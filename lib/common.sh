#!/usr/bin/env bash
# ============================================================================
# lib/common.sh — Общие константы, логирование, валидаторы и работа с конфигом
# ============================================================================

# Защита от повторного подключения
if [[ -n "${_AGH_COMMON_LOADED:-}" ]]; then
    return 0
fi
_AGH_COMMON_LOADED=1

# --- Основные пути и константы ---
STACK_DIR="${STACK_DIR:-/opt/adguard-stack}"
CONFIG_DIR="${CONFIG_DIR:-/etc/adguard-stack}"
STACK_ENV="${STACK_ENV:-${CONFIG_DIR}/stack.env}"
CREDS_ENV="${CREDS_ENV:-${CONFIG_DIR}/credentials.env}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/adguard-stack}"
LOG_DIR="${LOG_DIR:-/var/log/adguard-stack}"
SSH_SYNC_KEY="${SSH_SYNC_KEY:-/root/.ssh/agh_sync_ed25519}"

AGH_INTERNAL_HOST="127.0.0.1"
AGH_INTERNAL_PORT="8080"
AGH_WIZARD_PORT="3000"
AGH_CONTAINER="agh-dns"
NGINX_CONTAINER="agh-nginx"

# --- Цвета ANSI ---
C_RED='\033[0;31m'
C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_BLUE='\033[0;34m'
C_CYAN='\033[0;36m'
C_GRAY='\033[0;90m'
C_BOLD='\033[1m'
C_NC='\033[0m'

# --- Логирование ---
log_info()    { echo -e "${C_BLUE}[INFO]${C_NC} $*"; }
log_ok()      { echo -e "${C_GREEN}[ OK ]${C_NC} $*"; }
log_warn()    { echo -e "${C_YELLOW}[WARN]${C_NC} $*" >&2; }
log_error()   { echo -e "${C_RED}[ERR ]${C_NC} $*" >&2; }
log_step()    { echo -e "\n${C_CYAN}${C_BOLD}══════════════════════════════════════════════════════════════${C_NC}\n${C_CYAN}${C_BOLD}  $*${C_NC}\n${C_CYAN}${C_BOLD}══════════════════════════════════════════════════════════════${C_NC}"; }
die()         { log_error "$*"; exit 1; }

# --- Проверка root и TTY ---
require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        die "Требуются права root. Запустите через sudo."
    fi
}

ensure_tty() {
    if [[ ! -t 0 ]]; then
        if [[ -t 1 && -c /dev/tty ]]; then
            exec </dev/tty
        else
            die "Требуется интерактивный терминал (tty). Запустите скрипт вручную из SSH-сессии."
        fi
    fi
}

