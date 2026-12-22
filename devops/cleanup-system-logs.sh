#!/usr/bin/env bash
# Managed by cleanup-system-logs.sh

set -Eeuo pipefail

readonly LOG_DIR="/var/log"
readonly CONFIG_FILE="/etc/cleanup-system-logs.conf"
readonly LOCK_FILE="/run/cleanup-system-logs.lock"
MODE=clean
TEMP_FILE=""
readonly DEFAULT_DAYS=30
readonly DEFAULT_MAX_SIZE="5G"

DAYS=${DEFAULT_DAYS}
MAX_SIZE=${DEFAULT_MAX_SIZE}
DRY_RUN=false
ROTATE_INTERVAL=daily

log() {
    printf '[cleanup-system-logs] %s\n' "$*"
}

warn() {
    printf '[cleanup-system-logs] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[cleanup-system-logs] ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
清理并轮转系统日志。未配置时保留 30 天，/var/log 容量上限为 5G。

用法：
  cleanup-system-logs.sh [选项]

选项：
      --set-defaults    保存指定的天数、容量或轮转周期到 /etc/cleanup-system-logs.conf，不执行清理
      --show-defaults   显示当前默认值，不执行清理
  -d, --days DAYS       日志保留天数（不加 --set-defaults 时仅本次有效）
  -s, --max-size SIZE   /var/log 大小上限（不加 --set-defaults 时仅本次有效）
      --rotate-interval daily|weekly|monthly  默认 daily；加 --set-defaults 持久化
      --install-timer   从本地脚本安装或更新每天 03:00 执行的 systemd 定时器
      --disable-timer   停用定时器，保留配置
  -n, --dry-run         只显示将执行的操作，不修改文件
  -h, --help            显示帮助

SIZE 支持纯字节数，或 K、M、G、T 单位（也接受 KB、MiB、GB 等写法）。

示例：
  sudo ./cleanup-system-logs.sh --set-defaults --days 7 --max-size 2G
  sudo ./cleanup-system-logs.sh --set-defaults --rotate-interval weekly
  sudo ./cleanup-system-logs.sh --install-timer
  ./cleanup-system-logs.sh --show-defaults
  sudo ./cleanup-system-logs.sh
  sudo ./cleanup-system-logs.sh --days 7 --max-size 2G
  sudo ./cleanup-system-logs.sh --dry-run --days 14 --max-size 512M

处理范围：
  - systemd journal：先轮转，再按时间和大小执行 vacuum
  - 普通日志：调用 logrotate，并清理过期或超出总量限制的轮转归档
  - 不会直接删除或截断正在写入的活跃日志
EOF
}

load_defaults() {
    local line
    [[ ! -L $CONFIG_FILE ]] || die "拒绝符号链接：$CONFIG_FILE"
    [[ -e $CONFIG_FILE ]] || return 0
    [[ -f $CONFIG_FILE && -r $CONFIG_FILE ]] || die "配置文件不可读：$CONFIG_FILE"
    # 仅解析数据，禁止将配置作为 shell 代码执行。
    while IFS= read -r line || [[ -n $line ]]; do
        case $line in
            ROTATE_INTERVAL=*) ROTATE_INTERVAL=${line#*=} ;;
            DAYS=*) DAYS=${line#*=} ;;
            MAX_SIZE=*) MAX_SIZE=${line#*=} ;;
            *) die "配置格式错误：$CONFIG_FILE" ;;
        esac
    done < "$CONFIG_FILE"
}

print_defaults() {
    printf 'DAYS=%s\nMAX_SIZE=%s\nROTATE_INTERVAL=%s\n' "$DAYS" "$MAX_SIZE" "$ROTATE_INTERVAL"
}

