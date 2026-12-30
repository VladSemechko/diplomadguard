#!/usr/bin/env bash
# ============================================================================
# lib/ssl.sh — Управление SSL-сертификатами (Let's Encrypt, Custom, Self-Signed, Минцифры CA)
# ============================================================================

if [[ -n "${_AGH_SSL_LOADED:-}" ]]; then
    return 0
fi
_AGH_SSL_LOADED=1

# --- Проверка пары сертификат + приватный ключ (работает для RSA и ECDSA) ---
verify_cert_key_pair() {
    local cert="$1"
    local key="$2"
    [[ -f "$cert" && -f "$key" ]] || { log_error "Файлы сертификата/ключа не найдены."; return 1; }
    openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { log_error "Некорректный X.509 сертификат: $cert"; return 1; }
    openssl pkey -in "$key" -noout >/dev/null 2>&1 || { log_error "Некорректный приватный ключ: $key"; return 1; }

    local cert_pub key_pub
    cert_pub="$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | openssl sha256)"
    key_pub="$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256)"
    if [[ "$cert_pub" != "$key_pub" ]]; then
        log_error "Приватный ключ не соответствует сертификату!"
        return 1
    fi
    return 0
}

# --- Установка корневых сертификатов НУЦ Минцифры в доверие Ubuntu ---
install_mintsifry_root_ca() {
    log_info "Устанавливаю корневой и промежуточный сертификаты НУЦ Минцифры в Ubuntu..."
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    local root_url="https://gu-st.ru/content/lending/russian_trusted_root_ca_pem.crt"
    local sub_url="https://gu-st.ru/content/lending/russian_trusted_sub_ca_pem.crt"

    if curl -fsSL --max-time 20 "$root_url" -o "${tmp_dir}/russian_trusted_root_ca.crt" && \
       curl -fsSL --max-time 20 "$sub_url" -o "${tmp_dir}/russian_trusted_sub_ca.crt"; then
        if openssl x509 -in "${tmp_dir}/russian_trusted_root_ca.crt" -noout >/dev/null 2>&1 && \
           openssl x509 -in "${tmp_dir}/russian_trusted_sub_ca.crt" -noout >/dev/null 2>&1; then
            cp "${tmp_dir}/russian_trusted_root_ca.crt" /usr/local/share/ca-certificates/
            cp "${tmp_dir}/russian_trusted_sub_ca.crt" /usr/local/share/ca-certificates/
            update-ca-certificates >/dev/null
            set_env_var "$STACK_ENV" "MINTSIFRY_CA_INSTALLED" "true"
            log_ok "Корневые сертификаты НУЦ Минцифры добавлены в доверенное хранилище ОС."
            rm -rf "$tmp_dir"
            return 0
        fi
    fi

    rm -rf "$tmp_dir"
    log_warn "Не удалось скачать/проверить сертификаты НУЦ Минцифры (возможно, нет доступа к gu-st.ru)."
    set_env_var "$STACK_ENV" "MINTSIFRY_CA_INSTALLED" "false"
    return 0
}

# --- Генерация локального самоподписанного сертификата (LAN или временный для домена) ---
generate_self_signed_cert() {
    local ip="${SERVER_IP:-$(detect_local_ip)}"
    local cn="adguard-local-${ip}"
    local san="IP:${ip},IP:127.0.0.1,DNS:localhost"
    if [[ -n "${DOMAIN_NAME:-}" ]]; then
        cn="$DOMAIN_NAME"
        san="DNS:${DOMAIN_NAME},${san}"
    fi

    CERT_PATH="${STACK_DIR}/certs/fullchain.pem"
    KEY_PATH="${STACK_DIR}/certs/privkey.pem"

    log_info "Генерирую самоподписанный SSL-сертификат для ${cn} (3650 дней)..."
    openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -keyout "$KEY_PATH" \
        -out "$CERT_PATH" \
        -subj "/CN=${cn}" \
        -addext "subjectAltName=${san}" >/dev/null 2>&1

    chmod 644 "$CERT_PATH"
    chmod 600 "$KEY_PATH"
    set_env_var "$STACK_ENV" "CERT_PATH" "$CERT_PATH"
    set_env_var "$STACK_ENV" "KEY_PATH" "$KEY_PATH"
    log_ok "Самоподписанный SSL-сертификат создан: ${CERT_PATH}"
}

