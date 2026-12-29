#!/usr/bin/env bash
# ============================================================================
# panel/web_toggle.sh — Открытие и закрытие веб-панели через Nginx (+ таймер)
# ============================================================================

if [[ -n "${_AGH_WEB_TOGGLE_LOADED:-}" ]]; then
    return 0
fi
_AGH_WEB_TOGGLE_LOADED=1

# Применяет состояние веб-панели на выбранном узле (local | secondary)
apply_web_panel_state() {
    local target="$1"         # local | secondary
    local state="$2"          # open | closed
    local allowed_ip="${3:-any}"
    local minutes="${4:-0}"   # 0 = без автозакрытия

    if [[ "$target" == "local" ]]; then
        bash -s -- "$state" "$allowed_ip" "$minutes" <<'REMOTE_WEB'
set -euo pipefail
source /opt/adguard-stack/lib/common.sh
source /opt/adguard-stack/lib/docker_stack.sh

STATE="$1"
ALLOWED_IP="$2"
MINUTES="$3"

systemctl stop agh-web-autoclose.timer >/dev/null 2>&1 || true
systemctl stop agh-web-autoclose.service >/dev/null 2>&1 || true
systemctl reset-failed agh-web-autoclose.timer agh-web-autoclose.service >/dev/null 2>&1 || true

if [[ "$STATE" == "open" ]]; then
    write_nginx_web_access "open" "$ALLOWED_IP"
    reload_nginx_container

    UNTIL_STR="вручную"
    if (( MINUTES > 0 )); then
        UNTIL_STR="$(date -d "+${MINUTES} minutes" '+%H:%M (%d.%m)' 2>/dev/null || echo "через ${MINUTES} мин")"
        systemd-run --unit=agh-web-autoclose --on-active="${MINUTES}m" \
            /usr/bin/env bash -c 'source /opt/adguard-stack/lib/common.sh; source /opt/adguard-stack/lib/docker_stack.sh; write_nginx_web_access closed any; reload_nginx_container; set_env_var "$STACK_ENV" WEB_PANEL_STATE closed; set_env_var "$STACK_ENV" WEB_PANEL_ALLOWED_IP any; set_env_var "$STACK_ENV" WEB_PANEL_UNTIL closed' \
            >/dev/null 2>&1 || true
    fi
    set_env_var "$STACK_ENV" "WEB_PANEL_STATE" "open"
    set_env_var "$STACK_ENV" "WEB_PANEL_ALLOWED_IP" "$ALLOWED_IP"
    set_env_var "$STACK_ENV" "WEB_PANEL_UNTIL" "$UNTIL_STR"
else
    write_nginx_web_access "closed" "any"
    reload_nginx_container
    set_env_var "$STACK_ENV" "WEB_PANEL_STATE" "closed"
    set_env_var "$STACK_ENV" "WEB_PANEL_ALLOWED_IP" "any"
    set_env_var "$STACK_ENV" "WEB_PANEL_UNTIL" "closed"
fi
REMOTE_WEB
    else
        load_stack_env
        [[ -n "${SECONDARY_HOST:-}" ]] || { log_error "Резервный узел не привязан."; return 1; }
        local -a opts=()
        mapfile -t opts < <(_ssh_secondary_opts)
        ssh "${opts[@]}" "${SECONDARY_SSH_USER:-root}@${SECONDARY_HOST}" \
            bash -s -- "$state" "$allowed_ip" "$minutes" <<'REMOTE_WEB'
set -euo pipefail
source /opt/adguard-stack/lib/common.sh
source /opt/adguard-stack/lib/docker_stack.sh

STATE="$1"
ALLOWED_IP="$2"
MINUTES="$3"

systemctl stop agh-web-autoclose.timer >/dev/null 2>&1 || true
systemctl stop agh-web-autoclose.service >/dev/null 2>&1 || true
systemctl reset-failed agh-web-autoclose.timer agh-web-autoclose.service >/dev/null 2>&1 || true

if [[ "$STATE" == "open" ]]; then
    write_nginx_web_access "open" "$ALLOWED_IP"
    reload_nginx_container

    UNTIL_STR="вручную"
    if (( MINUTES > 0 )); then
        UNTIL_STR="$(date -d "+${MINUTES} minutes" '+%H:%M (%d.%m)' 2>/dev/null || echo "через ${MINUTES} мин")"
        systemd-run --unit=agh-web-autoclose --on-active="${MINUTES}m" \
            /usr/bin/env bash -c 'source /opt/adguard-stack/lib/common.sh; source /opt/adguard-stack/lib/docker_stack.sh; write_nginx_web_access closed any; reload_nginx_container; set_env_var "$STACK_ENV" WEB_PANEL_STATE closed; set_env_var "$STACK_ENV" WEB_PANEL_ALLOWED_IP any; set_env_var "$STACK_ENV" WEB_PANEL_UNTIL closed' \
            >/dev/null 2>&1 || true
    fi
    set_env_var "$STACK_ENV" "WEB_PANEL_STATE" "open"
    set_env_var "$STACK_ENV" "WEB_PANEL_ALLOWED_IP" "$ALLOWED_IP"
    set_env_var "$STACK_ENV" "WEB_PANEL_UNTIL" "$UNTIL_STR"
else
    write_nginx_web_access "closed" "any"
    reload_nginx_container
    set_env_var "$STACK_ENV" "WEB_PANEL_STATE" "closed"
    set_env_var "$STACK_ENV" "WEB_PANEL_ALLOWED_IP" "any"
    set_env_var "$STACK_ENV" "WEB_PANEL_UNTIL" "closed"
fi
REMOTE_WEB
    fi
}

