#!/usr/bin/env bash
# ============================================================================
# panel/settings.sh — Полное управление настройками AdGuard Home через REST API
# ============================================================================

if [[ -n "${_AGH_SETTINGS_LOADED:-}" ]]; then
    return 0
fi
_AGH_SETTINGS_LOADED=1

# --- 1. Основные настройки (как в веб-панели: Защита, Антифишинг, Род. контроль, Безоп. поиск, Статистика) ---
_submenu_general_settings() {
    while true; do
        draw_header "Настройки -> Основные"
        local st prot sb par ss
        st="$(agh_api GET "/control/status" 2>/dev/null || echo '{}')"
        prot="$(echo "$st" | jq -r '.protection_enabled // false')"
        sb="$(agh_api GET "/control/safebrowsing/status" 2>/dev/null | jq -r '.enabled // false')"
        par="$(agh_api GET "/control/parental/status" 2>/dev/null | jq -r '.enabled // false')"
        ss="$(agh_api GET "/control/safesearch/status" 2>/dev/null | jq -r '.enabled // false')"

        if [[ "$prot" == "true" ]]; then
            echo -e "  Фильтровать запросы (Защита DNS): ${C_GREEN}${C_BOLD}ВКЛЮЧЕНА${C_NC}"
        else
            echo -e "  Фильтровать запросы (Защита DNS): ${C_RED}${C_BOLD}ВЫКЛЮЧЕНА${C_NC}"
        fi
        echo "  Антифишинг (Safe Browsing):       ${sb}"
        echo "  Родительский контроль:            ${par}"
        echo "  Безопасный поиск:                 ${ss}"
        echo ""
        echo "  [1] Защита DNS: Включить"
        echo "  [2] Защита DNS: Пауза на 10 мин"
        echo "  [3] Защита DNS: Пауза на 30 мин"
        echo "  [4] Защита DNS: Выключить полностью"
        echo "  [5] Переключить Антифишинг (Safe Browsing)"
        echo "  [6] Переключить Родительский контроль («взрослые» сайты)"
        echo "  [7] Переключить Безопасный поиск (Яндекс/Google/YouTube)"
        echo "  [8] Сбросить статистику запросов"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1) agh_api POST "/control/protection" '{"enabled":true}' >/dev/null && log_ok "Защита DNS включена." ;;
            2) agh_api POST "/control/protection" '{"enabled":false,"duration":600000}' >/dev/null && log_warn "Защита приостановлена на 10 мин." ;;
            3) agh_api POST "/control/protection" '{"enabled":false,"duration":1800000}' >/dev/null && log_warn "Защита приостановлена на 30 мин." ;;
            4) agh_api POST "/control/protection" '{"enabled":false}' >/dev/null && log_warn "Защита отключена." ;;
            5)
                if [[ "$sb" == "true" ]]; then
                    agh_api POST "/control/safebrowsing/disable" >/dev/null && log_warn "Антифишинг (Safe Browsing) отключён."
                else
                    agh_api POST "/control/safebrowsing/enable" >/dev/null && log_ok "Антифишинг (Safe Browsing) включён."
                fi
                ;;
            6)
                if [[ "$par" == "true" ]]; then
                    agh_api POST "/control/parental/disable" >/dev/null && log_warn "Родительский контроль отключён."
                else
                    agh_api POST "/control/parental/enable" >/dev/null && log_ok "Родительский контроль включён."
                fi
                ;;
            7)
                local cur_ss new_en upd_ss
                cur_ss="$(agh_api GET "/control/safesearch/status" 2>/dev/null || echo '{"enabled":false}')"
                new_en="true"; [[ "$ss" == "true" ]] && new_en="false"
                upd_ss="$(echo "$cur_ss" | jq --argjson en "$new_en" '.enabled = $en')"
                agh_api PUT "/control/safesearch/settings" "$upd_ss" >/dev/null && log_ok "Безопасный поиск = ${new_en}"
                ;;
            8)
                if ask_yes_no "Сбросить всю статистику запросов?" "N"; then
                    agh_api POST "/control/stats_reset" >/dev/null && log_ok "Статистика сброшена."
                fi
                ;;
            0|"") return 0 ;;
        esac
        pause_prompt
    done
}

