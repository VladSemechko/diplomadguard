#!/usr/bin/env bash
# ============================================================================
# panel/ui.sh — ANSI-графика, прогресс-бары, sparkline-графики и шапка панели
# ============================================================================

if [[ -n "${_AGH_UI_LOADED:-}" ]]; then
    return 0
fi
_AGH_UI_LOADED=1

# Рисует прогресс-бар заданной ширины с цветовым порогом (зелёный / жёлтый / красный)
# Использование: render_bar <percent_0_100> [width=18]
render_bar() {
    local pct="${1:-0}"
    local width="${2:-18}"
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100

    local filled=$(( (pct * width + 50) / 100 ))
    (( filled > width )) && filled=$width
    local empty=$(( width - filled ))

    local color="$C_GREEN"
    if (( pct >= 85 )); then
        color="$C_RED"
    elif (( pct >= 60 )); then
        color="$C_YELLOW"
    fi

    local bar_fill="" bar_empty="" i
    for (( i=0; i<filled; i++ )); do bar_fill+="█"; done
    for (( i=0; i<empty; i++ ));  do bar_empty+="░"; done

    printf '%b%s%b%s%b %3d%%' "$color" "$bar_fill" "$C_GRAY" "$bar_empty" "$C_NC" "$pct"
}

# Рисует мини-график (sparkline) по списку целых чисел: render_sparkline "10 25 0 80 45"
render_sparkline() {
    local input="$*"
    local -a blocks=( "▁" "▂" "▃" "▄" "▅" "▆" "▇" "█" )
    local -a nums=()
    local max=0 v

    for v in $input; do
        # Отбрасываем дробную часть, если попалась
        v="${v%%.*}"
        [[ "$v" =~ ^[0-9]+$ ]] || v=0
        nums+=("$v")
        (( v > max )) && max=$v
    done

    if (( ${#nums[@]} == 0 )); then
        printf '%s' "────────"
        return 0
    fi

    local out="" idx
    for v in "${nums[@]}"; do
        if (( max == 0 )); then
            idx=0
        else
            idx=$(( (v * 7) / max ))
            (( idx > 7 )) && idx=7
        fi
        out+="${blocks[$idx]}"
    done
    printf '%s' "$out"
}

# Разделитель цифр пробелами (31939 -> 31 939)
format_number() {
    local n="${1:-0}"
    n="${n%%.*}"
    [[ "$n" =~ ^[0-9]+$ ]] || { printf '%s' "$1"; return 0; }
    printf '%s' "$n" | awk '{
        len = length($0); res = "";
        for (i = 1; i <= len; i++) {
            res = res substr($0, i, 1);
            rem = len - i;
            if (rem > 0 && rem % 3 == 0) res = res " ";
        }
        print res;
    }'
}

draw_line() {
    local ch="${1:-─}"
    local len="${2:-76}"
    local out="" i
    for (( i=0; i<len; i++ )); do out+="$ch"; done
    echo -e "${C_CYAN}${out}${C_NC}"
}

draw_header() {
    local subtitle="${1:-Главное меню}"
    load_stack_env

    local node_label
    if [[ "${ACTIVE_NODE:-local}" == "secondary" ]]; then
        node_label="${C_YELLOW}SECONDARY (${SECONDARY_HOST:-?})${C_NC}"
    else
        node_label="${C_GREEN}${NODE_ROLE^^} (локальный, ${SERVER_IP:-127.0.0.1})${C_NC}"
    fi

    local sync_info=""
    if [[ "${NODE_ROLE:-primary}" == "primary" ]]; then
        if has_secondary_configured; then
            sync_info=" | Синк: ${LAST_SYNC_STATUS:-ожидает} (${LAST_SYNC_TIME:-—})"
        else
            sync_info=" | Резервный узел: ${C_GRAY}не привязан${C_NC}"
        fi
    fi

    local title="agh-panel — ${subtitle}"
    if (( ${#title} > 72 )); then
        title="${title:0:69}..."
    fi
    local title_len="${#title}"
    local pad=$(( 72 - title_len ))
    (( pad < 0 )) && pad=0
    local spaces=""
    if (( pad > 0 )); then
        printf -v spaces "%${pad}s" ""
    fi

    if [[ "${AGH_NO_CLEAR:-0}" != "1" ]]; then
        clear 2>/dev/null || true
    fi
    echo -e "${C_CYAN}${C_BOLD}╔════════════════════════════════════════════════════════════════════════════╗${C_NC}"
    echo -e "${C_CYAN}${C_BOLD}║${C_NC}  ${C_BOLD}${title}${spaces}${C_NC}  ${C_CYAN}${C_BOLD}║${C_NC}"
    echo -e "${C_CYAN}${C_BOLD}╚════════════════════════════════════════════════════════════════════════════╝${C_NC}"
    echo -e "  Активный узел: ${node_label}${sync_info}"
    draw_line "─" 78
}

pause_prompt() {
    echo ""
    read -rp "Нажмите Enter для продолжения..." _ || true
}
