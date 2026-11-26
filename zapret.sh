#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BIN_NFQWS2="$BASE_DIR/bin/nfqws2"
STRATEGIES_DIR="$BASE_DIR/strategies"
LISTS_DIR="$BASE_DIR/lists"
LUA_DIR="$BASE_DIR/lua"
UTILS_DIR="$BASE_DIR/utils"
CONFIG_FILE="$UTILS_DIR/config.conf"
GAME_FILTER_FILE="$UTILS_DIR/game_filter.conf"
SERVICE_TEMPLATE="$BASE_DIR/systemd/zapret-discord-youtube.service.in"
SERVICE_NAME="zapret-discord-youtube.service"
SERVICE_DEST="/etc/systemd/system/$SERVICE_NAME"

LOG_DIR="$BASE_DIR/logs"
LOG_FILE="$LOG_DIR/zapret.log"

if [[ $EUID -eq 0 ]]; then
    RUN_DIR="/run/zapret-discord-youtube"
else
    RUN_DIR="$BASE_DIR/.run"
fi
GENERATED_CONF="$RUN_DIR/nfqws2.conf"
PID_FILE="$RUN_DIR/nfqws2.pid"

# Цвета для терминала
if [[ -t 1 ]]; then
    C_RED='\033[0;31m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_CYAN='\033[0;36m'
    C_BOLD='\033[1m'
    C_RESET='\033[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_BOLD='' C_RESET=''
fi

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

ensure_dirs() {
    mkdir -p "$LOG_DIR" "$RUN_DIR"
}

log_msg() {
    local level="$1"
    shift
    local msg="$*"
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    if [[ -w "$LOG_DIR" ]] || [[ -w "$LOG_FILE" ]]; then
        printf '[%s] [%s] %s\n' "$(timestamp)" "$level" "$msg" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

info() {
    log_msg "INFO" "$*"
    printf '%b[i]%b %s\n' "$C_CYAN" "$C_RESET" "$*"
}

ok() {
    log_msg "OK" "$*"
    printf '%b[ok]%b %s\n' "$C_GREEN" "$C_RESET" "$*"
}

warn() {
    log_msg "WARN" "$*"
    printf '%b[!]%b %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
}

err() {
    log_msg "ERR" "$*"
    printf '%b[err]%b %s\n' "$C_RED" "$C_RESET" "$*" >&2
}

die() {
    err "$*"
    exit 1
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        die "Требуются права root. Запустите через sudo: sudo $0 $*"
    fi
}

require_cmd() {
    local cmd="$1"
    command -v "$cmd" >/dev/null 2>&1 || die "Не найдена необходимая утилита: $cmd"
}

load_config() {
    DEFAULT_STRATEGY="general"
    QNUM=200
    FWMARK="0x40000000"
    NFT_TABLE="zapret_discord_youtube"
    IFACE_WAN=""
    DISABLE_IPV6=0
    NFT_TCP_PKT_OUT=20
    NFT_UDP_PKT_OUT=15
    NFT_TCP_PKT_IN=10
    NFT_UDP_PKT_IN=5
    DEBUG=0
    RUN_USER=""

    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
    else
        warn "Файл конфигурации не найден: $CONFIG_FILE (используются значения по умолчанию)"
    fi

    GAME_MODE="disabled"
    GAME_TCP_RANGE="1024-65535"
    GAME_UDP_RANGE="1024-65535"
    if [[ -f "$GAME_FILTER_FILE" ]]; then
        local k v
        while IFS='=' read -r k v; do
            k="${k//[[:space:]]/}"
            v="${v//$'\r'/}"
            v="${v#"${v%%[![:space:]]*}"}"
            v="${v%"${v##*[![:space:]]}"}"
            case "$k" in
                mode) GAME_MODE="$v" ;;
                tcp) [[ -n "$v" ]] && GAME_TCP_RANGE="$v" ;;
                udp) [[ -n "$v" ]] && GAME_UDP_RANGE="$v" ;;
            esac
        done < "$GAME_FILTER_FILE"
    fi

    case "$GAME_MODE" in
        all)
            EFFECTIVE_GAME_TCP="$GAME_TCP_RANGE"
            EFFECTIVE_GAME_UDP="$GAME_UDP_RANGE"
            ;;
        tcp)
            EFFECTIVE_GAME_TCP="$GAME_TCP_RANGE"
            EFFECTIVE_GAME_UDP="12"
            ;;
        udp)
            EFFECTIVE_GAME_TCP="12"
            EFFECTIVE_GAME_UDP="$GAME_UDP_RANGE"
            ;;
        disabled|"")
            GAME_MODE="disabled"
            EFFECTIVE_GAME_TCP="12"
            EFFECTIVE_GAME_UDP="12"
            ;;
        *)
            warn "Неизвестный mode='$GAME_MODE' в $GAME_FILTER_FILE, отключаю game filter"
            GAME_MODE="disabled"
            EFFECTIVE_GAME_TCP="12"
            EFFECTIVE_GAME_UDP="12"
            ;;
    esac
}

