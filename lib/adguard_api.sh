#!/usr/bin/env bash
# ============================================================================
# lib/adguard_api.sh — Единый клиент REST API AdGuard Home (local + secondary SSH)
# ============================================================================

if [[ -n "${_AGH_API_LOADED:-}" ]]; then
    return 0
fi
_AGH_API_LOADED=1

# Активный контекст для панели управления: local | secondary
ACTIVE_NODE="${ACTIVE_NODE:-local}"

# Базовые опции SSH для неинтерактивного подключения к Secondary
_ssh_secondary_opts() {
    local port="${SECONDARY_SSH_PORT:-22}"
    printf '%s\n' \
        "-i" "$SSH_SYNC_KEY" \
        "-p" "$port" \
        "-o" "BatchMode=yes" \
        "-o" "ConnectTimeout=6" \
        "-o" "StrictHostKeyChecking=accept-new" \
        "-o" "ServerAliveInterval=5" \
        "-o" "ServerAliveCountMax=2"
}

# Проверка наличия настроенного Secondary
has_secondary_configured() {
    load_stack_env
    [[ -n "${SECONDARY_HOST:-}" && -f "$SSH_SYNC_KEY" ]]
}

# Выполнение произвольного bash-кода на local или secondary (код передаётся через stdin)
node_exec_stdin() {
    local target="$1"
    shift
    if [[ "$target" == "local" ]]; then
        bash -s -- "$@"
    else
        load_stack_env
        [[ -n "${SECONDARY_HOST:-}" ]] || { log_error "Резервный узел не привязан."; return 1; }
        local -a opts=()
        mapfile -t opts < <(_ssh_secondary_opts)
        local cmd="bash -s"
        if (( $# > 0 )); then
            local arg
            cmd+=" --"
            for arg in "$@"; do
                cmd+=" $(printf '%q' "$arg")"
            done
        fi
        ssh "${opts[@]}" "${SECONDARY_SSH_USER:-root}@${SECONDARY_HOST}" "$cmd"
    fi
}

# Выполнение команды с аргументами на local или secondary
node_test_ssh() {
    has_secondary_configured || return 1
    local -a opts=()
    mapfile -t opts < <(_ssh_secondary_opts)
    ssh "${opts[@]}" "${SECONDARY_SSH_USER:-root}@${SECONDARY_HOST}" "echo ok" 2>/dev/null | grep -qx "ok"
}

# ============================================================================
# agh_api_target <local|secondary> <METHOD> <ENDPOINT> [JSON_BODY]
# Выводит тело ответа в stdout; возвращает 0 при HTTP 2xx, иначе 1
# ============================================================================
agh_api_target() {
    local target="$1"
    local method="$2"
    local endpoint="$3"
    local body="${4:-}"
    local timeout="${AGH_API_TIMEOUT:-15}"

    if [[ "$target" == "local" ]]; then
        load_stack_env
        local url="http://${AGH_INTERNAL_HOST}:${AGH_INTERNAL_PORT}${endpoint}"
        local tmp_out http_code
        tmp_out="$(mktemp)"

        if [[ -n "$body" ]]; then
            http_code="$(curl -sS -o "$tmp_out" -w '%{http_code}' --max-time "$timeout" \
                -X "$method" \
                -u "${ADMIN_USER}:${ADMIN_PASS}" \
                -H "Content-Type: application/json" \
                -d "$body" \
                "$url" 2>/dev/null || echo "000")"
        else
            http_code="$(curl -sS -o "$tmp_out" -w '%{http_code}' --max-time "$timeout" \
                -X "$method" \
                -u "${ADMIN_USER}:${ADMIN_PASS}" \
                "$url" 2>/dev/null || echo "000")"
        fi

        cat "$tmp_out"
        rm -f "$tmp_out"
        [[ "$http_code" =~ ^2[0-9][0-9]$ ]]
    else
        load_stack_env
        [[ -n "${SECONDARY_HOST:-}" ]] || { log_error "Резервный узел не привязан."; return 1; }
        local body_b64=""
        if [[ -n "$body" ]]; then
            body_b64="$(printf '%s' "$body" | base64 -w 0 2>/dev/null || printf '%s' "$body" | base64 | tr -d '\n')"
        fi

        local -a opts=()
        mapfile -t opts < <(_ssh_secondary_opts)
        # Пароль читается локально на Secondary из /etc/adguard-stack/credentials.env (chmod 600)
        ssh "${opts[@]}" "${SECONDARY_SSH_USER:-root}@${SECONDARY_HOST}" \
            bash -s -- "$method" "$endpoint" "$body_b64" "$timeout" <<'REMOTE_EOF'
set -euo pipefail
METHOD="$1"
ENDPOINT="$2"
BODY_B64="${3:-}"
TIMEOUT="${4:-15}"
# shellcheck disable=SC1091
source /etc/adguard-stack/credentials.env
URL="http://127.0.0.1:8080${ENDPOINT}"
TMP_OUT="$(mktemp)"
trap 'rm -f "$TMP_OUT"' EXIT
if [[ -n "$BODY_B64" ]]; then
    BODY="$(printf '%s' "$BODY_B64" | base64 -d)"
    CODE="$(curl -sS -o "$TMP_OUT" -w '%{http_code}' --max-time "$TIMEOUT" \
        -X "$METHOD" -u "${ADMIN_USER}:${ADMIN_PASS}" \
        -H "Content-Type: application/json" -d "$BODY" "$URL" 2>/dev/null || echo "000")"
else
    CODE="$(curl -sS -o "$TMP_OUT" -w '%{http_code}' --max-time "$TIMEOUT" \
        -X "$METHOD" -u "${ADMIN_USER}:${ADMIN_PASS}" "$URL" 2>/dev/null || echo "000")"
fi
cat "$TMP_OUT"
[[ "$CODE" =~ ^2[0-9][0-9]$ ]]
REMOTE_EOF
    fi
}

# Вызов API для текущего активного узла в панели (ACTIVE_NODE)
agh_api() {
    local method="$1"
    local endpoint="$2"
    local body="${3:-}"
    agh_api_target "${ACTIVE_NODE:-local}" "$method" "$endpoint" "$body"
}

# Быстрая проверка доступности API на указанном узле
agh_api_ping() {
    local target="${1:-local}"
    agh_api_target "$target" GET "/control/status" >/dev/null 2>&1
}

# Сбор системных метрик (CPU, RAM, Disk, Load, Uptime, Docker, UFW, Fail2ban, WebPanel) в JSON
collect_node_system_metrics() {
    local target="${1:-local}"
    node_exec_stdin "$target" <<'METRICS_EOF'
set -u
# CPU usage (короткий замер 0.25с по /proc/stat)
read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
sleep 0.25
read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
t1=$((u1+n1+s1+i1+w1+q1+sq1+st1))
t2=$((u2+n2+s2+i2+w2+q2+sq2+st2))
dt=$((t2-t1))
di=$(( (i2+w2) - (i1+w1) ))
cpu_pct=0
if (( dt > 0 )); then
    cpu_pct=$(( (100 * (dt - di)) / dt ))
fi

# RAM
read -r mem_total mem_used < <(free -m | awk '/^Mem:/ {print $2, $3}')
mem_pct=0
if (( mem_total > 0 )); then
    mem_pct=$(( (100 * mem_used) / mem_total ))
fi

# Disk /
read -r disk_used disk_total disk_pct < <(df -BG --output=used,size,pcent / | tail -1 | tr -d 'G%')

# Load & Uptime
load_avg="$(awk '{print $1", "$2", "$3}' /proc/loadavg)"
uptime_str="$(uptime -p 2>/dev/null | sed 's/^up //' || echo 'n/a')"

# Containers
agh_state="$(docker inspect -f '{{.State.Status}}' agh-dns 2>/dev/null || echo 'stopped')"
nginx_state="$(docker inspect -f '{{.State.Status}}' agh-nginx 2>/dev/null || echo 'stopped')"

# UFW & Fail2ban (кэшируем на 30 сек, т.к. оба вызывают python3 и грузят 1 vCPU)
slow_cache="/run/agh_slow_metrics.cache"
now_ts="$(date +%s)"
cache_valid=0
if [[ -f "$slow_cache" ]]; then
    cache_mtime="$(stat -c %Y "$slow_cache" 2>/dev/null || echo 0)"
    if (( now_ts - cache_mtime < 30 )); then
        cache_valid=1
    fi
fi
if (( cache_valid == 1 )); then
    read -r ufw_state f2b_banned < "$slow_cache"
else
    ufw_state="$(ufw status 2>/dev/null | awk '/^Status:/ {print $2}' || echo 'unknown')"
    f2b_banned="$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/ {gsub(/ /,"",$2); print $2}' || echo '0')"
    ufw_state="${ufw_state:-unknown}"
    f2b_banned="${f2b_banned:-0}"
    printf '%s %s\n' "$ufw_state" "$f2b_banned" > "$slow_cache" 2>/dev/null || true
fi
ufw_state="${ufw_state:-unknown}"
f2b_banned="${f2b_banned:-0}"

# Stack env metadata
web_state="closed"
web_until="closed"
node_role="primary"
server_ip=""
domain_name=""
if [[ -f /etc/adguard-stack/stack.env ]]; then
    # shellcheck disable=SC1091
    source /etc/adguard-stack/stack.env
    web_state="${WEB_PANEL_STATE:-closed}"
    web_until="${WEB_PANEL_UNTIL:-closed}"
    node_role="${NODE_ROLE:-primary}"
    server_ip="${SERVER_IP:-}"
    domain_name="${DOMAIN_NAME:-}"
fi

jq -n \
    --argjson cpu_pct "${cpu_pct:-0}" \
    --argjson mem_used "${mem_used:-0}" \
    --argjson mem_total "${mem_total:-1}" \
    --argjson mem_pct "${mem_pct:-0}" \
    --argjson disk_used "${disk_used:-0}" \
    --argjson disk_total "${disk_total:-1}" \
    --argjson disk_pct "${disk_pct:-0}" \
    --arg load_avg "$load_avg" \
    --arg uptime "$uptime_str" \
    --arg agh_state "$agh_state" \
    --arg nginx_state "$nginx_state" \
    --arg ufw_state "$ufw_state" \
    --arg f2b_banned "$f2b_banned" \
    --arg web_state "$web_state" \
    --arg web_until "$web_until" \
    --arg node_role "$node_role" \
    --arg server_ip "$server_ip" \
    --arg domain_name "$domain_name" \
    '{
        cpu_pct: $cpu_pct,
        mem_used: $mem_used,
        mem_total: $mem_total,
        mem_pct: $mem_pct,
        disk_used: $disk_used,
        disk_total: $disk_total,
        disk_pct: $disk_pct,
        load_avg: $load_avg,
        uptime: $uptime,
        agh_state: $agh_state,
        nginx_state: $nginx_state,
        ufw_state: $ufw_state,
        f2b_banned: $f2b_banned,
        web_state: $web_state,
        web_until: $web_until,
        node_role: $node_role,
        server_ip: $server_ip,
        domain_name: $domain_name
    }'
METRICS_EOF
}