# --- 2 & 3. Управление чёрными и белыми списками DNS ---
_submenu_filter_lists() {
    local is_wl="$1"   # false | true
    local title="Чёрные списки DNS"
    local key="filters"
    if [[ "$is_wl" == "true" ]]; then
        title="Белые списки DNS"
        key="whitelist_filters"
    fi

    while true; do
        draw_header "$title"
        local data
        data="$(agh_api GET "/control/filtering/status" 2>/dev/null || echo '{}')"
        local count
        count="$(echo "$data" | jq --arg k "$key" '(.[$k] // []) | length')"

        if (( count == 0 )); then
            echo "  (Список пуст)"
        else
            local idx=1
            while IFS=$'\t' read -r en name rules url; do
                local badge="${C_RED}[ВЫКЛ]${C_NC}"
                [[ "$en" == "true" ]] && badge="${C_GREEN}[ВКЛ ]${C_NC}"
                printf "  [%2d] %b %-34.34s (%s правил)\n" "$idx" "$badge" "$name" "$(format_number "$rules")"
                printf "       ${C_GRAY}%s${C_NC}\n" "$url"
                (( idx++ ))
            done < <(echo "$data" | jq -r --arg k "$key" '(.[$k] // [])[] | [.enabled, .name, (.rules_count // 0), .url] | @tsv')
        fi

        echo ""
        echo "  [a] Добавить список по URL"
        echo "  [t] Включить / выключить список по номеру"
        echo "  [d] Удалить список по номеру"
        echo "  [u] Принудительно обновить все списки сейчас"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            a|A)
                read -rp "Название списка: " fname || continue
                read -rp "URL списка (https://...): " furl || continue
                [[ -n "$fname" && -n "$furl" ]] || continue
                local payload
                payload="$(jq -n --arg n "$fname" --arg u "$furl" --argjson wl "$is_wl" '{name:$n,url:$u,whitelist:$wl}')"
                agh_api POST "/control/filtering/add_url" "$payload" >/dev/null && log_ok "Список добавлен." || log_error "Не удалось добавить список."
                pause_prompt
                ;;
            t|T)
                read -rp "Номер списка для переключения: " num || continue
                [[ "$num" =~ ^[0-9]+$ && "$num" -ge 1 && "$num" -le "$count" ]] || continue
                local i0=$(( num - 1 ))
                local row u n en new_en
                row="$(echo "$data" | jq -c --arg k "$key" --argjson i "$i0" '(.[$k] // [])[$i]')"
                u="$(echo "$row" | jq -r '.url')"
                n="$(echo "$row" | jq -r '.name')"
                en="$(echo "$row" | jq -r '.enabled')"
                new_en="true"; [[ "$en" == "true" ]] && new_en="false"
                local payload
                payload="$(jq -n --arg u "$u" --arg n "$n" --argjson en "$new_en" --argjson wl "$is_wl" \
                    '{url:$u,whitelist:$wl,data:{name:$n,url:$u,enabled:$en}}')"
                agh_api POST "/control/filtering/set_url" "$payload" >/dev/null && log_ok "Статус изменён." || log_error "Ошибка изменения."
                pause_prompt
                ;;
            d|D)
                read -rp "Номер списка для удаления: " num || continue
                [[ "$num" =~ ^[0-9]+$ && "$num" -ge 1 && "$num" -le "$count" ]] || continue
                local i0=$(( num - 1 ))
                local u
                u="$(echo "$data" | jq -r --arg k "$key" --argjson i "$i0" '(.[$k] // [])[$i].url')"
                local payload
                payload="$(jq -n --arg u "$u" --argjson wl "$is_wl" '{url:$u,whitelist:$wl}')"
                agh_api POST "/control/filtering/remove_url" "$payload" >/dev/null && log_ok "Список удалён." || log_error "Ошибка удаления."
                pause_prompt
                ;;
            u|U)
                local payload
                payload="$(jq -n --argjson wl "$is_wl" '{whitelist:$wl}')"
                agh_api POST "/control/filtering/refresh" "$payload" >/dev/null && log_ok "Списки обновлены." || log_error "Ошибка обновления."
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- 4. Пользовательские правила фильтрации ---
_submenu_user_rules() {
    while true; do
        draw_header "Пользовательские правила фильтрации"
        local data
        data="$(agh_api GET "/control/filtering/status" 2>/dev/null || echo '{}')"
        local -a rules=()
        mapfile -t rules < <(echo "$data" | jq -r '(.user_rules // [])[]')

        if (( ${#rules[@]} == 0 )); then
            echo "  (Правил пока нет)"
        else
            local i
            for (( i=0; i<${#rules[@]}; i++ )); do
                printf "  [%2d] %s\n" "$(( i + 1 ))" "${rules[$i]}"
            done
        fi

        echo ""
        echo -e "  ${C_GRAY}Примеры: ||tiktok.com^ (заблокировать) | @@||bank.ru^ (разрешить)${C_NC}"
        echo "  [a] Добавить правило"
        echo "  [d] Удалить правило по номеру"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            a|A)
                read -rp "Введите правило: " new_rule || continue
                [[ -n "$new_rule" ]] || continue
                rules+=("$new_rule")
                local payload
                payload="$(printf '%s\n' "${rules[@]}" | jq -R . | jq -s '{rules:.}')"
                agh_api POST "/control/filtering/set_rules" "$payload" >/dev/null && log_ok "Правило добавлено." || log_error "Ошибка."
                pause_prompt
                ;;
            d|D)
                read -rp "Номер правила для удаления: " num || continue
                [[ "$num" =~ ^[0-9]+$ && "$num" -ge 1 && "$num" -le "${#rules[@]}" ]] || continue
                local idx=$(( num - 1 ))
                unset 'rules[idx]'
                local payload
                if (( ${#rules[@]} == 0 )); then
                    payload='{"rules":[]}'
                else
                    payload="$(printf '%s\n' "${rules[@]}" | jq -R . | jq -s '{rules:.}')"
                fi
                agh_api POST "/control/filtering/set_rules" "$payload" >/dev/null && log_ok "Правило удалено." || log_error "Ошибка."
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- 5. Блокировка сервисов ---
_submenu_blocked_services() {
    while true; do
        draw_header "Блокировка сервисов (соцсети, торренты, видео, игры)"
        local cur_json all_json
        cur_json="$(agh_api GET "/control/blocked_services/get" 2>/dev/null || echo '{"ids":[]}')"
        all_json="$(agh_api GET "/control/blocked_services/all" 2>/dev/null || echo '{"blocked_services":[]}')"

        local cur_ids
        cur_ids="$(echo "$cur_json" | jq -r '(.ids // []) | join(", ")')"
        echo -e "  Сейчас заблокированы: ${C_RED}${cur_ids:-нет}${C_NC}"
        echo ""
        echo -e "  ${C_GRAY}Популярные ID: tiktok, youtube, vk, telegram, instagram, facebook, steam, twitch, discord, bittorrent${C_NC}"
        echo "  [1] Заблокировать сервис по ID (например, tiktok)"
        echo "  [2] Разблокировать сервис по ID"
        echo "  [3] Показать полный список доступных ID сервисов"
        echo "  [4] Сбросить все блокировки сервисов"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1)
                read -rp "Введите ID сервиса для блокировки: " sid || continue
                sid="${sid// /}"
                [[ -n "$sid" ]] || continue
                local upd
                upd="$(echo "$cur_json" | jq --arg id "$sid" '.ids = (((.ids // []) + [$id]) | unique)')"
                agh_api PUT "/control/blocked_services/update" "$upd" >/dev/null && log_ok "Сервис '${sid}' заблокирован." || log_error "Ошибка (проверьте ID)."
                pause_prompt
                ;;
            2)
                read -rp "Введите ID сервиса для разблокировки: " sid || continue
                sid="${sid// /}"
                [[ -n "$sid" ]] || continue
                local upd
                upd="$(echo "$cur_json" | jq --arg id "$sid" '.ids = ((.ids // []) | map(select(. != $id)))')"
                agh_api PUT "/control/blocked_services/update" "$upd" >/dev/null && log_ok "Сервис '${sid}' разблокирован." || log_error "Ошибка."
                pause_prompt
                ;;
            3)
                echo ""
                echo "$all_json" | jq -r '(.blocked_services // [])[] | "\(.id) (\(.name))"' | column 2>/dev/null || \
                    echo "$all_json" | jq -r '(.blocked_services // [])[] | "  \(.id) — \(.name)"'
                pause_prompt
                ;;
            4)
                local upd
                upd="$(echo "$cur_json" | jq '.ids = []')"
                agh_api PUT "/control/blocked_services/update" "$upd" >/dev/null && log_ok "Все блокировки сервисов сняты."
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- 2. Настройки DNS (апстримы, режим, DNSSEC, RateLimit, кэш, тест) ---
_submenu_dns_settings() {
    while true; do
        draw_header "Настройки -> DNS"
        local info
        info="$(agh_api GET "/control/dns_info" 2>/dev/null || echo '{}')"

        echo -e "  ${C_BOLD}Режим Upstream:${C_NC} $(echo "$info" | jq -r '.upstream_mode // "load_balance"')"
        echo -e "  ${C_BOLD}Апстрим DNS:${C_NC}"
        echo "$info" | jq -r '(.upstream_dns // [])[] | "    • " + .'
        echo -e "  ${C_BOLD}Bootstrap DNS:${C_NC}  $(echo "$info" | jq -r '(.bootstrap_dns // []) | join(", ")')"
        echo -e "  ${C_BOLD}DNSSEC:${C_NC}         $(echo "$info" | jq -r '.dnssec_enabled // false')"
        echo -e "  ${C_BOLD}Rate Limit:${C_NC}     $(echo "$info" | jq -r '.ratelimit // 0') запр/с"
        echo -e "  ${C_BOLD}Режим блок.:${C_NC}    $(echo "$info" | jq -r '.blocking_mode // "default"')"
        echo -e "  ${C_BOLD}Кэш (байт):${C_NC}     $(echo "$info" | jq -r '.cache_size // 0') (optimistic: $(echo "$info" | jq -r '.cache_optimistic // false'))"
        echo ""
        echo "  [1] Изменить список Upstream DNS"
        echo "  [2] Изменить режим Upstream (load_balance / parallel / fastest_addr)"
        echo "  [3] Переключить DNSSEC (вкл/выкл)"
        echo "  [4] Изменить Rate Limit (защита от DDoS)"
        echo "  [5] Изменить режим блокировки (default / null_ip / nxdomain / refused)"
        echo "  [6] Очистить DNS-кэш"
        echo "  [7] Протестировать текущие апстримы (/control/test_upstream_dns)"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1)
                echo "  Быстрые пресеты:"
                echo "   [1] Яндекс DNS (DoH + DoT)"
                echo "   [2] Яндекс Безопасный (DoH + DoT)"
                echo "   [3] Яндекс + Quad9 Security (DoH + DoT)"
                echo "   [4] Ввести адреса вручную через пробел"
                read -rp "Выбор пресета: " pr || continue
                local up_json=""
                case "$pr" in
                    1) up_json='["https://common.dot.dns.yandex.net/dns-query","tls://common.dot.dns.yandex.net"]' ;;
                    2) up_json='["https://safe.dot.dns.yandex.net/dns-query","tls://safe.dot.dns.yandex.net"]' ;;
                    3) up_json='["https://common.dot.dns.yandex.net/dns-query","tls://common.dot.dns.yandex.net","https://dns.quad9.net/dns-query","tls://dns.quad9.net"]' ;;
                    4)
                        read -rp "Адреса через пробел: " raw_up || continue
                        [[ -n "$raw_up" ]] || continue
                        up_json="$(printf '%s\n' $raw_up | jq -R . | jq -s .)"
                        ;;
                esac
                if [[ -n "$up_json" ]]; then
                    local payload
                    payload="$(jq -n --argjson u "$up_json" '{upstream_dns:$u}')"
                    agh_api POST "/control/dns_config" "$payload" >/dev/null && log_ok "Апстримы обновлены." || log_error "Ошибка."
                fi
                pause_prompt
                ;;
            2)
                echo "   [1] load_balance  — распределение нагрузки (по умолчанию)"
                echo "   [2] parallel      — параллельные запросы (минимальная задержка)"
                echo "   [3] fastest_addr  — выбор самого быстрого IP-адреса"
                read -rp "Режим [1]: " um_ch || continue
                local um="load_balance"
                case "${um_ch:-1}" in
                    1) um="load_balance" ;;
                    2) um="parallel" ;;
                    3) um="fastest_addr" ;;
                    *) log_error "Неверный выбор."; pause_prompt; continue ;;
                esac
                agh_api POST "/control/dns_config" "{\"upstream_mode\":\"${um}\"}" >/dev/null && log_ok "Режим Upstream = ${um}"
                pause_prompt
                ;;
            3)
                local cur new_val
                cur="$(echo "$info" | jq -r '.dnssec_enabled // false')"
                new_val="true"; [[ "$cur" == "true" ]] && new_val="false"
                agh_api POST "/control/dns_config" "{\"dnssec_enabled\":${new_val}}" >/dev/null && log_ok "DNSSEC = ${new_val}"
                pause_prompt
                ;;
            4)
                read -rp "Лимит запросов в секунду от одного клиента (0 = без лимита, рек. 20): " rl || continue
                [[ "$rl" =~ ^[0-9]+$ ]] || { log_error "Введите целое число."; pause_prompt; continue; }
                agh_api POST "/control/dns_config" "{\"ratelimit\":${rl}}" >/dev/null && log_ok "Rate Limit = ${rl}"
                pause_prompt
                ;;
            5)
                read -rp "Режим (default / null_ip / nxdomain / refused): " bm || continue
                case "$bm" in
                    default|null_ip|nxdomain|refused)
                        agh_api POST "/control/dns_config" "{\"blocking_mode\":\"${bm}\"}" >/dev/null && log_ok "Режим блокировки = ${bm}"
                        ;;
                    *) log_error "Недопустимый режим." ;;
                esac
                pause_prompt
                ;;
            6)
                agh_api POST "/control/cache_clear" >/dev/null && log_ok "DNS-кэш очищен." || log_error "Ошибка очистки кэша."
                pause_prompt
                ;;
            7)
                local test_p resp
                test_p="$(echo "$info" | jq '{upstream_dns, bootstrap_dns}')"
                resp="$(agh_api POST "/control/test_upstream_dns" "$test_p" 2>/dev/null || echo '{}')"
                echo ""
                echo "$resp" | jq -r 'to_entries[] | "  \(.key) -> \(.value)"'
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- Перенаправления DNS (локальные домены офиса / DNS Rewrites) ---
_submenu_rewrites() {
    while true; do
        draw_header "Фильтры -> Перенаправления DNS"
        local list
        list="$(agh_api GET "/control/rewrite/list" 2>/dev/null || echo '[]')"
        local count
        count="$(echo "$list" | jq 'length')"

        if (( count == 0 )); then
            echo "  (Перезаписей пока нет)"
        else
            local idx=1
            while IFS=$'\t' read -r dom ans; do
                printf "  [%2d] %-35s -> %s\n" "$idx" "$dom" "$ans"
                (( idx++ ))
            done < <(echo "$list" | jq -r '.[] | [.domain, .answer] | @tsv')
        fi
        echo ""
        echo "  [a] Добавить перезапись (например, crm.office.local -> 192.168.1.50)"
        echo "  [d] Удалить перезапись по номеру"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            a|A)
                read -rp "Домен (или *.office.local): " d || continue
                read -rp "Ответ (IP или домен): " a || continue
                [[ -n "$d" && -n "$a" ]] || continue
                local payload
                payload="$(jq -n --arg d "$d" --arg a "$a" '{domain:$d,answer:$a}')"
                agh_api POST "/control/rewrite/add" "$payload" >/dev/null && log_ok "Перезапись добавлена." || log_error "Ошибка."
                pause_prompt
                ;;
            d|D)
                read -rp "Номер записи для удаления: " num || continue
                [[ "$num" =~ ^[0-9]+$ && "$num" -ge 1 && "$num" -le "$count" ]] || continue
                local item
                item="$(echo "$list" | jq -c --argjson i "$(( num - 1 ))" '.[$i]')"
                agh_api POST "/control/rewrite/delete" "$item" >/dev/null && log_ok "Перезапись удалена." || log_error "Ошибка."
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- 9. Клиенты и контроль доступа ---
_submenu_clients_access() {
    while true; do
        draw_header "Клиенты и контроль доступа (ACL)"
        local cl_json acc_json
        cl_json="$(agh_api GET "/control/clients" 2>/dev/null || echo '{}')"
        acc_json="$(agh_api GET "/control/access/list" 2>/dev/null || echo '{}')"

        echo -e "  ${C_BOLD}Постоянные клиенты:${C_NC}"
        local cnt
        cnt="$(echo "$cl_json" | jq '(.clients // []) | length')"
        if (( cnt == 0 )); then
            echo "    (нет)"
        else
            echo "$cl_json" | jq -r '(.clients // [])[] | "    • \(.name): \((.ids // []) | join(", "))"'
        fi
        echo ""
        echo -e "  ${C_BOLD}Запрещённые клиенты (disallowed):${C_NC} $(echo "$acc_json" | jq -r '(.disallowed_clients // []) | join(", ")')"
        echo -e "  ${C_BOLD}Разрешённые клиенты (allowlist):${C_NC}  $(echo "$acc_json" | jq -r '(.allowed_clients // []) | join(", ")')"
        echo ""
        echo "  [1] Добавить постоянного клиента (имя + IP/CIDR)"
        echo "  [2] Удалить постоянного клиента по имени"
        echo "  [3] Заблокировать IP/CIDR клиента (disallowed_clients)"
        echo "  [4] Снять блокировку IP/CIDR клиента"
        echo "  [5] Добавить в Разрешённые клиенты (allowed_clients — строгий белый список)"
        echo "  [6] Убрать из Разрешённых клиентов (allowed_clients)"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1)
                read -rp "Имя клиента (например, Бухгалтерия): " cname || continue
                read -rp "IP или CIDR (например, 192.168.1.25): " cid || continue
                [[ -n "$cname" && -n "$cid" ]] || continue
                local payload
                payload="$(jq -n --arg n "$cname" --arg id "$cid" '{
                    name:$n, ids:[$id],
                    use_global_settings:true, filtering_enabled:true,
                    use_global_blocked_services:true, blocked_services:[]
                }')"
                agh_api POST "/control/clients/add" "$payload" >/dev/null && log_ok "Клиент добавлен." || log_error "Ошибка."
                pause_prompt
                ;;
            2)
                read -rp "Точное имя клиента для удаления: " cname || continue
                [[ -n "$cname" ]] || continue
                local payload
                payload="$(jq -n --arg n "$cname" '{name:$n}')"
                agh_api POST "/control/clients/delete" "$payload" >/dev/null && log_ok "Клиент удалён." || log_error "Ошибка."
                pause_prompt
                ;;
            3)
                read -rp "IP/CIDR для блокировки: " bip || continue
                [[ -n "$bip" ]] || continue
                local upd
                upd="$(echo "$acc_json" | jq --arg ip "$bip" '.disallowed_clients = (((.disallowed_clients // []) + [$ip]) | unique)')"
                agh_api POST "/control/access/set" "$upd" >/dev/null && log_ok "Клиент ${bip} заблокирован." || log_error "Ошибка."
                pause_prompt
                ;;
            4)
                read -rp "IP/CIDR для разблокировки: " bip || continue
                [[ -n "$bip" ]] || continue
                local upd
                upd="$(echo "$acc_json" | jq --arg ip "$bip" '.disallowed_clients = ((.disallowed_clients // []) | map(select(. != $ip)))')"
                agh_api POST "/control/access/set" "$upd" >/dev/null && log_ok "Блокировка снята." || log_error "Ошибка."
                pause_prompt
                ;;
            5)
                log_warn "ВНИМАНИЕ: если allowed_clients не пуст, сервер будет отвечать ТОЛЬКО этим клиентам!"
                read -rp "IP/CIDR/ClientID для разрешения: " aip || continue
                [[ -n "$aip" ]] || continue
                local upd
                upd="$(echo "$acc_json" | jq --arg ip "$aip" '.allowed_clients = (((.allowed_clients // []) + [$ip]) | unique)')"
                agh_api POST "/control/access/set" "$upd" >/dev/null && log_ok "Клиент ${aip} добавлен в allowed_clients." || log_error "Ошибка."
                pause_prompt
                ;;
            6)
                read -rp "IP/CIDR/ClientID для удаления из allowed_clients: " aip || continue
                [[ -n "$aip" ]] || continue
                local upd
                upd="$(echo "$acc_json" | jq --arg ip "$aip" '.allowed_clients = ((.allowed_clients // []) | map(select(. != $ip)))')"
                agh_api POST "/control/access/set" "$upd" >/dev/null && log_ok "Клиент ${aip} убран из allowed_clients." || log_error "Ошибка."
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- Извлечение номеров правил UFW строго для порта 53 (без задевания 853, 5300 и IP с .53) ---
extract_ufw_port53_rule_nums() {
    awk '
        /^\[[[:space:]]*[0-9]+\]/ {
            num = $0
            sub(/^\[[[:space:]]*/, "", num)
            sub(/\].*/, "", num)
            rest = $0
            sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", rest)
            if (rest ~ /^53(\/(tcp|udp))?([[:space:]]|\(|$)/) {
                print num
            }
        }
    ' | sort -rn
}

# --- Применение политики порта 53 (UFW + stack.env) на выбранном узле ---
apply_port53_policy() {
    local target="$1"          # local | secondary
    local policy="$2"          # closed | office | open
    local office_cidr="${3:-}" # IPv4 или CIDR для режима office

    if [[ "$policy" == "office" ]]; then
        validate_ipv4_or_cidr "$office_cidr" || {
            log_error "Некорректный IPv4 или CIDR: '${office_cidr}'"
            return 1
        }
    fi

    node_exec_stdin "$target" "$policy" "$office_cidr" <<'REMOTE_P53'
set -euo pipefail
source /opt/adguard-stack/lib/common.sh

POLICY="$1"
OFFICE_CIDR="${2:-}"

if ! command -v ufw >/dev/null 2>&1; then
    echo "[ERR ] UFW не установлен на этом узле." >&2
    exit 1
fi

# Удаляем все существующие правила UFW строго для порта 53 (в обратном порядке номеров)
mapfile -t rule_nums < <(
    ufw status numbered | awk '
        /^\[[[:space:]]*[0-9]+\]/ {
            num = $0
            sub(/^\[[[:space:]]*/, "", num)
            sub(/\].*/, "", num)
            rest = $0
            sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", rest)
            if (rest ~ /^53(\/(tcp|udp))?([[:space:]]|\(|$)/) {
                print num
            }
        }
    ' | sort -rn
)
for num in "${rule_nums[@]}"; do
    [[ -n "$num" ]] && ufw --force delete "$num" >/dev/null 2>&1 || true
done

case "$POLICY" in
    closed)
        ;;
    office)
        ufw allow from "$OFFICE_CIDR" to any port 53 proto tcp comment 'DNS-TCP-Office' >/dev/null
        ufw allow from "$OFFICE_CIDR" to any port 53 proto udp comment 'DNS-UDP-Office' >/dev/null
        ;;
    open)
        ufw allow 53/tcp comment 'DNS-TCP' >/dev/null
        ufw allow 53/udp comment 'DNS-UDP' >/dev/null
        ;;
    *)
        echo "[ERR ] Неизвестная политика порта 53: ${POLICY}" >&2
        exit 1
        ;;