ensure_binary() {
    [[ -f "$BIN_NFQWS2" ]] || die "Бинарник nfqws2 не найден: $BIN_NFQWS2"
    if [[ ! -x "$BIN_NFQWS2" ]]; then
        chmod +x "$BIN_NFQWS2" 2>/dev/null || die "Нет прав на запуск $BIN_NFQWS2"
    fi
}

ensure_user_lists() {
    mkdir -p "$LISTS_DIR"
    if [[ ! -f "$LISTS_DIR/ipset-exclude-user.txt" ]]; then
        printf '203.0.113.113/32\n' > "$LISTS_DIR/ipset-exclude-user.txt"
        chmod 644 "$LISTS_DIR/ipset-exclude-user.txt" 2>/dev/null || true
    fi
    if [[ ! -f "$LISTS_DIR/list-general-user.txt" ]]; then
        printf '# Never leave this file empty\ndomain.example.abc\n' > "$LISTS_DIR/list-general-user.txt"
        chmod 644 "$LISTS_DIR/list-general-user.txt" 2>/dev/null || true
    fi
    if [[ ! -f "$LISTS_DIR/list-exclude-user.txt" ]]; then
        printf 'domain.example.abc\n' > "$LISTS_DIR/list-exclude-user.txt"
        chmod 644 "$LISTS_DIR/list-exclude-user.txt" 2>/dev/null || true
    fi
}

resolve_strategy_file() {
    local name="${1:-$DEFAULT_STRATEGY}"
    name="${name%.conf}"
    local path="$STRATEGIES_DIR/${name}.conf"
    [[ -f "$path" ]] || die "Стратегия '$name' не найдена ($path). Список: $0 strategy"
    printf '%s\n' "$path"
}

