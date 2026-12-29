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

# --- Генерация локального самоподписанного сертификата (LAN-режим) ---
generate_self_signed_cert() {
    local ip="${SERVER_IP:-$(detect_local_ip)}"
    CERT_PATH="${STACK_DIR}/certs/fullchain.pem"
    KEY_PATH="${STACK_DIR}/certs/privkey.pem"

    log_info "Генерирую локальный самоподписанный SSL-сертификат для IP ${ip} (3650 дней)..."
    local san="IP:${ip},IP:127.0.0.1,DNS:localhost"
    openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -keyout "$KEY_PATH" \
        -out "$CERT_PATH" \
        -subj "/CN=adguard-local-${ip}" \
        -addext "subjectAltName=${san}" >/dev/null 2>&1

    chmod 644 "$CERT_PATH"
    chmod 600 "$KEY_PATH"
    set_env_var "$STACK_ENV" "CERT_PATH" "$CERT_PATH"
    set_env_var "$STACK_ENV" "KEY_PATH" "$KEY_PATH"
    log_ok "Локальный SSL-сертификат создан: ${CERT_PATH}"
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

# --- Выпуск Let's Encrypt через webroot (без остановки DNS!) ---
issue_letsencrypt_cert() {
    local domain="$DOMAIN_NAME"
    local email="$LETS_EMAIL"

    export DEBIAN_FRONTEND=noninteractive
    if ! command -v certbot >/dev/null 2>&1; then
        log_info "Устанавливаю Certbot..."
        apt-get install -y certbot
    fi

    # Поднимаем временный Nginx на порту 80 для ACME-валидации
    write_nginx_web_access "closed" "any"
    write_nginx_bootstrap_http_conf "$domain"
    write_docker_compose
    docker compose -f "${STACK_DIR}/docker-compose.yml" up -d nginx
    sleep 2

    log_info "Запрашиваю SSL-сертификат Let's Encrypt для ${domain} (--webroot)..."
    local attempt=1 max_attempts=3 cert_ok=0
    while (( attempt <= max_attempts )); do
        if certbot certonly --webroot \
            -w "${STACK_DIR}/nginx/acme-webroot" \
            -d "$domain" \
            --email "$email" \
            --agree-tos \
            --non-interactive \
            --no-eff-email; then
            cert_ok=1
            break
        fi
        if (( attempt < max_attempts )); then
            log_warn "Попытка ${attempt}/${max_attempts} выпуска Let's Encrypt не удалась (возможен сетевой сбой/ТСПУ). Повтор через 5с..."
            sleep 5
        fi
        attempt=$((attempt + 1))
    done

    if (( cert_ok == 0 )); then
        log_error "Не удалось выпустить сертификат Let's Encrypt для ${domain} после ${max_attempts} попыток."
        log_error "Проверьте A-запись домена, открытый порт 80 и доступность acme-v02.api.letsencrypt.org."
        return 1
    fi

    CERT_PATH="/etc/letsencrypt/live/${domain}/fullchain.pem"
    KEY_PATH="/etc/letsencrypt/live/${domain}/privkey.pem"
    set_env_var "$STACK_ENV" "CERT_PATH" "$CERT_PATH"
    set_env_var "$STACK_ENV" "KEY_PATH" "$KEY_PATH"

    # Deploy-hook: перезагружает Nginx и перезапускает AdGuard ТОЛЬКО при реальном продлении
    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
    cat > /etc/letsencrypt/renewal-hooks/deploy/adguard-stack.sh <<EOF
#!/usr/bin/env bash
docker exec ${NGINX_CONTAINER} nginx -s reload >/dev/null 2>&1 || true
docker restart ${AGH_CONTAINER} >/dev/null 2>&1 || true
EOF
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/adguard-stack.sh
    log_ok "Сертификат Let's Encrypt получен; автопродление настроено без остановки DNS."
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