# --- Подключение готового сертификата (Минцифры / корпоративный УЦ) ---
import_custom_cert() {
    local src_cert="$CUSTOM_CERT_SRC"
    local src_key="$CUSTOM_KEY_SRC"
    verify_cert_key_pair "$src_cert" "$src_key" || return 1

    CERT_PATH="${STACK_DIR}/certs/fullchain.pem"
    KEY_PATH="${STACK_DIR}/certs/privkey.pem"
    cp "$src_cert" "$CERT_PATH"
    cp "$src_key" "$KEY_PATH"
    chmod 644 "$CERT_PATH"
    chmod 600 "$KEY_PATH"
    set_env_var "$STACK_ENV" "CERT_PATH" "$CERT_PATH"
    set_env_var "$STACK_ENV" "KEY_PATH" "$KEY_PATH"
    log_ok "Пользовательский сертификат подключён и проверен."
}

# --- Deploy-hook Certbot (перезагрузка Nginx и AdGuard при продлении) ---
setup_letsencrypt_deploy_hook() {
    local domain="$1"
    CERT_PATH="/etc/letsencrypt/live/${domain}/fullchain.pem"
    KEY_PATH="/etc/letsencrypt/live/${domain}/privkey.pem"
    set_env_var "$STACK_ENV" "CERT_PATH" "$CERT_PATH"
    set_env_var "$STACK_ENV" "KEY_PATH" "$KEY_PATH"

    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
    cat > /etc/letsencrypt/renewal-hooks/deploy/adguard-stack.sh <<EOF
#!/usr/bin/env bash
docker exec ${NGINX_CONTAINER} nginx -s reload >/dev/null 2>&1 || true
docker restart ${AGH_CONTAINER} >/dev/null 2>&1 || true
EOF
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/adguard-stack.sh
}

# --- Ручной выпуск Let's Encrypt по DNS-01 (TXT-запись, без порта 80!) ---
issue_letsencrypt_dns_manual() {
    local domain="$1"
    local email="$2"

    echo ""
    log_info "Запускаю выпуск Let's Encrypt через DNS-01 (TXT-запись)."
    echo -e "${C_YELLOW}Сейчас Certbot покажет имя (_acme-challenge.${domain}) и значение TXT-записи.${C_NC}"
    echo -e "${C_YELLOW}Добавьте её в панели DNS вашего домена, подождите 1–2 минуты и нажмите Enter.${C_NC}"
    echo ""

    if ! certbot certonly --manual \
        --preferred-challenges dns \
        -d "$domain" \
        --email "$email" \
        --agree-tos \
        --no-eff-email; then
        log_error "Не удалось выпустить сертификат через DNS-01."
        return 1
    fi

    setup_letsencrypt_deploy_hook "$domain"
    set_env_var "$STACK_ENV" "SSL_MODE" "letsencrypt_dns"
    log_ok "Сертификат Let's Encrypt (DNS-01) получен! (Продление вручную раз в 90 дней.)"
    return 0
}