list_strategies() {
    local f
    shopt -s nullglob
    for f in "$STRATEGIES_DIR"/*.conf; do
        basename "$f" .conf
    done | LC_ALL=C sort
    shopt -u nullglob
}

render_nfqws_conf() {
    local strategy_file="$1"
    local out_file="$2"

    ensure_dirs
    ensure_user_lists

    {
        printf -- '--qnum=%s\n' "$QNUM"
        printf -- '--fwmark=%s\n' "$FWMARK"
        printf -- '--chdir=%s\n' "$BASE_DIR"
        printf -- '--debug=%s\n' "$DEBUG"
        if [[ -n "${RUN_USER:-}" ]]; then
            printf -- '--user=%s\n' "$RUN_USER"
        elif [[ $EUID -eq 0 ]]; then
            local owner_uid_gid
            owner_uid_gid="$(stat -c '%u:%g' "$BASE_DIR" 2>/dev/null || printf '0:0')"
            printf -- '--uid=%s\n' "$owner_uid_gid"
        fi

        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line//$'\r'/}"
            # Пропускаем пустые строки, комментарии и дублирующий --debug из шаблона
            [[ -z "$line" || "$line" == \#* || "$line" == --debug=* ]] && continue
            line="${line//\{\{LUA\}\}/$LUA_DIR}"
            line="${line//\{\{LISTS\}\}/$LISTS_DIR}"
            line="${line//\{\{GAME_TCP\}\}/$EFFECTIVE_GAME_TCP}"
            line="${line//\{\{GAME_UDP\}\}/$EFFECTIVE_GAME_UDP}"
            printf '%s\n' "$line"
        done < "$strategy_file"
    } > "$out_file"
}

dry_run_conf() {
    local conf_file="$1"
    ensure_binary
    local -a args=()
    mapfile -t args < "$conf_file"

    local output
    if ! output="$("$BIN_NFQWS2" --dry-run "${args[@]}" 2>&1)"; then
        err "Ошибка проверки конфигурации nfqws2 (--dry-run):"
        printf '%s\n' "$output" | tee -a "$LOG_FILE" >&2
        return 1
    fi
    return 0
}

extract_ports() {
    local proto="$1"
    local conf_file="$2"
    local raw
    raw="$(grep -E "^--filter-${proto}=" "$conf_file" \
        | sed -E "s/^--filter-${proto}=//" \
        | tr ',' '\n' \
        | sed '/^[[:space:]]*$/d' \
        | grep -vx '12' \
        | LC_ALL=C sort -u \
        | paste -sd ',' - || true)"
    printf '%s' "$raw"
}

is_systemd_active() {
    command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

is_systemd_installed() {
    [[ -f "$SERVICE_DEST" ]]
}

read_pid() {
    [[ -f "$PID_FILE" ]] || return 1
    local pid
    pid="$(tr -d '[:space:]' < "$PID_FILE" 2>/dev/null || true)"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    printf '%s' "$pid"
}

fw_down() {
    require_root fw-down
    require_cmd nft
    nft delete table inet "$NFT_TABLE" 2>/dev/null || true
    log_msg "INFO" "Таблица nftables inet $NFT_TABLE удалена"
}

fw_up() {
    require_root fw-up
    require_cmd nft
    local conf_file="${1:-$GENERATED_CONF}"
    [[ -f "$conf_file" ]] || die "Не найден сгенерированный конфиг: $conf_file"

    modprobe -q nfnetlink_queue 2>/dev/null || true
    modprobe -q nft_queue 2>/dev/null || true

    local tcp_ports udp_ports
    tcp_ports="$(extract_ports tcp "$conf_file")"
    udp_ports="$(extract_ports udp "$conf_file")"

    local tcp_pkt_filter="" udp_pkt_filter=""
    local tcp_in_pkt_filter="" udp_in_pkt_filter=""
    if [[ "${NFT_TCP_PKT_OUT:-0}" -ge 1 ]] 2>/dev/null; then
        if [[ "$NFT_TCP_PKT_OUT" -eq 1 ]]; then
            tcp_pkt_filter="ct original packets 1 "
        else
            tcp_pkt_filter="ct original packets 1-$NFT_TCP_PKT_OUT "
        fi
    fi
    if [[ "${NFT_UDP_PKT_OUT:-0}" -ge 1 ]] 2>/dev/null; then
        if [[ "$NFT_UDP_PKT_OUT" -eq 1 ]]; then
            udp_pkt_filter="ct original packets 1 "
        else
            udp_pkt_filter="ct original packets 1-$NFT_UDP_PKT_OUT "
        fi
    fi
    if [[ "${NFT_TCP_PKT_IN:-0}" -ge 1 ]] 2>/dev/null; then
        if [[ "$NFT_TCP_PKT_IN" -eq 1 ]]; then
            tcp_in_pkt_filter="ct reply packets 1 "
        else
            tcp_in_pkt_filter="ct reply packets 1-$NFT_TCP_PKT_IN "
        fi
    fi
    if [[ "${NFT_UDP_PKT_IN:-0}" -ge 1 ]] 2>/dev/null; then
        if [[ "$NFT_UDP_PKT_IN" -eq 1 ]]; then
            udp_in_pkt_filter="ct reply packets 1 "
        else
            udp_in_pkt_filter="ct reply packets 1-$NFT_UDP_PKT_IN "
        fi
    fi

    local wan_out_rule="" wan_in_rule=""
    if [[ -n "${IFACE_WAN// /}" ]]; then
        local ifaces_nft
        ifaces_nft="$(printf '%s' "$IFACE_WAN" | xargs | sed 's/ /", "/g')"
        wan_out_rule="oifname != { \"$ifaces_nft\" } return"
        wan_in_rule="iifname != { \"$ifaces_nft\" } return"
    fi

    local ipv6_rule=""
    if [[ "${DISABLE_IPV6:-0}" == "1" ]]; then
        ipv6_rule="meta nfproto != ipv4 return"
    fi

    nft delete table inet "$NFT_TABLE" 2>/dev/null || true

    local nft_script
    nft_script=$(
        cat <<EOF
add table inet $NFT_TABLE
add chain inet $NFT_TABLE predefrag { type filter hook output priority -401; policy accept; }
add rule inet $NFT_TABLE predefrag meta mark and $FWMARK != 0 notrack
add chain inet $NFT_TABLE postrouting { type filter hook postrouting priority 101; policy accept; }
add rule inet $NFT_TABLE postrouting oifname "lo" return
add rule inet $NFT_TABLE postrouting meta mark and $FWMARK != 0 return
EOF
        if [[ -n "$wan_out_rule" ]]; then printf 'add rule inet %s postrouting %s\n' "$NFT_TABLE" "$wan_out_rule"; fi
        if [[ -n "$ipv6_rule" ]]; then printf 'add rule inet %s postrouting %s\n' "$NFT_TABLE" "$ipv6_rule"; fi
        if [[ -n "$tcp_ports" ]]; then
            printf 'add rule inet %s postrouting tcp dport { %s } %scounter queue num %s bypass\n' \
                "$NFT_TABLE" "$tcp_ports" "$tcp_pkt_filter" "$QNUM"
            printf 'add rule inet %s postrouting tcp dport { %s } tcp flags fin,rst counter queue num %s bypass\n' \
                "$NFT_TABLE" "$tcp_ports" "$QNUM"
        fi
        if [[ -n "$udp_ports" ]]; then
            printf 'add rule inet %s postrouting udp dport { %s } %scounter queue num %s bypass\n' \
                "$NFT_TABLE" "$udp_ports" "$udp_pkt_filter" "$QNUM"
        fi
        cat <<EOF
add chain inet $NFT_TABLE prerouting { type filter hook prerouting priority 0; policy accept; }
add rule inet $NFT_TABLE prerouting iifname "lo" return
EOF
        if [[ -n "$wan_in_rule" ]]; then printf 'add rule inet %s prerouting %s\n' "$NFT_TABLE" "$wan_in_rule"; fi
        if [[ -n "$ipv6_rule" ]]; then printf 'add rule inet %s prerouting %s\n' "$NFT_TABLE" "$ipv6_rule"; fi
        if [[ -n "$tcp_ports" ]]; then
            if [[ -n "$tcp_in_pkt_filter" ]]; then
                printf 'add rule inet %s prerouting tcp sport { %s } %scounter queue num %s bypass\n' \
                    "$NFT_TABLE" "$tcp_ports" "$tcp_in_pkt_filter" "$QNUM"
            fi
            printf 'add rule inet %s prerouting tcp sport { %s } tcp flags & (syn | ack) == (syn | ack) counter queue num %s bypass\n' \
                "$NFT_TABLE" "$tcp_ports" "$QNUM"
            printf 'add rule inet %s prerouting tcp sport { %s } tcp flags fin,rst counter queue num %s bypass\n' \
                "$NFT_TABLE" "$tcp_ports" "$QNUM"
        fi
        if [[ -n "$udp_ports" && -n "$udp_in_pkt_filter" ]]; then
            printf 'add rule inet %s prerouting udp sport { %s } %scounter queue num %s bypass\n' \
                "$NFT_TABLE" "$udp_ports" "$udp_in_pkt_filter" "$QNUM"
        fi
    )

    local nft_err
    if ! nft_err="$(printf '%s\n' "$nft_script" | nft -f - 2>&1)"; then
        err "Не удалось применить правила nftables:"
        printf '%s\n' "$nft_err" | tee -a "$LOG_FILE" >&2
        nft delete table inet "$NFT_TABLE" 2>/dev/null || true
        return 1
    fi

    log_msg "INFO" "nftables применены (table=$NFT_TABLE qnum=$QNUM tcp=[$tcp_ports] udp=[$udp_ports])"
}

show_recent_errors() {
    if [[ -s "$LOG_FILE" ]]; then
        printf '\n%b--- Последние записи лога (%s) ---%b\n' "$C_YELLOW" "$LOG_FILE" "$C_RESET" >&2
        tail -n 25 "$LOG_FILE" >&2
    fi
}

cmd_daemon_run() {
    require_root daemon-run
    load_config
    ensure_binary

    local strategy_file
    strategy_file="$(resolve_strategy_file "$DEFAULT_STRATEGY")"
    render_nfqws_conf "$strategy_file" "$GENERATED_CONF"
    dry_run_conf "$GENERATED_CONF"
    fw_up "$GENERATED_CONF"

    local child_pid=""
    cleanup_daemon() {
        if [[ -n "$child_pid" ]] && kill -0 "$child_pid" 2>/dev/null; then
            kill -TERM "$child_pid" 2>/dev/null || true
            wait "$child_pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
        nft delete table inet "$NFT_TABLE" 2>/dev/null || true
    }
    trap cleanup_daemon INT TERM EXIT

    local -a args=()
    mapfile -t args < "$GENERATED_CONF"

    log_msg "INFO" "Запуск daemon-run со стратегией $(basename "$strategy_file" .conf)"
    "$BIN_NFQWS2" "${args[@]}" > >(tee -a "$LOG_FILE") 2>&1 &
    child_pid=$!
    printf '%s\n' "$child_pid" > "$PID_FILE"

    local rc=0
    wait "$child_pid" || rc=$?
    child_pid=""
    if [[ $rc -ne 0 ]]; then
        err "nfqws2 завершился с кодом $rc"
    fi
    return "$rc"
}

cmd_start() {
    require_root start "$@"
    load_config
    ensure_binary

    if is_systemd_active; then
        die "Сервис $SERVICE_NAME уже запущен через systemd. Используйте: sudo $0 restart (или systemctl restart $SERVICE_NAME)"
    fi

    local existing_pid
    if existing_pid="$(read_pid)"; then
        die "nfqws2 уже запущен (PID $existing_pid). Используйте: sudo $0 restart"
    fi
    if command -v pgrep >/dev/null 2>&1; then
        local orphan_pids
        orphan_pids="$(pgrep -f "^$BIN_NFQWS2 " 2>/dev/null || true)"
        if [[ -n "$orphan_pids" ]]; then
            die "Обнаружен запущенный процесс nfqws2 (PID: ${orphan_pids//$'\n'/, }), занимающий очередь NFQUEUE $QNUM. Выполните: sudo $0 stop"
        fi
    fi

    local strategy_name="$DEFAULT_STRATEGY"
    local arg
    for arg in "$@"; do
        case "$arg" in
            --debug|-d) DEBUG=1 ;;
            *) strategy_name="$arg" ;;
        esac
    done
    local strategy_file
    strategy_file="$(resolve_strategy_file "$strategy_name")"

    render_nfqws_conf "$strategy_file" "$GENERATED_CONF"
    dry_run_conf "$GENERATED_CONF"
    fw_up "$GENERATED_CONF"

    local -a args=()
    mapfile -t args < "$GENERATED_CONF"

    log_msg "INFO" "Запуск nfqws2 в фоне (стратегия: $(basename "$strategy_file" .conf))"
    nohup "$BIN_NFQWS2" "${args[@]}" >> "$LOG_FILE" 2>&1 < /dev/null &
    local pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"

    sleep 0.4
    if ! kill -0 "$pid" 2>/dev/null; then
        rm -f "$PID_FILE"
        fw_down
        err "nfqws2 сразу завершился после старта"
        show_recent_errors
        exit 1
    fi

    ok "Запущено: стратегия $(basename "$strategy_file" .conf) (PID $pid)"
}

cmd_stop() {
    require_root stop
    load_config

    if is_systemd_active; then
        info "Останавливаю systemd-сервис $SERVICE_NAME..."
        systemctl stop "$SERVICE_NAME"
    fi

    local pid
    if pid="$(read_pid)"; then
        info "Останавливаю nfqws2 (PID $pid)..."
        kill -TERM "$pid" 2>/dev/null || true
        local i
        for ((i = 0; i < 20; i++)); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            warn "nfqws2 не завершился по SIGTERM, отправляю SIGKILL"
            kill -KILL "$pid" 2>/dev/null || true
        fi
    else
        # Подстраховка: если остался осиротевший процесс нашего бинарника
        if pkill -TERM -f "^$BIN_NFQWS2 " 2>/dev/null; then
            local i
            for ((i = 0; i < 20; i++)); do
                pgrep -f "^$BIN_NFQWS2 " >/dev/null 2>&1 || break
                sleep 0.1
            done
            pkill -KILL -f "^$BIN_NFQWS2 " 2>/dev/null || true
        fi
    fi

    rm -f "$PID_FILE"
    fw_down
    ok "Остановлено"
}

cmd_restart() {
    require_root restart "$@"
    load_config
    if [[ $# -ge 1 ]]; then
        set_default_strategy "$1"
    fi

    if is_systemd_active; then
        info "Перезапускаю systemd-сервис $SERVICE_NAME..."
        systemctl restart "$SERVICE_NAME"
        ok "Сервис $SERVICE_NAME перезапущен (стратегия: $DEFAULT_STRATEGY)"
    else
        cmd_stop
        cmd_start "$DEFAULT_STRATEGY"
    fi
}

set_default_strategy() {
    local target="$1"
    target="${target%.conf}"
    resolve_strategy_file "$target" >/dev/null

    if [[ -f "$CONFIG_FILE" ]] && grep -qE '^DEFAULT_STRATEGY=' "$CONFIG_FILE"; then
        sed -i -E "s|^DEFAULT_STRATEGY=.*|DEFAULT_STRATEGY=\"$target\"|" "$CONFIG_FILE"
    else
        printf 'DEFAULT_STRATEGY="%s"\n' "$target" >> "$CONFIG_FILE"
    fi
    DEFAULT_STRATEGY="$target"
    log_msg "INFO" "Выбрана стратегия: $target"
}

cmd_strategy() {
    load_config

    local strategies=()
    while IFS= read -r s; do
        strategies+=("$s")
    done < <(list_strategies)

    [[ ${#strategies[@]} -gt 0 ]] || die "В $STRATEGIES_DIR не найдено ни одной стратегии (*.conf)"

    local chosen="${1:-}"
    if [[ -z "$chosen" ]]; then
        printf '%bДоступные стратегии%b (активная отмечена *):\n' "$C_BOLD" "$C_RESET"
        local i=1 s mark
        for s in "${strategies[@]}"; do
            mark=" "
            [[ "$s" == "$DEFAULT_STRATEGY" ]] && mark="*"
            printf '  %2d) %s %s\n' "$i" "$mark" "$s"
            ((i++))
        done

        if [[ ! -t 0 ]]; then
            return 0
        fi

        printf '\nВведите номер или имя стратегии (Enter — отмена): '
        local input=""
        read -r input || true
        [[ -z "$input" ]] && return 0

        if [[ "$input" =~ ^[0-9]+$ ]]; then
            local idx=$((input - 1))
            if (( idx < 0 || idx >= ${#strategies[@]} )); then
                die "Неверный номер стратегии: $input"
            fi
            chosen="${strategies[$idx]}"
        else
            chosen="$input"
        fi
    fi

    local strategy_file
    strategy_file="$(resolve_strategy_file "$chosen")"
    chosen="$(basename "$strategy_file" .conf)"

    local tmp_conf
    tmp_conf="$(mktemp)"
    render_nfqws_conf "$strategy_file" "$tmp_conf"
    if ! dry_run_conf "$tmp_conf"; then
        rm -f "$tmp_conf"
        die "Стратегия '$chosen' не прошла проверку --dry-run, изменения не сохранены"
    fi
    rm -f "$tmp_conf"

    set_default_strategy "$chosen"
    ok "Стратегия переключена на: $chosen"

    if is_systemd_active; then
        if [[ $EUID -eq 0 ]]; then
            info "Перезапускаю $SERVICE_NAME для применения..."
            systemctl restart "$SERVICE_NAME"
            ok "Сервис перезапущен"
        else
            info "Для применения перезапустите сервис: sudo systemctl restart $SERVICE_NAME"
        fi
    elif read_pid >/dev/null 2>&1; then
        if [[ $EUID -eq 0 ]]; then
            cmd_restart "$chosen"
        else
            info "Для применения перезапустите процесс: sudo $0 restart"
        fi
    fi
}

cmd_game() {
    load_config
    local new_mode="${1:-}"
    if [[ -z "$new_mode" ]]; then
        printf 'Текущий режим game_filter: %b%s%b (tcp=%s, udp=%s)\n' \
            "$C_BOLD" "$GAME_MODE" "$C_RESET" "$GAME_TCP_RANGE" "$GAME_UDP_RANGE"
        printf 'Использование: %s game <disabled|all|tcp|udp>\n' "$0"
        return 0
    fi

    case "$new_mode" in
        disabled|all|tcp|udp) ;;
        *) die "Допустимые режимы: disabled, all, tcp, udp" ;;
    esac

    cat > "$GAME_FILTER_FILE" <<EOF
mode=$new_mode
tcp=$GAME_TCP_RANGE
udp=$GAME_UDP_RANGE
EOF
    ok "game_filter установлен в режим: $new_mode (tcp=$GAME_TCP_RANGE, udp=$GAME_UDP_RANGE)"
    info "Если zapret уже запущен, выполните: sudo $0 restart"
}

cmd_test() {
    load_config
    local strategy_name="$DEFAULT_STRATEGY"
    local arg
    for arg in "$@"; do
        case "$arg" in
            --debug|-d) DEBUG=1 ;;
            *) strategy_name="$arg" ;;
        esac
    done
    local strategy_file
    strategy_file="$(resolve_strategy_file "$strategy_name")"

    local tmp_conf
    tmp_conf="$(mktemp)"
    render_nfqws_conf "$strategy_file" "$tmp_conf"

    info "Проверка стратегии '$strategy_name' через nfqws2 --dry-run..."
    if dry_run_conf "$tmp_conf"; then
        local tcp_p udp_p
        tcp_p="$(extract_ports tcp "$tmp_conf")"
        udp_p="$(extract_ports udp "$tmp_conf")"
        ok "Конфиг валиден (TCP: ${tcp_p:-none} | UDP: ${udp_p:-none})"
    else
        rm -f "$tmp_conf"
        exit 1
    fi
    rm -f "$tmp_conf"
}

cmd_status() {
    load_config
    printf '%bZapret Linux Status%b\n' "$C_BOLD" "$C_RESET"
    printf '  Стратегия:   %s\n' "$DEFAULT_STRATEGY"
    printf '  Game filter: %s (tcp=%s, udp=%s)\n' "$GAME_MODE" "$GAME_TCP_RANGE" "$GAME_UDP_RANGE"
    printf '  NFQUEUE:     qnum=%s, fwmark=%s, table=%s\n' "$QNUM" "$FWMARK" "$NFT_TABLE"

    local pid
    if is_systemd_active; then
        printf '  Процесс:     %bactive (systemd: %s)%b\n' "$C_GREEN" "$SERVICE_NAME" "$C_RESET"
    elif pid="$(read_pid)"; then
        printf '  Процесс:     %brunning (PID %s)%b\n' "$C_GREEN" "$pid" "$C_RESET"
    elif pgrep -f "^$BIN_NFQWS2 " >/dev/null 2>&1; then
        printf '  Процесс:     %brunning (без pidfile)%b\n' "$C_YELLOW" "$C_RESET"
    else
        printf '  Процесс:     %bstopped%b\n' "$C_RED" "$C_RESET"
    fi

    if is_systemd_installed; then
        local enabled_state="disabled"
        systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && enabled_state="enabled"
        printf '  Systemd:     установлен (%s)\n' "$enabled_state"
    else
        printf '  Systemd:     не установлен\n'
    fi

    if [[ $EUID -eq 0 ]] && command -v nft >/dev/null 2>&1; then
        if nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
            printf '  nftables:    %bактивна (inet %s)%b\n' "$C_GREEN" "$NFT_TABLE" "$C_RESET"
            nft list table inet "$NFT_TABLE" 2>/dev/null | grep -E 'queue num|packets' | sed 's/^[[:space:]]*/    /'
        else
            printf '  nftables:    %bне активна%b\n' "$C_YELLOW" "$C_RESET"
        fi
    else
        printf '  nftables:    для проверки таблицы нужен sudo\n'
    fi

    if [[ -f "$LOG_FILE" ]]; then
        local errs
        errs="$(grep -E '\[(ERR|WARN)\]|error|fail|unrecognized|cannot' -i "$LOG_FILE" | tail -n 5 || true)"
        if [[ -n "$errs" ]]; then
            printf '\n%bПоследние ошибки/предупреждения (%s):%b\n' "$C_YELLOW" "$LOG_FILE" "$C_RESET"
            printf '%s\n' "$errs"
        fi
    fi
}

