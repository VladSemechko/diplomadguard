#!/usr/bin/env bash
# ============================================================================
# lib/docker_stack.sh — Установка Docker + Compose, генерация docker-compose и Nginx
# ============================================================================

if [[ -n "${_AGH_DOCKER_LOADED:-}" ]]; then
    return 0
fi
_AGH_DOCKER_LOADED=1

# --- Настройка зеркал Docker Hub (для РФ / при блокировке registry-1.docker.io) ---
configure_docker_mirrors() {
    mkdir -p /etc/docker
    local daemon_json="/etc/docker/daemon.json"
    local mirrors='["https://dockerhub.timeweb.cloud","https://dh-mirror.gitverse.ru","https://mirror.gcr.io"]'

    if [[ -f "$daemon_json" ]]; then
        cp "$daemon_json" "${daemon_json}.agh.bak"
        if command -v jq >/dev/null 2>&1; then
            local tmp_json
            tmp_json="$(mktemp)"
            if jq --argjson m "$mirrors" '.["registry-mirrors"] = $m' "$daemon_json" > "$tmp_json" 2>/dev/null; then
                mv "$tmp_json" "$daemon_json"
            else
                rm -f "$tmp_json"
                printf '{\n  "registry-mirrors": %s\n}\n' "$mirrors" > "$daemon_json"
            fi
        else
            printf '{\n  "registry-mirrors": %s\n}\n' "$mirrors" > "$daemon_json"
        fi
    else
        printf '{\n  "registry-mirrors": %s\n}\n' "$mirrors" > "$daemon_json"
    fi

    log_ok "Настроены зеркала Docker Hub в ${daemon_json}."
    if systemctl is-active --quiet docker 2>/dev/null; then
        systemctl restart docker >/dev/null 2>&1 || true
    fi
}

# --- [4] Установка Docker Engine и Compose Plugin ---
step_install_docker() {
    export DEBIAN_FRONTEND=noninteractive
    local -a apt_opts=(
        -o Acquire::ForceIPv4=true
        -o Acquire::http::Timeout=15
        -o Acquire::https::Timeout=15
        -o Acquire::Retries=2
    )

    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        log_info "Docker и Docker Compose уже установлены."
        if [[ "${USE_RU_MIRRORS:-false}" == "true" ]]; then
            configure_docker_mirrors
        fi
        systemctl enable --now docker >/dev/null 2>&1 || true
        return 0
    fi

    local use_ubuntu_docker="false"
    if [[ "${USE_RU_MIRRORS:-false}" == "true" ]]; then
        if ! curl -4 -fsS -o /dev/null --connect-timeout 3 --max-time 5 \
            "https://download.docker.com/linux/ubuntu/dists/jammy/InRelease" 2>/dev/null; then
            use_ubuntu_docker="true"
        fi
    fi

    if [[ "$use_ubuntu_docker" == "true" ]]; then
        log_info "download.docker.com недоступен — ставлю Docker (docker.io + docker-compose-v2) из зеркала Ubuntu..."
        apt-get "${apt_opts[@]}" update -y
        apt-get "${apt_opts[@]}" install -y docker.io docker-compose-v2
        configure_docker_mirrors
        systemctl enable --now docker
        return 0
    fi

    log_info "Устанавливаю Docker Engine и Docker Compose Plugin..."
    install -m 0755 -d /etc/apt/keyrings
    if [[ ! -f /etc/apt/keyrings/docker.gpg ]]; then
        curl -4 -fsSL --retry 2 --max-time 20 https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
        chmod a+r /etc/apt/keyrings/docker.gpg
    fi

    local arch codename
    arch="$(dpkg --print-architecture)"
    codename="$(. /etc/os-release && echo "${VERSION_CODENAME}")"

    cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${codename} stable
EOF

    apt-get "${apt_opts[@]}" update -y
    apt-get "${apt_opts[@]}" install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
    if [[ "${USE_RU_MIRRORS:-false}" == "true" ]]; then
        configure_docker_mirrors
    fi
    systemctl enable --now docker
}

