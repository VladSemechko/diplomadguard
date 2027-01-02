#!/usr/bin/env bash
# ============================================================================
# install.sh — Автоматическое развертывание защищённой отказоустойчивой системы
#              DNS-фильтрации (AdGuard Home + Nginx в Docker + agh-panel)
# ----------------------------------------------------------------------------
# Запуск одной командой с GitHub:
#   curl -fsSL https://raw.githubusercontent.com/VladSemechko/diplomadguard/main/install.sh | sudo bash
# Локальный запуск из репозитория:
#   sudo bash install.sh
# ============================================================================

set -euo pipefail

# Адрес репозитория для автоматической докачки модулей при запуске через curl | bash
AGH_STACK_REPO="${AGH_STACK_REPO:-https://github.com/VladSemechko/diplomadguard.git}"
AGH_STACK_BRANCH="${AGH_STACK_BRANCH:-main}"
AGH_RAW_BASE="${AGH_RAW_BASE:-https://raw.githubusercontent.com/VladSemechko/diplomadguard/${AGH_STACK_BRANCH}}"
STACK_DIR="${STACK_DIR:-/opt/adguard-stack}"

# --- Минимальная предпроверка до загрузки модулей ---
if [[ "$(id -u)" -ne 0 ]]; then
    echo "[ERR ] Запустите установщик от имени root: sudo bash $0" >&2
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "[ERR ] Поддерживается только Debian/Ubuntu Linux (apt-get не найден)." >&2
    exit 1
fi

