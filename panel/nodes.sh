#!/usr/bin/env bash
# ============================================================================
# panel/nodes.sh — Привязка резервного узла (Secondary), переключение и синк
# ============================================================================

if [[ -n "${_AGH_NODES_LOADED:-}" ]]; then
    return 0
fi
_AGH_NODES_LOADED=1

# --- Привязка Secondary по SSH ED25519 ---
pair_secondary_node() {
    load_stack_env
    if [[ "${NODE_ROLE:-primary}" != "primary" ]]; then
        log_error "Привязку резервного узла нужно выполнять с ОСНОВНОГО (Primary) сервера."
        return 1
    fi

    draw_header "Привязка резервного DNS-узла (Secondary)"
    echo "  На втором сервере уже должен быть запущен install.sh с ролью Secondary."
    echo ""

    local sec_ip="" sec_port="22" sec_user="root"
    while true; do
        read -rp "IP-адрес или хост резервного сервера: " sec_ip || return 0
        sec_ip="${sec_ip// /}"
        [[ -n "$sec_ip" ]] && break
    done
    read -rp "SSH-порт резервного сервера [22]: " sec_port || return 0
    sec_port="${sec_port:-22}"
    validate_port "$sec_port" || { log_error "Некорректный порт SSH."; return 1; }

    # 1. Генерируем выделенный SSH-ключ ED25519 для кластера, если его ещё нет
    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    if [[ ! -f "$SSH_SYNC_KEY" ]]; then
        log_info "Генерирую выделенный SSH-ключ ED25519 (${SSH_SYNC_KEY})..."
        ssh-keygen -t ed25519 -N "" -C "adguard-stack-sync" -f "$SSH_SYNC_KEY" >/dev/null
        chmod 600 "$SSH_SYNC_KEY"
        log_ok "Ключ создан."
    fi

    # 2. Копируем публичный ключ на Secondary (понадобится один раз ввести пароль SSH от Secondary)
    echo ""
    log_info "Переношу публичный ключ на ${sec_user}@${sec_ip}:${sec_port} (введите пароль SSH от второго сервера один раз)..."
    local copy_ok=false
    if command -v ssh-copy-id >/dev/null 2>&1; then
        ssh-copy-id -i "${SSH_SYNC_KEY}.pub" -p "$sec_port" -o StrictHostKeyChecking=accept-new "${sec_user}@${sec_ip}" && copy_ok=true || true
    else
        local pubkey
        pubkey="$(cat "${SSH_SYNC_KEY}.pub")"
        ssh -p "$sec_port" -o StrictHostKeyChecking=accept-new "${sec_user}@${sec_ip}" \
            "mkdir -p ~/.ssh && chmod 700 ~/.ssh && grep -qxF '$pubkey' ~/.ssh/authorized_keys 2>/dev/null || echo '$pubkey' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys" && copy_ok=true || true
    fi

    if [[ "$copy_ok" != "true" ]]; then
        log_warn "Автоматический перенос ключа не удался (возможно, на Secondary отключён вход по паролю)."
        echo ""
        echo "  Добавьте следующую строку вручную в /root/.ssh/authorized_keys на Secondary:"
        echo -e "  ${C_CYAN}$(cat "${SSH_SYNC_KEY}.pub")${C_NC}"
        echo ""
        ask_yes_no "Ключ добавлен вручную? Продолжить проверку связи?" "N" || return 1
    fi

    # 3. Сохраняем параметры в stack.env и проверяем связь с API Secondary
    set_env_var "$STACK_ENV" "SECONDARY_HOST" "$sec_ip"
    set_env_var "$STACK_ENV" "SECONDARY_SSH_PORT" "$sec_port"
    set_env_var "$STACK_ENV" "SECONDARY_SSH_USER" "$sec_user"
    load_stack_env

    log_info "Проверяю неинтерактивное SSH-подключение по ключу..."
    if ! node_test_ssh; then
        log_error "SSH по ключу не сработал."
        return 1
    fi
    log_ok "SSH-канал ED25519 работает."

    log_info "Проверяю REST API AdGuard Home на резервном узле..."
    if ! agh_api_ping secondary; then
        log_error "API AdGuard Home на Secondary не отвечает. Убедитесь, что стек на Secondary установлен."
        return 1
    fi
    log_ok "API резервного узла доступен через SSH."

    # 4. Запускаем первую синхронизацию и включаем автосинхронизацию каждые 10 мин
    log_info "Запускаю первичную полную синхронизацию настроек Primary -> Secondary..."
    sync_primary_to_secondary || log_warn "Синхронизация завершилась с предупреждениями (см. ${SYNC_LOG})."
    setup_sync_timer "${SYNC_INTERVAL_MIN:-10}"
    log_ok "Резервный узел ${sec_ip} успешно привязан! Пропишите оба IP (${SERVER_IP} и ${sec_ip}) на роутере."
}

