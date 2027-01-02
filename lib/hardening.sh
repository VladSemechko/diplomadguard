#!/usr/bin/env bash
# ============================================================================
# lib/hardening.sh — Обновление ОС, освобождение порта 53, SSH, UFW, Fail2ban
# ============================================================================

if [[ -n "${_AGH_HARDENING_LOADED:-}" ]]; then
    return 0
fi
_AGH_HARDENING_LOADED=1

# --- Переключение APT-зеркала Ubuntu на рабочее зеркало (22.04 / 24.04 / 26.04) ---
switch_apt_to_yandex_mirror() {
    local mirror_url="${APT_MIRROR_URL:-}"
    if [[ -z "$mirror_url" ]]; then
        mirror_url="$(pick_working_apt_mirror 2>/dev/null || echo "https://mirror.yandex.ru/ubuntu")"
    fi
    local codename
    codename="$(detect_ubuntu_codename)"

    local changed=0
    if [[ -f /etc/apt/sources.list ]] && grep -qE '(archive|security)\.ubuntu\.com' /etc/apt/sources.list; then
        cp /etc/apt/sources.list /etc/apt/sources.list.agh.bak
        sed -i -E "s#https?://([a-z]{2}\.)?(archive|security)\.ubuntu\.com/ubuntu#${mirror_url}#g" /etc/apt/sources.list
        changed=1
    fi
    if [[ -f /etc/apt/sources.list.d/ubuntu.sources ]] && grep -qE '(archive|security)\.ubuntu\.com' /etc/apt/sources.list.d/ubuntu.sources; then
        cp /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list.d/ubuntu.sources.agh.bak
        sed -i -E "s#https?://([a-z]{2}\.)?(archive|security)\.ubuntu\.com/ubuntu#${mirror_url}#g" /etc/apt/sources.list.d/ubuntu.sources
        changed=1
    fi
    if (( changed == 1 )); then
        log_ok "Репозитории Ubuntu переключены на ${mirror_url} (бэкап *.agh.bak)."
    fi

    # Если мешает зависающий репозиторий download.docker.com, отключаем его на время обновления
    if [[ -f /etc/apt/sources.list.d/docker.list ]]; then
        if ! curl -4 -fsS -o /dev/null --connect-timeout 3 --max-time 5 \
            "https://download.docker.com/linux/ubuntu/dists/${codename}/InRelease" 2>/dev/null; then
            mv /etc/apt/sources.list.d/docker.list /etc/apt/sources.list.d/docker.list.agh.bak
            log_warn "Временно отключён недоступный docker.list (-> docker.list.agh.bak)."
        fi
    fi
}

# --- [1] Обновление ОС и базовые пакеты ---
step_install_packages() {
    export DEBIAN_FRONTEND=noninteractive
    if [[ "${USE_RU_MIRRORS:-false}" == "true" ]]; then
        switch_apt_to_yandex_mirror
    fi

    local -a apt_opts=(
        -o Acquire::ForceIPv4=true
        -o Acquire::http::Timeout=15
        -o Acquire::https::Timeout=15
        -o Acquire::Retries=2
    )

    log_info "Обновляю индекс пакетов (IPv4, таймаут 15с)..."
    local apt_log apt_rc=0
    apt_log="$(mktemp)"
    set +e
    apt-get "${apt_opts[@]}" update -y 2>&1 | tee "$apt_log"
    apt_rc="${PIPESTATUS[0]}"
    set -e

    if (( apt_rc != 0 )) || grep -qE '^(W: Failed to fetch|Err:)' "$apt_log"; then
        log_warn "Не все APT-репозитории ответили корректно:"
        grep -E '^(W: Failed to fetch|Err:)' "$apt_log" | sed 's/^/  /' >&2 || true
        if grep -q 'download\.docker\.com' "$apt_log"; then
            log_warn "Подсказка: если мешает старый /etc/apt/sources.list.d/docker.list, временно переименуйте его в .bak."
        fi
        if grep -q 'archive\.ubuntu\.com\|security\.ubuntu\.com' "$apt_log"; then
            log_warn "Подсказка: проверьте сеть/MTU или замените зеркало Ubuntu в /etc/apt/sources.list."
        fi
    fi
    rm -f "$apt_log"

    log_info "Устанавливаю базовые зависимости..."
    apt-get "${apt_opts[@]}" install -y --no-install-recommends \
        curl wget jq ca-certificates gnupg lsb-release \
        dnsutils iproute2 net-tools openssl \
        ufw fail2ban unattended-upgrades apt-listchanges \
        openssh-client tar gzip
}

verify_install_packages() {
    local cmd
    for cmd in curl jq dig openssl ufw fail2ban-client ss; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Утилита не найдена после установки: $cmd"
            return 1
        fi
    done
    log_ok "Все базовые утилиты установлены."
}