# --- Определение источника модулей (локальная папка или загрузка с GitHub) ---
bootstrap_stack_files() {
    local script_dir=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi

    mkdir -p "$STACK_DIR"

    if [[ -n "$script_dir" && -f "${script_dir}/lib/common.sh" && -f "${script_dir}/panel/agh-panel.sh" ]]; then
        if [[ "$script_dir" != "$STACK_DIR" ]]; then
            echo "[INFO] Копирую модули проекта из ${script_dir} в ${STACK_DIR}..."
            cp -r "${script_dir}/lib" "${script_dir}/panel" "${script_dir}/install.sh" "${script_dir}/uninstall.sh" "$STACK_DIR/"
        fi
    else
        echo "[INFO] Загружаю модули проекта напрямую с ${AGH_RAW_BASE} (IPv4)..."
        mkdir -p "${STACK_DIR}/lib" "${STACK_DIR}/panel"
        local -a raw_files=(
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
        local rel dl_ok=true
        for rel in "${raw_files[@]}"; do
            if ! curl -4 -fsSL --retry 2 --max-time 20 "${AGH_RAW_BASE}/${rel}" -o "${STACK_DIR}/${rel}"; then
                dl_ok=false
                echo "[WARN] Не удалось скачать ${rel} с ${AGH_RAW_BASE}" >&2
                break
            fi
        done

        if [[ "$dl_ok" != "true" ]]; then
            echo "[INFO] Пробую резервную загрузку через git clone (${AGH_STACK_REPO})..."
            if ! command -v git >/dev/null 2>&1; then
                export DEBIAN_FRONTEND=noninteractive
                apt-get update -qq && apt-get install -y -qq git ca-certificates
            fi
            local tmp_clone
            tmp_clone="$(mktemp -d)"
            git clone --depth 1 --branch "$AGH_STACK_BRANCH" "$AGH_STACK_REPO" "$tmp_clone"
            cp -r "${tmp_clone}/lib" "${tmp_clone}/panel" "${tmp_clone}/install.sh" "${tmp_clone}/uninstall.sh" "$STACK_DIR/"
            rm -rf "$tmp_clone"
        fi
    fi

    chmod +x "${STACK_DIR}/install.sh" "${STACK_DIR}/uninstall.sh" "${STACK_DIR}/panel/agh-panel.sh"
    chmod +x "${STACK_DIR}/lib/"*.sh "${STACK_DIR}/panel/"*.sh
}

# ============================================================================
# Интерактивный мастер сбора параметров
# ============================================================================
collect_parameters() {
    clear 2>/dev/null || true
    echo -e "${C_CYAN}${C_BOLD}"
    echo "╔══════════════════════════════════════════════════════════════════╗"
    echo "║   AdGuard Home Enterprise Stack — Автоматическая установка       ║"
    echo "║   Docker + Nginx-изоляция + Hardening + Primary/Secondary HA     ║"
    echo "╚══════════════════════════════════════════════════════════════════╝"
    echo -e "${C_NC}"

    LOCAL_IP="$(detect_local_ip)"
    PUBLIC_IP="$(detect_public_ip)"
    SERVER_IP="${PUBLIC_IP:-$LOCAL_IP}"

    log_info "Обнаружен локальный IP: ${LOCAL_IP}${PUBLIC_IP:+ | внешний IP: ${PUBLIC_IP}}"

    # --- 1. Роль узла ---
    echo ""
    echo -e "${C_BOLD}1. Выберите роль этого DNS-сервера:${C_NC}"
    echo "   [1] Основной сервер (Primary) — главный DNS, управляет резервным"
    echo "   [2] Резервный сервер (Secondary) — запасной DNS, получает настройки с Primary"
    local role_choice=""
    while true; do
        read -rp "Выбор [1]: " role_choice || die "Ввод прерван."
        case "${role_choice:-1}" in
            1) NODE_ROLE="primary"; break ;;
            2) NODE_ROLE="secondary"; break ;;
            *) log_error "Введите 1 или 2." ;;
        esac
    done

    # --- 2. Режим сети и SSL ---
    echo ""
    echo -e "${C_BOLD}2. Где размещён сервер (сетевой режим и SSL):${C_NC}"
    echo "   [1] Удалённый сервер (VPS) или офис с доменом и SSL (DoH + DoT + DoQ)"
    echo "   [2] Локальный сервер / ПК внутри офиса (LAN, без домена)"
    local net_choice=""
    while true; do
        read -rp "Выбор [1]: " net_choice || die "Ввод прерван."
        case "${net_choice:-1}" in
            1) NET_MODE="domain"; break ;;
            2) NET_MODE="lan"; break ;;
            *) log_error "Введите 1 или 2." ;;
        esac
    done

    DOMAIN_NAME=""
    LETS_EMAIL=""
    CUSTOM_CERT_SRC=""
    CUSTOM_KEY_SRC=""

    if [[ "$NET_MODE" == "domain" ]]; then
        while true; do
            read -rp "Введите домен для DNS-сервера (например, dns.company.ru): " DOMAIN_NAME || die "Ввод прерван."
            DOMAIN_NAME="${DOMAIN_NAME// /}"
            if ! validate_domain "$DOMAIN_NAME"; then
                log_error "Некорректный формат домена: '${DOMAIN_NAME}'."
                continue
            fi

            # Проверка DNS-записи (сначала Яндекс 77.88.8.8, затем системный DNS и 1.1.1.1)
            local resolved_ip=""
            if command -v dig >/dev/null 2>&1; then
                local dns_srv
                for dns_srv in 77.88.8.8 1.1.1.1; do
                    resolved_ip="$(dig +short +time=2 +tries=1 "$DOMAIN_NAME" "@${dns_srv}" 2>/dev/null | grep -E '^[0-9.]+$' | tail -1 || true)"
                    [[ -n "$resolved_ip" ]] && break
                done
            fi
            if [[ -z "$resolved_ip" ]]; then
                resolved_ip="$(getent ahostsv4 "$DOMAIN_NAME" 2>/dev/null | awk '{print $1; exit}' || true)"
            fi
            if [[ -z "$resolved_ip" ]]; then
                log_warn "A-запись для ${DOMAIN_NAME} пока не резолвится в DNS."
                ask_yes_no "Продолжить с этим доменом всё равно?" "N" && break
            elif [[ -n "$PUBLIC_IP" && "$resolved_ip" != "$PUBLIC_IP" ]]; then
                log_warn "${DOMAIN_NAME} указывает на ${resolved_ip}, а внешний IP сервера — ${PUBLIC_IP}."
                ask_yes_no "Продолжить с этим доменом всё равно?" "N" && break
            else
                log_ok "DNS-проверка пройдена: ${DOMAIN_NAME} -> ${resolved_ip}"
                break
            fi
        done

        echo ""
        echo -e "${C_BOLD}   Источник SSL-сертификата:${C_NC}"
        echo "   [1] Let's Encrypt — автоматический выпуск и продление через Certbot"
        echo "   [2] Готовые файлы сертификата (.crt/.key — например, УЦ Минцифры или корп. УЦ)"
        local ssl_choice=""
        while true; do
            read -rp "Выбор [1]: " ssl_choice || die "Ввод прерван."
            case "${ssl_choice:-1}" in
                1)
                    SSL_MODE="letsencrypt"
                    while true; do
                        read -rp "Email для уведомлений Let's Encrypt: " LETS_EMAIL || die "Ввод прерван."
                        validate_email "$LETS_EMAIL" && break
                        log_error "Некорректный email."
                    done
                    break
                    ;;
                2)
                    SSL_MODE="custom"
                    while true; do
                        read -rp "Полный путь к файлу сертификата (fullchain.pem / .crt): " CUSTOM_CERT_SRC || die "Ввод прерван."
                        read -rp "Полный путь к файлу приватного ключа (privkey.pem / .key): " CUSTOM_KEY_SRC || die "Ввод прерван."
                        verify_cert_key_pair "$CUSTOM_CERT_SRC" "$CUSTOM_KEY_SRC" && break
                    done
                    break
                    ;;
                *) log_error "Введите 1 или 2." ;;
            esac
        done

        # Политика порта 53 на VPS (защита от Open Resolver / DDoS)
        echo ""
        echo -e "${C_BOLD}3. Политика доступа к обычному DNS-порту 53 (защита от Open Resolver):${C_NC}"
        echo "   [1] Закрыть порт 53 снаружи (только шифрованные DoH 443 / DoT 853 / DoQ 784 — рекомендуется для VPS)"
        echo "   [2] Открыть порт 53 ТОЛЬКО для белого IP офиса (если роутер не умеет DoH/DoT)"
        echo "   [3] Открыть порт 53 для всех (с обязательным Rate Limiting = 20 запр/с)"
        local p53_choice=""
        OFFICE_CIDR=""
        while true; do
            read -rp "Выбор [1]: " p53_choice || die "Ввод прерван."
            case "${p53_choice:-1}" in
                1) PORT53_POLICY="closed"; break ;;
                2)
                    PORT53_POLICY="office"
                    while true; do
                        read -rp "Введите белый IP или подсеть офиса (например, 203.0.113.10 или 192.168.1.0/24): " OFFICE_CIDR || die "Ввод прерван."
                        validate_ipv4_or_cidr "$OFFICE_CIDR" && break
                        log_error "Некорректный IPv4 или CIDR."
                    done
                    break
                    ;;
                3) PORT53_POLICY="open"; break ;;
                *) log_error "Введите 1, 2 или 3." ;;
            esac
        done

        # Выбор шифрованных протоколов (минимизация открытых портов)
        echo ""
        echo -e "${C_BOLD}   Шифрованные протоколы DNS (минимизация открытых портов):${C_NC}"
        echo "   [1] Только DoH (порт 443 через Nginx — самый популярный, минимум открытых портов)"
        echo "   [2] Все шифрованные: DoH (443) + DoT (853) + DoQ (784) — для Android и роутеров"
        local enc_choice=""
        while true; do
            read -rp "Выбор [2]: " enc_choice || die "Ввод прерван."
            case "${enc_choice:-2}" in
                1) ENABLE_DOT="false"; ENABLE_DOQ="false"; break ;;
                2) ENABLE_DOT="true";  ENABLE_DOQ="true";  break ;;
                *) log_error "Введите 1 или 2." ;;
            esac
        done
    else
        SSL_MODE="selfsigned"
        PORT53_POLICY="lan"
        ENABLE_DOT="false"
        ENABLE_DOQ="false"
        SERVER_IP="$LOCAL_IP"
    fi

    # --- 4. Учётные данные локального API AdGuard Home ---
    echo ""
    echo -e "${C_BOLD}4. Учётная запись администратора AdGuard Home:${C_NC}"
    read -rp "Логин администратора [admin]: " ADMIN_USER || die "Ввод прерван."
    ADMIN_USER="${ADMIN_USER:-admin}"

    if [[ "$NODE_ROLE" == "secondary" ]] && ask_yes_no "Сгенерировать надёжный пароль API автоматически?" "Y"; then
        ADMIN_PASS="$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 16)"
        log_ok "Сгенерирован случайный пароль API (сохранён в ${CREDS_ENV} с правами 600)."
    else
        while true; do
            read -s -rp "Пароль администратора (минимум 8 символов): " ADMIN_PASS || die "Ввод прерван."; echo
            read -s -rp "Повторите пароль: " ADMIN_PASS2 || die "Ввод прерван."; echo
            if [[ ${#ADMIN_PASS} -lt 8 ]]; then
                log_error "Пароль слишком короткий (минимум 8 символов)."
                continue
            fi
            [[ "$ADMIN_PASS" == "$ADMIN_PASS2" ]] && break
            log_error "Пароли не совпадают."
        done
    fi

    # --- 5. Апстрим DNS (для Primary; для Secondary приедет при синхронизации) ---
    SELECTED_UPSTREAMS="yandex_common"
    if [[ "$NODE_ROLE" == "primary" ]]; then
        echo ""
        echo -e "${C_BOLD}5. Зашифрованные Upstream DNS-серверы (DoH/DoT):${C_NC}"
        echo "   По умолчанию включён: Яндекс DNS (common.dot.dns.yandex.net — DoH + DoT)"
        if ask_yes_no "Добавить дополнительные шифрованные апстримы?" "N"; then
            echo "   Укажите номера через пробел (например: 1 2). Все варианты работают по DoH + DoT:"
            echo "   [1] Яндекс Безопасный — блокирует вирусы/фишинг (safe.dot.dns.yandex.net — DoH + DoT)"
            echo "   [2] Quad9 Security (dns.quad9.net — DoH + DoT)"
            echo "   [3] Cloudflare (dns.cloudflare.com / one.one.one.one — DoH + DoT)"
            echo "   [4] AdGuard DNS (dns.adguard-dns.com — DoH + DoT)"
            local extra_up=""
            read -rp "Дополнительные апстримы [пусто]: " extra_up || die "Ввод прерван."
            local item
            for item in $extra_up; do
                case "$item" in
                    1) SELECTED_UPSTREAMS+=",yandex_safe" ;;
                    2) SELECTED_UPSTREAMS+=",quad9" ;;
                    3) SELECTED_UPSTREAMS+=",cloudflare" ;;
                    4) SELECTED_UPSTREAMS+=",adguard" ;;
                esac
            done
        fi
    else
        log_info "Для узла Secondary фильтры и апстримы будут синхронизированы с Primary."
    fi

    # --- 6. Защита сервера (Hardening) ---
    echo ""
    echo -e "${C_BOLD}6. Настройка безопасности сервера (Hardening):${C_NC}"
    local cur_ssh
    cur_ssh="$(detect_current_ssh_port)"
    SSH_PORT="$cur_ssh"
    if ask_yes_no "Изменить порт SSH (сейчас: ${cur_ssh}) для защиты от ботов?" "N"; then
        while true; do
            read -rp "Новый порт SSH (например, 10022): " SSH_PORT || die "Ввод прерван."
            validate_port "$SSH_PORT" && [[ "$SSH_PORT" != "53" && "$SSH_PORT" != "80" && "$SSH_PORT" != "443" && "$SSH_PORT" != "853" && "$SSH_PORT" != "8080" ]] && break
            log_error "Некорректный или занятый сервисом порт."
        done
    fi

    SSH_ADD_PUBKEY=""
    SSH_DISABLE_PASSWORDS="false"
    if ask_yes_no "Добавить публичный SSH-ключ администратора сейчас?" "N"; then
        read -rp "Вставьте строку публичного ключа (ssh-ed25519 ... / ssh-rsa ...): " SSH_ADD_PUBKEY || die "Ввод прерван."
    fi
    if [[ -n "$SSH_ADD_PUBKEY" || -s /root/.ssh/authorized_keys ]]; then
        if ask_yes_no "Отключить вход по SSH-паролю (оставить только по ключам)?" "N"; then
            SSH_DISABLE_PASSWORDS="true"
        fi
    fi

    INSTALL_MINTSIFRY_CA="false"
    echo "   (Это корневые CA для самой ОС Ubuntu — для доверия рос. сайтам с сертификатами НУЦ;"
    echo "    на выбранный в п. 2 SSL-сертификат Let's Encrypt для вашего домена это не влияет.)"
    if ask_yes_no "Установить корневые сертификаты НУЦ Минцифры в доверие ОС Ubuntu?" "N"; then
        INSTALL_MINTSIFRY_CA="true"
    fi

    # --- Итоговое подтверждение ---
    echo ""
    echo -e "${C_CYAN}${C_BOLD}─── Сводка параметров перед установкой ───${C_NC}"
    echo "  Роль узла:         ${NODE_ROLE^^}"
    echo "  Сетевой режим:     ${NET_MODE} (IP: ${SERVER_IP})"
    [[ -n "$DOMAIN_NAME" ]] && echo "  Домен:             ${DOMAIN_NAME}"
    echo "  SSL-сертификат:    ${SSL_MODE}"
    echo "  Порт 53 (UFW):     ${PORT53_POLICY}${OFFICE_CIDR:+ (${OFFICE_CIDR})}"
    echo "  Порт SSH:          ${SSH_PORT} (отключить пароли: ${SSH_DISABLE_PASSWORDS})"
    echo "  Апстримы (DoH/T):  ${SELECTED_UPSTREAMS}"
    echo "  Корни Минцифры:    ${INSTALL_MINTSIFRY_CA}"
    echo "  Веб-панель:        ЗАКРЫТА по умолчанию (вкл/выкл через agh-panel)"
    echo ""
    ask_yes_no "Начать установку?" "Y" || { log_info "Установка отменена."; exit 0; }
}

