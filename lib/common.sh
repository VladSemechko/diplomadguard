#!/usr/bin/env bash
# ============================================================================
# lib/common.sh — Общие константы, логирование, валидаторы и работа с конфигом
# ============================================================================

# Защита от повторного подключения
if [[ -n "${_AGH_COMMON_LOADED:-}" ]]; then
    return 0
fi
_AGH_COMMON_LOADED=1

# --- Основные пути и константы ---
STACK_DIR="${STACK_DIR:-/opt/adguard-stack}"
CONFIG_DIR="${CONFIG_DIR:-/etc/adguard-stack}"
STACK_ENV="${STACK_ENV:-${CONFIG_DIR}/stack.env}"
CREDS_ENV="${CREDS_ENV:-${CONFIG_DIR}/credentials.env}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/adguard-stack}"
LOG_DIR="${LOG_DIR:-/var/log/adguard-stack}"
SSH_SYNC_KEY="${SSH_SYNC_KEY:-/root/.ssh/agh_sync_ed25519}"

AGH_INTERNAL_HOST="127.0.0.1"
AGH_INTERNAL_PORT="8080"
AGH_WIZARD_PORT="3000"
AGH_CONTAINER="agh-dns"
NGINX_CONTAINER="agh-nginx"

# --- Цвета ANSI ---
C_RED='\033[0;31m'
C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_BLUE='\033[0;34m'
C_CYAN='\033[0;36m'
C_GRAY='\033[0;90m'
C_BOLD='\033[1m'
C_NC='\033[0m'

# --- Логирование ---
log_info()    { echo -e "${C_BLUE}[INFO]${C_NC} $*"; }
log_ok()      { echo -e "${C_GREEN}[ OK ]${C_NC} $*"; }
log_warn()    { echo -e "${C_YELLOW}[WARN]${C_NC} $*" >&2; }
log_error()   { echo -e "${C_RED}[ERR ]${C_NC} $*" >&2; }
log_step()    { echo -e "\n${C_CYAN}${C_BOLD}══════════════════════════════════════════════════════════════${C_NC}\n${C_CYAN}${C_BOLD}  $*${C_NC}\n${C_CYAN}${C_BOLD}══════════════════════════════════════════════════════════════${C_NC}"; }
die()         { log_error "$*"; exit 1; }

# --- Проверка root и TTY ---
require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        die "Требуются права root. Запустите через sudo."
    fi
}

ensure_tty() {
    if [[ ! -t 0 ]]; then
        if [[ -t 1 && -c /dev/tty ]]; then
            exec </dev/tty
        else
            die "Требуется интерактивный терминал (tty). Запустите скрипт вручную из SSH-сессии."
        fi
    fi
}