# --- [2] Освобождение порта 53 от systemd-resolved ---
step_free_port_53() {
    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        log_info "Отключаю systemd-resolved для освобождения порта 53..."
        systemctl disable --now systemd-resolved
    else
        log_info "systemd-resolved не активен."
    fi

    # Пересоздаём /etc/resolv.conf без symlink (и без опасного chattr +i)
    if [[ -L /etc/resolv.conf ]]; then
        rm -f /etc/resolv.conf
    fi
    cat > /etc/resolv.conf <<'EOF'
# Управляется adguard-stack (резервные DNS для самого хоста)
nameserver 77.88.8.8
nameserver 1.1.1.1
EOF
    log_info "Настроен /etc/resolv.conf для системных запросов хоста."

    # Проверяем, не занят ли порт 53 сторонним процессом (кроме нашего контейнера)
    if ss -tulnp 2>/dev/null | grep -qE ':53[[:space:]]'; then
        if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$AGH_CONTAINER"; then
            log_warn "Порт 53 всё ещё занят процессом:"
            ss -tulnp 2>/dev/null | grep -E ':53[[:space:]]' || true
            return 1
        fi
    fi
}

verify_free_port_53() {
    if ss -tulnp 2>/dev/null | grep -qE ':53[[:space:]]'; then
        if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$AGH_CONTAINER"; then
            log_ok "Порт 53 занят нашим контейнером ${AGH_CONTAINER}."
            return 0
        fi
        log_error "Порт 53 занят посторонним процессом. Освободите его и повторите шаг."
        return 1
    fi
    log_ok "Порт 53 свободен."
}

# --- Определение текущего SSH-порта ---
detect_current_ssh_port() {
    local p=""
    p="$(sshd -T 2>/dev/null | awk '/^port / {print $2; exit}' || true)"
    if validate_port "${p:-}"; then
        echo "$p"
    else
        echo "22"
    fi
}

# --- [3] Защита SSH, UFW, Fail2ban и автообновления безопасности ---
step_hardening_os() {
    local target_ssh_port="${SSH_PORT:-22}"
    local current_ssh_port
    current_ssh_port="$(detect_current_ssh_port)"

    # 3.1 Настройка SSH (только если меняем порт или отключаем пароли / добавляем ключ)
    if [[ -n "${SSH_ADD_PUBKEY:-}" ]]; then
        mkdir -p /root/.ssh
        chmod 700 /root/.ssh
        touch /root/.ssh/authorized_keys
        chmod 600 /root/.ssh/authorized_keys
        if ! grep -qxF "$SSH_ADD_PUBKEY" /root/.ssh/authorized_keys; then
            echo "$SSH_ADD_PUBKEY" >> /root/.ssh/authorized_keys
            log_ok "Публичный SSH-ключ добавлен в /root/.ssh/authorized_keys."
        fi
    fi

    local ssh_dropin="/etc/ssh/sshd_config.d/99-adguard-stack.conf"
    mkdir -p /etc/ssh/sshd_config.d

    # Открываем оба порта в UFW заранее (если UFW уже активен), чтобы не потерять сессию
    ufw allow "${current_ssh_port}/tcp" comment 'SSH-current' >/dev/null 2>&1 || true
    if [[ "$target_ssh_port" != "$current_ssh_port" ]]; then
        ufw allow "${target_ssh_port}/tcp" comment 'SSH' >/dev/null 2>&1 || true
    fi

    {
        echo "# Настроено автоматически adguard-stack"
        echo "Port ${target_ssh_port}"
        echo "MaxAuthTries 4"
        echo "LoginGraceTime 30"
        echo "X11Forwarding no"
        if [[ "${SSH_DISABLE_PASSWORDS:-false}" == "true" ]]; then
            # Дополнительная страховка: не отключаем пароли, если authorized_keys пуст
            if [[ -s /root/.ssh/authorized_keys ]] || [[ -n "${SUDO_USER:-}" && -s "/home/${SUDO_USER}/.ssh/authorized_keys" ]]; then
                echo "PasswordAuthentication no"
                echo "KbdInteractiveAuthentication no"
                echo "PermitRootLogin prohibit-password"
            else
                log_warn "Файл authorized_keys пуст — вход по паролю оставлен включённым для безопасности доступа."
                echo "PasswordAuthentication yes"
            fi
        fi
    } > "$ssh_dropin"

    # Проверка синтаксиса sshd перед перезапуском
    if ! sshd -t; then
        log_error "Ошибка конфигурации SSH! Откатываю ${ssh_dropin}."
        rm -f "$ssh_dropin"
        return 1
    fi

    # Ubuntu 24.04 использует ssh.socket — переопределяем порт сокета, если он активен
    if systemctl is-active --quiet ssh.socket 2>/dev/null; then
        mkdir -p /etc/systemd/system/ssh.socket.d
        cat > /etc/systemd/system/ssh.socket.d/listen.conf <<EOF
[Socket]
ListenStream=
ListenStream=${target_ssh_port}
EOF
        systemctl daemon-reload
        systemctl restart ssh.socket || systemctl restart ssh || true
    else
        systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
    fi
    log_ok "SSH настроен (порт ${target_ssh_port})."

    # 3.2 Настройка UFW (без сброса существующих правил)
    log_info "Настраиваю межсетевой экран UFW..."
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    ufw allow "${target_ssh_port}/tcp" comment 'SSH' >/dev/null

    # HTTP/HTTPS для Nginx (DoH + ACME + опциональная веб-панель)
    ufw allow 80/tcp  comment 'HTTP-ACME-Redirect' >/dev/null
    ufw allow 443/tcp comment 'HTTPS-DoH-WebProxy' >/dev/null

    # DoT и DoQ (только в режиме с доменом и если не отключены при установке)
    if [[ "${NET_MODE:-lan}" == "domain" ]]; then
        if [[ "${ENABLE_DOT:-true}" != "false" ]]; then
            ufw allow 853/tcp comment 'DoT' >/dev/null
        fi
        if [[ "${ENABLE_DOQ:-true}" != "false" ]]; then
            ufw allow 784/udp comment 'DoQ' >/dev/null
        fi
    fi

    # Политика порта 53 (защита от Open Resolver на VPS!)
    case "${PORT53_POLICY:-lan}" in
        lan|open)
            ufw allow 53/tcp comment 'DNS-TCP' >/dev/null
            ufw allow 53/udp comment 'DNS-UDP' >/dev/null
            ;;
        office)
            if [[ -n "${OFFICE_CIDR:-}" ]]; then
                ufw allow from "$OFFICE_CIDR" to any port 53 proto tcp comment 'DNS-TCP-Office' >/dev/null
                ufw allow from "$OFFICE_CIDR" to any port 53 proto udp comment 'DNS-UDP-Office' >/dev/null
            else
                log_warn "OFFICE_CIDR не задан, порт 53 остаётся закрытым снаружи."
            fi
            ;;
        closed)
            log_info "Порт 53 закрыт снаружи в UFW (разрешены только шифрованные DoH/DoT/DoQ)."
            ;;
    esac

    # Временный порт 3000 не открываем вообще — wizard работает строго на 127.0.0.1
    ufw --force enable >/dev/null
    systemctl enable ufw >/dev/null 2>&1 || true

    # Если SSH-порт был изменён, оставляем предупреждение про старый порт
    if [[ "$target_ssh_port" != "$current_ssh_port" ]]; then
        ufw delete allow "${current_ssh_port}/tcp" >/dev/null 2>&1 || true
        ufw reload >/dev/null 2>&1 || true
        log_warn "Порт SSH изменён на ${target_ssh_port}. В новых сессиях подключайтесь: ssh -p ${target_ssh_port} root@<IP>"
    fi

    # 3.3 Настройка Fail2ban для SSH
    log_info "Настраиваю Fail2ban для защиты SSH (порт ${target_ssh_port})..."
    mkdir -p /etc/fail2ban/jail.d
    cat > /etc/fail2ban/jail.d/adguard-sshd.local <<EOF
