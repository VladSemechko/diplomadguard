#!/usr/bin/env bash
# ============================================================================
# panel/querylog.sh — Журнал DNS-запросов, поиск, проверка домена, очистка
# ============================================================================

if [[ -n "${_AGH_QUERYLOG_LOADED:-}" ]]; then
    return 0
fi
_AGH_QUERYLOG_LOADED=1

_print_querylog_table() {
    local limit="${1:-25}"
    local search="${2:-}"
    local ep="/control/querylog?limit=${limit}&response_status=all"
    if [[ -n "$search" ]]; then
        local enc
        enc="$(jq -rn --arg s "$search" '$s|@uri')"
        ep="${ep}&search=${enc}"
    fi

    local data
    data="$(agh_api GET "$ep" 2>/dev/null || echo "")"
    if [[ -z "$data" ]]; then
        log_error "Не удалось загрузить журнал запросов."
        return 1
    fi

    printf "  ${C_BOLD}%-8s %-16s %-30s %-6s %-14s${C_NC}\n" "ВРЕМЯ" "КЛИЕНТ" "ДОМЕН" "ТИП" "СТАТУС"
    draw_line "─" 78

    local line
    while IFS=$'\t' read -r t client dom qtype reason; do
        [[ -z "$dom" ]] && continue
        local hhmm="${t:11:8}"
        local status_col="${C_GREEN}OK${C_NC}"
        case "$reason" in
            Filtered*) status_col="${C_RED}BLOCKED${C_NC}" ;;
            NotFilteredWhiteList) status_col="${C_CYAN}WHITELIST${C_NC}" ;;
            Rewrite*) status_col="${C_YELLOW}REWRITE${C_NC}" ;;
        esac
        printf "  %-8s %-16.16s %-30.30s %-6s %b\n" "$hhmm" "$client" "$dom" "$qtype" "$status_col"
    done < <(echo "$data" | jq -r '(.data // [])[] | [.time, .client, .question.name, .question.type, .reason] | @tsv' 2>/dev/null)
}

_check_domain_filtering() {
    read -rp "Введите домен для проверки (например, doubleclick.net): " dom || return 0
    dom="${dom// /}"
    [[ -n "$dom" ]] || return 0
    local enc
    enc="$(jq -rn --arg d "$dom" '$d|@uri')"
    local resp
    resp="$(agh_api GET "/control/filtering/check_host?name=${enc}" 2>/dev/null || echo "")"
    if [[ -z "$resp" ]]; then
        log_error "Не удалось проверить домен через API."
        return 1
    fi
    local reason rule
    reason="$(echo "$resp" | jq -r '.reason // "NotFilteredNotFound"')"
    rule="$(echo "$resp" | jq -r '.rule // "—"')"
    echo ""
    echo -e "  Домен:    ${C_BOLD}${dom}${C_NC}"
    if [[ "$reason" == Filtered* ]]; then
        echo -e "  Вердикт:  ${C_RED}${C_BOLD}ЗАБЛОКИРОВАН${C_NC} (${reason})"
    else
        echo -e "  Вердикт:  ${C_GREEN}${C_BOLD}РАЗРЕШЁН${C_NC} (${reason})"
    fi
    echo -e "  Правило:  ${C_CYAN}${rule}${C_NC}"
}

menu_querylog() {
    while true; do
        draw_header "Журнал DNS-запросов и проверка домена"
        echo "  [1] Показать последние 25 запросов"
        echo "  [2] Показать последние 50 запросов"
        echo "  [3] Поиск по домену или IP клиента"
        echo "  [4] Проверить домен по текущим фильтрам (check_host)"
        echo "  [5] Очистить журнал запросов"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выберите пункт: " ch || return 0
        case "$ch" in
            1) draw_header "Последние 25 DNS-запросов"; _print_querylog_table 25 ""; pause_prompt ;;
            2) draw_header "Последние 50 DNS-запросов"; _print_querylog_table 50 ""; pause_prompt ;;
            3)
                read -rp "Поисковый запрос (домен или IP): " q || continue
                draw_header "Поиск в журнале: ${q}"
                _print_querylog_table 40 "$q"
                pause_prompt
                ;;
            4) _check_domain_filtering; pause_prompt ;;
            5)
                if ask_yes_no "Очистить весь журнал запросов на активном узле?" "N"; then
                    agh_api POST "/control/querylog_clear" >/dev/null && log_ok "Журнал очищен." || log_error "Ошибка очистки."
                fi
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}