# --- Сохранение метаданных ---
persist_stack_config() {
    init_config_storage
    set_env_var "$STACK_ENV" "NODE_ROLE" "$NODE_ROLE"
    set_env_var "$STACK_ENV" "NET_MODE" "$NET_MODE"
    set_env_var "$STACK_ENV" "SSL_MODE" "$SSL_MODE"
    set_env_var "$STACK_ENV" "DOMAIN_NAME" "$DOMAIN_NAME"
    set_env_var "$STACK_ENV" "LETS_EMAIL" "$LETS_EMAIL"
    set_env_var "$STACK_ENV" "PORT53_POLICY" "$PORT53_POLICY"
    set_env_var "$STACK_ENV" "OFFICE_CIDR" "${OFFICE_CIDR:-}"
    set_env_var "$STACK_ENV" "ENABLE_DOT" "${ENABLE_DOT:-true}"
    set_env_var "$STACK_ENV" "ENABLE_DOQ" "${ENABLE_DOQ:-true}"
    set_env_var "$STACK_ENV" "SSH_PORT" "$SSH_PORT"
    set_env_var "$STACK_ENV" "SERVER_IP" "$SERVER_IP"
    set_env_var "$STACK_ENV" "SELECTED_UPSTREAMS" "$SELECTED_UPSTREAMS"
    set_env_var "$STACK_ENV" "USE_RU_MIRRORS" "${USE_RU_MIRRORS:-false}"
    set_env_var "$STACK_ENV" "WEB_PANEL_STATE" "closed"
    set_env_var "$STACK_ENV" "WEB_PANEL_ALLOWED_IP" "any"
    set_env_var "$STACK_ENV" "WEB_PANEL_UNTIL" "closed"
    set_env_var "$STACK_ENV" "SYNC_INTERVAL_MIN" "10"

    set_env_var "$CREDS_ENV" "ADMIN_USER" "$ADMIN_USER"
    set_env_var "$CREDS_ENV" "ADMIN_PASS" "$ADMIN_PASS"
}

