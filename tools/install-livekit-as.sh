#!/usr/bin/env bash
# =============================================================================
# Install LiveKit JWT Service AS-mode (MSC4512, MSC4502) — ЭКСПЕРИМЕНТАЛЬНАЯ ФИЧА
# =============================================================================
#
# Проверяет native registration MDAD, удаляет legacy lk-as.yaml,
# валидирует vars.yml/nginx, затем перезапускает synapse + jwt-service.
#
# Запускать ПОСЛЕ `just install-all` с vars.yml от wizard'а c LIVEKIT_AS_MODE=true.
#
# Использование:
#   bash tools/install-livekit-as.sh [--vars PATH] [--domain EXAMPLE.COM] \
#       [--data-path /matrix] [--skip-restart] [-y]
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tools/_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

VARS_FILE=""
DOMAIN=""
DATA_PATH_LK=""
SKIP_RESTART=false
ASSUME_YES=false

usage() {
    cat <<EOF
$(header_text "install-livekit-as.sh" 2>&1 || true)

Проверяет native Application Service режим lk-jwt-service (MSC4512/MSC4502).
⚠️  ЭКСПЕРИМЕНТАЛЬНАЯ ФИЧА - используй осторожно. legacy-путь не трогает.

Опции:
  --vars PATH        путь к vars.yml (по умолчанию inventory/host_vars/matrix.<domain>)
  --domain DOMAIN    bare-домен matrix_domain
  --data-path PATH   путь хранения данных (по умолчанию из vars.yml: matrix_base_data_path, иначе /matrix)
  --skip-restart     не перезапускать matrix-сервисы в конце
  -y                 не переспрашивать перед рестартом
  -h, --help         эта справка
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --vars)
            VARS_FILE="$2"
            shift 2
            ;;
        --domain)
            DOMAIN="$2"
            shift 2
            ;;
        --data-path)
            DATA_PATH_LK="$2"
            shift 2
            ;;
        --skip-restart)
            SKIP_RESTART=true
            shift
            ;;
        -y)
            ASSUME_YES=true
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            err "Неизвестный параметр: $1"
            usage
            exit 1
            ;;
    esac
done

require_root

PLAYBOOK_ROOT="${TEMPLATE_SCRIPT_DIR:-${SCRIPT_DIR}/..}"
[[ ! -f "${PLAYBOOK_ROOT}/setup.yml" ]] && PLAYBOOK_ROOT="/root/matrix-docker-ansible-deploy"
[[ ! -f "${PLAYBOOK_ROOT}/setup.yml" ]] && PLAYBOOK_ROOT="/opt/matrix-docker-ansible-deploy"

# --- найти vars.yml ---
if [[ -z "$VARS_FILE" ]]; then
    if [[ -n "$DOMAIN" ]]; then
        VARS_FILE="${PLAYBOOK_ROOT}/inventory/host_vars/matrix.${DOMAIN}/vars.yml"
    else
        for candidate in "${PLAYBOOK_ROOT}"/inventory/host_vars/matrix.*; do
            [[ -d "$candidate" ]] || continue
            if [[ -f "${candidate}/vars.yml" ]]; then
                VARS_FILE="${candidate}/vars.yml"
                break
            fi
        done
    fi
fi
[[ -n "$VARS_FILE" && -f "$VARS_FILE" ]] || die "vars.yml не найден. Укажи --vars PATH"

AS_FILE="$(dirname "$VARS_FILE")/lk-as.yaml"

echo ""
echo -e "${BOLD}${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${BOLD}${YELLOW}  ЭКСПЕРИМЕНТАЛЬНАЯ ФИЧА - lk-jwt-service AS-mode (MSC4512)${NC}"
echo -e "${BOLD}${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
info "vars.yml: ${VARS_FILE}"
[[ -f "$AS_FILE" ]] && info "Legacy AS file: ${AS_FILE}"
echo ""

# --- 1) валидация vars.yml ---
header_text "1/5  Валидация vars.yml"
vars_remove_obsolete_livekit_jwt_settings "$VARS_FILE"
MISSING=0
_check_var() {
    if grep -q "^$1:" "$VARS_FILE"; then
        ok "  присутствует: $1"
    else
        err "  ОТСУТСТВУЕТ: $1"
        MISSING=$((MISSING + 1))
    fi
}
_check_var "matrix_synapse_experimental_features_custom"
_check_var "matrix_synapse_matrix_rtc_transports"
_check_var "matrix_livekit_jwt_service_appservice_registration_as_token"
_check_var "matrix_livekit_jwt_service_appservice_registration_hs_token"
_check_var "livekit_server_path_prefix"