# --- Валидаторы ---
validate_domain() {
    local domain="$1"
    [[ -n "$domain" && ${#domain} -le 253 ]] || return 1
    [[ "$domain" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]
}

validate_email() {
    local email="$1"
    [[ "$email" =~ ^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$ ]]
}

validate_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets=($ip)
    local o
    for o in "${octets[@]}"; do
        (( o >= 0 && o <= 255 )) || return 1
    done
    return 0
}

validate_ipv4_or_cidr() {
    local val="$1"
    if [[ "$val" == */* ]]; then
        local ip="${val%/*}"
        local prefix="${val#*/}"
        validate_ipv4 "$ip" || return 1
        [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
        (( prefix >= 0 && prefix <= 32 ))
    else
        validate_ipv4 "$val"
    fi
}

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    (( port >= 1 && port <= 65535 ))
}

# --- Сетевые хелперы ---
detect_local_ip() {
    local ip=""
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
    if [[ -z "$ip" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    echo "${ip:-127.0.0.1}"
}

detect_public_ip() {
    local ip=""
    ip="$(curl -fsS -4 --max-time 4 https://ifconfig.me 2>/dev/null || curl -fsS -4 --max-time 4 https://api.ipify.org 2>/dev/null || true)"
    if validate_ipv4 "$ip"; then
        echo "$ip"
    else
        echo ""
    fi
}

wait_for_tcp_port() {
    local host="$1"
    local port="$2"
    local tries="${3:-45}"
    local i
    for (( i=1; i<=tries; i++ )); do
        if curl -sS -o /dev/null --max-time 2 "http://${host}:${port}/" 2>/dev/null; then
            return 0
        fi
        if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "(${host}|0\.0\.0\.0|\[::\]):${port}$"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# --- Работа с stack.env и credentials.env ---
init_config_storage() {
    mkdir -p "$CONFIG_DIR" "$LOG_DIR" "$BACKUP_DIR"
    chmod 700 "$CONFIG_DIR"
    if [[ ! -f "$STACK_ENV" ]]; then
        : > "$STACK_ENV"
        chmod 600 "$STACK_ENV"
    fi
    if [[ ! -f "$CREDS_ENV" ]]; then
        : > "$CREDS_ENV"
        chmod 600 "$CREDS_ENV"
    fi
}

# Безопасная запись KEY=VALUE в env-файл (с экранированием printf %q)
set_env_var() {
    local file="$1"
    local key="$2"
    local val="$3"
    local escaped tmp_file
    printf -v escaped '%q' "$val"

    mkdir -p "$(dirname "$file")"
    tmp_file="$(mktemp "${file}.XXXXXX")"
    if [[ -f "$file" ]]; then
        grep -v "^${key}=" "$file" > "$tmp_file" || true
    fi
    printf '%s=%s\n' "$key" "$escaped" >> "$tmp_file"
    chmod 600 "$tmp_file"
    mv "$tmp_file" "$file"
}

load_stack_env() {
    if [[ -f "$STACK_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$STACK_ENV"
    fi
    if [[ -f "$CREDS_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$CREDS_ENV"
    fi
}

# --- Выполнение этапа с проверкой и выбором при ошибке ---
run_verified_step() {
    local title="$1"
    local action_fn="$2"
    local verify_fn="$3"

    while true; do
        log_step "$title"
        local action_rc=0
        set +e
        "$action_fn"
        action_rc=$?
        set -e

        local verify_rc=0
        if (( action_rc == 0 )); then
            set +e
            "$verify_fn"
            verify_rc=$?
            set -e
        else
            verify_rc=1
        fi

        if (( action_rc == 0 && verify_rc == 0 )); then
            log_ok "Этап подтверждён: $title"
            return 0
        fi

        log_error "Проверка этапа не пройдена: $title (action_rc=${action_rc}, verify_rc=${verify_rc})"
        echo ""
        echo -e "  ${C_YELLOW}[R]${C_NC} Повторить этот этап"
        echo -e "  ${C_YELLOW}[S]${C_NC} Продолжить на свой риск (пропустить проверку)"
        echo -e "  ${C_YELLOW}[Q]${C_NC} Прервать установку"
        local choice=""
        read -rp "Выберите действие [R/s/q]: " choice || die "Ввод прерван."
        case "${choice:-R}" in
            [RrКк]) continue ;;
            [SsЫы]) log_warn "Этап продолжен без подтверждения проверки."; return 0 ;;
            [QqЙй]) die "Установка прервана администратором на этапе: $title" ;;
            *) log_warn "Неизвестный выбор, повторяем этап..." ;;
        esac
    done
}

# --- Запрос подтверждения да/нет ---
ask_yes_no() {
    local prompt="$1"
    local default="${2:-N}"
    local suffix="[y/N]"
    [[ "$default" =~ ^[Yy]$ ]] && suffix="[Y/n]"
    local ans=""
    read -rp "${prompt} ${suffix}: " ans || die "Ввод прерван."
    ans="${ans:-$default}"
    [[ "$ans" =~ ^[YyДд]$ ]]
}
