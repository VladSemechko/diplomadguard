#!/usr/bin/env bash
# ============================================================================
# panel/settings.sh — Полное управление настройками AdGuard Home через REST API
# ============================================================================

if [[ -n "${_AGH_SETTINGS_LOADED:-}" ]]; then
    return 0
fi
_AGH_SETTINGS_LOADED=1

# --- 1. Управление защитой DNS ---
_submenu_protection() {
    while true; do
        draw_header "Управление защитой DNS"
        local st prot
        st="$(agh_api GET "/control/status" 2>/dev/null || echo '{}')"
        prot="$(echo "$st" | jq -r '.protection_enabled // false')"
        if [[ "$prot" == "true" ]]; then
            echo -e "  Текущее состояние: ${C_GREEN}${C_BOLD}ЗАЩИТА ВКЛЮЧЕНА${C_NC}"
        else
            echo -e "  Текущее состояние: ${C_RED}${C_BOLD}ЗАЩИТА ВЫКЛЮЧЕНА${C_NC}"
        fi
        echo ""
        echo "  [1] Включить защиту"
        echo "  [2] Приостановить защиту на 10 минут"
        echo "  [3] Приостановить защиту на 30 минут"
        echo "  [4] Выключить защиту полностью"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1) agh_api POST "/control/protection" '{"enabled":true}' >/dev/null && log_ok "Защита включена." ;;
            2) agh_api POST "/control/protection" '{"enabled":false,"duration":600000}' >/dev/null && log_warn "Защита приостановлена на 10 мин." ;;
            3) agh_api POST "/control/protection" '{"enabled":false,"duration":1800000}' >/dev/null && log_warn "Защита приостановлена на 30 мин." ;;
            4) agh_api POST "/control/protection" '{"enabled":false}' >/dev/null && log_warn "Защита отключена." ;;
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

# --- 6. Настройки DNS (апстримы, DNSSEC, RateLimit, кэш, тест) ---
_submenu_dns_settings() {
    while true; do
        draw_header "Настройки DNS (апстримы, DNSSEC, RateLimit, кэш)"
        local info
        info="$(agh_api GET "/control/dns_info" 2>/dev/null || echo '{}')"

        echo -e "  ${C_BOLD}Апстрим DNS:${C_NC}"
        echo "$info" | jq -r '(.upstream_dns // [])[] | "    • " + .'
        echo -e "  ${C_BOLD}Bootstrap DNS:${C_NC} $(echo "$info" | jq -r '(.bootstrap_dns // []) | join(", ")')"
        echo -e "  ${C_BOLD}DNSSEC:${C_NC}        $(echo "$info" | jq -r '.dnssec_enabled // false')"
        echo -e "  ${C_BOLD}Rate Limit:${C_NC}    $(echo "$info" | jq -r '.ratelimit // 0') запр/с"
        echo -e "  ${C_BOLD}Режим блок.:${C_NC}   $(echo "$info" | jq -r '.blocking_mode // "default"')"
        echo -e "  ${C_BOLD}Кэш (байт):${C_NC}    $(echo "$info" | jq -r '.cache_size // 0') (optimistic: $(echo "$info" | jq -r '.cache_optimistic // false'))"
        echo ""
        echo "  [1] Изменить список Upstream DNS"
        echo "  [2] Переключить DNSSEC (вкл/выкл)"
        echo "  [3] Изменить Rate Limit (защита от DDoS)"
        echo "  [4] Изменить режим блокировки (default / null_ip / nxdomain / refused)"
        echo "  [5] Протестировать текущие апстримы (/control/test_upstream_dns)"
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
                local cur new_val
                cur="$(echo "$info" | jq -r '.dnssec_enabled // false')"
                new_val="true"; [[ "$cur" == "true" ]] && new_val="false"
                agh_api POST "/control/dns_config" "{\"dnssec_enabled\":${new_val}}" >/dev/null && log_ok "DNSSEC = ${new_val}"
                pause_prompt
                ;;
            3)
                read -rp "Лимит запросов в секунду от одного клиента (0 = без лимита, рек. 20): " rl || continue
                [[ "$rl" =~ ^[0-9]+$ ]] || { log_error "Введите целое число."; pause_prompt; continue; }
                agh_api POST "/control/dns_config" "{\"ratelimit\":${rl}}" >/dev/null && log_ok "Rate Limit = ${rl}"
                pause_prompt
                ;;
            4)
                read -rp "Режим (default / null_ip / nxdomain / refused): " bm || continue
                case "$bm" in
                    default|null_ip|nxdomain|refused)
                        agh_api POST "/control/dns_config" "{\"blocking_mode\":\"${bm}\"}" >/dev/null && log_ok "Режим блокировки = ${bm}"
                        ;;
                    *) log_error "Недопустимый режим." ;;
                esac
                pause_prompt
                ;;
            5)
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