verify_install_docker() {
    if ! docker info >/dev/null 2>&1; then
        log_error "Демон Docker не отвечает."
        return 1
    fi
    if ! docker compose version >/dev/null 2>&1; then
        log_error "Docker Compose plugin недоступен."
        return 1
    fi
    log_ok "Docker $(docker --version | awk '{print $3}' | tr -d ',') и Compose готовы."
}

# --- Подготовка каталогов стека ---
prepare_stack_dirs() {
    mkdir -p \
        "${STACK_DIR}/data/work" \
        "${STACK_DIR}/data/conf" \
        "${STACK_DIR}/certs" \
        "${STACK_DIR}/nginx/conf.d" \
        "${STACK_DIR}/nginx/includes" \
        "${STACK_DIR}/nginx/acme-webroot" \
        /etc/letsencrypt
    chmod 700 "${STACK_DIR}/certs"
}

# --- Генерация web_access.inc (атомарная запись, чтобы inode внутри каталога обновлялся) ---
write_nginx_web_access() {
    local state="$1"        # closed | open
    local allowed_ip="${2:-any}"
    local inc_dir="${STACK_DIR}/nginx/includes"
    local inc_file="${inc_dir}/web_access.inc"
    mkdir -p "$inc_dir"

    local tmp_file
    tmp_file="$(mktemp "${inc_dir}/.web_access.XXXXXX")"

    if [[ "$state" == "open" ]]; then
        {
            echo "# Веб-панель ВРЕМЕННО ОТКРЫТА через agh-panel"
            if [[ "$allowed_ip" != "any" && -n "$allowed_ip" ]]; then
                echo "allow ${allowed_ip};"
                echo "deny all;"
            fi
            echo "proxy_pass http://${AGH_INTERNAL_HOST}:${AGH_INTERNAL_PORT};"
            echo "proxy_set_header Host \$host;"
            echo "proxy_set_header X-Real-IP \$remote_addr;"
            echo "proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
            echo "proxy_set_header X-Forwarded-Proto \$scheme;"
            echo "proxy_http_version 1.1;"
            echo "proxy_set_header Upgrade \$http_upgrade;"
            echo "proxy_set_header Connection \"upgrade\";"
        } > "$tmp_file"
    else
        {
            echo "# Веб-панель ЗАКРЫТА по умолчанию (управление через agh-panel по SSH)"
            echo "return 403;"
        } > "$tmp_file"
    fi

    chmod 644 "$tmp_file"
    mv "$tmp_file" "$inc_file"
}

# Проверка активности IPv6 на хосте (чтобы Nginx не падал, если IPv6 отключён)
host_has_ipv6() {
    [[ -f /proc/net/if_inet6 ]] && [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" == "0" ]]
}

# --- Временный HTTP-конфиг Nginx для выпуска сертификата Let's Encrypt (--webroot) ---
write_nginx_bootstrap_http_conf() {
    local domain="$1"
    local ipv6_80=""
    host_has_ipv6 && ipv6_80="    listen [::]:80;"
    {
        echo "server {"
        echo "    listen 80;"
        [[ -n "$ipv6_80" ]] && echo "$ipv6_80"
        cat <<EOF
    server_name ${domain};

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        return 403;
    }
}
EOF
    } > "${STACK_DIR}/nginx/conf.d/default.conf"
}

