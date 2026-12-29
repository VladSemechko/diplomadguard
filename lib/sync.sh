#!/usr/bin/env bash
# ============================================================================
# lib/sync.sh — Синхронизация конфигурации Primary -> Secondary через REST API по SSH
# ============================================================================

if [[ -n "${_AGH_SYNC_LOADED:-}" ]]; then
    return 0
fi
_AGH_SYNC_LOADED=1

SYNC_LOG="${LOG_DIR:-/var/log/adguard-stack}/sync.log"

_sync_log() {
    mkdir -p "$(dirname "$SYNC_LOG")"
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$SYNC_LOG" >/dev/null
}

# --- Полная синхронизация настроек Primary -> Secondary ---
sync_primary_to_secondary() {
    load_stack_env
    if [[ "${NODE_ROLE:-primary}" != "primary" ]]; then
        log_error "Синхронизацию можно запускать только с основного узла (Primary)."
        return 1
    fi
    if ! has_secondary_configured; then
        log_error "Резервный узел (Secondary) не привязан."
        return 1
    fi

    _sync_log "Старт синхронизации Primary -> Secondary (${SECONDARY_HOST}:${SECONDARY_SSH_PORT:-22})"

    if ! agh_api_ping local; then
        _sync_log "ОШИБКА: API Primary недоступен."
        set_env_var "$STACK_ENV" "LAST_SYNC_STATUS" "ERROR: Primary API unreachable"
        return 1
    fi
    if ! agh_api_ping secondary; then
        _sync_log "ОШИБКА: API Secondary (${SECONDARY_HOST}) недоступен по SSH."
        set_env_var "$STACK_ENV" "LAST_SYNC_STATUS" "ERROR: Secondary unreachable"
        return 1
    fi

    local errors=0

    # 1. Настройки DNS (апстримы, bootstrap, DNSSEC, RateLimit, кэш, blocking_mode)
    local dns_info dns_cfg
    dns_info="$(agh_api_target local GET "/control/dns_info" 2>/dev/null || echo "")"
    if [[ -n "$dns_info" ]]; then
        dns_cfg="$(echo "$dns_info" | jq '{
            upstream_dns,
            bootstrap_dns,
            fallback_dns,
            upstream_mode,
            dnssec_enabled,
            ratelimit,
            ratelimit_subnet_len_ipv4,
            ratelimit_subnet_len_ipv6,
            blocking_mode,
            blocking_ipv4,
            blocking_ipv6,
            edns_cs_enabled,
            disable_ipv6,
            cache_size,
            cache_ttl_min,
            cache_ttl_max,
            cache_optimistic
        } | with_entries(select(.value != null))')"
        if agh_api_target secondary POST "/control/dns_config" "$dns_cfg" >/dev/null 2>&1; then
            _sync_log "OK: dns_config синхронизирован"
        else
            _sync_log "WARN: ошибка синхронизации dns_config"
            (( errors++ )) || true
        fi
    fi

    # 2. Фильтры (чёрные списки, белые списки, пользовательские правила, интервал)
    local p_filt s_filt
    p_filt="$(agh_api_target local GET "/control/filtering/status" 2>/dev/null || echo "")"
    s_filt="$(agh_api_target secondary GET "/control/filtering/status" 2>/dev/null || echo "")"

    if [[ -n "$p_filt" && -n "$s_filt" ]]; then
        # Интервал и включённость фильтрации
        local f_cfg
        f_cfg="$(echo "$p_filt" | jq '{enabled: .enabled, interval: .interval}')"
        agh_api_target secondary POST "/control/filtering/config" "$f_cfg" >/dev/null 2>&1 || (( errors++ )) || true

        # Пользовательские правила
        local rules_payload
        rules_payload="$(echo "$p_filt" | jq '{rules: (.user_rules // [])}')"
        agh_api_target secondary POST "/control/filtering/set_rules" "$rules_payload" >/dev/null 2>&1 || (( errors++ )) || true

        # Синхронизация списков URL (whitelist=false и whitelist=true)
        local wl_flag key
        for wl_flag in false true; do
            key="filters"
            [[ "$wl_flag" == "true" ]] && key="whitelist_filters"

            # Удаляем списки, которых больше нет на Primary
            local rm_url
            while IFS= read -r rm_url; do
                [[ -z "$rm_url" ]] && continue
                if ! echo "$p_filt" | jq -e --arg k "$key" --arg u "$rm_url" '(.[$k] // []) | any(.url == $u)' >/dev/null 2>&1; then
                    local rm_payload
                    rm_payload="$(jq -n --arg u "$rm_url" --argjson wl "$wl_flag" '{url:$u, whitelist:$wl}')"
                    agh_api_target secondary POST "/control/filtering/remove_url" "$rm_payload" >/dev/null 2>&1 || true
                fi
            done < <(echo "$s_filt" | jq -r --arg k "$key" '(.[$k] // [])[].url')

            # Добавляем или обновляем списки с Primary
            local row
            while IFS= read -r row; do
                [[ -z "$row" ]] && continue
                local f_url f_name f_en
                f_url="$(echo "$row" | jq -r '.url')"
                f_name="$(echo "$row" | jq -r '.name')"
                f_en="$(echo "$row" | jq -r '.enabled')"

                if echo "$s_filt" | jq -e --arg k "$key" --arg u "$f_url" '(.[$k] // []) | any(.url == $u)' >/dev/null 2>&1; then
                    local upd_payload
                    upd_payload="$(jq -n --arg u "$f_url" --arg n "$f_name" --argjson en "$f_en" --argjson wl "$wl_flag" \
                        '{url:$u, whitelist:$wl, data:{name:$n, url:$u, enabled:$en}}')"
                    agh_api_target secondary POST "/control/filtering/set_url" "$upd_payload" >/dev/null 2>&1 || true
                else
                    local add_payload
                    add_payload="$(jq -n --arg u "$f_url" --arg n "$f_name" --argjson wl "$wl_flag" \
                        '{name:$n, url:$u, whitelist:$wl}')"
                    AGH_API_TIMEOUT=60 agh_api_target secondary POST "/control/filtering/add_url" "$add_payload" >/dev/null 2>&1 || true
                    if [[ "$f_en" == "false" ]]; then
                        local dis_payload
                        dis_payload="$(jq -n --arg u "$f_url" --arg n "$f_name" --argjson wl "$wl_flag" \
                            '{url:$u, whitelist:$wl, data:{name:$n, url:$u, enabled:false}}')"
                        agh_api_target secondary POST "/control/filtering/set_url" "$dis_payload" >/dev/null 2>&1 || true
                    fi
                fi
            done < <(echo "$p_filt" | jq -c --arg k "$key" '(.[$k] // [])[]')
        done
        _sync_log "OK: фильтры и пользовательские правила синхронизированы"
    fi

    # 3. Заблокированные сервисы
    local p_svc
    p_svc="$(agh_api_target local GET "/control/blocked_services/get" 2>/dev/null || echo "")"
    if [[ -n "$p_svc" ]]; then
        if agh_api_target secondary PUT "/control/blocked_services/update" "$p_svc" >/dev/null 2>&1; then
            _sync_log "OK: blocked_services синхронизированы"
        else
            _sync_log "WARN: ошибка синхронизации blocked_services"
            (( errors++ )) || true
        fi
    fi

    # 4. DNS-перезаписи (rewrites)
    local p_rw s_rw
    p_rw="$(agh_api_target local GET "/control/rewrite/list" 2>/dev/null || echo "[]")"
    s_rw="$(agh_api_target secondary GET "/control/rewrite/list" 2>/dev/null || echo "[]")"
    local rw_item
    while IFS= read -r rw_item; do
        [[ -z "$rw_item" ]] && continue
        if ! echo "$p_rw" | jq -e --argjson item "$rw_item" 'any(.domain == $item.domain and .answer == $item.answer)' >/dev/null 2>&1; then
            agh_api_target secondary POST "/control/rewrite/delete" "$rw_item" >/dev/null 2>&1 || true
        fi
    done < <(echo "$s_rw" | jq -c '.[]')
    while IFS= read -r rw_item; do
        [[ -z "$rw_item" ]] && continue
        if ! echo "$s_rw" | jq -e --argjson item "$rw_item" 'any(.domain == $item.domain and .answer == $item.answer)' >/dev/null 2>&1; then
            agh_api_target secondary POST "/control/rewrite/add" "$rw_item" >/dev/null 2>&1 || true
        fi
    done < <(echo "$p_rw" | jq -c '.[]')
    _sync_log "OK: DNS-перезаписи синхронизированы"

    # 5. Safe Browsing, Parental Control, Safe Search
    local sb_en par_en ss_cfg
    sb_en="$(agh_api_target local GET "/control/safebrowsing/status" 2>/dev/null | jq -r '.enabled // false')"
    if [[ "$sb_en" == "true" ]]; then
        agh_api_target secondary POST "/control/safebrowsing/enable" >/dev/null 2>&1 || true
    else
        agh_api_target secondary POST "/control/safebrowsing/disable" >/dev/null 2>&1 || true
    fi

    par_en="$(agh_api_target local GET "/control/parental/status" 2>/dev/null | jq -r '.enabled // false')"
    if [[ "$par_en" == "true" ]]; then
        agh_api_target secondary POST "/control/parental/enable" >/dev/null 2>&1 || true
    else
        agh_api_target secondary POST "/control/parental/disable" >/dev/null 2>&1 || true
    fi

    ss_cfg="$(agh_api_target local GET "/control/safesearch/status" 2>/dev/null || echo "")"
    if [[ -n "$ss_cfg" ]]; then
        agh_api_target secondary PUT "/control/safesearch/settings" "$ss_cfg" >/dev/null 2>&1 || true
    fi

    # 6. Контроль доступа (Access Control)
    local acc_cfg
    acc_cfg="$(agh_api_target local GET "/control/access/list" 2>/dev/null || echo "")"
    if [[ -n "$acc_cfg" ]]; then
        agh_api_target secondary POST "/control/access/set" "$acc_cfg" >/dev/null 2>&1 || true
    fi

    local now_ts
    now_ts="$(date '+%Y-%m-%d %H:%M:%S')"
    set_env_var "$STACK_ENV" "LAST_SYNC_TIME" "$now_ts"
    if (( errors == 0 )); then
        set_env_var "$STACK_ENV" "LAST_SYNC_STATUS" "OK"
        _sync_log "Завершено успешно (${now_ts})."
        return 0
    else
        set_env_var "$STACK_ENV" "LAST_SYNC_STATUS" "WARN (${errors} err)"
        _sync_log "Завершено с предупреждениями (ошибок: ${errors})."
        return 1
    fi
}

# --- Установка systemd timer для автосинхронизации ---
setup_sync_timer() {
    local interval_min="${1:-10}"
    set_env_var "$STACK_ENV" "SYNC_INTERVAL_MIN" "$interval_min"

    cat > /etc/systemd/system/adguard-stack-sync.service <<EOF
[Unit]
Description=AdGuard Home Stack — Primary to Secondary API Sync
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash -c 'source ${STACK_DIR}/lib/common.sh; source ${STACK_DIR}/lib/adguard_api.sh; source ${STACK_DIR}/lib/sync.sh; sync_primary_to_secondary'
EOF

    cat > /etc/systemd/system/adguard-stack-sync.timer <<EOF
[Unit]
Description=AdGuard Home Stack — Periodic Sync Timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=${interval_min}min
Unit=adguard-stack-sync.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now adguard-stack-sync.timer >/dev/null 2>&1
    log_ok "Автосинхронизация включена (каждые ${interval_min} мин)."
}