# --- Шаг запуска Docker-стека и Nginx-изоляции ---
step_deploy_containers() {
    write_nginx_web_access "closed" "any"
    write_nginx_prod_conf
    write_docker_compose

    log_info "Загружаю образы и запускаю контейнеры (${AGH_CONTAINER}, ${NGINX_CONTAINER})..."
    docker_pull_with_retry "adguard/adguardhome:latest" 120 || return 1
    docker_pull_with_retry "nginx:alpine" 120 || return 1
    docker compose -f "${STACK_DIR}/docker-compose.yml" up -d || return 1
    reload_nginx_container
}

verify_deploy_containers() {
    local ok=0
    if ! docker ps --format '{{.Names}}' | grep -qx "$AGH_CONTAINER"; then
        log_error "Контейнер ${AGH_CONTAINER} не запущен!"
        ok=1
    fi
    if ! docker ps --format '{{.Names}}' | grep -qx "$NGINX_CONTAINER"; then
        log_error "Контейнер ${NGINX_CONTAINER} не запущен!"
        ok=1
    fi
    if (( ok == 0 )); then
        if ! docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1; then
            log_error "Ошибка конфигурации Nginx!"
            ok=1
        fi
    fi
    (( ok == 0 )) && log_ok "Контейнеры ${AGH_CONTAINER} и ${NGINX_CONTAINER} работают штатно."
    return "$ok"
}

