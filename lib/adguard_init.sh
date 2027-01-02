#!/usr/bin/env bash
# ============================================================================
# lib/adguard_init.sh — Автоинициализация AdGuard Home через REST API
# ============================================================================

if [[ -n "${_AGH_INIT_LOADED:-}" ]]; then
    return 0
fi
_AGH_INIT_LOADED=1

# Построение JSON-массива шифрованных апстримов по SELECTED_UPSTREAMS
build_upstreams_json() {
    local csv="${1:-yandex_common}"
    local -a list=()
    local IFS=','
    local item
    for item in $csv; do
        case "$item" in
            yandex_common)
                list+=("https://common.dot.dns.yandex.net/dns-query" "tls://common.dot.dns.yandex.net")
                ;;
            yandex_safe)
                list+=("https://safe.dot.dns.yandex.net/dns-query" "tls://safe.dot.dns.yandex.net")
                ;;
            quad9)
                list+=("https://dns.quad9.net/dns-query" "tls://dns.quad9.net")
                ;;
            cloudflare)
                list+=("https://dns.cloudflare.com/dns-query" "tls://one.one.one.one")
                ;;
            adguard)
                list+=("https://dns.adguard-dns.com/dns-query" "tls://dns.adguard-dns.com")
                ;;
        esac
    done
    if (( ${#list[@]} == 0 )); then
        list+=("https://common.dot.dns.yandex.net/dns-query" "tls://common.dot.dns.yandex.net")
    fi
    printf '%s\n' "${list[@]}" | jq -R . | jq -s 'unique'
}

# Добавление блок-листа (идемпотентно — пропускает, если URL уже есть)
ensure_blocklist() {
    local name="$1"
    local url="$2"
    local existing_json="$3"

    if echo "$existing_json" | jq -e --arg u "$url" '(.filters // []) | any(.url == $u)' >/dev/null 2>&1; then
        log_info "Фильтр уже добавлен: ${name}"
        return 0
    fi

    local payload
    payload="$(jq -n --arg name "$name" --arg url "$url" '{name:$name, url:$url, whitelist:false}')"
    if AGH_API_TIMEOUT=60 agh_api_target local POST "/control/filtering/add_url" "$payload" >/dev/null 2>&1; then
        log_ok "Добавлен блок-лист: ${name}"
    else
        log_warn "Не удалось добавить блок-лист: ${name} (${url})"
    fi
}

# Включает http.doh.insecure_enabled: true строго внутри блока http -> doh (AdGuard Home v1.0+ / v0.107.44+)
patch_doh_insecure_yaml() {
    local yaml_file="$1"
    [[ -f "$yaml_file" ]] || return 1
    local tmp_yaml
    tmp_yaml="$(mktemp)"
    awk '
        /^[A-Za-z_][A-Za-z0-9_]*:/ {
            in_http = ($0 ~ /^http:/)
            in_doh = 0
        }
        in_http && /^  [A-Za-z_][A-Za-z0-9_]*:/ {
            in_doh = ($0 ~ /^  doh:/)
        }
        in_http && in_doh && /^    insecure_enabled:[[:space:]]*false[[:space:]]*$/ {
            print "    insecure_enabled: true"
            next
        }
        { print }
    ' "$yaml_file" > "$tmp_yaml"
    mv "$tmp_yaml" "$yaml_file"
}

doh_insecure_is_false() {
    local yaml_file="$1"
    [[ -f "$yaml_file" ]] || return 1
    awk '
        /^[A-Za-z_][A-Za-z0-9_]*:/ { in_http = ($0 ~ /^http:/); in_doh = 0 }
        in_http && /^  [A-Za-z_][A-Za-z0-9_]*:/ { in_doh = ($0 ~ /^  doh:/) }
        in_http && in_doh && /^    insecure_enabled:[[:space:]]*false[[:space:]]*$/ { found = 1 }
        END { exit(found ? 0 : 1) }
    ' "$yaml_file"
}

enable_insecure_doh_in_agh() {
    local yaml_file="${STACK_DIR}/data/conf/AdGuardHome.yaml"
    if ! doh_insecure_is_false "$yaml_file"; then
        return 0
    fi
    log_info "Включаю http.doh.insecure_enabled: true в AdGuardHome.yaml (для DoH через Nginx)..."
    docker compose -f "${STACK_DIR}/docker-compose.yml" stop adguardhome >/dev/null
    patch_doh_insecure_yaml "$yaml_file"
    docker compose -f "${STACK_DIR}/docker-compose.yml" start adguardhome >/dev/null
    wait_for_tcp_port "$AGH_INTERNAL_HOST" "$AGH_INTERNAL_PORT" 45 || {
        log_error "API AdGuard Home не поднялся после включения http.doh.insecure_enabled."
        return 1
    }
    sleep 2
    log_ok "DoH за обратным прокси Nginx (http.doh.insecure_enabled) активирован."
}

# Проверка доступности сервиса Safe Browsing (family.adguard-dns.com) из сети сервера
check_safebrowsing_reachable() {
    local code
    code="$(curl -4 -sS -o /dev/null --connect-timeout 3 --max-time 5 -w '%{http_code}' \
        "https://family.adguard-dns.com/dns-query?dns=AAABAAABAAAAAAAAA3lhbnJ1AgAAAEAA" 2>/dev/null || echo "000")"
    [[ "$code" != "000" && -n "$code" ]]
}

# --- [7] Полная инициализация AdGuard Home через REST API ---
step_init_adguard() {
    load_stack_env

    # 1. Проверяем, запущен ли AdGuard уже на 8080 или ждёт мастера на 3000
    if ! curl -sS -o /dev/null --max-time 2 "http://${AGH_INTERNAL_HOST}:${AGH_INTERNAL_PORT}/control/status" 2>/dev/null; then
        log_info "Ожидаю мастер первичной настройки AdGuard Home (127.0.0.1:${AGH_WIZARD_PORT})..."
        wait_for_tcp_port "$AGH_INTERNAL_HOST" "$AGH_WIZARD_PORT" 45 || {
            log_error "Мастер AdGuard Home не поднялся на порту ${AGH_WIZARD_PORT}."
            return 1
        }

        log_info "Выполняю первичную настройку через /control/install/configure..."
        local wizard_payload
        wizard_payload="$(jq -n \
            --arg web_ip "$AGH_INTERNAL_HOST" \
            --argjson web_port "$AGH_INTERNAL_PORT" \
            --arg user "$ADMIN_USER" \
            --arg pass "$ADMIN_PASS" \
            '{
                web: {ip: $web_ip, port: $web_port},
                dns: {ip: "0.0.0.0", port: 53},
                username: $user,
                password: $pass
            }')"

        local resp code tmp_resp
        tmp_resp="$(mktemp)"
        code="$(curl -sS -o "$tmp_resp" -w '%{http_code}' --max-time 15 \
            -X POST "http://${AGH_INTERNAL_HOST}:${AGH_WIZARD_PORT}/control/install/configure" \
            -H "Content-Type: application/json" \
            -d "$wizard_payload" || echo "000")"
        resp="$(cat "$tmp_resp")"
        rm -f "$tmp_resp"

        if [[ "$code" != "200" ]]; then
            log_error "Ошибка /control/install/configure (HTTP ${code}): ${resp}"
            return 1
        fi
        log_ok "Учётная запись и порты (Web 127.0.0.1:8080, DNS 0.0.0.0:53) применены."
    else
        log_info "AdGuard Home уже инициализирован на порту ${AGH_INTERNAL_PORT}."
    fi

    # 2. Ждём поднятия API на 127.0.0.1:8080
    log_info "Ожидаю готовность REST API на ${AGH_INTERNAL_HOST}:${AGH_INTERNAL_PORT}..."
    wait_for_tcp_port "$AGH_INTERNAL_HOST" "$AGH_INTERNAL_PORT" 45 || {
        log_error "API AdGuard Home не поднялся на порту ${AGH_INTERNAL_PORT}."
        return 1
    }
    sleep 2

    # 3. Настройка DNS (шифрованные апстримы, DNSSEC, Rate Limit, Trusted Proxies)
    log_info "Применяю настройки DNS (шифрованные апстримы, DNSSEC, Rate Limit = 20)..."
    local upstreams_json rl_wl_json dns_payload
    upstreams_json="$(build_upstreams_json "${SELECTED_UPSTREAMS:-yandex_common}")"
    rl_wl_json='[]'
    if [[ "${PORT53_POLICY:-closed}" == "office" && -n "${OFFICE_CIDR:-}" ]]; then
        rl_wl_json="$(jq -n --arg c "$OFFICE_CIDR" '[$c]')"
    fi
    dns_payload="$(jq -n \
        --argjson upstreams "$upstreams_json" \
        --argjson rl_wl "$rl_wl_json" \
        '{
            upstream_dns: $upstreams,
            bootstrap_dns: ["77.88.8.8", "77.88.8.1", "1.1.1.1"],
            fallback_dns: ["https://common.dot.dns.yandex.net/dns-query"],
            upstream_mode: "load_balance",
            dnssec_enabled: true,
            ratelimit: 20,
            ratelimit_whitelist: $rl_wl,
            ratelimit_subnet_len_ipv4: 24,
            ratelimit_subnet_len_ipv6: 56,
            blocking_mode: "default",
            cache_size: 4194304,
            cache_optimistic: true,
            trusted_proxies: ["127.0.0.1/32", "::1/128"]
        }')"
    agh_api_target local POST "/control/dns_config" "$dns_payload" >/dev/null || {
        log_error "Не удалось применить /control/dns_config."
        return 1
    }
    log_ok "Настройки DNS и защита от DDoS (RateLimit + DNSSEC) применены."

    # 4. Настройка TLS в AdGuard Home (DoH через Nginx + опционально DoT 853 / DoQ 784)
    if [[ "${NET_MODE:-lan}" == "domain" && -n "${DOMAIN_NAME:-}" ]]; then
        local dot_port=853 doq_port=784
        [[ "${ENABLE_DOT:-true}" == "false" ]] && dot_port=0
        [[ "${ENABLE_DOQ:-true}" == "false" ]] && doq_port=0
        log_info "Включаю шифрование DNS (DoH 443, DoT=${dot_port}, DoQ=${doq_port})..."
        local tls_payload
        tls_payload="$(jq -n \
            --arg domain "$DOMAIN_NAME" \
            --arg cert "$CERT_PATH" \
            --arg key "$KEY_PATH" \
            --argjson dot "$dot_port" \
            --argjson doq "$doq_port" \
            '{
                enabled: true,
                server_name: $domain,
                force_https: false,
                port_https: 0,
                port_dns_over_tls: $dot,
                port_dns_over_quic: $doq,
                port_dnscrypt: 0,
                allow_unencrypted_doh: true,
                serve_plain_dns: true,
                certificate_path: $cert,
                private_key_path: $key,
                strict_sni_check: false
            }')"
        agh_api_target local POST "/control/tls/configure" "$tls_payload" >/dev/null || {
            log_error "Не удалось применить /control/tls/configure."
            return 1
        }
        enable_insecure_doh_in_agh || return 1
        log_ok "Шифрование DNS активировано (DoH 443, DoT=${dot_port}, DoQ=${doq_port})."
    fi

    # 5. Настройка корпоративных блок-листов и Safe Browsing
    log_info "Настраиваю корпоративные списки фильтрации (реклама RU + малварь + фишинг + угрозы)..."
    local filt_cfg
    filt_cfg='{"enabled":true,"interval":24}'
    agh_api_target local POST "/control/filtering/config" "$filt_cfg" >/dev/null || true

    local existing_filters
    existing_filters="$(agh_api_target local GET "/control/filtering/status" 2>/dev/null || echo '{}')"

    ensure_blocklist "AdGuard DNS filter" \
        "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt" "$existing_filters"
    ensure_blocklist "AdGuard Russian filter" \
        "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/filters/filter_1_Russian/filter.txt" "$existing_filters"
    ensure_blocklist "Malicious URL Blocklist (URLHaus)" \
        "https://adguardteam.github.io/HostlistsRegistry/assets/filter_11.txt" "$existing_filters"
    ensure_blocklist "Phishing URL Blocklist (PhishTank+OpenPhish)" \
        "https://adguardteam.github.io/HostlistsRegistry/assets/filter_30.txt" "$existing_filters"
    ensure_blocklist "HaGeZi Threat Intelligence Feeds" \
        "https://adguardteam.github.io/HostlistsRegistry/assets/filter_44.txt" "$existing_filters"

    # Включаем встроенный Safe Browsing только если family.adguard-dns.com реально доступен из сети
    if check_safebrowsing_reachable; then
        agh_api_target local POST "/control/safebrowsing/enable" >/dev/null 2>&1 || true
        log_ok "Списки фильтрации и Safe Browsing настроены."
    else
        agh_api_target local POST "/control/safebrowsing/disable" >/dev/null 2>&1 || true
        log_warn "Safe Browsing (family.adguard-dns.com) недоступен из сети — оставляю выключенным, чтобы не вызывать таймауты DNS."
        log_ok "Списки фильтрации (реклама RU + малварь + фишинг + угрозы) настроены."
    fi

    # Запускаем обновление баз с увеличенным таймаутом
    AGH_API_TIMEOUT=60 agh_api_target local POST "/control/filtering/refresh" '{"whitelist":false}' >/dev/null 2>&1 || true
}

verify_init_adguard() {
    local status_json
    status_json="$(agh_api_target local GET "/control/status" 2>/dev/null || echo "")"
    if [[ -z "$status_json" ]]; then
        log_error "REST API AdGuard Home не отвечает на /control/status."
        return 1
    fi
    local running version
    running="$(echo "$status_json" | jq -r '.running // false')"
    version="$(echo "$status_json" | jq -r '.version // "unknown"')"
    if [[ "$running" != "true" ]]; then
        log_error "AdGuard Home сообщает running=${running}."
        return 1
    fi
    log_ok "AdGuard Home ${version} активен, API проверен."
}