cmd_logs() {
    local follow=0
    local lines=50
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f|--follow) follow=1 ;;
            -n)
                shift
                lines="${1:-50}"
                ;;
            *) die "Неизвестный флаг logs: $1" ;;
        esac
        shift
    done

    if is_systemd_installed && command -v journalctl >/dev/null 2>&1 && { is_systemd_active || [[ ! -s "$LOG_FILE" ]]; }; then
        if [[ $follow -eq 1 ]]; then
            exec journalctl -u "$SERVICE_NAME" -n "$lines" -f
        else
            journalctl -u "$SERVICE_NAME" -n "$lines" --no-pager || true
        fi
    fi

    if [[ -f "$LOG_FILE" ]]; then
        if [[ $follow -eq 1 ]]; then
            exec tail -n "$lines" -f "$LOG_FILE"
        else
            tail -n "$lines" "$LOG_FILE"
        fi
    else
        info "Лог-файл пока пуст ($LOG_FILE)"
    fi
}

cmd_install() {
    require_root install
    require_cmd systemctl
    require_cmd nft
    load_config
    ensure_binary
    ensure_user_lists

    [[ -f "$SERVICE_TEMPLATE" ]] || die "Не найден шаблон сервиса: $SERVICE_TEMPLATE"

    local tmp_conf
    tmp_conf="$(mktemp)"
    render_nfqws_conf "$(resolve_strategy_file "$DEFAULT_STRATEGY")" "$tmp_conf"
    dry_run_conf "$tmp_conf"
    rm -f "$tmp_conf"

    sed "s|__BASE_DIR__|$BASE_DIR|g" "$SERVICE_TEMPLATE" > "$SERVICE_DEST"
    chmod 644 "$SERVICE_DEST"
    systemctl daemon-reload
    systemctl enable --now "$SERVICE_NAME"
    ok "Сервис $SERVICE_NAME установлен, включён в автозапуск и запущен (стратегия: $DEFAULT_STRATEGY)"
}