# --- Шаг установки консольной панели и таймеров ---
step_install_panel_and_timers() {
    ln -sf "${STACK_DIR}/panel/agh-panel.sh" /usr/local/bin/agh-panel
    chmod +x /usr/local/bin/agh-panel
    setup_backup_timer
    log_ok "Команда agh-panel установлена в /usr/local/bin/agh-panel."
}

verify_install_panel_and_timers() {
    if [[ ! -x /usr/local/bin/agh-panel ]]; then
        log_error "Команда /usr/local/bin/agh-panel не найдена."
        return 1
    fi
    # Проверка, что веб-панель снаружи действительно закрыта (403)
    local http_code
    http_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 4 "https://127.0.0.1/" 2>/dev/null || echo "000")"
    if [[ "$http_code" != "403" ]]; then
        log_warn "Ожидался HTTP 403 при закрытой веб-панели, получено: ${http_code}."
    else
        log_ok "Изоляция веб-панели подтверждена: HTTPS / возвращает 403 Forbidden."
    fi

    # Проверка DNS-резолвинга на локальном порту 53
    if dig +short +time=3 +tries=1 ya.ru @127.0.0.1 >/dev/null 2>&1; then
        log_ok "Локальный DNS-сервер (порт 53) отвечает на запросы."
    else
        log_warn "Локальный тест dig @127.0.0.1 ya.ru не вернул ответ (проверьте доступ к апстримам)."
    fi
    return 0
}