# --- Сводная таблица обоих узлов ---
show_cluster_overview() {
    draw_header "Сводный статус кластера (Primary + Secondary)"
    load_stack_env

    local p_api="OFFLINE" p_cpu="-" p_ram="-" p_q="-"
    if agh_api_ping local; then
        p_api="ONLINE"
        local psys pstat
        psys="$(collect_node_system_metrics local 2>/dev/null || echo '{}')"
        pstat="$(agh_api_target local GET "/control/stats" 2>/dev/null || echo '{}')"
        p_cpu="$(echo "$psys" | jq -r '.cpu_pct // 0')%"
        p_ram="$(echo "$psys" | jq -r '.mem_pct // 0')%"
        p_q="$(format_number "$(echo "$pstat" | jq -r '.num_dns_queries // 0')")"
    fi

    printf "  ${C_BOLD}%-12s %-18s %-10s %-8s %-8s %-12s${C_NC}\n" "РОЛЬ" "IP / ХОСТ" "API" "CPU" "RAM" "ЗАПРОСЫ 24ч"
    draw_line "─" 78
    printf "  %-12s %-18s %-10s %-8s %-8s %-12s\n" "${NODE_ROLE^^}" "${SERVER_IP:-127.0.0.1}" "$p_api" "$p_cpu" "$p_ram" "$p_q"

    if has_secondary_configured; then
        local s_api="OFFLINE" s_cpu="-" s_ram="-" s_q="-"
        if agh_api_ping secondary; then
            s_api="ONLINE"
            local ssys sstat
            ssys="$(collect_node_system_metrics secondary 2>/dev/null || echo '{}')"
            sstat="$(agh_api_target secondary GET "/control/stats" 2>/dev/null || echo '{}')"
            s_cpu="$(echo "$ssys" | jq -r '.cpu_pct // 0')%"
            s_ram="$(echo "$ssys" | jq -r '.mem_pct // 0')%"
            s_q="$(format_number "$(echo "$sstat" | jq -r '.num_dns_queries // 0')")"
        fi
        printf "  %-12s %-18s %-10s %-8s %-8s %-12s\n" "SECONDARY" "${SECONDARY_HOST}" "$s_api" "$s_cpu" "$s_ram" "$s_q"
        echo ""
        echo "  Последняя синхронизация: ${LAST_SYNC_TIME:-ещё не запускалась} (${LAST_SYNC_STATUS:-—})"
        echo "  Интервал автосинка:      каждые ${SYNC_INTERVAL_MIN:-10} мин"
    else
        echo -e "  ${C_GRAY}Резервный узел (Secondary) пока не привязан.${C_NC}"
    fi
}

menu_nodes() {
    while true; do
        draw_header "Отказоустойчивость и управление узлами"
        load_stack_env
        if has_secondary_configured; then
            echo -e "  Привязанный Secondary: ${C_CYAN}${SECONDARY_HOST}:${SECONDARY_SSH_PORT:-22}${C_NC} | Последний синк: ${LAST_SYNC_STATUS:-—} (${LAST_SYNC_TIME:-—})"
        else
            echo -e "  Привязанный Secondary: ${C_GRAY}не настроен${C_NC}"
        fi
        echo ""
        echo "  [1] Привязать резервный сервер (Secondary) по SSH-ключу"
        echo "  [2] Переключить активный узел панели (сейчас: ${ACTIVE_NODE:-local})"
        echo "  [3] Запустить синхронизацию Primary -> Secondary прямо сейчас"
        echo "  [4] Сводный статус обоих узлов (Primary vs Secondary)"
        echo "  [5] Просмотреть журнал синхронизации (последние 25 строк)"
        echo "  [6] Отвязать резервный сервер"
        echo "  [0] Назад"
        echo ""
        local ch=""
        read -rp "Выбор: " ch || return 0
        case "$ch" in
            1) pair_secondary_node; pause_prompt ;;
            2)
                if ! has_secondary_configured; then
                    log_warn "Сначала привяжите резервный сервер (пункт 1)."
                elif [[ "${ACTIVE_NODE:-local}" == "local" ]]; then
                    ACTIVE_NODE="secondary"
                    log_ok "Панель переключена на управление резервным узлом (${SECONDARY_HOST})."
                else
                    ACTIVE_NODE="local"
                    log_ok "Панель переключена на локальный узел (${NODE_ROLE^^})."
                fi
                pause_prompt
                ;;
            3)
                sync_primary_to_secondary && log_ok "Синхронизация завершена успешно." || log_warn "См. подробности в ${SYNC_LOG}."
                pause_prompt
                ;;
            4) show_cluster_overview; pause_prompt ;;
            5)
                draw_header "Журнал синхронизации (${SYNC_LOG})"
                if [[ -f "$SYNC_LOG" ]]; then
                    tail -n 25 "$SYNC_LOG"
                else
                    echo "  (Журнал пока пуст)"
                fi
                pause_prompt
                ;;
            6)
                if ask_yes_no "Отвязать резервный сервер и остановить автосинхронизацию?" "N"; then
                    systemctl disable --now adguard-stack-sync.timer >/dev/null 2>&1 || true
                    set_env_var "$STACK_ENV" "SECONDARY_HOST" ""
                    ACTIVE_NODE="local"
                    log_ok "Резервный сервер отвязан."
                fi
                pause_prompt
                ;;
            0|"") return 0 ;;
        esac
    done
}
