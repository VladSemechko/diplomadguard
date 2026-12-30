#!/usr/bin/env bash
# ============================================================================
# panel/agh-panel.sh — Главная точка входа консольной панели управления (SSH)
# ============================================================================

set -euo pipefail

STACK_DIR="${STACK_DIR:-/opt/adguard-stack}"

# Определяем реальный каталог скрипта, если запущено через симлинк /usr/local/bin/agh-panel
if [[ ! -f "${STACK_DIR}/lib/common.sh" ]]; then
    SCRIPT_REAL="$(readlink -f "${BASH_SOURCE[0]}")"
    STACK_DIR="$(cd "$(dirname "$SCRIPT_REAL")/.." && pwd)"
fi

# shellcheck source=../lib/common.sh
source "${STACK_DIR}/lib/common.sh"
# shellcheck source=../lib/docker_stack.sh
source "${STACK_DIR}/lib/docker_stack.sh"
# shellcheck source=../lib/adguard_api.sh
source "${STACK_DIR}/lib/adguard_api.sh"
# shellcheck source=../lib/sync.sh
source "${STACK_DIR}/lib/sync.sh"
# shellcheck source=../lib/backup.sh
source "${STACK_DIR}/lib/backup.sh"
# shellcheck source=ui.sh
source "${STACK_DIR}/panel/ui.sh"
# shellcheck source=dashboard.sh
source "${STACK_DIR}/panel/dashboard.sh"
# shellcheck source=querylog.sh
source "${STACK_DIR}/panel/querylog.sh"
# shellcheck source=settings.sh
source "${STACK_DIR}/panel/settings.sh"
# shellcheck source=web_toggle.sh
source "${STACK_DIR}/panel/web_toggle.sh"
# shellcheck source=nodes.sh
source "${STACK_DIR}/panel/nodes.sh"

require_root
load_stack_env

# --- Экран-памятка: Инструкция по подключению роутера и устройств ---
show_setup_guide() {
    draw_header "Инструкция по настройке роутера и устройств"
    load_stack_env
    echo -e "${C_BOLD} 1. Корпоративный маршрутизатор / DHCP-сервер:${C_NC}"
    if [[ "${PORT53_POLICY:-lan}" != "closed" ]]; then
        echo "    Основной DNS (Primary):   ${SERVER_IP:-127.0.0.1}"
        if has_secondary_configured; then
            echo "    Резервный DNS (Secondary): ${SECONDARY_HOST}"
        else
            echo "    Резервный DNS (Secondary): (привяжите второй сервер в разделе [5])"
        fi
    else
        echo "    Обычный порт 53 закрыт политикой безопасности. Используйте DoH/DoT ниже"
        echo "    (или откройте порт 53 для IP офиса в меню [3] -> [11])."
    fi

    if [[ "${NET_MODE:-lan}" == "domain" && -n "${DOMAIN_NAME:-}" ]]; then
        echo ""
        echo -e "${C_BOLD} 2. Шифрованный DNS (Windows 11 / Android / iOS / Браузеры / MikroTik):${C_NC}"
        echo "    DNS-over-HTTPS (DoH):     https://${DOMAIN_NAME}/dns-query"
        echo "    DNS-over-TLS   (DoT):     ${DOMAIN_NAME}  (порт 853)"
        echo "    DNS-over-QUIC  (DoQ):     quic://${DOMAIN_NAME}:784"
    fi

    echo ""
    echo -e "${C_BOLD} 3. Проверка фильтрации с рабочего ПК:${C_NC}"
    echo "    nslookup ya.ru ${SERVER_IP:-127.0.0.1}           # должен вернуть реальный IP"
    echo "    nslookup doubleclick.net ${SERVER_IP:-127.0.0.1} # должен вернуть 0.0.0.0"
    pause_prompt
}

# --- Меню резервного копирования и диагностики ---
menu_backup_and_diag() {
    while true; do
        draw_header "Резервные копии и диагностика сервера"
        echo "  [1] Создать резервную копию конфигурации сейчас"
        echo "  [2] Восстановить конфигурацию из резервной копии"
        echo "  [3] Статус файрвола UFW"
        echo "  [4] Статус Fail2ban (заблокированные IP по SSH)"
        echo "  [5] Проверка автопродления SSL (certbot renew --dry-run)"
        echo "  [6] Последние 30 строк логов контейнера AdGuard Home"
        echo "  [7] Последние 30 строк логов контейнера Nginx"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1) create_stack_backup; pause_prompt ;;
            2)
                local -a backups=()
                mapfile -t backups < <(list_stack_backups)
                if (( ${#backups[@]} == 0 )); then
                    log_warn "Резервных копий в ${BACKUP_DIR} не найдено."
                else
                    echo ""
                    local i
                    for (( i=0; i<${#backups[@]}; i++ )); do
                        printf "  [%2d] %s (%s)\n" "$(( i + 1 ))" "$(basename "${backups[$i]}")" "$(du -h "${backups[$i]}" | awk '{print $1}')"
                    done
                    echo ""
                    read -rp "Номер архива для восстановления [0 — отмена]: " bnum || continue
                    if [[ "$bnum" =~ ^[0-9]+$ && "$bnum" -ge 1 && "$bnum" -le "${#backups[@]}" ]]; then
                        if ask_yes_no "Восстановить конфигурацию из $(basename "${backups[$(( bnum - 1 ))]}")?" "N"; then
                            restore_stack_backup "${backups[$(( bnum - 1 ))]}"
                        fi
                    fi
                fi
                pause_prompt
                ;;
            3) draw_header "Статус UFW"; node_exec_stdin "${ACTIVE_NODE:-local}" <<< "ufw status verbose"; pause_prompt ;;
            4) draw_header "Статус Fail2ban"; node_exec_stdin "${ACTIVE_NODE:-local}" <<< "fail2ban-client status sshd || true"; pause_prompt ;;
            5)
                draw_header "Тест продления SSL"
                if command -v certbot >/dev/null 2>&1; then
                    certbot renew --dry-run || log_warn "Проверка завершилась с предупреждениями."
                else
                    log_info "Certbot не установлен (используется локальный или собственный сертификат)."
                fi
                pause_prompt
                ;;
            6) draw_header "Логи agh-dns"; node_exec_stdin "${ACTIVE_NODE:-local}" <<< "docker logs --tail 30 ${AGH_CONTAINER}"; pause_prompt ;;
            7) draw_header "Логи agh-nginx"; node_exec_stdin "${ACTIVE_NODE:-local}" <<< "docker logs --tail 30 ${NGINX_CONTAINER}"; pause_prompt ;;
            0|"") return 0 ;;
        esac
    done
}

