#!/usr/bin/env bash
# ============================================================================
# panel/dashboard.sh — Живой дашборд мониторинга (ОС + графики/статистика AGH)
# ============================================================================

if [[ -n "${_AGH_DASHBOARD_LOADED:-}" ]]; then
    return 0
fi
_AGH_DASHBOARD_LOADED=1

_render_dashboard_once() {
    local target="${ACTIVE_NODE:-local}"

    # Сначала собираем все метрики (без очистки экрана, чтобы не мигало)
    local sys_json stats_json status_json
    sys_json="$(collect_node_system_metrics "$target" 2>/dev/null || echo "")"
    status_json="$(agh_api_target "$target" GET "/control/status" 2>/dev/null || echo "")"
    stats_json="$(agh_api_target "$target" GET "/control/stats" 2>/dev/null || echo "")"

    # Рендерим весь кадр в буфер, затем выводим одним махом
    local frame
    frame="$(
        AGH_NO_CLEAR=1 draw_header "Живой мониторинг (автообновление 5 сек)"

        # --- Блок 1: Состояние сервера и контейнеров ---
        echo -e "${C_BOLD} [1] СИСТЕМНЫЕ РЕСУРСЫ И ЗАЩИТА СЕРВЕРА${C_NC}"
        if [[ -n "$sys_json" ]]; then
            local cpu mem_u mem_t mem_p dsk_u dsk_t dsk_p load up agh_st ngx_st ufw_st f2b web_st web_u
            cpu="$(echo "$sys_json"   | jq -r '.cpu_pct // 0')"
            mem_u="$(echo "$sys_json" | jq -r '.mem_used // 0')"
            mem_t="$(echo "$sys_json" | jq -r '.mem_total // 1')"
            mem_p="$(echo "$sys_json" | jq -r '.mem_pct // 0')"
            dsk_u="$(echo "$sys_json" | jq -r '.disk_used // 0')"
            dsk_t="$(echo "$sys_json" | jq -r '.disk_total // 1')"
            dsk_p="$(echo "$sys_json" | jq -r '.disk_pct // 0')"
            load="$(echo "$sys_json"  | jq -r '.load_avg // "-"')"
            up="$(echo "$sys_json"    | jq -r '.uptime // "-"')"
            agh_st="$(echo "$sys_json" | jq -r '.agh_state // "stopped"')"
            ngx_st="$(echo "$sys_json" | jq -r '.nginx_state // "stopped"')"
            ufw_st="$(echo "$sys_json" | jq -r '.ufw_state // "unknown"')"
            f2b="$(echo "$sys_json"    | jq -r '.f2b_banned // "0"')"
            web_st="$(echo "$sys_json" | jq -r '.web_state // "closed"')"
            web_u="$(echo "$sys_json"  | jq -r '.web_until // "closed"')"

            local agh_badge="${C_RED}● ${agh_st}${C_NC}"
            [[ "$agh_st" == "running" ]] && agh_badge="${C_GREEN}● running${C_NC}"
            local ngx_badge="${C_RED}● ${ngx_st}${C_NC}"
            [[ "$ngx_st" == "running" ]] && ngx_badge="${C_GREEN}● running${C_NC}"
            local web_badge="${C_GREEN}ЗАКРЫТА (403)${C_NC}"
            [[ "$web_st" == "open" ]] && web_badge="${C_YELLOW}ОТКРЫТА (${web_u})${C_NC}"

            printf "  CPU:  %s   | Load: %s\n" "$(render_bar "$cpu" 16)" "$load"
            printf "  RAM:  %s   | %s / %s МБ | Uptime: %s\n" "$(render_bar "$mem_p" 16)" "$mem_u" "$mem_t" "$up"
            printf "  DISK: %s   | %s / %s ГБ\n" "$(render_bar "$dsk_p" 16)" "$dsk_u" "$dsk_t"
            echo -e "  Контейнеры: DNS=${agh_badge}  Nginx=${ngx_badge}  | UFW: ${C_CYAN}${ufw_st}${C_NC} | Fail2ban банов: ${C_YELLOW}${f2b}${C_NC}"
            echo -e "  Веб-панель: ${web_badge}"
            if [[ "$target" == "local" && -n "${CERT_PATH:-}" && -f "${CERT_PATH}" ]]; then
                local end_raw end_ts now_ts days_left ssl_color ssl_note=""
                end_raw="$(openssl x509 -in "$CERT_PATH" -enddate -noout 2>/dev/null | cut -d= -f2 || true)"
                if [[ -n "$end_raw" ]]; then
                    end_ts="$(date -d "$end_raw" +%s 2>/dev/null || echo 0)"
                    now_ts="$(date +%s)"
                    if (( end_ts > 0 )); then
                        days_left=$(( (end_ts - now_ts) / 86400 ))
                        ssl_color="$C_GREEN"
                        (( days_left <= 21 )) && ssl_color="$C_YELLOW"
                        (( days_left <= 7 ))  && ssl_color="$C_RED"
                        [[ "${SSL_MODE:-}" == "letsencrypt_dns" ]] && ssl_note=" (DNS-01 вручную — обновите до истечения)"
                        echo -e "  SSL-серт.:  ${ssl_color}${days_left} дн.${C_NC} (${SSL_MODE:-?})${ssl_note}"
                    fi
                fi
            fi
        else
            echo -e "  ${C_RED}Не удалось получить системные метрики узла (${target}).${C_NC}"
        fi

        draw_line "─" 78

        # --- Блок 2: Статистика DNS AdGuard Home ---
        echo -e "${C_BOLD} [2] СТАТИСТИКА DNS-ФИЛЬТРАЦИИ (за последние 24 часа)${C_NC}"
        if [[ -n "$status_json" && -n "$stats_json" ]]; then
            local prot ver total blocked sb_blk par_blk ss_blk avg_sec avg_ms blk_pct
            prot="$(echo "$status_json" | jq -r '.protection_enabled // false')"
            ver="$(echo "$status_json"  | jq -r '.version // "?"')"

            total="$(echo "$stats_json"   | jq -r '.num_dns_queries // 0')"
            blocked="$(echo "$stats_json" | jq -r '.num_blocked_filtering // 0')"
            sb_blk="$(echo "$stats_json"  | jq -r '.num_replaced_safebrowsing // 0')"
            par_blk="$(echo "$stats_json" | jq -r '.num_replaced_parental // 0')"
            ss_blk="$(echo "$stats_json"  | jq -r '.num_replaced_safesearch // 0')"
            avg_sec="$(echo "$stats_json" | jq -r '.avg_processing_time // 0')"
            avg_ms="$(awk -v s="$avg_sec" 'BEGIN { printf "%.1f", s * 1000 }')"

            blk_pct="0.0"
            if (( total > 0 )); then
                blk_pct="$(awk -v b="$blocked" -v t="$total" 'BEGIN { printf "%.1f", (b * 100.0) / t }')"
            fi

            local q_series b_series q_spark b_spark
            q_series="$(echo "$stats_json" | jq -r '(.dns_queries // []) | map(tostring) | join(" ")')"
            b_series="$(echo "$stats_json" | jq -r '(.blocked_filtering // []) | map(tostring) | join(" ")')"
            q_spark="$(render_sparkline "$q_series")"
            b_spark="$(render_sparkline "$b_series")"

            local prot_badge="${C_RED}ВЫКЛЮЧЕНА${C_NC}"
            [[ "$prot" == "true" ]] && prot_badge="${C_GREEN}ВКЛЮЧЕНА${C_NC}"

            echo -e "  AdGuard Home ${C_CYAN}${ver}${C_NC} | Защита DNS: ${prot_badge} | Среднее время ответа: ${C_BOLD}${avg_ms} мс${C_NC}"
            echo ""
            printf "  DNS-запросы:           ${C_BLUE}${C_BOLD}%-12s${C_NC}  График: ${C_BLUE}%s${C_NC}\n" "$(format_number "$total")" "$q_spark"
            printf "  Заблокировано:         ${C_RED}${C_BOLD}%-12s${C_NC}  (%s%%)   ${C_RED}%s${C_NC}\n" "$(format_number "$blocked")" "$blk_pct" "$b_spark"
            printf "  Вредоносные/фишинг:    ${C_GREEN}${C_BOLD}%-12s${C_NC}  Взрослые: ${C_YELLOW}%s${C_NC}  | Безоп. поиск: ${C_CYAN}%s${C_NC}\n" \
                "$(format_number "$sb_blk")" "$(format_number "$par_blk")" "$(format_number "$ss_blk")"

            draw_line "─" 78

            # --- Блок 3: Частые клиенты и топ заблокированных доменов ---
            echo -e "${C_BOLD} [3] ЧАСТЫЕ КЛИЕНТЫ (Топ-6)                 [4] ТОП ЗАБЛОКИРОВАННЫХ ДОМЕНОВ${C_NC}"
            local -a clients=() domains=()
            mapfile -t clients < <(echo "$stats_json" | jq -r '(.top_clients // [])[:6][] | to_entries[0] | "\(.key)|\(.value)"' 2>/dev/null || true)
            mapfile -t domains < <(echo "$stats_json" | jq -r '(.top_blocked_domains // [])[:6][] | to_entries[0] | "\(.key)|\(.value)"' 2>/dev/null || true)

            local i c_line d_line c_ip c_cnt d_dom d_cnt
            for (( i=0; i<6; i++ )); do
                c_line="${clients[$i]:-}"
                d_line="${domains[$i]:-}"
                if [[ -n "$c_line" ]]; then
                    c_ip="${c_line%%|*}"
                    c_cnt="${c_line##*|}"
                    printf "  %-24.24s %9s" "$c_ip" "$(format_number "$c_cnt")"
                else
                    printf "  %-24s %9s" "—" ""
                fi
                printf "   │  "
                if [[ -n "$d_line" ]]; then
                    d_dom="${d_line%%|*}"
                    d_cnt="${d_line##*|}"
                    printf "%-28.28s %7s\n" "$d_dom" "$(format_number "$d_cnt")"
                else
                    printf "%s\n" "—"
                fi
            done
        else
            echo -e "  ${C_RED}REST API AdGuard Home недоступен на узле (${target}).${C_NC}"
        fi

        draw_line "─" 78
        echo -e "  ${C_GRAY}[q] Выход в меню   [r] Обновить сейчас   [n] Переключить узел (Primary/Secondary)${C_NC}"
    )"

    # Перерисовываем экран целиком за один вывод (\033[H = курсор в 0,0; \033[J = стереть хвост)
    printf '\033[H%s\033[J\n' "$frame"
}

show_live_dashboard() {
    clear 2>/dev/null || true
    while true; do
        _render_dashboard_once
        local key=""
        if read -rsn1 -t 5 key; then
            case "$key" in
                q|Q|й|Й) break ;;
                r|R|к|К) continue ;;
                n|N|т|Т)
                    if has_secondary_configured; then
                        if [[ "${ACTIVE_NODE:-local}" == "local" ]]; then
                            ACTIVE_NODE="secondary"
                        else
                            ACTIVE_NODE="local"
                        fi
                    fi
                    ;;
            esac
        fi
    done
}