menu_web_toggle() {
    while true; do
        draw_header "Изоляция веб-панели AdGuard Home (Nginx)"
        local target="${ACTIVE_NODE:-local}"
        local sys_json
        sys_json="$(collect_node_system_metrics "$target" 2>/dev/null || echo '{}')"
        local st until ip dom
        st="$(echo "$sys_json"    | jq -r '.web_state // "closed"')"
        until="$(echo "$sys_json" | jq -r '.web_until // "closed"')"
        ip="$(echo "$sys_json"    | jq -r '.server_ip // "127.0.0.1"')"
        dom="$(echo "$sys_json"   | jq -r '.domain_name // ""')"

        local url="https://${dom:-$ip}/"

        if [[ "$st" == "open" ]]; then
            echo -e "  Статус веб-панели: ${C_YELLOW}${C_BOLD}ОТКРЫТА${C_NC} (автозакрытие: ${until})"
            echo -e "  Адрес в браузере:  ${C_CYAN}${url}${C_NC}"
        else
            echo -e "  Статус веб-панели: ${C_GREEN}${C_BOLD}ЗАКРЫТА (403 Forbidden)${C_NC}"
            echo -e "  ${C_GRAY}Шифрованный DNS (DoH /dns-query, DoT 853, DoQ 784) продолжает работать без перерыва.${C_NC}"
        fi
        echo ""
        echo "  [1] Открыть веб-панель (с выбором IP и таймера автозакрытия)"
        echo "  [2] Закрыть веб-панель немедленно"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1)
                local my_ip=""
                if [[ -n "${SSH_CLIENT:-}" ]]; then
                    my_ip="${SSH_CLIENT%% *}"
                fi
                echo ""
                echo "  Ограничение доступа по IP-адресу:"
                if [[ -n "$my_ip" ]]; then
                    echo "   [1] Только мой текущий IP из SSH (${my_ip}) — рекомендую"
                else
                    echo "   [1] Указать конкретный IP-адрес администратора"
                fi
                echo "   [2] Разрешить с любого IP"
                local ip_ch allowed="any"
                read -rp "Выбор [1]: " ip_ch || continue
                case "${ip_ch:-1}" in
                    1)
                        if [[ -n "$my_ip" ]]; then
                            allowed="$my_ip"
                        else
                            read -rp "Введите IP/CIDR администратора: " allowed || continue
                            validate_ipv4_or_cidr "$allowed" || { log_error "Некорректный IP/CIDR."; pause_prompt; continue; }
                        fi
                        ;;
                    2) allowed="any" ;;
                esac

                echo ""
                echo "  Таймер автоматического закрытия:"
                echo "   [1] 15 минут"
                echo "   [2] 30 минут (рекомендую)"
                echo "   [3] 60 минут"
                echo "   [4] Без таймера (закрыть вручную)"
                local t_ch mins=30
                read -rp "Выбор [2]: " t_ch || continue
                case "${t_ch:-2}" in
                    1) mins=15 ;;
                    2) mins=30 ;;
                    3) mins=60 ;;
                    4) mins=0 ;;
                esac

                if apply_web_panel_state "$target" "open" "$allowed" "$mins"; then
                    log_ok "Веб-панель открыта без перезапуска DNS! URL: ${url} (IP: ${allowed}, таймер: ${mins} мин)"
                else
                    log_error "Не удалось открыть веб-панель."
                fi
                pause_prompt
                ;;
            2)
                if apply_web_panel_state "$target" "closed" "any" 0; then
                    log_ok "Веб-панель закрыта (HTTP 403). Таймер отменён."
                else
                    log_error "Не удалось закрыть веб-панель."
                fi
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}
