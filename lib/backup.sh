#!/usr/bin/env bash
# ============================================================================
# lib/backup.sh — Резервное копирование, ротация и восстановление конфигов
# ============================================================================

if [[ -n "${_AGH_BACKUP_LOADED:-}" ]]; then
    return 0
fi
_AGH_BACKUP_LOADED=1

BACKUP_KEEP_COUNT="${BACKUP_KEEP_COUNT:-14}"

create_stack_backup() {
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    local ts archive
    ts="$(date '+%Y%m%d_%H%M%S')"
    archive="${BACKUP_DIR}/adguard_backup_${ts}.tar.gz"

    local -a paths=()
    [[ -d "${STACK_DIR}/data/conf" ]] && paths+=("${STACK_DIR}/data/conf")
    [[ -d "${STACK_DIR}/nginx" ]]     && paths+=("${STACK_DIR}/nginx")
    [[ -d "${STACK_DIR}/certs" ]]     && paths+=("${STACK_DIR}/certs")
    [[ -d "${CONFIG_DIR}" ]]          && paths+=("${CONFIG_DIR}")

    if (( ${#paths[@]} == 0 )); then
        log_error "Не найдены каталоги конфигурации для резервного копирования."
        return 1
    fi

    tar -czf "$archive" "${paths[@]}" 2>/dev/null
    chmod 600 "$archive"
    log_ok "Резервная копия создана: ${archive}"

    # Ротация: оставляем последние BACKUP_KEEP_COUNT архивов
    local -a old_files=()
    mapfile -t old_files < <(ls -1t "${BACKUP_DIR}"/adguard_backup_*.tar.gz 2>/dev/null | tail -n +$(( BACKUP_KEEP_COUNT + 1 )) || true)
    if (( ${#old_files[@]} > 0 )); then
        rm -f "${old_files[@]}"
        log_info "Ротация: удалено старых копий — ${#old_files[@]}."
    fi
}

list_stack_backups() {
    mkdir -p "$BACKUP_DIR"
    ls -1t "${BACKUP_DIR}"/adguard_backup_*.tar.gz 2>/dev/null || true
}

restore_stack_backup() {
    local archive="$1"
    [[ -f "$archive" ]] || { log_error "Архив не найден: $archive"; return 1; }

    log_info "Создаю страховочную копию перед восстановлением..."
    create_stack_backup || true

    log_info "Останавливаю контейнеры..."
    docker compose -f "${STACK_DIR}/docker-compose.yml" stop >/dev/null 2>&1 || true

    log_info "Распаковываю архив ${archive}..."
    tar -xzf "$archive" -C /

    log_info "Запускаю контейнеры..."
    docker compose -f "${STACK_DIR}/docker-compose.yml" up -d >/dev/null 2>&1
    sleep 3

    if docker ps --format '{{.Names}}' | grep -qx "$AGH_CONTAINER"; then
        log_ok "Восстановление из $(basename "$archive") успешно завершено."
    else
        log_error "Контейнер ${AGH_CONTAINER} не поднялся после восстановления!"
        return 1
    fi
}

setup_backup_timer() {
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    cat > /etc/systemd/system/adguard-stack-backup.service <<EOF
[Unit]
Description=AdGuard Home Stack — Daily Config Backup

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash -c 'source ${STACK_DIR}/lib/common.sh; source ${STACK_DIR}/lib/backup.sh; create_stack_backup'
EOF

    cat > /etc/systemd/system/adguard-stack-backup.timer <<EOF
[Unit]
Description=AdGuard Home Stack — Daily Backup Timer (03:30)

[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=true
Unit=adguard-stack-backup.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now adguard-stack-backup.timer >/dev/null 2>&1
    log_ok "Ежедневное авторезервирование настроено (03:30, хранение ${BACKUP_KEEP_COUNT} копий)."
}