# --- Обновление скриптов стека с GitHub (без потери данных, конфигов и сертификатов) ---
self_update_stack() {
    draw_header "Обновление скриптов с GitHub"
    local branch="${AGH_STACK_BRANCH:-main}"
    local raw_base="${AGH_RAW_BASE:-https://raw.githubusercontent.com/VladSemechko/diplomadguard/${branch}}"
    local -a files=(
        "install.sh"
        "uninstall.sh"
        "lib/common.sh"
        "lib/hardening.sh"
        "lib/docker_stack.sh"
        "lib/ssl.sh"
        "lib/adguard_api.sh"
        "lib/adguard_init.sh"
        "lib/sync.sh"
        "lib/backup.sh"
        "panel/agh-panel.sh"
        "panel/ui.sh"
        "panel/dashboard.sh"
        "panel/querylog.sh"
        "panel/settings.sh"
        "panel/web_toggle.sh"
        "panel/nodes.sh"
    )

    log_info "Источник: ${raw_base}"
    echo "Будут обновлены только файлы в ${STACK_DIR}/{lib,panel} и install.sh/uninstall.sh."
    echo "Конфиги (/etc/adguard-stack), данные AdGuard Home и SSL-сертификаты НЕ затрагиваются."
    echo ""
    ask_yes_no "Загрузить и применить обновление?" "Y" || return 0

    local tmp_dir rel
    tmp_dir="$(mktemp -d)"
    mkdir -p "${tmp_dir}/lib" "${tmp_dir}/panel"

    for rel in "${files[@]}"; do
        if ! curl -4 -fsSL --retry 2 --max-time 20 "${raw_base}/${rel}" -o "${tmp_dir}/${rel}"; then
            log_error "Не удалось скачать ${rel}."
            rm -rf "$tmp_dir"
            pause_prompt
            return 1
        fi
        if ! bash -n "${tmp_dir}/${rel}" 2>/dev/null; then
            log_error "Ошибка синтаксиса в загруженном ${rel} — обновление отменено."
            rm -rf "$tmp_dir"
            pause_prompt
            return 1
        fi
    done

    cp -f "${tmp_dir}/install.sh" "${tmp_dir}/uninstall.sh" "${STACK_DIR}/"
    cp -f "${tmp_dir}/lib/"*.sh "${STACK_DIR}/lib/"
    cp -f "${tmp_dir}/panel/"*.sh "${STACK_DIR}/panel/"
    chmod +x "${STACK_DIR}/install.sh" "${STACK_DIR}/uninstall.sh" "${STACK_DIR}/panel/agh-panel.sh"
    chmod +x "${STACK_DIR}/lib/"*.sh "${STACK_DIR}/panel/"*.sh
    rm -rf "$tmp_dir"

    log_ok "Скрипты успешно обновлены! Перезапускаю agh-panel..."
    sleep 1
    exec "${STACK_DIR}/panel/agh-panel.sh" "$@"
}

# --- Главное меню панели ---
main_menu() {
    while true; do
        draw_header "Главное меню"
        echo "  [1] Живой дашборд мониторинга (CPU/RAM/диск + графики и топы AdGuard)"
        echo "  [2] Журнал DNS-запросов и проверка домена"
        echo "  [3] Настройки и фильтрация AdGuard Home (фильтры, правила, DNS, клиенты)"
        echo "  [4] Веб-панель AdGuard Home (Открыть / Закрыть + таймер)"
        echo "  [5] Отказоустойчивость и узлы (Primary <-> Secondary, синхронизация)"
        echo "  [6] Резервные копии и диагностика (Backup, UFW, Fail2ban, SSL, логи)"
        echo "  [7] Инструкция по настройке роутера и устройств"
        echo "  [8] Обновить скрипты с GitHub (без потери данных)"
        echo "  [0] Выход"
        echo ""
        local choice=""
        read -rp "Выберите раздел [0-8]: " choice || exit 0
        case "$choice" in
            1) show_live_dashboard ;;
            2) menu_querylog ;;
            3) menu_settings ;;
            4) menu_web_toggle ;;
            5) menu_nodes ;;
            6) menu_backup_and_diag ;;
            7) show_setup_guide ;;
            8) self_update_stack ;;
            0|q|Q) echo "Выход из agh-panel."; exit 0 ;;
            *) log_warn "Неверный пункт меню." ; sleep 1 ;;
        esac
    done
}

main_menu "$@"