# Флаги ВНУТРИ custom-блока: их отсутствие = 404 M_UNRECOGNIZED на MSC-эндпоинтах.
# Без msc4502_enabled jwt-service >= 0.9 падает с 502 "Unable to verify room membership".
for flag in msc4512_enabled msc4502_enabled; do
    if awk -v flag="$flag" '
        /^matrix_synapse_experimental_features_custom:/ {f=1; next}
        /^[^[:space:]#]/ {f=0}
        f && $1 == flag":" && $2 == "true" {found=1}
        END {exit !found}' "$VARS_FILE"; then
        ok "  ${flag}: true"
    else
        err "  ОТСУТСТВУЕТ: ${flag}: true в matrix_synapse_experimental_features_custom"
        MISSING=$((MISSING + 1))
    fi
done
[[ "$MISSING" -eq 0 ]] || die "В vars.yml не хватает блоков (см. выше). Ответь 'y' на вопрос AS-режима в wizard'е и перегенерируй vars."

if grep -q "^matrix_synapse_matrix_rtc_transports_custom:" "$VARS_FILE"; then
    warn "найден matrix_synapse_matrix_rtc_transports_custom — хотя мы делаем ОДИН override из плейбука"
    warn "  возможно получится ДВЕ livekit-записи (default + custom). Тогда transports.url дублируется:"
    warn "  клиент возьмёт ту, которая первая. Проверь что custom не дублирует нашу структуру."
fi

# --- 2) токены native registration ---
header_text "2/5  Проверка токенов"
AS_T_FILE="$(awk '/^matrix_livekit_jwt_service_appservice_registration_as_token:/ {sub(/^matrix_livekit_jwt_service_appservice_registration_as_token:[[:space:]]*/,""); gsub(/^["'"'"']|["'"'"']$/,""); print; exit}' "$VARS_FILE")"
HS_T_FILE="$(awk '/^matrix_livekit_jwt_service_appservice_registration_hs_token:/ {sub(/^matrix_livekit_jwt_service_appservice_registration_hs_token:[[:space:]]*/,""); gsub(/^["'"'"']|["'"'"']$/,""); print; exit}' "$VARS_FILE")"
[[ -n "$AS_T_FILE" && -n "$HS_T_FILE" ]] || die "Не смог прочитать токены native registration из $VARS_FILE"
ok "  токены native registration заданы"

# --- 3) валидация nginx ---
header_text "3/5  Валидация nginx"
if command -v nginx &>/dev/null; then
    if nginx -t >/dev/null 2>&1; then
        ok "  nginx -t: OK"
    else
        die "nginx -t ОШИБОК - конфиг невалиден. Почини его прежде чем продолжать."
    fi
    NGINX_MATRIX_CONF="/etc/nginx/sites-enabled/matrix.conf"
    [[ ! -f "$NGINX_MATRIX_CONF" ]] && NGINX_MATRIX_CONF="/etc/nginx/sites-available/matrix.conf"
    if [[ -f "$NGINX_MATRIX_CONF" ]]; then
        if grep -qE 'proxy_set_header\s+Upgrade' "$NGINX_MATRIX_CONF"; then
            ok "  Upgrade-хедеры в ${NGINX_MATRIX_CONF}: на месте"
        else
            warn "  ${NGINX_MATRIX_CONF}: нет proxy_set_header Upgrade — WS до SFU может не подняться"
            warn "  Если matrix.conf сгенерирован prepare_server.sh — хедер обычно уже есть (_proxy_block)."
        fi
    else
        warn "  matrix.conf не найден (норма если Traefik-only)"
    fi
else
    info "  nginx не установлен (Traefik-only?) — проверку пропускаем"
fi

# --- 4) native registration ---
header_text "4/5  Native registration"
SYNAPSE_CFG="${DATA_PATH_LK:-$(awk '/^matrix_base_data_path:/ {sub(/^matrix_base_data_path:[[:space:]]*/,""); gsub(/^["'\'']|["'\'']$/,""); print; exit}' "$VARS_FILE")}"
SYNAPSE_CFG="${SYNAPSE_CFG:-/matrix}"
NATIVE_REG="${SYNAPSE_CFG}/livekit-jwt-service/registration.yaml"
[[ -f "$NATIVE_REG" ]] || die "Native registration не найдена: ${NATIVE_REG}. Сначала just install-all."
ok "  native registration: ${NATIVE_REG}"

DEST="${SYNAPSE_CFG}/synapse/config/lk-as.yaml"
if [[ -f "$DEST" ]]; then
    rm -f "$DEST"
    ok "  legacy registration удалена: ${DEST}"
fi

if [[ "$SKIP_RESTART" != true ]]; then
    if [[ "$ASSUME_YES" != true ]]; then
        # || true: закрывшийся stdin (cron/pipe) даёт read=1 под set -e - а файл
        # уже на месте, глупо помирать до решения о рестарте
        read -r -p "Перезапустить matrix-synapse и matrix-livekit-jwt-service? [y/N] " answer || true
        [[ "$answer" =~ ^[Yy] ]] || { info "пропускаем рестарт (скрипт успешен, сервисы перестартует install-all/вручную)"; }
    else
        answer="y"
    fi
    if [[ "$answer" =~ ^[Yy] ]]; then
        systemctl restart matrix-synapse matrix-livekit-jwt-service
        sleep 5
        ok "  сервисы перезапущены"
    fi
else
    info "  restart пропущен (--skip-restart)"
fi

# --- 5) smoke-проверки ---
header_text "5/5  Smoke-проверки"
MATRIX_HOST="matrix.${DOMAIN:-$(awk -F': *' '/^matrix_domain:/ {gsub(/["'"'"']/,"",$2); print $2; exit}' "$VARS_FILE")}"
ok_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 \
    "https://${MATRIX_HOST}/_matrix/client/unstable/org.matrix.msc4143/rtc/transports" || echo "000")
