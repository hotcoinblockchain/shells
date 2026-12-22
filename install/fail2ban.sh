#!/usr/bin/env bash

set -Eeuo pipefail

CONF_FILE="${CONF_FILE:-/etc/fail2ban/jail.d/99-hotcoin-sshd.local}"
TEMP_FILE=""
BACKUP_FILE=""
HAD_CONFIG=false
CONFIG_CHANGED=false
OS_FAMILY=""
PACKAGE_MANAGER=""
ANOLIS=false
BACKEND=systemd

log() {
    printf '[fail2ban.sh] %s\n' "$*"
}

die() {
    printf '[fail2ban.sh] ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    local rc=$? cmd
    trap - EXIT
    if (( rc != 0 )); then
        if $CONFIG_CHANGED; then rollback_config; fi
        if $SOURCE_PENDING; then
            systemctl disable --now fail2ban.service >/dev/null 2>&1 || true
            rm -f -- "$UNIT"
            for cmd in fail2ban-client fail2ban-server fail2ban-regex; do
                if [[ $(readlink "/usr/local/bin/$cmd" || true) == "$PREFIX/bin/$cmd" ]]; then
                    rm -f -- "/usr/local/bin/$cmd"
                fi
            done
            rm -rf -- "$PREFIX"
            systemctl daemon-reload || true
        fi
    fi
    if [[ $WORK == /var/tmp/fail2ban.???????? ]]; then rm -rf -- "$WORK"; fi
    [[ -z ${TEMP_FILE} || ! -f ${TEMP_FILE} ]] || rm -f -- "${TEMP_FILE}"
    [[ -z ${BACKUP_FILE} || ! -f ${BACKUP_FILE} ]] || rm -f -- "${BACKUP_FILE}"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

require_root() {
    [[ ${EUID} -eq 0 ]] || die "请使用 root 执行"
}

# Use ID_LIKE as well as ID: Alibaba Cloud Linux commonly uses ID=alinux.
detect_system() {
    [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release，无法识别系统"
    local ID="" ID_LIKE="" PRETTY_NAME="" VERSION_ID=""
    # shellcheck source=/dev/null
    . /etc/os-release
    case " ${ID} ${ID_LIKE} " in
        *" anolis "*|*" anolisos "*|*" alinux "*|*" aliyun "*) ANOLIS=true ;;
    esac
    case " ${ID} ${ID_LIKE} " in
        *" debian "*|*" ubuntu "*)
            OS_FAMILY=debian
            PACKAGE_MANAGER=apt-get
            command -v dpkg-query >/dev/null 2>&1 || die "缺少 dpkg-query 命令"
            ;;
        *" rhel "*|*" centos "*|*" fedora "*|*" rocky "*|*" almalinux "*|*" ol "*|*" anolis "*|*" anolisos "*|*" alinux "*|*" aliyun "*)
            OS_FAMILY=rhel
            if command -v dnf >/dev/null 2>&1; then
                PACKAGE_MANAGER=dnf
            elif command -v yum >/dev/null 2>&1; then
                PACKAGE_MANAGER=yum
            else
                die "Red Hat 系统缺少 dnf 或 yum"
            fi
            command -v rpm >/dev/null 2>&1 || die "缺少 rpm 命令"
            ;;
        *) die "暂不支持此系统：${PRETTY_NAME:-${ID:-unknown}}" ;;
    esac
    command -v "${PACKAGE_MANAGER}" >/dev/null 2>&1 || die "缺少 ${PACKAGE_MANAGER} 命令"
    command -v systemctl >/dev/null 2>&1 || die "需要 systemd（systemctl）"
    log "检测到系统：${PRETTY_NAME:-${ID}} ${VERSION_ID}，使用 ${PACKAGE_MANAGER}"
}

diagnose() {
    if [[ $OS_FAMILY == debian ]]; then
        apt-cache policy fail2ban
        return
    fi
    "$PACKAGE_MANAGER" repolist
    "$PACKAGE_MANAGER" list --showduplicates 'fail2ban*' python3-systemd
}

readonly RELEASE_KEY=8738559E26F671DF9E2C6D9E683BF1BEBD0A882C
PREFIX=""
readonly UNIT=/etc/systemd/system/fail2ban.service
WORK=""
SOURCE_PENDING=false
INSTALL_ONLY=false
ACTION=""
PYTHON=/usr/bin/python3
export PATH="/usr/local/sbin:/usr/local/bin:$PATH"