save_defaults() {
    TEMP_FILE=$(mktemp "$CONFIG_FILE.tmp.XXXXXXXX")
    print_defaults > "$TEMP_FILE"
    chmod 0644 "$TEMP_FILE"
    if [[ -f $CONFIG_FILE ]] && cmp -s "$TEMP_FILE" "$CONFIG_FILE"; then
        log "默认值未变化"
    else
        mv -T -- "$TEMP_FILE" "$CONFIG_FILE"
        TEMP_FILE=""
        log "已保存至 ${CONFIG_FILE}，未执行清理"
    fi
    print_defaults
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --set-defaults|--show-defaults|--install-timer|--disable-timer)
                [[ $MODE == clean ]] || die "只能指定一种管理操作"
                MODE=${1#--}
                shift
                ;;
            --rotate-interval)
                (( $# >= 2 )) || die "$1 缺少参数"
                CLI_INTERVAL=$2
                shift 2
                ;;
            --rotate-interval=*)
                CLI_INTERVAL=${1#*=}
                shift
                ;;
            -d|--days)
                (( $# >= 2 )) || die "$1 缺少参数"
                CLI_DAYS=$2
                shift 2
                ;;
            --days=*)
                CLI_DAYS=${1#*=}
                shift
                ;;
            -s|--max-size)
                (( $# >= 2 )) || die "$1 缺少参数"
                CLI_SIZE=$2
                shift 2
                ;;
            --max-size=*)
                CLI_SIZE=${1#*=}
                shift
                ;;
            -n|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --)
                shift
                (( $# == 0 )) || die "不支持位置参数：$*"
                ;;
            *)
                die "未知参数：$1（使用 --help 查看帮助）"
                ;;
        esac
    done
}

validate_args() {
    case $ROTATE_INTERVAL in
        daily|weekly|monthly) ;;
        *) die "轮转周期必须为 daily、weekly 或 monthly" ;;
    esac
    [[ ${DAYS} =~ ^[1-9][0-9]*$ ]] || die "DAYS 必须是正整数：${DAYS}"
    (( ${#DAYS} <= 5 && DAYS <= 36500 )) || die "DAYS 数值过大：${DAYS}"
    [[ ${MAX_SIZE} =~ ^[0-9]+([KkMmGgTt]([Ii]?[Bb])?)?$ ]] || \
        die "SIZE 格式无效：${MAX_SIZE}"
}

size_to_bytes() {
    local value

    value=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')
    value=${value%IB}
    value=${value%B}
    command -v numfmt >/dev/null 2>&1 || die "缺少 numfmt，请安装 coreutils"
    numfmt --from=iec "${value}"
}

human_size() {
    numfmt --to=iec-i --suffix=B "$1"
}

require_environment() {
    [[ -d ${LOG_DIR} ]] || die "日志目录不存在：${LOG_DIR}"
    command -v find >/dev/null 2>&1 || die "缺少 find 命令"
    command -v sort >/dev/null 2>&1 || die "缺少 sort 命令"
    command -v du >/dev/null 2>&1 || die "缺少 du 命令"
}

is_rotated_log() {
    local file=$1
    local name=${file##*/}

    [[ ${name} == *.gz || ${name} == *.xz || ${name} == *.zst || \
       ${name} == *.bz2 || ${name} == *.old || ${name} == *.journal~ || \
       ${name} =~ \.[0-9]+(\.(gz|xz|zst|bz2))?$ ]]
}

readonly UNIT_DIR=/etc/systemd/system
readonly TIMER=cleanup-system-logs.timer
readonly SERVICE=cleanup-system-logs.service
readonly PROGRAM=/usr/local/sbin/cleanup-system-logs.sh
readonly STATE_DIR=/var/lib/cleanup-system-logs
readonly ROTATE_CONF=/etc/logrotate.conf
TX=""
COMMITTED=false
WAS_ACTIVE=false
WAS_ENABLED=false

cleanup() {
    local rc=$? path name
    trap - EXIT INT TERM
    set +e
    if [[ -n $TX && -d $TX ]]; then
        if ! $COMMITTED; then
            if [[ -f $TX/activating ]]; then
                if ! $WAS_ACTIVE; then systemctl stop "$TIMER"; fi
                if ! $WAS_ENABLED; then systemctl disable "$TIMER"; fi
            fi
            for path in "$PROGRAM" "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$TIMER"; do
                name=${path##*/}
                if [[ -f $TX/$name.old ]]; then
                    cp -p -- "$TX/$name.old" "$path" || warn "恢复失败：$path"
                elif [[ -f $TX/$name.new ]]; then
                    rm -f -- "$path"
                fi
            done
            systemctl daemon-reload
            if $WAS_ACTIVE; then systemctl restart "$TIMER"; fi
        fi
        rm -rf -- "$TX"
    fi
    if [[ -n $TEMP_FILE ]]; then rm -f -- "$TEMP_FILE"; fi
    exit "$rc"
}

publish_file() {
    local src=$1 dest=$2 mode=$3 name=${2##*/}
    [[ ! -L $dest ]] || die "拒绝覆盖符号链接：$dest"
    if [[ -e $dest ]]; then
        [[ -f $dest ]] && grep -Fxq '# Managed by cleanup-system-logs.sh' "$dest" ||
            die "拒绝覆盖非本脚本管理的文件：$dest"
        if cmp -s "$src" "$dest"; then return; fi
        cp -p -- "$dest" "$TX/$name.old"
    else
        touch "$TX/$name.new"
    fi
    TEMP_FILE=$(mktemp "$dest.tmp.XXXXXXXX")
    install -m "$mode" "$src" "$TEMP_FILE"
    mv -T -- "$TEMP_FILE" "$dest"
    TEMP_FILE=""
}

manage_timer() {
    local script=${BASH_SOURCE[0]:-}
    command -v systemctl >/dev/null || die "需要 systemd"
    if [[ $MODE == disable-timer ]]; then
        if [[ ! -e $UNIT_DIR/$TIMER ]]; then log "定时器未安装"; return; fi
        grep -Fxq '# Managed by cleanup-system-logs.sh' "$UNIT_DIR/$TIMER" || die "非本脚本管理的定时器"
        systemctl disable --now "$TIMER"
        log "已停用定时器，保留脚本、配置和轮转记录"
        return
    fi
    [[ -f $script ]] || die "安装定时器请先将脚本下载到本地，再执行 --install-timer"
    bash -n "$script"
    mkdir -p "${PROGRAM%/*}"
    systemctl is-active --quiet "$TIMER" && WAS_ACTIVE=true
    systemctl is-enabled --quiet "$TIMER" && WAS_ENABLED=true
    TX=$(mktemp -d /run/cleanup-system-logs.XXXXXXXX)
    cat > "$TX/$SERVICE" <<UNIT
# Managed by cleanup-system-logs.sh
[Unit]
Description=Rotate and clean system logs
After=logrotate.service

[Service]
Type=oneshot
ExecStart=/bin/bash $PROGRAM
UNIT
    cat > "$TX/$TIMER" <<UNIT
# Managed by cleanup-system-logs.sh
[Unit]
Description=Daily system log cleanup

[Timer]
OnCalendar=*-*-* 03:00:00
Persistent=true

[Install]
WantedBy=timers.target
UNIT
    if command -v systemd-analyze >/dev/null; then
        systemd-analyze verify "$TX/$SERVICE" "$TX/$TIMER"
    fi
    publish_file "$script" "$PROGRAM" 0755
    publish_file "$TX/$SERVICE" "$UNIT_DIR/$SERVICE" 0644
    publish_file "$TX/$TIMER" "$UNIT_DIR/$TIMER" 0644
    systemctl daemon-reload
    touch "$TX/activating"
    systemctl enable --now "$TIMER"
    if $WAS_ACTIVE && [[ -f $TX/$TIMER.old ]]; then systemctl restart "$TIMER"; fi
    systemctl is-active --quiet "$TIMER"
    systemctl is-enabled --quiet "$TIMER"
    COMMITTED=true
    log "已启用 ${TIMER}，每天本地时间 03:00 清理"
}

# Compare calendar periods, including the ISO week-year at New Year.
rotation_due() {
    local stamp="$STATE_DIR/$1" format last
    [[ -f $stamp ]] || return 0
    case $ROTATE_INTERVAL in
        daily) format=+%F ;;
        weekly) format=+%G-%V ;;
        monthly) format=+%Y-%m ;;
    esac
    last=$(date -r "$stamp" "$format") || die "无法读取轮转时间"
    [[ $last != "$(date "$format")" ]]
}

rotate_logs() {
    local force=$1
    local -a args=()
    if ! command -v logrotate >/dev/null || [[ ! -f $ROTATE_CONF ]]; then
        warn "缺少 logrotate 或配置，跳过普通日志轮转"
        return
    fi
    if [[ $force == true ]]; then
        args+=(-f)
    elif ! rotation_due logrotate; then
        log "当前周期已检查普通日志轮转"
        return
    fi
    if $DRY_RUN; then
        log "[dry-run] logrotate 默认周期 ${ROTATE_INTERVAL}，强制轮转 $force"
        return
    fi
    # Override global frequency only. Keep includes, per-service rules and shared state.
    TEMP_FILE=$(mktemp /run/cleanup-logrotate.XXXXXXXX)
    awk -v interval="$ROTATE_INTERVAL" '
        BEGIN { print interval }
        /^[[:space:]]*[^#]*\{[[:space:]]*$/ { block=1 }
        /^[[:space:]]*\}/ { block=0 }
        !block && /^[[:space:]]*(hourly|daily|weekly|monthly|yearly)([[:space:]]|$)/ { next }
        { print }
    ' "$ROTATE_CONF" > "$TEMP_FILE"
    args+=("$TEMP_FILE")
    if logrotate "${args[@]}"; then
        touch "$STATE_DIR/logrotate"
    else
        warn "logrotate 返回错误，将继续清理已有轮转日志"
    fi
    rm -f -- "$TEMP_FILE"
    TEMP_FILE=""
}

vacuum_journal() {
    local rotate=false
    if rotation_due journal; then rotate=true; fi
    command -v journalctl >/dev/null 2>&1 || {
        warn "未找到 journalctl，跳过 systemd journal 清理"
        return
    }

    if [[ ${DRY_RUN} == true ]]; then
        if $rotate; then log "[dry-run] 将执行：journalctl --rotate"; fi
        log "[dry-run] 将执行：journalctl --vacuum-time=${DAYS}d"
        log "[dry-run] 将执行：journalctl --vacuum-size=${MAX_SIZE}"
        return
    fi

    log "轮转并清理 systemd journal..."
    if $rotate; then
        journalctl --rotate
        touch "$STATE_DIR/journal"
    fi
    journalctl --vacuum-time="${DAYS}d"
    journalctl --vacuum-size="${MAX_SIZE}"
}

remove_file() {
    local file=$1
    local reason=$2

    if [[ ${DRY_RUN} == true ]]; then
        log "[dry-run] ${reason}：${file}"
    else
        rm -f -- "${file}"
        log "${reason}：${file}"
    fi
}

remove_expired_archives() {
    local file
    local removed=0

    log "查找超过 ${DAYS} 天的轮转日志..."
    while IFS= read -r -d '' file; do
        is_rotated_log "${file}" || continue
        remove_file "${file}" "删除过期轮转日志"
        (( removed += 1 ))
    done < <(find "${LOG_DIR}" -xdev -type f -mmin "+$((DAYS * 1440))" -print0)

    log "过期轮转日志处理数量：${removed}"
}

directory_size() {
    du -sb "${LOG_DIR}" | awk '{print $1}'
}

enforce_size_limit() {
    local max_bytes=$1
    local current_bytes record metadata file file_bytes
    local removed=0

    current_bytes=$(directory_size)
    log "${LOG_DIR} 当前大小：$(human_size "${current_bytes}")，上限：$(human_size "${max_bytes}")"
    (( current_bytes > max_bytes )) || return 0

    while IFS= read -r -d '' record; do
        (( current_bytes > max_bytes )) || break

        metadata=${record#* }
        file_bytes=${metadata%% *}
        file=${metadata#* }
        [[ -f ${file} ]] || continue
        is_rotated_log "${file}" || continue

        remove_file "${file}" "按容量删除最旧轮转日志"
        (( current_bytes = current_bytes > file_bytes ? current_bytes - file_bytes : 0 ))
        (( removed += 1 ))
    done < <(find "${LOG_DIR}" -xdev -type f -printf '%T@ %s %p\0' | sort -z -n)

    if [[ ${DRY_RUN} == false ]]; then
        current_bytes=$(directory_size)
    fi
    if (( current_bytes > max_bytes )); then
        warn "轮转归档清理后仍有 $(human_size "${current_bytes}")；活跃日志不会被强制截断"
        return 2
    fi

    log "容量限制处理数量：${removed}，预计/当前大小：$(human_size "${current_bytes}")"
}

main() {
    local max_bytes
    local before_bytes after_bytes
    local force_rotation=false

    unset CLI_DAYS CLI_SIZE CLI_INTERVAL
    parse_args "$@"
    if [[ $MODE != clean ]]; then
        [[ $DRY_RUN == false ]] || die "管理操作不能与 --dry-run 同用"
        if [[ $MODE == set-defaults ]]; then
            [[ ${CLI_DAYS+set} || ${CLI_SIZE+set} || ${CLI_INTERVAL+set} ]] ||
                die "请指定 --days、--max-size 或 --rotate-interval"
        elif [[ ${CLI_DAYS+set} || ${CLI_SIZE+set} || ${CLI_INTERVAL+set} ]]; then
            die "请使用 --set-defaults 单独保存清理参数"
        fi
    fi
    if [[ $MODE != show-defaults && $DRY_RUN == false ]]; then
        (( EUID == 0 )) || die "请使用 root 运行"
        exec 9>>"$LOCK_FILE"
        flock -w 30 9 || die "另一个清理或配置任务正在运行"
    fi
    if [[ $MODE == disable-timer ]]; then manage_timer; return; fi
    load_defaults
    DAYS=${CLI_DAYS-$DAYS}
    MAX_SIZE=${CLI_SIZE-$MAX_SIZE}
    ROTATE_INTERVAL=${CLI_INTERVAL-$ROTATE_INTERVAL}
    validate_args
    max_bytes=$(size_to_bytes "${MAX_SIZE}")
    [[ $max_bytes =~ ^[1-9][0-9]*$ ]] && (( ${#max_bytes} < 19 || (${#max_bytes} == 19 && max_bytes > 0) )) ||
        die "SIZE 必须大于 0 且在支持的范围内"
    case $MODE in
        set-defaults) save_defaults; return ;;
        show-defaults) print_defaults; return ;;
    esac
    require_environment "$@"

    if [[ $MODE == install-timer ]]; then manage_timer; return; fi
    if ! $DRY_RUN; then mkdir -p "$STATE_DIR"; fi
    before_bytes=$(directory_size)
    log "开始清理：轮转周期 ${ROTATE_INTERVAL}，保留 ${DAYS} 天，总量上限 ${MAX_SIZE}，当前 $(human_size "${before_bytes}")"
    if (( before_bytes > max_bytes )); then
        force_rotation=true
        log "日志总量已超过上限，将强制轮转后按最旧优先清理"
    fi

    rotate_logs "${force_rotation}"
    vacuum_journal
    remove_expired_archives
    enforce_size_limit "${max_bytes}"

    after_bytes=$(directory_size)
    if [[ ${DRY_RUN} == true ]]; then
        log "dry-run 完成，未修改文件"
    else
        log "清理完成：$(human_size "${before_bytes}") -> $(human_size "${after_bytes}")"
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
main "$@"