cmd_uninstall() {
    require_root uninstall
    require_cmd systemctl
    load_config

    if systemctl list-unit-files "$SERVICE_NAME" >/dev/null 2>&1; then
        systemctl disable --now "$SERVICE_NAME" 2>/dev/null || true
    fi
    rm -f "$SERVICE_DEST"
    systemctl daemon-reload 2>/dev/null || true
    fw_down
    ok "Сервис $SERVICE_NAME удалён"
}

check_url() {
    local url="$1"
    local timeout="${2:-4}"
    local code
    if code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout "$timeout" --max-time "$timeout" "$url" 2>/dev/null)"; then
        [[ "$code" != "000" ]] && printf '%s' "$code" && return 0
    fi
    return 1
}

cmd_probe() {
    require_cmd curl
    load_config
    info "Проверка доступности YouTube и Discord (таймаут 5с)..."

    local yt_code="" dc_code=""
    if yt_code="$(check_url "https://www.youtube.com/" 5)"; then
        ok "YouTube: доступен (HTTP $yt_code)"
    else
        err "YouTube: недоступен / таймаут TLS"
    fi

    if dc_code="$(check_url "https://discord.com/" 5)"; then
        ok "Discord: доступен (HTTP $dc_code)"
    else
        err "Discord: недоступен / таймаут TLS"
    fi

    if [[ $EUID -eq 0 ]] && command -v nft >/dev/null 2>&1 && nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
        printf '\n%bСчётчики nftables:%b\n' "$C_BOLD" "$C_RESET"
        nft list table inet "$NFT_TABLE" | grep -E 'queue num' | sed 's/^[[:space:]]*/  /'
    fi
}