has_journal() {
    "$PYTHON" -c 'from systemd import journal' >/dev/null 2>&1
}

has_server() {
    command -v fail2ban-client >/dev/null && command -v fail2ban-server >/dev/null &&
        systemctl cat fail2ban.service >/dev/null 2>&1
}

fetch_release_file() {
    curl -q -fsSL --retry 3 --connect-timeout 15 --max-time 180 \
        --proto '=https' --proto-redir '=https' "$1" -o "$2"
}

latest_release() {
    /usr/bin/python3 - "$1" <<'PYTHON'
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    release = json.load(stream)
tag = release["tag_name"]
if release["draft"] or release["prerelease"] or not re.fullmatch(r"v?[0-9]+(?:\.[0-9]+){2,3}", tag):
    sys.exit("拒绝非正式版本或无效的 Release 标签")
print(tag)
PYTHON
}

verify_release() {
    local home="$WORK/gnupg"
    mkdir -m 0700 "$home"
    gpg --batch --homedir "$home" --dearmor -o "$home/release.gpg" "$WORK/key.asc"
    gpg --batch --homedir "$home" --no-default-keyring --keyring "$home/release.gpg" --status-fd 1 --verify "$WORK/src.asc" "$WORK/src.tgz" > "$WORK/status" ||
        die "Fail2Ban 源码签名无效"
    grep -Fq "[GNUPG:] VALIDSIG $RELEASE_KEY " "$WORK/status" ||
        die "Fail2Ban 发布密钥指纹不匹配"
}

