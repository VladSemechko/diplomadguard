#!/usr/bin/env bash
# ============================================================================
# uninstall.sh — Безопасное удаление AdGuard Home Enterprise Stack
# ============================================================================

set -euo pipefail

STACK_DIR="${STACK_DIR:-/opt/adguard-stack}"
CONFIG_DIR="${CONFIG_DIR:-/etc/adguard-stack}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/adguard-stack}"

if [[ "$(id -u)" -ne 0 ]]; then
    echo "[ERR ] Запустите от root: sudo bash $0" >&2
    exit 1
fi

echo "=== Удаление AdGuard Home Enterprise Stack ==="
read -rp "Вы уверены, что хотите остановить и удалить контейнеры и конфиги? [y/N]: " ans
[[ "${ans:-N}" =~ ^[YyДд]$ ]] || { echo "Отменено."; exit 0; }

# 1. Остановка таймеров systemd
for unit in adguard-stack-sync.timer adguard-stack-sync.service adguard-stack-backup.timer adguard-stack-backup.service agh-web-autoclose.timer agh-web-autoclose.service; do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${unit}"
done
systemctl daemon-reload >/dev/null 2>&1 || true

# 2. Остановка и удаление контейнеров Docker
if [[ -f "${STACK_DIR}/docker-compose.yml" ]] && command -v docker >/dev/null 2>&1; then
    docker compose -f "${STACK_DIR}/docker-compose.yml" down --remove-orphans || true
fi

# 3. Удаление симлинка панели и deploy-hook
rm -f /usr/local/bin/agh-panel
rm -f /etc/letsencrypt/renewal-hooks/deploy/adguard-stack.sh

# 4. Удаление каталогов стека и конфигов
rm -rf "$STACK_DIR" "$CONFIG_DIR"

read -rp "Удалить также резервные копии в ${BACKUP_DIR}? [y/N]: " del_bak
if [[ "${del_bak:-N}" =~ ^[YyДд]$ ]]; then
    rm -rf "$BACKUP_DIR"
    echo "[ OK ] Резервные копии удалены."
else
    echo "[INFO] Резервные копии сохранены в ${BACKUP_DIR}."
fi

echo "[ OK ] Стек удалён. UFW, Fail2ban и Docker Engine оставлены в системе."