esac

ufw --force enable >/dev/null 2>&1 || true
systemctl enable ufw >/dev/null 2>&1 || true
ufw reload >/dev/null 2>&1 || true
rm -f /run/agh_slow_metrics.cache 2>/dev/null || true

set_env_var "$STACK_ENV" "PORT53_POLICY" "$POLICY"
if [[ "$POLICY" == "office" ]]; then
    set_env_var "$STACK_ENV" "OFFICE_CIDR" "$OFFICE_CIDR"
else
    set_env_var "$STACK_ENV" "OFFICE_CIDR" ""
fi
REMOTE_P53
}

# --- 11. Управление доступом к обычному DNS (порт 53 / UFW) ---
_submenu_port53_access() {
    local target="${ACTIVE_NODE:-local}"
    while true; do
        draw_header "Доступ к обычному DNS (порт 53 / UFW)"
        local info_out cur_policy cur_cidr cur_rules
        info_out="$(node_exec_stdin "$target" <<'CHECK_P53'
set -u
POLICY="closed"
CIDR=""
if [[ -f /etc/adguard-stack/stack.env ]]; then
    # shellcheck disable=SC1091
    source /etc/adguard-stack/stack.env
    POLICY="${PORT53_POLICY:-closed}"
    CIDR="${OFFICE_CIDR:-}"
fi
echo "POLICY=${POLICY}"
echo "CIDR=${CIDR}"
echo "---RULES---"
ufw status 2>/dev/null | awk '$1 ~ /^53(\/(tcp|udp))?$/ { print "  " $0 }' || true
CHECK_P53
)"
        cur_policy="$(echo "$info_out" | awk -F= '/^POLICY=/ {print $2; exit}')"
        cur_cidr="$(echo "$info_out" | awk -F= '/^CIDR=/ {print $2; exit}')"
        cur_rules="$(echo "$info_out" | sed -n '/^---RULES---$/,$p' | tail -n +2)"

        case "${cur_policy:-closed}" in
            closed)
                echo -e "  Текущий режим: ${C_GREEN}${C_BOLD}ЗАКРЫТ снаружи${C_NC} (только DoH 443 / DoT 853 / DoQ 784)"
                ;;
            office)
                echo -e "  Текущий режим: ${C_YELLOW}${C_BOLD}ТОЛЬКО ДЛЯ IP/ПОДСЕТИ ОФИСА${C_NC} (${cur_cidr:-не задан})"
                ;;
            open|lan)
                echo -e "  Текущий режим: ${C_RED}${C_BOLD}ОТКРЫТ ДЛЯ ВСЕХ${C_NC} (обычный DNS 53/TCP+UDP)"
                ;;
            *)
                echo -e "  Текущий режим: ${cur_policy}"
                ;;
        esac

        echo ""
        echo -e "  ${C_BOLD}Активные правила UFW для порта 53:${C_NC}"
        if [[ -n "$cur_rules" ]]; then
            echo "$cur_rules"
        else
            echo -e "  ${C_GRAY}(нет разрешающих правил — порт 53 закрыт снаружи)${C_NC}"
        fi

        echo ""
        echo "  [1] Закрыть порт 53 снаружи (только шифрованные DoH / DoT / DoQ)"
        echo "  [2] Открыть порт 53 ТОЛЬКО для IP/подсети (для роутеров без DoH/DoT)"
        echo "  [3] Открыть порт 53 для ВСЕХ (риск Open Resolver / DDoS)"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1)
                if apply_port53_policy "$target" "closed"; then
                    agh_api POST "/control/dns_config" '{"ratelimit_whitelist":[]}' >/dev/null 2>&1 || true
                    [[ "$target" == "local" ]] && load_stack_env
                    log_ok "Порт 53 закрыт снаружи в UFW. Шифрованные протоколы работают как прежде."
                else
                    log_error "Не удалось обновить правила UFW."
                fi
                pause_prompt
                ;;
            2)
                local ssh_ip="${SSH_CLIENT%% *}"
                local hint=""
                [[ -n "$ssh_ip" ]] && validate_ipv4 "$ssh_ip" && hint=" [${ssh_ip}]"
                echo ""
                echo -e "  ${C_GRAY}Укажите белый IP роутера/офиса или CIDR (например 203.0.113.10 или 203.0.113.0/24).${C_NC}"
                echo -e "  ${C_GRAY}Для этого IP автоматически будет снят Rate Limit (ratelimit_whitelist), чтобы офис не упирался в 20 запр/с.${C_NC}"
                local input_cidr=""
                read -rp "IP / CIDR${hint}: " input_cidr || continue
                input_cidr="${input_cidr:-${ssh_ip:-}}"
                if ! validate_ipv4_or_cidr "$input_cidr"; then
                    log_error "Некорректный IPv4 или CIDR."
                    pause_prompt
                    continue
                fi
                if apply_port53_policy "$target" "office" "$input_cidr"; then
                    local rl_payload
                    rl_payload="$(jq -n --arg c "$input_cidr" '{ratelimit:20, ratelimit_whitelist:[$c]}')"
                    agh_api POST "/control/dns_config" "$rl_payload" >/dev/null 2>&1 || true
                    [[ "$target" == "local" ]] && load_stack_env
                    log_ok "Порт 53 (TCP/UDP) открыт только для ${input_cidr} (лимит скорости для офиса снят)."
                    echo -e "  ${C_GRAY}Теперь в настройках роутера можно указать IP DNS: ${SERVER_IP:-<IP_сервера>}${C_NC}"
                else
                    log_error "Не удалось обновить правила UFW."
                fi
                pause_prompt
                ;;
            3)
                echo ""
                log_warn "ВНИМАНИЕ: открытый порт 53 на VPS делает сервер видимым для сканеров (Open Resolver / DNS Amplification)."
                echo -e "  ${C_GRAY}Для защиты от DDoS при открытии для всех принудительно включается Rate Limit = 20 запр/с.${C_NC}"
                if ask_yes_no "Точно открыть порт 53 (TCP/UDP) для всего интернета?" "N"; then
                    if apply_port53_policy "$target" "open"; then
                        agh_api POST "/control/dns_config" '{"ratelimit":20,"ratelimit_whitelist":[]}' >/dev/null 2>&1 || true
                        [[ "$target" == "local" ]] && load_stack_env
                        log_ok "Порт 53 (TCP/UDP) открыт для всех (принудительно включён Rate Limit = 20 запр/с)."
                    else
                        log_error "Не удалось обновить правила UFW."
                    fi
                fi
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- Переключение шифрованного протокола DoT (853/tcp) или DoQ (784/udp) в AdGuard Home + UFW ---
toggle_encrypted_proto() {
    local target="$1"
    local proto="$2"   # dot | doq
    local tls
    tls="$(agh_api GET "/control/tls/status" 2>/dev/null || echo '{}')"
    local tls_en
    tls_en="$(echo "$tls" | jq -r '.enabled // false')"
    if [[ "$tls_en" != "true" ]]; then
        log_error "TLS в AdGuard Home не включён (доступно только в режиме с доменом и SSL)."
        return 1
    fi

    local cur_dot cur_doq new_dot new_doq port_num proto_l4 env_key new_flag comment
    cur_dot="$(echo "$tls" | jq -r '.port_dns_over_tls // 0')"
    cur_doq="$(echo "$tls" | jq -r '.port_dns_over_quic // 0')"
    new_dot="$cur_dot"
    new_doq="$cur_doq"

    if [[ "$proto" == "dot" ]]; then
        port_num=853; proto_l4="tcp"; env_key="ENABLE_DOT"; comment="DoT"
        if (( cur_dot > 0 )); then new_dot=0; new_flag="false"; else new_dot=853; new_flag="true"; fi
    else
        port_num=784; proto_l4="udp"; env_key="ENABLE_DOQ"; comment="DoQ"
        if (( cur_doq > 0 )); then new_doq=0; new_flag="false"; else new_doq=784; new_flag="true"; fi
    fi

    local payload
    payload="$(echo "$tls" | jq --argjson dot "$new_dot" --argjson doq "$new_doq" '{
        enabled: .enabled,
        server_name: .server_name,
        force_https: false,
        port_https: (.port_https // 0),
        port_dns_over_tls: $dot,
        port_dns_over_quic: $doq,
        port_dnscrypt: (.port_dnscrypt // 0),
        serve_plain_dns: (.serve_plain_dns // true),
        certificate_path: .certificate_path,
        private_key_path: .private_key_path,
        strict_sni_check: (.strict_sni_check // false)
    }')"

    agh_api POST "/control/tls/configure" "$payload" >/dev/null || {
        log_error "Не удалось обновить конфигурацию TLS в AdGuard Home."
        return 1
    }

    node_exec_stdin "$target" "$port_num" "$proto_l4" "$new_flag" "$env_key" "$comment" <<'REMOTE_PROTO'
set -euo pipefail
source /opt/adguard-stack/lib/common.sh
PORT="$1"; L4="$2"; ENABLED="$3"; ENV_KEY="$4"; COMMENT="$5"
if command -v ufw >/dev/null 2>&1; then
    if [[ "$ENABLED" == "true" ]]; then
        ufw allow "${PORT}/${L4}" comment "$COMMENT" >/dev/null 2>&1 || true
    else
        ufw --force delete allow "${PORT}/${L4}" >/dev/null 2>&1 || true
    fi
    ufw reload >/dev/null 2>&1 || true
    rm -f /run/agh_slow_metrics.cache 2>/dev/null || true
fi
set_env_var "$STACK_ENV" "$ENV_KEY" "$ENABLED"
REMOTE_PROTO

    [[ "$target" == "local" ]] && load_stack_env
    if [[ "$new_flag" == "true" ]]; then
        log_ok "${comment} (${port_num}/${proto_l4}) ВКЛЮЧЁН в AdGuard Home и открыт в UFW."
    else
        log_warn "${comment} (${port_num}/${proto_l4}) ОТКЛЮЧЁН в AdGuard Home и закрыт в UFW."
    fi
}

# --- 3. Протоколы, шифрование и сеть (DoH/DoT/DoQ + порт 53 UFW + перезапуск) ---
_submenu_protocols_network() {
    local target="${ACTIVE_NODE:-local}"
    while true; do
        draw_header "Настройки -> Протоколы и сеть"
        local tls dot_p doq_p dot_st doq_st
        tls="$(agh_api GET "/control/tls/status" 2>/dev/null || echo '{}')"
        dot_p="$(echo "$tls" | jq -r '.port_dns_over_tls // 0')"
        doq_p="$(echo "$tls" | jq -r '.port_dns_over_quic // 0')"
        dot_st="${C_RED}ВЫКЛ${C_NC}"; (( dot_p > 0 )) && dot_st="${C_GREEN}ВКЛ (порт ${dot_p}/tcp)${C_NC}"
        doq_st="${C_RED}ВЫКЛ${C_NC}"; (( doq_p > 0 )) && doq_st="${C_GREEN}ВКЛ (порт ${doq_p}/udp)${C_NC}"

        echo -e "  TLS / Домен:      $(echo "$tls" | jq -r '.server_name // "—"') (сертификат валиден: $(echo "$tls" | jq -r '.valid_cert // false'))"
        echo -e "  DoH (443/tcp):    ${C_GREEN}ВКЛ${C_NC} (через Nginx /dns-query)"
        echo -e "  DoT (853/tcp):    ${dot_st}"
        echo -e "  DoQ (784/udp):    ${doq_st}"
        echo -e "  Обычный DNS (53): ${PORT53_POLICY:-closed}${OFFICE_CIDR:+ (${OFFICE_CIDR})}"
        echo ""
        echo "  [1] Включить / выключить DoT (853/tcp — AdGuard Home + UFW)"
        echo "  [2] Включить / выключить DoQ (784/udp — AdGuard Home + UFW)"
        echo "  [3] Доступ к обычному DNS (порт 53 / UFW + авто-лимиты)"
        echo "  [4] Перезапустить контейнер AdGuard Home (agh-dns)"
        echo "  [0] Назад"
        echo ""
        local sc=""
        read -rp "Выбор: " sc || return 0
        case "$sc" in
            1) toggle_encrypted_proto "$target" "dot"; pause_prompt ;;
            2) toggle_encrypted_proto "$target" "doq"; pause_prompt ;;
            3) _submenu_port53_access ;;
            4)
                node_exec_stdin "$target" <<< "docker restart ${AGH_CONTAINER}" >/dev/null && log_ok "Контейнер перезапущен."
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- Главное меню настроек (структура 1-в-1 как в веб-панели AdGuard Home) ---
menu_settings() {
    while true; do
        draw_header "Настройки и фильтры AdGuard Home"
        echo -e "  ${C_GRAY}── НАСТРОЙКИ ──${C_NC}"
        echo "  [1] Основные (Защита DNS, Антифишинг, Род. контроль, Безоп. поиск, сброс стат.)"
        echo "  [2] DNS (апстримы, режим, DNSSEC, Rate Limit, блокировка, кэш, тест)"
        echo "  [3] Протоколы и сеть (TLS / DoH / DoT / DoQ, порт 53 в UFW, перезапуск DNS)"
        echo "  [4] Клиенты и доступ (постоянные клиенты, разрешённые / запрещённые IP)"
        echo ""
        echo -e "  ${C_GRAY}── ФИЛЬТРЫ ──${C_NC}"
        echo "  [5] Чёрные списки DNS (реклама, малварь, фишинг)"
        echo "  [6] Белые списки DNS (исключения)"
        echo "  [7] Перенаправления DNS (локальные корпоративные домены)"
        echo "  [8] Заблокированные сервисы (TikTok, YouTube, торренты и др.)"
        echo "  [9] Пользовательские правила фильтрации"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выберите раздел [0-9]: " ch || return 0
        case "$ch" in
            1) _submenu_general_settings ;;
            2) _submenu_dns_settings ;;
            3) _submenu_protocols_network ;;
            4) _submenu_clients_access ;;
            5) _submenu_filter_lists false ;;
            6) _submenu_filter_lists true ;;
            7) _submenu_rewrites ;;
            8) _submenu_blocked_services ;;
            9) _submenu_user_rules ;;
            0|"") return 0 ;;
        esac
    done
}