# --- Итоговый экран ---
print_final_summary() {
    load_stack_env
    echo ""
    echo -e "${C_GREEN}${C_BOLD}╔══════════════════════════════════════════════════════════════════╗${C_NC}"
    echo -e "${C_GREEN}${C_BOLD}║              УСТАНОВКА УСПЕШНО ЗАВЕРШЕНА!                       ║${C_NC}"
    echo -e "${C_GREEN}${C_BOLD}╚══════════════════════════════════════════════════════════════════╝${C_NC}"
    echo ""
    echo -e "${C_BOLD}Роль узла:${C_NC}         ${NODE_ROLE^^}"
    echo -e "${C_BOLD}IP-адрес сервера:${C_NC}  ${SERVER_IP}"
    echo -e "${C_BOLD}Порт SSH:${C_NC}          ${SSH_PORT}"
    echo -e "${C_BOLD}Веб-панель:${C_NC}        ${C_YELLOW}ЗАКРЫТА снаружи (403 Forbidden)${C_NC}"
    echo ""
    echo -e "${C_BOLD}Адреса DNS для роутера / устройств:${C_NC}"
    if [[ "$PORT53_POLICY" != "closed" ]]; then
        echo "  Обычный DNS (порт 53):  ${SERVER_IP}"
    fi
    if [[ "$NET_MODE" == "domain" && -n "$DOMAIN_NAME" ]]; then
        echo "  DNS-over-HTTPS (DoH):   https://${DOMAIN_NAME}/dns-query"
        echo "  DNS-over-TLS   (DoT):   tls://${DOMAIN_NAME}  (порт 853)"
        echo "  DNS-over-QUIC  (DoQ):   quic://${DOMAIN_NAME} (порт 784)"
    fi
    echo ""
    echo -e "${C_BOLD}Запуск консольной панели управления и мониторинга:${C_NC}"
    echo -e "  ${C_CYAN}${C_BOLD}sudo agh-panel${C_NC}"
    echo ""

    if [[ "$NODE_ROLE" == "secondary" ]]; then
        echo -e "${C_YELLOW}${C_BOLD}─── Карточка привязки резервного узла (Secondary) ───${C_NC}"
        echo "  IP резервного узла:  ${SERVER_IP}"
        echo "  SSH-порт:            ${SSH_PORT}"
        echo "  Далее откройте на ОСНОВНОМ (Primary) сервере:"
        echo "    sudo agh-panel -> [5] Отказоустойчивость и узлы -> [1] Привязать резервный узел"
        echo ""
    else
        echo -e "${C_GRAY}Для отказоустойчивости запустите этот же скрипт на втором сервере с ролью Secondary.${C_NC}"
        echo ""
    fi
}