# --- Автовыпуск и автопродление Let's Encrypt через Cloudflare DNS-01 API ---
issue_letsencrypt_dns_cloudflare() {
    local domain="$1"
    local email="$2"

    echo ""
    log_info "Проверяю доступность api.cloudflare.com..."
    if ! curl -sS -o /dev/null --connect-timeout 3 --max-time 6 "https://api.cloudflare.com/client/v4/ips" 2>/dev/null; then
        log_error "api.cloudflare.com недоступен с этого сервера (блокировка ТСПУ/сети)."
        log_warn "Выберите [3] DNS-01 вручную по TXT-записи — доступ к API Cloudflare не требуется."
        return 1
    fi

    log_info "Настройка автовыпуска и автопродления Let's Encrypt через Cloudflare DNS-01 (без порта 80)."
    local cf_token=""
    read -s -rp "Введите Cloudflare API Token (права: Zone:DNS:Edit): " cf_token || die "Ввод прерван."
    echo ""
    if [[ -z "$cf_token" ]]; then
        log_error "API Token не может быть пустым."
        return 1
    fi

    export DEBIAN_FRONTEND=noninteractive
    if ! dpkg -s python3-certbot-dns-cloudflare >/dev/null 2>&1; then
        log_info "Устанавливаю плагин python3-certbot-dns-cloudflare..."
        local -a apt_opts=(
            -o Acquire::ForceIPv4=true
            -o Acquire::http::Timeout=15
            -o Acquire::https::Timeout=15
            -o Acquire::Retries=2
        )
        apt-get "${apt_opts[@]}" install -y python3-certbot-dns-cloudflare
    fi

    local cf_ini="${CONFIG_DIR}/cloudflare.ini"
    mkdir -p "$CONFIG_DIR"
    printf 'dns_cloudflare_api_token = %s\n' "$cf_token" > "$cf_ini"
    chmod 600 "$cf_ini"

    if ! timeout 120 certbot certonly \
        --dns-cloudflare \
        --dns-cloudflare-credentials "$cf_ini" \
        --dns-cloudflare-propagation-seconds 30 \
        -d "$domain" \
        --email "$email" \
        --agree-tos \
        --non-interactive \
        --no-eff-email; then
        log_error "Не удалось выпустить сертификат через Cloudflare DNS-01 (ошибка или таймаут 120с)."
        return 1
    fi

    setup_letsencrypt_deploy_hook "$domain"
    set_env_var "$STACK_ENV" "SSL_MODE" "letsencrypt_cf"
    log_ok "Сертификат Let's Encrypt (Cloudflare DNS-01) получен; АВТОПРОДЛЕНИЕ настроено без порта 80!"
    return 0
}