cmd_find() {
    require_root find
    require_cmd curl
    require_cmd nft
    load_config
    ensure_binary

    if is_systemd_active; then
        die "Остановите systemd-сервис перед подбором: sudo systemctl stop $SERVICE_NAME"
    fi
    if read_pid >/dev/null 2>&1; then
        die "Остановите запущенный процесс перед подбором: sudo $0 stop"
    fi

    local strategies=()
    while IFS= read -r s; do
        strategies+=("$s")
    done < <(list_strategies)

    local working=()
    local partial=()
    local find_pid=""

    cleanup_find() {
        if [[ -n "$find_pid" ]] && kill -0 "$find_pid" 2>/dev/null; then
            kill -TERM "$find_pid" 2>/dev/null || true
            wait "$find_pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
        nft delete table inet "$NFT_TABLE" 2>/dev/null || true
    }
    trap cleanup_find INT TERM HUP EXIT

    info "Начинаю подбор рабочей стратегии (${#strategies[@]} шт.)..."

    local s sfile yt_ok dc_ok
    for s in "${strategies[@]}"; do
        sfile="$(resolve_strategy_file "$s")"
        render_nfqws_conf "$sfile" "$GENERATED_CONF"
        if ! dry_run_conf "$GENERATED_CONF" >/dev/null 2>&1; then
            warn "$s: пропущена (ошибка dry-run)"
            continue
        fi
        if ! fw_up "$GENERATED_CONF"; then
            warn "$s: пропущена (ошибка nftables)"
            continue
        fi

        local -a args=()
        mapfile -t args < "$GENERATED_CONF"
        "$BIN_NFQWS2" "${args[@]}" >> "$LOG_FILE" 2>&1 < /dev/null &
        find_pid=$!
        printf '%s\n' "$find_pid" > "$PID_FILE"
        sleep 0.3

        if ! kill -0 "$find_pid" 2>/dev/null; then
            find_pid=""
            nft delete table inet "$NFT_TABLE" 2>/dev/null || true
            warn "$s: nfqws2 упал при старте"
            continue
        fi

        yt_ok=0
        dc_ok=0
        if check_url "https://www.youtube.com/" 4 >/dev/null; then yt_ok=1; fi
        if check_url "https://discord.com/" 4 >/dev/null; then dc_ok=1; fi

        kill -TERM "$find_pid" 2>/dev/null || true
        wait "$find_pid" 2>/dev/null || true
        find_pid=""
        nft delete table inet "$NFT_TABLE" 2>/dev/null || true

        if [[ $yt_ok -eq 1 && $dc_ok -eq 1 ]]; then
            ok "$s: YouTube OK, Discord OK"
            working+=("$s")
        elif [[ $yt_ok -eq 1 || $dc_ok -eq 1 ]]; then
            warn "$s: частично (YouTube=$yt_ok, Discord=$dc_ok)"
            partial+=("$s")
        else
            printf '  [-] %s: не пробило\n' "$s"
        fi
    done

    trap - INT TERM EXIT

    printf '\n%bИтоги подбора:%b\n' "$C_BOLD" "$C_RESET"
    if [[ ${#working[@]} -gt 0 ]]; then
        printf '  %bПолностью рабочие:%b %s\n' "$C_GREEN" "$C_RESET" "${working[*]}"
        printf '  Для запуска выполните: sudo %s start %s\n' "$0" "${working[0]}"
    else
        printf '  %bПолностью рабочих стратегий через curl не найдено.%b\n' "$C_RED" "$C_RESET"
        [[ ${#partial[@]} -gt 0 ]] && printf '  Частично сработали: %s\n' "${partial[*]}"
        printf '  Проверьте: DISABLE_IPV6=1 в %s, системный DNS/DoH и %s logs\n' "$CONFIG_FILE" "$0"
    fi
}

print_help() {
    load_config
    cat <<EOF
Использование: $(basename "$0") <команда> [аргументы]

Команды:
  start [strategy] [--debug] Запустить в фоне (нужен sudo)
  stop                       Остановить и очистить правила nftables (нужен sudo)
  restart [strategy]         Перезапустить (и при необходимости сменить стратегию)
  status                     Показать статус, счётчики nftables и последние ошибки
  strategy [name]            Выбрать стратегию (интерактивно или по имени)
  game [disabled|all|tcp|udp] Режим GameFilter (сейчас: $GAME_MODE)
  test [strategy]            Проверить стратегию через nfqws2 --dry-run (без root)
  probe                      Проверить доступность YouTube/Discord через curl
  find                       Автоподбор рабочей стратегии по всем *.conf (нужен sudo)
  logs [-f] [-n N]           Показать логи ошибок/работы ($LOG_FILE / journalctl)
  install                    Установить и запустить systemd-сервис (нужен sudo)
  uninstall                  Удалить systemd-сервис (нужен sudo)

Служебные команды (для systemd):
  daemon-run                 Запуск в foreground с автоочисткой nftables
  fw-up / fw-down            Применить / удалить правила nftables

Текущая стратегия: $DEFAULT_STRATEGY
EOF
}

main() {
    local cmd="${1:-help}"
    shift || true

    case "$cmd" in
        start)      cmd_start "$@" ;;
        stop)       cmd_stop ;;
        restart)    cmd_restart "$@" ;;
        status)     cmd_status ;;
        strategy)   cmd_strategy "$@" ;;
        game)       cmd_game "$@" ;;
        test)       cmd_test "$@" ;;
        probe)      cmd_probe ;;
        find)       cmd_find ;;
        logs)       cmd_logs "$@" ;;
        install)    cmd_install ;;
        uninstall)  cmd_uninstall ;;
        daemon-run) cmd_daemon_run ;;
        fw-up)      load_config; fw_up "$@" ;;
        fw-down)    load_config; fw_down ;;
        help|-h|--help) print_help ;;
        *)
            err "Неизвестная команда: $cmd"
            print_help >&2
            exit 1
            ;;
    esac
}

main "$@"