# ============================================================================
# Главный конвейер установки (с проверкой каждого этапа)
# ============================================================================
main() {
    # Переключаем stdin на /dev/tty ТОЛЬКО внутри main(), когда bash уже полностью
    # дочитал скрипт из pipe при запуске через `curl ... | sudo bash`.
    if [[ ! -t 0 ]]; then
        if [[ -t 1 && -c /dev/tty ]]; then
            exec </dev/tty
        else
            echo "[ERR ] Требуется интерактивный терминал (tty)." >&2
            exit 1
        fi
    fi

    bootstrap_stack_files

    # shellcheck source=lib/common.sh
    source "${STACK_DIR}/lib/common.sh"
    # shellcheck source=lib/hardening.sh
    source "${STACK_DIR}/lib/hardening.sh"
    # shellcheck source=lib/docker_stack.sh
    source "${STACK_DIR}/lib/docker_stack.sh"
    # shellcheck source=lib/ssl.sh
    source "${STACK_DIR}/lib/ssl.sh"
    # shellcheck source=lib/adguard_api.sh
    source "${STACK_DIR}/lib/adguard_api.sh"
    # shellcheck source=lib/adguard_init.sh
    source "${STACK_DIR}/lib/adguard_init.sh"
    # shellcheck source=lib/sync.sh
    source "${STACK_DIR}/lib/sync.sh"
    # shellcheck source=lib/backup.sh
    source "${STACK_DIR}/lib/backup.sh"

    collect_parameters
    persist_stack_config
    preflight_network_check

    run_verified_step "[1/7] Обновление системы и установка базовых утилит"       step_install_packages        verify_install_packages \
        "  • Проверьте интернет, DNS (/etc/resolv.conf) и MTU интерфейса.\n  • Если висит старый docker.list: mv /etc/apt/sources.list.d/docker.list /etc/apt/sources.list.d/docker.list.bak\n  • Если режется archive.ubuntu.com: переключите /etc/apt/sources.list на зеркало (например, mirror.yandex.ru/ubuntu)."
    run_verified_step "[2/7] Освобождение порта 53 (systemd-resolved)"             step_free_port_53            verify_free_port_53
    run_verified_step "[3/7] Защита ОС (SSH, UFW, Fail2ban, автообновления)"       step_hardening_os            verify_hardening_os
    run_verified_step "[4/7] Установка Docker Engine и Docker Compose"             step_install_docker          verify_install_docker \
        "  • Проверьте доступность https://download.docker.com.\n  • Альтернатива: установить пакет docker.io + docker-compose-v2 из репозитория Ubuntu."
    run_verified_step "[5/7] Настройка SSL-сертификатов и доверия ОС"              step_setup_ssl               verify_setup_ssl \
        "  • Проверьте A-запись домена, открытый порт 80 и доступность acme-v02.api.letsencrypt.org.\n  • Если Let's Encrypt режется на этом VPS: используйте готовый сертификат (.crt/.key)."
    run_verified_step "[6/7] Развертывание контейнеров AdGuard Home + Nginx"       step_deploy_containers       verify_deploy_containers \
        "  • Проверьте доступность registry-1.docker.io (Docker Hub).\n  • Если Docker Hub режется: настройте зеркало в /etc/docker/daemon.json и перезапустите Docker."
    run_verified_step "[7/7] Инициализация AdGuard Home (API, фильтры, шифрование)" step_init_adguard           verify_init_adguard \
        "  • Проверьте логи контейнера: docker logs agh-dns\n  • Проверьте доступность выбранных DoH-апстримов и хостов блок-листов."

    step_install_panel_and_timers
    verify_install_panel_and_timers
    print_final_summary
}

main "$@"