if [[ "$ok_code" == "401" || "$ok_code" == "200" ]]; then
    ok "  /rtc/transports жив (HTTP ${ok_code}; 401 = недостаток токена, что норма без AT)"
else
    warn "  /rtc/transports: HTTP ${ok_code} (ожидалось 200/401. 404 → msc4143 не включён,"
    warn "     в MDAD включается автоматически при ненулевых transports)"
fi

SMOKE_BAD=false
PROXY_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 -X POST \
    -H 'Content-Type: application/json' -d '{}' \
    "https://${MATRIX_HOST}/_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token" || echo "000")
if [[ "$PROXY_CODE" == "404" ]]; then
    SMOKE_BAD=true
    err "  прокси отдаёт 404 M_UNRECOGNIZED - НЕ работает AS-проксирование"
    err "  причины: нет msc4512_enabled, native registration не создана и т.п. См. docs/LIVEKIT-AS-MODE-MSC4512.md"
else
    ok "  MSC4512-прокси жив (HTTP ${PROXY_CODE}; сервис отвечает своей ошибкой - что и надо)"
fi

# MSC4502 is_joined: при включённом флаге отвечает {"joined":...} даже на несуществующую
# комнату/юзера, при выключенном - 404 M_UNRECOGNIZED (роут не регистрируется).
ISJ_RESP=$(curl -s --max-time 10 \
    -H "Authorization: Bearer ${AS_T_FILE}" \
    "https://${MATRIX_HOST}/_matrix/client/unstable/io.element.msc4502/rooms/!smoke:${DOMAIN}/is_joined?mxid=@smoke:${DOMAIN}" || true)
if [[ "$ISJ_RESP" == *'"joined"'* ]]; then
    ok "  MSC4502 is_joined жив (jwt-service >= 0.9 сможет проверять membership)"
else
    SMOKE_BAD=true
    err "  is_joined НЕ работает: ${ISJ_RESP:-нет ответа}"
    err "  причина: нет msc4502_enabled: true в experimental_features - без него jwt-service"
    err "  >= 0.9 даёт 502 \"Unable to verify room membership\" на /sfu/get и /get_token"
fi

echo ""
if [[ "$SMOKE_BAD" == true ]]; then
    warn "Native registration на месте, но smoke не пройден - допроверяй до реального звонка."
else
    log "AS-режим проверен. Проверь реальный звонок в свежем Element Call/Web."
fi
info "Логи: journalctl -fu matrix-livekit-jwt-service"
info "Откат:  bash ${SCRIPT_DIR}/livekit-as-setup.sh --uninstall"