[sshd]
enabled = true
port = ${target_ssh_port}
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
    systemctl enable --now fail2ban >/dev/null 2>&1 || true
    systemctl restart fail2ban

    # 3.4 Автообновления безопасности ОС
    log_info "Включаю автоматические обновления безопасности (unattended-upgrades)..."
    cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true

    # 3.5 Авто-swap 2 ГБ на серверах с < 1.8 ГБ ОЗУ (защита от OOM при обновлении фильтров)
    local ram_mb swap_mb free_mb
    ram_mb="$(free -m | awk '/^Mem:/ {print $2}')"
    swap_mb="$(free -m | awk '/^Swap:/ {print $2}')"
    free_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
    if (( ${ram_mb:-2048} < 1800 && ${swap_mb:-0} == 0 && ${free_mb:-0} >= 5120 )) && [[ ! -f /swapfile ]]; then
        log_info "Обнаружено ${ram_mb} МБ ОЗУ без swap — создаю 2 ГБ /swapfile для стабильной работы фильтров..."
        if fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none; then
            chmod 600 /swapfile
            mkswap /swapfile >/dev/null
            swapon /swapfile
            grep -q '^/swapfile ' /etc/fstab 2>/dev/null || echo '/swapfile none swap sw 0 0' >> /etc/fstab
            echo 'vm.swappiness=20' > /etc/sysctl.d/99-adguard-swap.conf
            sysctl -p /etc/sysctl.d/99-adguard-swap.conf >/dev/null 2>&1 || true
            log_ok "Создан файл подкачки 2 ГБ (/swapfile, swappiness=20)."
        fi
    fi
}

verify_hardening_os() {
    local ok=0
    if ! ufw status | grep -q "Status: active"; then
        log_error "UFW не активен!"
        ok=1
    fi
    if ! systemctl is-active --quiet fail2ban; then
        log_error "Fail2ban не запущен!"
        ok=1
    fi
    if ! sshd -t 2>/dev/null; then
        log_error "Конфигурация sshd содержит ошибки!"
        ok=1
    fi
    (( ok == 0 )) && log_ok "UFW, Fail2ban и SSH проверены."
    return "$ok"
}