install_source() {
    local src bin cmd site tag version
    for cmd in "$UNIT" /usr/local/bin/fail2ban-{client,server,regex}; do
        [[ ! -e $cmd && ! -L $cmd ]] || die "拒绝覆盖现有安装：$cmd"
    done
    if command -v fail2ban-client >/dev/null || command -v fail2ban-server >/dev/null ||
        systemctl cat fail2ban.service >/dev/null 2>&1; then
        die "检测到不完整的 Fail2Ban 安装，请先修复，避免混用 RPM 和源码"
    fi
    for cmd in curl tar gzip python3; do
        command -v "$cmd" >/dev/null || "$PACKAGE_MANAGER" -y install "$cmd"
    done
    /usr/bin/python3 -c 'import venv, sqlite3, sys; sys.exit(sys.version_info < (3, 8))' ||
        die "源码安装需要系统 Python 3.8+、venv 和 sqlite3"
    WORK=$(mktemp -d /var/tmp/fail2ban.XXXXXXXX)
    command -v gpg >/dev/null || "$PACKAGE_MANAGER" -y install gnupg2
    fetch_release_file https://api.github.com/repos/fail2ban/fail2ban/releases/latest "$WORK/release.json"
    tag=$(latest_release "$WORK/release.json")
    version=${tag#v}
    PREFIX="/opt/fail2ban-$version"
    [[ ! -e $PREFIX && ! -L $PREFIX ]] || die "拒绝覆盖现有安装：$PREFIX"
    log "下载并验证 Fail2Ban 最新正式版 $tag"
    fetch_release_file "https://codeload.github.com/fail2ban/fail2ban/tar.gz/refs/tags/$tag" "$WORK/src.tgz"
    fetch_release_file "https://github.com/fail2ban/fail2ban/releases/download/$tag/$tag.tar.gz.asc" "$WORK/src.asc"
    fetch_release_file "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$RELEASE_KEY" "$WORK/key.asc"
    verify_release
    tar -xzf "$WORK/src.tgz" --no-same-owner -C "$WORK"
    src="$WORK/fail2ban-$version"
    bin="$PREFIX/bin"
    mkdir -p /opt /usr/local/bin
    mkdir "$PREFIX"
    SOURCE_PENDING=true
    /usr/bin/python3 -m venv --without-pip --system-site-packages "$PREFIX"
    PYTHON="$bin/python3"
    site=$("$PYTHON" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
    [[ $site == "$PREFIX/"* ]] || die "虚拟环境路径异常"
    cp -R "$src/fail2ban" "$site/"
    for cmd in fail2ban-client fail2ban-server fail2ban-regex; do
        sed "1s|^.*$|#!$PYTHON|" "$src/bin/$cmd" > "$bin/$cmd"
        chmod 0755 "$bin/$cmd"
    done
    [[ $("$bin/fail2ban-client" -V) == "$version" ]] || die "源码版本与 Release 不一致"
    sed 's/^before = paths-debian.conf$/before = paths-fedora.conf/' "$src/config/jail.conf" > "$WORK/jail.conf"
    mv "$WORK/jail.conf" "$src/config/jail.conf"
    tar -C "$src/config" -cf - . | tar --skip-old-files -C /etc/fail2ban -xf -
    sed "s|@BINDIR@|$bin|g" "$src/files/fail2ban.service.in" > "$PREFIX/fail2ban.service"
    for cmd in fail2ban-client fail2ban-server fail2ban-regex; do
        ln -s "$bin/$cmd" "/usr/local/bin/$cmd"
    done
    install -m 0644 "$PREFIX/fail2ban.service" "$UNIT"
    if command -v restorecon >/dev/null; then restorecon -R "$PREFIX" "$UNIT" /etc/fail2ban; fi
    systemctl daemon-reload
    has_server || die "未能加载 Fail2Ban 服务"
}

install_anolis() {
    local pkg
    if ! has_server; then
        for pkg in fail2ban fail2ban-server; do
            if "$PACKAGE_MANAGER" -y install "$pkg" && has_server; then break; fi
            log "$pkg 未安装成功，尝试其他安装方式"
        done
        has_server || install_source
    fi
    local client
    client=$(readlink -f /usr/local/bin/fail2ban-client 2>/dev/null || true)
    if [[ $client =~ ^/opt/fail2ban-[0-9.]+/bin/fail2ban-client$ ]]; then
        PYTHON="${client%/*}/python3"
    fi
    if ! has_journal; then
        "$PACKAGE_MANAGER" -y install python3-systemd || log "未能安装 python3-systemd"
        if ! has_journal && [[ $PYTHON == /usr/bin/python3 ]]; then
            "$PACKAGE_MANAGER" -y install fail2ban-systemd || log "未能安装 fail2ban-systemd"
        fi
    fi
    if ! has_journal; then
        [[ -f /var/log/secure && -r /var/log/secure ]] &&
            systemctl is-active --quiet rsyslog.service ||
            die "缺少 Python systemd 日志绑定，且没有可用的 rsyslog /var/log/secure"
        BACKEND=polling
        log "使用文件后端，请确认 SSH 日志持续写入 /var/log/secure"
    fi
    if systemctl is-active --quiet firewalld.service && command -v firewall-cmd >/dev/null &&
        [[ -f /etc/fail2ban/action.d/firewallcmd-rich-rules.conf ]]; then
        ACTION=firewallcmd-rich-rules
    else
        command -v nft >/dev/null || "$PACKAGE_MANAGER" -y install nftables
        command -v nft >/dev/null || die "缺少 nft 命令"
        if [[ -f /etc/fail2ban/action.d/nftables.conf ]]; then
            ACTION=nftables
        elif [[ -f /etc/fail2ban/action.d/nftables-multiport.conf ]]; then
            ACTION=nftables-multiport
        else
            die "缺少 Fail2Ban nftables 动作配置"
        fi
    fi
    log "日志后端 $BACKEND，封禁动作 $ACTION"
}

install_package() {
    if [[ ${OS_FAMILY} == debian ]]; then
        if dpkg-query -W -f='${db:Status-Abbrev}' fail2ban 2>/dev/null | grep -q '^ii'; then
            log "fail2ban 已安装，跳过 apt 安装"
            return
        fi
        log "安装 fail2ban..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y fail2ban
    elif [[ $ANOLIS == true ]]; then
        install_anolis
    else
        if rpm -q fail2ban fail2ban-systemd >/dev/null 2>&1; then
            log "fail2ban 及 systemd 后端已安装，跳过 RPM 安装"
            return
        fi
        # Prefer configured vendor repositories, including Alibaba Cloud mirrors.
        # Never infer an EPEL release from Alibaba Cloud Linux's VERSION_ID.
        if ! "${PACKAGE_MANAGER}" -y install fail2ban fail2ban-systemd; then
            log "当前仓库安装失败，尝试安装系统提供的 epel-release 后重试"
            "${PACKAGE_MANAGER}" -y install epel-release ||
                die "无法安装 epel-release，请先配置适用于本系统的 EPEL/扩展仓库（RHEL 可能还需启用 CodeReady Builder）"
            "${PACKAGE_MANAGER}" -y install fail2ban fail2ban-systemd ||
                die "安装 fail2ban 失败，请检查系统仓库、扩展仓库依赖及网络；CentOS 旧版可能需要有效的归档源"
        fi
    fi
}

build_config() {
    mkdir -p "$(dirname "${CONF_FILE}")"
    TEMP_FILE=$(mktemp "${CONF_FILE}.tmp.XXXXXX")
    cat > "${TEMP_FILE}" <<'EOF'
# Managed by hotcoinblockchain/shells install/fail2ban.sh
[sshd]
enabled = true
bantime = 1h
findtime = 10m
maxretry = 5
EOF
    if [[ ${OS_FAMILY} == rhel ]]; then
        # Read sshd journal entries even when rsyslog does not create /var/log/secure.
        if [[ $BACKEND == polling ]]; then
            printf 'backend = polling\nlogpath = /var/log/secure\n'
        else
            printf 'backend = systemd\n'
        fi >> "${TEMP_FILE}"
    fi
    if [[ -n $ACTION ]]; then printf 'banaction = %s\n' "$ACTION" >> "$TEMP_FILE"; fi
    chmod 0644 "${TEMP_FILE}"
}

install_config() {
    if [[ -f ${CONF_FILE} ]] && cmp -s "${CONF_FILE}" "${TEMP_FILE}"; then
        log "配置已经符合要求，无需修改：${CONF_FILE}"
        return
    fi

    if [[ -f ${CONF_FILE} ]]; then
        BACKUP_FILE=$(mktemp "${CONF_FILE}.backup.XXXXXX")
        cp -a "${CONF_FILE}" "${BACKUP_FILE}"
        HAD_CONFIG=true
    fi

    mv -f -- "${TEMP_FILE}" "${CONF_FILE}"
    TEMP_FILE=""
    CONFIG_CHANGED=true
    log "配置已原子更新：${CONF_FILE}"
}

rollback_config() {
    [[ ${CONFIG_CHANGED} == true ]] || return

    if [[ ${HAD_CONFIG} == true ]]; then
        mv -f -- "${BACKUP_FILE}" "${CONF_FILE}"
        BACKUP_FILE=""
    else
        rm -f -- "${CONF_FILE}"
    fi
    CONFIG_CHANGED=false
    log "已恢复原 fail2ban 配置"
}

apply_config() {
    fail2ban-client -t || die "fail2ban 配置校验失败"
    if [[ ${CONFIG_CHANGED} == true ]]; then
        if ! systemctl restart fail2ban.service; then
            rollback_config
            systemctl restart fail2ban.service || true
            die "fail2ban 重启失败，已经回滚配置"
        fi
        log "fail2ban 配置校验及重启成功"
    else
        systemctl start fail2ban.service
    fi

    systemctl is-active --quiet fail2ban.service || die "fail2ban 服务未正常运行"
}

main() {
    if [[ ${1:-} == --check ]]; then
        detect_system
        diagnose
        return
    fi
    case ${1:-} in
        --install-only) INSTALL_ONLY=true ;;
        "") ;;
        *) die "用法：fail2ban.sh [--check|--install-only]" ;;
    esac
    require_root
    umask 022
    command -v flock >/dev/null 2>&1 || die "缺少 flock 命令"
    detect_system

    mkdir -p "$(dirname "${CONF_FILE}")"
    exec 9>"${CONF_FILE}.lock"
    flock -n 9 || die "已有另一个 fail2ban 配置进程正在运行"

    install_package
    build_config
    install_config
    if $INSTALL_ONLY; then
        fail2ban-client -t
        log "已安装并校验配置，服务状态交由迁移脚本处理"
        return
    fi
    apply_config
    local attempt
    for attempt in {1..10}; do
        if fail2ban-client status sshd >/dev/null 2>&1; then
            systemctl enable fail2ban.service
            log "Fail2Ban 已启动，sshd jail 检查通过"
            return
        fi
        sleep 1
    done
    if $CONFIG_CHANGED; then rollback_config; systemctl restart fail2ban.service || true; fi
    die "sshd jail 未启动，请检查 journalctl -u fail2ban.service -n 50"
}

main "$@"