# --- Валидаторы ---
validate_domain() {
    local domain="$1"
    [[ -n "$domain" && ${#domain} -le 253 ]] || return 1
    [[ "$domain" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]
}

validate_email() {
    local email="$1"
    [[ "$email" =~ ^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$ ]]
}

validate_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets=($ip)
    local o
    for o in "${octets[@]}"; do
        (( o >= 0 && o <= 255 )) || return 1
    done
    return 0
}

validate_ipv4_or_cidr() {
    local val="$1"
    if [[ "$val" == */* ]]; then
        local ip="${val%/*}"
        local prefix="${val#*/}"
        validate_ipv4 "$ip" || return 1
        [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
        (( prefix >= 0 && prefix <= 32 ))
    else
        validate_ipv4 "$val"
    fi
}

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    (( port >= 1 && port <= 65535 ))
}

# --- Сетевые хелперы ---
detect_local_ip() {
    local ip=""
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
    if [[ -z "$ip" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    echo "${ip:-127.0.0.1}"
}

detect_public_ip() {
    local ip=""
    ip="$(curl -fsS -4 --max-time 4 https://ifconfig.me 2>/dev/null || curl -fsS -4 --max-time 4 https://api.ipify.org 2>/dev/null || true)"
    if validate_ipv4 "$ip"; then
        echo "$ip"
    else
        echo ""
    fi
}

wait_for_tcp_port() {
    local host="$1"
    local port="$2"
    local tries="${3:-45}"
    local i
    for (( i=1; i<=tries; i++ )); do
        if curl -sS -o /dev/null --max-time 2 "http://${host}:${port}/" 2>/dev/null; then
            return 0
        fi
        if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "(${host}|0\.0\.0\.0|\[::\]):${port}$"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# --- Работа с stack.env и credentials.env ---
init_config_storage() {
    mkdir -p "$CONFIG_DIR" "$LOG_DIR" "$BACKUP_DIR"
    chmod 700 "$CONFIG_DIR"
    if [[ ! -f "$STACK_ENV" ]]; then
        : > "$STACK_ENV"
        chmod 600 "$STACK_ENV"
    fi
    if [[ ! -f "$CREDS_ENV" ]]; then
        : > "$CREDS_ENV"
        chmod 600 "$CREDS_ENV"
    fi
}

# Безопасная запись KEY=VALUE в env-файл (с экранированием printf %q)
set_env_var() {
    local file="$1"
    local key="$2"
    local val="$3"
    local escaped tmp_file
    printf -v escaped '%q' "$val"

    mkdir -p "$(dirname "$file")"
    tmp_file="$(mktemp "${file}.XXXXXX")"
    if [[ -f "$file" ]]; then
        grep -v "^${key}=" "$file" > "$tmp_file" || true
    fi
    printf '%s=%s\n' "$key" "$escaped" >> "$tmp_file"
    chmod 600 "$tmp_file"
    mv "$tmp_file" "$file"
}

load_stack_env() {
    if [[ -f "$STACK_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$STACK_ENV"
    fi
    if [[ -f "$CREDS_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$CREDS_ENV"
    fi
}

# --- Выполнение этапа с проверкой и выбором при ошибке ---
run_verified_step() {
    local title="$1"
    local action_fn="$2"
    local verify_fn="$3"
    local hint_text="${4:-}"

    while true; do
        log_step "$title"
        local action_rc=0
        set +e
        "$action_fn"
        action_rc=$?
        set -e

        local verify_rc=0
        if (( action_rc == 0 )); then
            set +e
            "$verify_fn"
            verify_rc=$?
            set -e
        else
            verify_rc=1
        fi

        if (( action_rc == 0 && verify_rc == 0 )); then
            log_ok "Этап подтверждён: $title"
            return 0
        fi

        log_error "Проверка этапа не пройдена: $title (action_rc=${action_rc}, verify_rc=${verify_rc})"
        if [[ -n "$hint_text" ]]; then
            echo ""
            echo -e "${C_YELLOW}Что проверить и как исправить:${C_NC}"
            echo -e "$hint_text"
        fi
        echo ""
        echo -e "  ${C_YELLOW}[R]${C_NC} Повторить этот этап"
        echo -e "  ${C_YELLOW}[S]${C_NC} Продолжить на свой риск (пропустить проверку)"
        echo -e "  ${C_YELLOW}[Q]${C_NC} Прервать установку"
        local choice=""
        read -rp "Выберите действие [R/s/q]: " choice || die "Ввод прерван."
        case "${choice:-R}" in
            [RrКк]) continue ;;
            [SsЫы]) log_warn "Этап продолжен без подтверждения проверки."; return 0 ;;
            [QqЙй]) die "Установка прервана администратором на этапе: $title" ;;
            *) log_warn "Неизвестный выбор, повторяем этап..." ;;
        esac
    done
}

# --- Быстрая проверка доступности одного URL (IPv4 + диагностика TCP/TLS) ---
# Выводит статус и возвращает 0, если получен любой HTTP-ответ (>000)
probe_endpoint() {
    local label="$1"
    local url="$2"
    local impact="$3"
    local raw code tcp tls tot

    raw="$(curl -4 -sS -o /dev/null --connect-timeout 4 --max-time 8 \
        -w '%{http_code} %{time_connect} %{time_appconnect} %{time_total}' \
        "$url" 2>/dev/null || true)"
    IFS=' ' read -r code tcp tls tot <<< "${raw:-000 0 0 0}"

    if [[ "$code" != "000" && -n "$code" ]]; then
        printf "  ${C_GREEN}[ OK ]${C_NC} %-34s HTTP=%-3s (${tot}s)\n" "$label" "$code"
        return 0
    fi

    if [[ "$url" == https://* && "$tcp" != "0.000000" && "$tcp" != "0" && ( "$tls" == "0.000000" || "$tls" == "0" ) ]]; then
        printf "  ${C_RED}[FAIL]${C_NC} %-34s TCP ок (%ss), но TLS завис/сброшен (ТСПУ/DPI или MTU) -> %s\n" "$label" "$tcp" "$impact"
    else
        printf "  ${C_RED}[FAIL]${C_NC} %-34s недоступен (timeout/reset) -> %s\n" "$label" "$impact"
    fi
    return 1
}

# --- Предполётная проверка сети под выбранные параметры установки ---
preflight_network_check() {
    if ! command -v curl >/dev/null 2>&1; then
        log_warn "curl ещё не установлен — пропускаю предполётную проверку сети."
        return 0
    fi

    while true; do
        log_step "[0/7] Предполётная проверка сети (доступность репозиториев и сервисов)"
        local fails=0
        local need_ru_mirrors=0
        local bad_foreign_upstreams=0
        local acme_failed=0

        if ! probe_endpoint "Ubuntu APT (archive.ubuntu.com)" \
            "http://archive.ubuntu.com/ubuntu/dists/jammy/InRelease" \
            "шаг [1/7] (пакеты ОС)"; then
            fails=$((fails + 1))
            need_ru_mirrors=1
        fi

        if ! command -v docker >/dev/null 2>&1 || [[ -f /etc/apt/sources.list.d/docker.list ]]; then
            if ! probe_endpoint "Docker APT (download.docker.com)" \
                "https://download.docker.com/linux/ubuntu/dists/jammy/InRelease" \
                "шаги [1/7] и [4/7]"; then
                fails=$((fails + 1))
                need_ru_mirrors=1
            fi
        fi

        if ! probe_endpoint "Docker Hub (registry-1.docker.io)" \
            "https://registry-1.docker.io/v2/" \
            "шаг [6/7] (загрузка образов)"; then
            fails=$((fails + 1))
            need_ru_mirrors=1
        fi

        if [[ "${SSL_MODE:-}" == "letsencrypt" ]]; then
            if ! probe_endpoint "Let's Encrypt ACME" \
                "https://acme-v02.api.letsencrypt.org/directory" \
                "шаг [5/7] (выпуск SSL)"; then
                fails=$((fails + 1))
                acme_failed=1
            fi
        fi

        local -a ups=()
        IFS=',' read -r -a ups <<< "${SELECTED_UPSTREAMS:-yandex_common}"
        local up
        for up in "${ups[@]}"; do
            case "$up" in
                yandex_common)
                    probe_endpoint "Upstream: Яндекс DNS (DoH)" \
                        "https://common.dot.dns.yandex.net/dns-query" \
                        "резолвинг в шаге [7/7]" || fails=$((fails + 1))
                    ;;
                yandex_safe)
                    probe_endpoint "Upstream: Яндекс Безопасный" \
                        "https://safe.dot.dns.yandex.net/dns-query" \
                        "резолвинг в шаге [7/7]" || fails=$((fails + 1))
                    ;;
                quad9)
                    if ! probe_endpoint "Upstream: Quad9 (DoH)" \
                        "https://dns.quad9.net/dns-query" \
                        "резолвинг в шаге [7/7]"; then
                        fails=$((fails + 1))
                        bad_foreign_upstreams=1
                    fi
                    ;;
                cloudflare)
                    if ! probe_endpoint "Upstream: Cloudflare (DoH)" \
                        "https://dns.cloudflare.com/dns-query" \
                        "резолвинг в шаге [7/7]"; then
                        fails=$((fails + 1))
                        bad_foreign_upstreams=1
                    fi
                    ;;
                adguard)
                    if ! probe_endpoint "Upstream: AdGuard DNS (DoH)" \
                        "https://dns.adguard-dns.com/dns-query" \
                        "резолвинг в шаге [7/7]"; then
                        fails=$((fails + 1))
                        bad_foreign_upstreams=1
                    fi
                    ;;
            esac
        done

        probe_endpoint "Blocklists (adguardteam.github.io)" \
            "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt" \
            "шаг [7/7] (списки фильтрации)" || fails=$((fails + 1))

        if (( fails == 0 )); then
            log_ok "Все необходимые внешние сервисы доступны."
            return 0
        fi

        echo ""
        log_warn "Обнаружено проблемных адресов: ${fails}."

        local ru_mirrors_ok=0
        if (( need_ru_mirrors == 1 )); then
            echo ""
            log_info "Проверяю доступность российских зеркал (APT + Docker Hub)..."
            local m_ok=0
            probe_endpoint "RU Mirror: Yandex APT" \
                "https://mirror.yandex.ru/ubuntu/dists/jammy/InRelease" \
                "замена archive.ubuntu.com" && m_ok=$((m_ok + 1)) || true
            probe_endpoint "RU Mirror: Timeweb Docker Hub" \
                "https://dockerhub.timeweb.cloud/v2/" \
                "замена registry-1.docker.io" && m_ok=$((m_ok + 1)) || true
            if (( m_ok >= 1 )); then
                ru_mirrors_ok=1
            fi
        fi

        echo ""
        echo -e "${C_YELLOW}Рекомендации:${C_NC}"
        if (( ru_mirrors_ok == 1 )); then
            echo "  • Выберите [M] ниже, чтобы автоматически переключить APT на mirror.yandex.ru"
            echo "    и Docker Hub на зеркала (timeweb / gitverse / gcr)."
        fi
        if (( bad_foreign_upstreams == 1 )); then
            echo "  • Недоступные зарубежные апстримы (Cloudflare/Quad9/AdGuard) при выборе [M]"
            echo "    будут заменены на Яндекс DNS (common.dot.dns.yandex.net + safe.dot.dns.yandex.net)."
        fi
        if (( acme_failed == 1 )); then
            echo "  • Let's Encrypt (acme-v02.api.letsencrypt.org) недоступен напрямую —"
            echo "    понадобится либо прокси, либо готовый сертификат (.crt/.key), либо зарубежный VPS."
        fi
        echo ""
        if (( ru_mirrors_ok == 1 || bad_foreign_upstreams == 1 )); then
            echo -e "  ${C_GREEN}[M]${C_NC} Включить российские зеркала / Яндекс-апстримы автоматически и продолжить"
        fi
        echo -e "  ${C_YELLOW}[R]${C_NC} Повторить проверку сети"
        echo -e "  ${C_YELLOW}[C]${C_NC} Продолжить установку на свой риск"
        echo -e "  ${C_YELLOW}[Q]${C_NC} Прервать установку"
        local pchoice=""
        local default_choice="R"
        (( ru_mirrors_ok == 1 || bad_foreign_upstreams == 1 )) && default_choice="M"
        read -rp "Выберите действие [${default_choice}]: " pchoice || die "Ввод прерван."
        case "${pchoice:-$default_choice}" in
            [MmЬь])
                USE_RU_MIRRORS="true"
                set_env_var "$STACK_ENV" "USE_RU_MIRRORS" "true"
                if (( bad_foreign_upstreams == 1 )); then
                    SELECTED_UPSTREAMS="yandex_common,yandex_safe"
                    set_env_var "$STACK_ENV" "SELECTED_UPSTREAMS" "$SELECTED_UPSTREAMS"
                    log_ok "Апстримы переключены на Яндекс DNS (common + safe)."
                fi
                log_ok "Российские зеркала включены (APT: mirror.yandex.ru, Docker Hub: timeweb/gitverse/gcr)."
                return 0
                ;;
            [RrКк]) continue ;;
            [CcСс]) log_warn "Продолжаю установку несмотря на проблемы с сетью."; return 0 ;;
            [QqЙй]) die "Установка прервана после предполётной проверки сети." ;;
            *) log_warn "Неизвестный выбор, повторяем проверку..." ;;
        esac
    done
}

# --- Запрос подтверждения да/нет ---
ask_yes_no() {
    local prompt="$1"
    local default="${2:-N}"
    local suffix="[y/N]"
    [[ "$default" =~ ^[Yy]$ ]] && suffix="[Y/n]"
    local ans=""
    read -rp "${prompt} ${suffix}: " ans || die "Ввод прерван."
    ans="${ans:-$default}"
    [[ "$ans" =~ ^[YyДд]$ ]]
}
