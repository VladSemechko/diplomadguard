#!/usr/bin/env bash
# ============================================================================
# tests/lint_and_unit.sh — Проверка синтаксиса (bash -n), LF и модульные тесты
# ============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

ok()   { echo "  [PASS] $*"; (( PASS++ )) || true; }
fail() { echo "  [FAIL] $*" >&2; (( FAIL++ )) || true; }

echo "=== [1/3] Проверка окончаний строк (LF) и синтаксиса bash -n ==="
mapfile -t SH_FILES < <(find "$ROOT_DIR" -maxdepth 2 -type f -name '*.sh' | sort)
if (( ${#SH_FILES[@]} == 0 )); then
    fail "Не найдено ни одного .sh файла!"
fi

for f in "${SH_FILES[@]}"; do
    rel="${f#"$ROOT_DIR"/}"
    if grep -q $'\r' "$f"; then
        fail "CRLF найден в ${rel} (требуется LF)"
    else
        ok "LF OK: ${rel}"
    fi

    if bash -n "$f" 2>/dev/null; then
        ok "Syntax OK: ${rel}"
    else
        fail "Ошибка синтаксиса в ${rel}"
        bash -n "$f" || true
    fi
done

echo ""
echo "=== [2/3] Модульные тесты lib/common.sh и lib/docker_stack.sh ==="
TMP_TEST="$(mktemp -d)"
trap 'rm -rf "$TMP_TEST"' EXIT

export STACK_DIR="${TMP_TEST}/stack"
export CONFIG_DIR="${TMP_TEST}/etc"
export STACK_ENV="${CONFIG_DIR}/stack.env"
export CREDS_ENV="${CONFIG_DIR}/credentials.env"
export BACKUP_DIR="${TMP_TEST}/backups"
export LOG_DIR="${TMP_TEST}/logs"

# shellcheck source=../lib/common.sh
source "${ROOT_DIR}/lib/common.sh"
# shellcheck source=../lib/docker_stack.sh
source "${ROOT_DIR}/lib/docker_stack.sh"
# shellcheck source=../lib/adguard_init.sh
source "${ROOT_DIR}/lib/adguard_init.sh"
# shellcheck source=../panel/settings.sh
source "${ROOT_DIR}/panel/settings.sh"
# shellcheck source=../panel/ui.sh
source "${ROOT_DIR}/panel/ui.sh"

# Валидаторы
validate_domain "dns.company.ru"        && ok "validate_domain valid"      || fail "validate_domain valid"
! validate_domain "bad domain"          && ok "validate_domain invalid"    || fail "validate_domain invalid"
! validate_domain "localhost"           && ok "validate_domain no-tld"     || fail "validate_domain no-tld"

validate_email "admin@company.ru"       && ok "validate_email valid"       || fail "validate_email valid"
! validate_email "not-an-email"         && ok "validate_email invalid"     || fail "validate_email invalid"

validate_ipv4 "192.168.1.10"            && ok "validate_ipv4 valid"        || fail "validate_ipv4 valid"
! validate_ipv4 "256.1.1.1"             && ok "validate_ipv4 >255"         || fail "validate_ipv4 >255"

validate_ipv4_or_cidr "10.0.0.0/24"     && ok "validate_cidr valid"        || fail "validate_cidr valid"
! validate_ipv4_or_cidr "10.0.0.0/33"   && ok "validate_cidr >32"          || fail "validate_cidr >32"

validate_port "10022"                   && ok "validate_port valid"        || fail "validate_port valid"
! validate_port "0"                     && ok "validate_port 0"            || fail "validate_port 0"
! validate_port "70000"                 && ok "validate_port >65535"       || fail "validate_port >65535"

# Round-trip пароля со спецсимволами в credentials.env
init_config_storage
TEST_SECRET='P@ss'\''w"or$d!# 123'
set_env_var "$CREDS_ENV" "ADMIN_PASS" "$TEST_SECRET"
ADMIN_PASS=""
load_stack_env
if [[ "$ADMIN_PASS" == "$TEST_SECRET" ]]; then
    ok "set_env_var / load_stack_env сохраняет спецсимволы в пароле"
else
    fail "set_env_var исказил пароль: '${ADMIN_PASS}'"
fi

# Генерация Nginx web_access.inc (closed / open с IP)
write_nginx_web_access "closed" "any"
if grep -q "return 403;" "${STACK_DIR}/nginx/includes/web_access.inc"; then
    ok "Nginx web_access.inc (closed -> 403)"
else
    fail "Nginx web_access.inc closed неверный"
fi

write_nginx_web_access "open" "203.0.113.5"
if grep -q "allow 203.0.113.5;" "${STACK_DIR}/nginx/includes/web_access.inc" && \
   grep -q "proxy_pass http://127.0.0.1:8080;" "${STACK_DIR}/nginx/includes/web_access.inc"; then
    ok "Nginx web_access.inc (open с ограничением IP)"
else
    fail "Nginx web_access.inc open неверный"
fi

# Генерация prod Nginx conf (domain mode vs lan mode)
NET_MODE="domain"
DOMAIN_NAME="dns.example.ru"
CERT_PATH="/etc/letsencrypt/live/dns.example.ru/fullchain.pem"
KEY_PATH="/etc/letsencrypt/live/dns.example.ru/privkey.pem"
mkdir -p "${STACK_DIR}/nginx/conf.d"
write_nginx_prod_conf
if grep -q "location /dns-query" "${STACK_DIR}/nginx/conf.d/default.conf" && \
   grep -q "include /etc/nginx/includes/web_access.inc;" "${STACK_DIR}/nginx/conf.d/default.conf"; then
    ok "Nginx default.conf (domain: DoH + web_access.inc)"
else
    fail "Nginx default.conf domain неверный"
fi

NET_MODE="lan"
DOMAIN_NAME=""
write_nginx_prod_conf
if ! grep -q "location /dns-query" "${STACK_DIR}/nginx/conf.d/default.conf" && \
   grep -q "include /etc/nginx/includes/web_access.inc;" "${STACK_DIR}/nginx/conf.d/default.conf"; then
    ok "Nginx default.conf (lan: без DoH + web_access.inc)"
else
    fail "Nginx default.conf lan неверный"
fi

# Генерация docker-compose.yml
write_docker_compose
if grep -q "network_mode: host" "${STACK_DIR}/docker-compose.yml" && \
   grep -q "container_name: agh-dns" "${STACK_DIR}/docker-compose.yml" && \
   grep -q "container_name: agh-nginx" "${STACK_DIR}/docker-compose.yml"; then
    ok "docker-compose.yml (network_mode: host, agh-dns + agh-nginx)"
else
    fail "docker-compose.yml неверный"
fi

# Патчинг http.doh.insecure_enabled в AdGuardHome.yaml (AdGuard Home v1.0+)
TEST_YAML="${TMP_TEST}/AdGuardHome.yaml"
cat > "$TEST_YAML" <<'EOF'
http:
  doh:
    routes:
      - GET /dns-query
    insecure_enabled: false
  pprof:
    enabled: false
tls:
  enabled: true
EOF
if doh_insecure_is_false "$TEST_YAML"; then
    patch_doh_insecure_yaml "$TEST_YAML"
    if ! doh_insecure_is_false "$TEST_YAML" && \
       grep -q "    insecure_enabled: true" "$TEST_YAML" && \
       grep -q "    enabled: false" "$TEST_YAML"; then
        ok "patch_doh_insecure_yaml (меняет только http.doh.insecure_enabled)"
    else
        fail "patch_doh_insecure_yaml изменил не те строки"
    fi
else
    fail "doh_insecure_is_false не обнаружил false"
fi

# Парсинг номеров правил UFW строго для порта 53 (не должен задевать 853, 5300 и IP с .53)
UFW_SAMPLE='Status: active

     To                         Action      From
     --                         ------      ----
[ 1] 22/tcp                     ALLOW IN    192.0.2.53                 # SSH
[ 2] 853/tcp                    ALLOW IN    Anywhere                   # DoT
[ 3] 53/tcp                     ALLOW IN    203.0.113.10               # DNS-TCP-Office
[ 4] 53/udp                     ALLOW IN    203.0.113.10               # DNS-UDP-Office
[ 5] 5300/tcp                   ALLOW IN    Anywhere                   # Custom
[ 6] 53/udp (v6)                ALLOW IN    Anywhere (v6)              # DNS-UDP'
got_nums="$(printf '%s\n' "$UFW_SAMPLE" | extract_ufw_port53_rule_nums | tr '\n' ' ')"
if [[ "$got_nums" == "6 4 3 " ]]; then
    ok "extract_ufw_port53_rule_nums (строго порт 53: 6 4 3)"
else
    fail "extract_ufw_port53_rule_nums вернул '${got_nums}' (ожидалось '6 4 3 ')"
fi

echo ""
echo "=== [3/3] Модульные тесты panel/ui.sh ==="
sp="$(render_sparkline "0 20 50 100 10")"
if [[ -n "$sp" && "$sp" == *"█"* && "$sp" == *"▁"* ]]; then
    ok "render_sparkline: ${sp}"
else
    fail "render_sparkline неверный вывод: '${sp}'"
fi

fmt="$(format_number 31939)"
if [[ "$fmt" == "31 939" ]]; then
    ok "format_number(31939) -> '${fmt}'"
else
    fail "format_number(31939) -> '${fmt}'"
fi

bar="$(render_bar 50 10)"
if [[ "$bar" == *"50%"* ]]; then
    ok "render_bar(50, 10) OK"
else
    fail "render_bar(50, 10) неверный вывод"
fi

echo ""
echo "============================================"
echo "ИТОГО: PASS=${PASS}, FAIL=${FAIL}"
echo "============================================"
(( FAIL == 0 ))