# --- Выпуск Let's Encrypt через webroot с умным fallback при сбое порта 80 / ТСПУ ---
issue_letsencrypt_cert() {
    local domain="$DOMAIN_NAME"
    local email="$LETS_EMAIL"

    export DEBIAN_FRONTEND=noninteractive
    if ! command -v certbot >/dev/null 2>&1; then
        log_info "Устанавливаю Certbot..."
        local -a apt_opts=(
            -o Acquire::ForceIPv4=true
            -o Acquire::http::Timeout=15
            -o Acquire::https::Timeout=15
            -o Acquire::Retries=2
        )
        apt-get "${apt_opts[@]}" install -y certbot
    fi

    # Поднимаем временный Nginx на порту 80 для ACME HTTP-01 валидации (без depends_on на adguardhome)
    write_nginx_web_access "closed" "any"
    write_nginx_bootstrap_http_conf "$domain"
    write_docker_compose
    docker_pull_with_retry "nginx:alpine" 120 || return 1
    if ! docker compose -f "${STACK_DIR}/docker-compose.yml" up -d --no-deps nginx; then
        log_error "Не удалось запустить временный Nginx для проверки HTTP-01."
        return 1
    fi
    sleep 2
    if ! docker ps --format '{{.Names}}' | grep -qx "$NGINX_CONTAINER"; then
        log_error "Временный контейнер ${NGINX_CONTAINER} не запущен (порт 80 не готов для HTTP-01)."
        return 1
    fi

    while true; do
        log_info "Запрашиваю SSL-сертификат Let's Encrypt для ${domain} (HTTP-01, --webroot)..."
        local attempt=1 max_attempts=2 cert_ok=0 http01_blocked=0 cb_log
        cb_log="$(mktemp)"
        while (( attempt <= max_attempts )); do
            set +e
            certbot certonly --webroot \
                -w "${STACK_DIR}/nginx/acme-webroot" \
                -d "$domain" \
                --email "$email" \
                --agree-tos \
                --non-interactive \
                --no-eff-email 2>&1 | tee "$cb_log"
            local cb_rc="${PIPESTATUS[0]}"
            set -e

            if (( cb_rc == 0 )); then
                cert_ok=1
                break
            fi

            # Если сам Let's Encrypt ответил, что не может достучаться до порта 80 —
            # повторять HTTP-01 бессмысленно, сразу переходим к резервным вариантам.
            if grep -qE 'failed to authenticate some domains|Error getting validation data|Timeout after connect|Connection refused' "$cb_log"; then
                log_warn "Let's Encrypt не смог проверить домен через порт 80 (HTTP-01) — сразу предлагаю резервные способы."
                http01_blocked=1
                break
            fi

            if (( attempt < max_attempts )); then
                log_warn "Попытка ${attempt}/${max_attempts} не удалась (сетевой сбой/ТСПУ). Повтор через 3с..."
                sleep 3
            fi
            attempt=$((attempt + 1))
        done
        rm -f "$cb_log"

        if (( cert_ok == 1 )); then
            setup_letsencrypt_deploy_hook "$domain"
            log_ok "Сертификат Let's Encrypt получен; автопродление настроено без остановки DNS."
            return 0
        fi

        echo ""
        if (( http01_blocked == 1 )); then
            log_error "Проверка HTTP-01 через порт 80 не прошла (порт 80 закрыт/фильтруется)."
        else
            log_error "Не удалось выпустить сертификат Let's Encrypt через HTTP-01 после ${max_attempts} попыток."
        fi

        local retry_http01=0
        while true; do
            echo ""
            echo -e "${C_YELLOW}Выберите резервный способ получения доверенного SSL-сертификата:${C_NC}"
            echo "  [1] Повторить HTTP-01 (проверка через порт 80 — если открыли порт в панели хостера)"
            echo "  [2] DNS-01 через API Cloudflare (АВТОвыпуск и АВТОпродление, порт 80 не нужен!)"
            echo "  [3] DNS-01 вручную по TXT-записи (любой регистратор; напоминание в agh-panel)"
            echo "  [4] Готовые файлы сертификата (.crt/.key — корп. УЦ / Минцифры / внешний выпуск)"
            echo "  [Q] Прервать установку"
            local ssl_fb=""
            read -rp "Выбор [3]: " ssl_fb || die "Ввод прерван."
            case "${ssl_fb:-3}" in
                1)
                    retry_http01=1
                    break
                    ;;
                2)
                    if issue_letsencrypt_dns_cloudflare "$domain" "$email"; then
                        return 0
                    fi
                    ;;
                3)
                    if issue_letsencrypt_dns_manual "$domain" "$email"; then
                        return 0
                    fi
                    ;;
                4)
                    local src_c="" src_k=""
                    read -rp "Полный путь к файлу сертификата (fullchain.pem / .crt): " src_c || die "Ввод прерван."
                    read -rp "Полный путь к файлу приватного ключа (privkey.pem / .key): " src_k || die "Ввод прерван."
                    CUSTOM_CERT_SRC="$src_c"
                    CUSTOM_KEY_SRC="$src_k"
                    if import_custom_cert; then
                        SSL_MODE="custom"
                        set_env_var "$STACK_ENV" "SSL_MODE" "custom"
                        return 0
                    fi
                    ;;
                [QqЙй])
                    return 1
                    ;;
                *)
                    log_warn "Введите 1, 2, 3, 4 или Q."
                    ;;
            esac
        done
        (( retry_http01 == 1 )) && continue
    done
}

# --- Единый шаг настройки SSL ---
step_setup_ssl() {
    prepare_stack_dirs

    if [[ "${INSTALL_MINTSIFRY_CA:-false}" == "true" ]]; then
        install_mintsifry_root_ca
    fi

    case "${SSL_MODE:-selfsigned}" in
        letsencrypt)
            issue_letsencrypt_cert
            ;;
        custom)
            import_custom_cert
            ;;
        selfsigned)
            generate_self_signed_cert
            ;;
        *)
            log_error "Неизвестный SSL_MODE: ${SSL_MODE}"
            return 1
            ;;
    esac
}

verify_setup_ssl() {
    verify_cert_key_pair "${CERT_PATH:-}" "${KEY_PATH:-}" || return 1
    local exp
    exp="$(openssl x509 -in "$CERT_PATH" -enddate -noout 2>/dev/null | cut -d= -f2 || true)"
    log_ok "Сертификат валиден (действителен до: ${exp:-неизвестно})."
}