# --- 7. Safe Browsing, Safe Search, Родительский контроль ---
_submenu_safety_features() {
    while true; do
        draw_header "Защитные функции фильтрации"
        local sb par ss
        sb="$(agh_api GET "/control/safebrowsing/status" 2>/dev/null | jq -r '.enabled // false')"
        par="$(agh_api GET "/control/parental/status" 2>/dev/null | jq -r '.enabled // false')"
        ss="$(agh_api GET "/control/safesearch/status" 2>/dev/null | jq -r '.enabled // false')"

        echo "  [1] Safe Browsing (блокировка фишинга/малвари):  ${sb}"
        echo "  [2] Родительский контроль («взрослые» сайты):    ${par}"
        echo "  [3] Безопасный поиск (Яндекс/Google/YouTube):    ${ss}"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выберите пункт для переключения: " ch || return 0
        case "$ch" in
            1)
                if [[ "$sb" == "true" ]]; then
                    agh_api POST "/control/safebrowsing/disable" >/dev/null && log_warn "Safe Browsing отключён."
                else
                    agh_api POST "/control/safebrowsing/enable" >/dev/null && log_ok "Safe Browsing включён."
                fi
                pause_prompt
                ;;
            2)
                if [[ "$par" == "true" ]]; then
                    agh_api POST "/control/parental/disable" >/dev/null && log_warn "Родительский контроль отключён."
                else
                    agh_api POST "/control/parental/enable" >/dev/null && log_ok "Родительский контроль включён."
                fi
                pause_prompt
                ;;
            3)
                local cur_ss new_en upd_ss
                cur_ss="$(agh_api GET "/control/safesearch/status" 2>/dev/null || echo '{"enabled":false}')"
                new_en="true"; [[ "$ss" == "true" ]] && new_en="false"
                upd_ss="$(echo "$cur_ss" | jq --argjson en "$new_en" '.enabled = $en')"
                agh_api PUT "/control/safesearch/settings" "$upd_ss" >/dev/null && log_ok "Safe Search = ${new_en}"
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}

# --- 8. DNS-перезаписи (локальные домены офиса) ---
_submenu_rewrites() {
    while true; do
        draw_header "DNS-перезаписи (локальные корпоративные домены)"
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
        echo "  [3] Заблокировать IP-адрес клиента (disallowed_clients)"
        echo "  [4] Снять блокировку IP-адреса клиента"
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
            0|"") return 0 ;;
        esac
    done
}

# --- Главное меню настроек ---
menu_settings() {
    while true; do
        draw_header "Управление настройками AdGuard Home (REST API)"
        echo "  [1] Защита DNS (Вкл / Выкл / Пауза)"
        echo "  [2] Чёрные списки DNS (фильтры рекламы, малвари, фишинга)"
        echo "  [3] Белые списки DNS (исключения)"
        echo "  [4] Пользовательские правила фильтрации"
        echo "  [5] Блокировка сервисов (TikTok, YouTube, торренты и др.)"
        echo "  [6] Настройки DNS (апстримы, DNSSEC, Rate Limit, режим блокировки)"
        echo "  [7] Защитные функции (Safe Browsing, Родительский контроль, Safe Search)"
        echo "  [8] DNS-перезаписи (корпоративные локальные домены)"
        echo "  [9] Клиенты и контроль доступа (ACL)"
        echo "  [10] Сбросить статистику / Статус TLS / Перезапуск контейнера DNS"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выберите раздел: " ch || return 0
        case "$ch" in
            1) _submenu_protection ;;
            2) _submenu_filter_lists false ;;
            3) _submenu_filter_lists true ;;
            4) _submenu_user_rules ;;
            5) _submenu_blocked_services ;;
            6) _submenu_dns_settings ;;
            7) _submenu_safety_features ;;
            8) _submenu_rewrites ;;
            9) _submenu_clients_access ;;
            10)
                draw_header "Сервисные действия и TLS"
                local tls
                tls="$(agh_api GET "/control/tls/status" 2>/dev/null || echo '{}')"
                echo "  TLS включён: $(echo "$tls" | jq -r '.enabled // false') | Домен: $(echo "$tls" | jq -r '.server_name // "—"')"
                echo "  DoT порт: $(echo "$tls" | jq -r '.port_dns_over_tls // 0') | DoQ порт: $(echo "$tls" | jq -r '.port_dns_over_quic // 0') | Валидность сертификата: $(echo "$tls" | jq -r '.valid_cert // false')"
                echo ""
                echo "  [1] Сбросить статистику запросов"
                echo "  [2] Перезапустить контейнер AdGuard Home (agh-dns)"
                echo "  [0] Назад"
                read -rp "Выбор: " sc || continue
                case "$sc" in
                    1)
                        if ask_yes_no "Сбросить всю статистику?" "N"; then
                            agh_api POST "/control/stats_reset" >/dev/null && log_ok "Статистика сброшена."
                        fi
                        pause_prompt
                        ;;
                    2)
                        node_exec_stdin "${ACTIVE_NODE:-local}" <<< "docker restart ${AGH_CONTAINER}" >/dev/null && log_ok "Контейнер перезапущен."
                        pause_prompt
                        ;;
                esac
                ;;
            0|"") return 0 ;;
        esac
    done
}