# --- Основной production-конфиг Nginx (HTTPS + DoH + изолированная веб-панель) ---
write_nginx_prod_conf() {
    local server_name="${DOMAIN_NAME:-_}"
    local cert_path="${CERT_PATH}"
    local key_path="${KEY_PATH}"
    local enable_doh="false"
    [[ "${NET_MODE:-lan}" == "domain" ]] && enable_doh="true"
    local has_v6="false"
    host_has_ipv6 && has_v6="true"

    {
        echo "server_tokens off;"
        echo ""
        echo "server {"
        echo "    listen 80;"
        [[ "$has_v6" == "true" ]] && echo "    listen [::]:80;"
        cat <<EOF
    server_name ${server_name};

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
EOF
        [[ "$has_v6" == "true" ]] && echo "    listen [::]:443 ssl;"
        cat <<EOF
    http2 on;
    server_name ${server_name};

    ssl_certificate     ${cert_path};
    ssl_certificate_key ${key_path};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_prefer_server_ciphers on;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 10m;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "no-referrer" always;
EOF

        if [[ "$enable_doh" == "true" ]]; then
            cat <<EOF

    # Шифрованный DNS-over-HTTPS (DoH) доступен ВСЕГДА, даже при закрытой веб-панели
    location /dns-query {
        proxy_pass http://${AGH_INTERNAL_HOST}:${AGH_INTERNAL_PORT}/dns-query;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_buffering off;
    }
EOF
        fi

        cat <<'EOF'

    # Веб-панель AdGuard Home управляется переключателем в agh-panel
    location / {
        include /etc/nginx/includes/web_access.inc;
    }
}
EOF
    } > "${STACK_DIR}/nginx/conf.d/default.conf"
}

# --- Генерация docker-compose.yml ---
write_docker_compose() {
    cat > "${STACK_DIR}/docker-compose.yml" <<EOF
services:
  adguardhome:
    image: adguard/adguardhome:latest
    container_name: ${AGH_CONTAINER}
    restart: unless-stopped
    network_mode: host
    volumes:
      - ${STACK_DIR}/data/work:/opt/adguardhome/work
      - ${STACK_DIR}/data/conf:/opt/adguardhome/conf
      - ${STACK_DIR}/certs:${STACK_DIR}/certs:ro
      - /etc/letsencrypt:/etc/letsencrypt:ro
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

  nginx:
    image: nginx:alpine
    container_name: ${NGINX_CONTAINER}
    restart: unless-stopped
    network_mode: host
    depends_on:
      - adguardhome
    volumes:
      - ${STACK_DIR}/nginx/conf.d:/etc/nginx/conf.d:ro
      - ${STACK_DIR}/nginx/includes:/etc/nginx/includes:ro
      - ${STACK_DIR}/nginx/acme-webroot:/var/www/acme:ro
      - ${STACK_DIR}/certs:${STACK_DIR}/certs:ro
      - /etc/letsencrypt:/etc/letsencrypt:ro
    logging:
      driver: json-file
      options:
        max-size: "5m"
        max-file: "3"
EOF
}

# --- Последовательная загрузка одного Docker-образа с таймаутом и фолбэком на RU-зеркала ---
docker_pull_with_retry() {
    local image="$1"
    local pull_timeout="${2:-120}"

    if docker image inspect "$image" >/dev/null 2>&1; then
        log_info "Образ ${image} уже загружен локально."
        return 0
    fi

    local attempt=1
    while (( attempt <= 2 )); do
        log_info "Загружаю образ ${image} (попытка ${attempt}/2, таймаут ${pull_timeout}с)..."
        if timeout "$pull_timeout" docker pull "$image"; then
            return 0
        fi

        log_warn "Загрузка ${image} не удалась или превысила таймаут (${pull_timeout}с)."
        if (( attempt == 1 )); then
            if [[ ! -f /etc/docker/daemon.json ]] || ! grep -q 'dockerhub.timeweb.cloud' /etc/docker/daemon.json 2>/dev/null; then
                log_info "Подключаю резервные зеркала Docker Hub и повторяю загрузку..."
                configure_docker_mirrors
                sleep 2
            else
                sleep 3
            fi
        fi
        attempt=$((attempt + 1))
    done

    log_error "Не удалось загрузить Docker-образ ${image}."
    return 1
}

reload_nginx_container() {
    if docker ps --format '{{.Names}}' | grep -qx "$NGINX_CONTAINER"; then
        docker exec "$NGINX_CONTAINER" nginx -t >/dev/null
        docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null
    else
        docker compose -f "${STACK_DIR}/docker-compose.yml" up -d --no-deps nginx >/dev/null
    fi
}
