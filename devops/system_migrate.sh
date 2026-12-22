#!/usr/bin/env bash
# Debian/Ubuntu、Alibaba Cloud Linux 与 RHEL 系列系统备份与迁移脚本
# 备份：root 的 .ssh、fstab、Nginx/Tinyproxy/firewalld 配置、crontab 和迁移元数据
# 恢复：安装源机已安装的迁移服务、还原并检查配置、恢复服务启用和运行状态

set -Eeuo pipefail
export PATH="$PATH:/usr/local/bin"
IFS=$'\n\t'
umask 077

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_VERSION="1.3.0"
readonly APT_SERVICE_POLICY="/usr/sbin/policy-rc.d"

TEMP_DIR=""
PARTIAL_ARCHIVE=""
SERVICE_POLICY_TEMP=""
FSTAB_TEMP=""
KEYS_TEMP=""
NGINX_TEMP=""
ASSUME_YES=false
DRY_RUN=false

log()  { printf '[INFO] %s\n' "$*" >&2; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

remove_service_policy() {
  [[ -n "$SERVICE_POLICY_TEMP" ]] || return 0
  if [[ ! -L "$APT_SERVICE_POLICY" && "$APT_SERVICE_POLICY" -ef "$SERVICE_POLICY_TEMP" ]]; then
    rm -f -- "$APT_SERVICE_POLICY"
  fi
  rm -f -- "$SERVICE_POLICY_TEMP"
  SERVICE_POLICY_TEMP=""
}

cleanup() {
  [[ "$BASH_SUBSHELL" -eq 0 ]] || return 0
  if $GUARD_PENDING; then rollback_service tinyproxy || warn "Tinyproxy 加固回滚未完成"; fi
  if $TP_PENDING; then tp_rollback || warn "Tinyproxy 回滚未完成"; fi
  remove_service_policy
  if [[ -n "$NGINX_TEMP" ]]; then
    rm -f -- "$NGINX_TEMP"
  fi
  if [[ -n "$KEYS_TEMP" ]]; then
    rm -f -- "$KEYS_TEMP"
  fi
  if [[ -n "$FSTAB_TEMP" ]]; then
    rm -f -- "$FSTAB_TEMP"
  fi
  if [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
    rm -rf -- "${TEMP_DIR}"
  fi
  if [[ -n "${PARTIAL_ARCHIVE}" && -f "${PARTIAL_ARCHIVE}" ]]; then
    rm -f -- "${PARTIAL_ARCHIVE}"
  fi
}
trap cleanup EXIT
trap 'die "第 ${LINENO} 行执行失败"' ERR
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
  cat <<'EOF'
用法：
  system_migrate.sh backup [选项]
  system_migrate.sh restore --archive <备份包> [选项]
  system_migrate.sh inspect --archive <备份包>
  system_migrate.sh --version
  system_migrate.sh fingerprint
  system_migrate.sh compare --archive <备份包>

备份选项：
  -o, --output FILE          备份包完整路径，扩展名决定格式：
                             .tar、.tar.gz、.tgz、.zip
                             （默认：当前目录/HOST_YYYYmmdd_HHMMSS.tar.gz）
      --include PATH         额外备份绝对路径，可重复
      --exclude PATTERN      额外 tar 排除模式，可重复
      --include-service-data 额外包含常见服务数据目录（见下方说明）
  -y, --yes                  不询问确认

恢复选项：
  -a, --archive FILE         要恢复的备份包
      --skip-packages        不安装源机已安装的 nginx、tinyproxy、cron、firewalld、fail2ban
                             按目标系统选用 apt-get、dnf 或 yum，仓库缺包时跳过并汇总
      --skip-files           跳过普通文件恢复，不影响显式指定的 --restore-fstab
      --restore-fstab        仅合并目标机存在且无冲突的 UUID 数据盘，不执行挂载
      --fingerprint-mode MODE  auto（默认）或 strict（仅 SAME_SYSTEM 可恢复）
      --allow-cross-host ITEM  跨机单独放行 fstab 或下方数据目录名，可重复
                               fstab 还需 --restore-fstab，不能放行防火墙状态
      --skip-crontabs        不恢复用户 crontab
      --skip-services        跳过服务状态恢复及 Tinyproxy 安全加固
      --dry-run              只显示恢复计划，不做任何更改
  -y, --yes                  不询问确认（适合自动化）

恢复前自动保存原配置到 /var/backups/system-migrate.*（保留供人工核查）。
单项失败自动回滚对应配置，软件包安装及其副作用无法完整撤销。
支持 Debian/Ubuntu 与 RPM 系统（含 Alibaba Cloud Linux 4）之间迁移。
cron 在 RPM 系统对应 cronie 和 crond.service。跨发行版系列默认手工启用 firewalld。
跨系列时仅在原默认用户不存在、目标默认用户存在时转换 nginx.conf 的 user 指令。
不会自动启用 sites-available 站点或添加第三方软件源。
恢复时独立项失败后继续，最后逐项汇总。退出码 0 表示无失败（可能有跳过），
2 表示存在失败项，1 表示参数、备份包、权限或锁等前置检查失败。

inspect 只读取备份包，显示来源机器、时间、系统版本和内容概要。

默认文件范围：
  /root/.ssh /etc/fstab /etc/crontab
  /etc/fstab 默认只备份。合并时保留目标配置，跳过系统目录、swap 和非 UUID 项。
  /etc/nginx/nginx.conf /etc/nginx/sites-available/default /etc/nginx/conf.d
  /etc/tinyproxy /etc/tinyproxy.conf /etc/firewalld（存在时备份整个配置目录）
  用户 crontab 仍通过 crontab 命令导出并保存到备份元数据。
  其他文件或目录可用 --include 添加，例如 --include /home/alice/.ssh。
  恢复按源机安装记录选服务，校验配置后按源机记录启用和运行服务。
  .ssh/authorized_keys 单独合并，按公钥去重，保留目标机已有授权及限制。
  重装及跨机器仍恢复 /root/.ssh（含私钥），请妥善保护备份包。
  主机不一致、冲突、指纹缺失（包括旧包）时，默认跳过 fstab 和服务原始数据。
  仅同机、同发行版系列且网卡指纹一致时同步 firewalld 状态。否则仅恢复并离线校验配置，
  保留已有服务状态，新装不启用，核对网卡和管理端口后人工开启。
  --yes 不绕过设备判断。指纹只用于防误操作，仅恢复可信备份包。

--include-service-data 还会尝试包含：
  /var/lib/mysql /var/lib/postgresql /var/lib/redis /var/lib/docker
  /var/lib/containerd /var/lib/mongodb /var/lib/rabbitmq
注意：在线复制数据库文件可能不一致。生产迁移应先停服务，或另外执行
mysqldump、pg_dump/pg_dumpall、redis BGSAVE 等原生备份。

示例：
  sudo ./system_migrate.sh backup -o /mnt/backup/server-a.tar.gz
  sudo ./system_migrate.sh backup -o /mnt/backup/server-a.tar
  sudo ./system_migrate.sh backup -o /mnt/backup/server-a.zip
  sudo ./system_migrate.sh backup -o /mnt/backup/web-01.tar.gz --yes
  ./system_migrate.sh inspect -a /mnt/backup/web-01.tar.gz
  sudo ./system_migrate.sh restore -a /mnt/backup/web-01.tar.gz --dry-run
  sudo ./system_migrate.sh restore -a /mnt/backup/web-01.tar.gz
EOF
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "该操作需要 root 权限，请使用 sudo 运行"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "缺少必要命令：$1"
}

archive_type() {
  case "$1" in
    *.tar.gz|*.tgz) printf 'tar.gz\n' ;;
    *.tar)          printf 'tar\n' ;;
    *.zip)          printf 'zip\n' ;;
    *) die "不支持的备份包扩展名：$1（支持 .tar、.tar.gz、.tgz、.zip）" ;;
  esac
}

list_archive() {
  local archive="$1"
  case "$(archive_type "${archive}")" in
    tar)    tar -tf "${archive}" ;;
    tar.gz) tar -tzf "${archive}" ;;
    zip)    require_command unzip; unzip -p "${archive}" | tar -tf - ;;
  esac
}

make_temp_dir() {
  local temp_base="${TMPDIR:-/var/tmp}"
  TEMP_DIR="$(mktemp -d "${temp_base%/}/system-migrate.XXXXXXXX")"
}

confirm() {
  local prompt="$1" answer
  ${ASSUME_YES} && return 0
  [[ -t 0 ]] || die "非交互环境必须使用 --yes"
  read -r -p "${prompt} [y/N] " answer
  [[ "${answer}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

write_if_command() {
  local output="$1"
  shift
  if command -v "$1" >/dev/null 2>&1; then
    "$@" >"${output}" 2>&1 || true
  else
    printf 'command not found: %s\n' "$1" >"${output}"
  fi
}

# The archive contains data, never shell assignments. Keep stable host signals
# separate from installation, disk and interface identifiers.
HOST_MATCH=UNKNOWN
FIREWALL_MANUAL=true
FIREWALL_FILES=false
ALLOW_CROSS=""

identity_value() {
  [[ -r "$1" ]] || return 0
  LC_ALL=C awk 'NR==1 {
    gsub(/^[[:space:]]+|[[:space:]]+$/, "")
    value=tolower($0)
    if (value !~ /^(unknown|none|null|not specified|not applicable|default string|system serial number|to be filled by o.e.m.|iid-local01|uninitialized|[0-]+|[f-]+)$/) print value
    exit
  }' "$1" 2>/dev/null || true
}

fingerprint_field() {
  local digest
  [[ -n "$2" ]] || return 0
  digest="$(printf 'system-migrate/v1/%s\0%s' "$1" "$2" | sha256sum)"
  printf '%s\t%s\n' "$1" "${digest%% *}"
}

collect_fingerprint() {
  local root="${TARGET_ROOT%/}" uuid machine cloud instance iface mac disk
  require_command sha256sum
  printf 'version\t1\n'
  uuid="$(identity_value "$root/sys/class/dmi/id/product_uuid")"
  if [[ "$uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
    fingerprint_field product_uuid "$uuid"
  fi
  fingerprint_field product_serial "$(identity_value "$root/sys/class/dmi/id/product_serial")"
  fingerprint_field board_serial "$(identity_value "$root/sys/class/dmi/id/board_serial")"
  cloud="$(identity_value "$root/run/cloud-init/cloud-id")"
  if [[ -z "$cloud" && -r "$root/var/lib/cloud/data/instance-id" ]]; then
    cloud="$(cloud-id 2>/dev/null || true)"
  fi
  instance="$(identity_value "$root/var/lib/cloud/data/instance-id")"
  case "$cloud" in
    ''|nocloud|configdrive) ;;
    *) if [[ -n "$instance" ]]; then fingerprint_field cloud_instance "$cloud/$instance"; fi ;;
  esac
  machine="$(identity_value "$root/etc/machine-id")"
  if [[ "$machine" =~ ^[0-9a-f]{32}$ ]]; then
    fingerprint_field machine_id "$machine"
  fi
  fingerprint_field root_uuid "$(findmnt -nro UUID / 2>/dev/null || true)"
  while IFS= read -r disk; do
    fingerprint_field storage "$disk"
  done < <(lsblk -nr -o WWN,SERIAL,UUID,PARTUUID,FSTYPE 2>/dev/null | LC_ALL=C sort -u || true)
  for iface in "$root"/sys/class/net/*; do
    [[ -e "$iface/device" ]] || continue
    mac="$(ethtool -P "${iface##*/}" 2>/dev/null | awk '{print tolower($NF)}' || true)"
    if [[ ! "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ || "$mac" == 00:00:00:00:00:00 ]]; then
      grep -qx 0 "$iface/addr_assign_type" 2>/dev/null || continue
      mac="$(identity_value "$iface/address")"
    fi
    if [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ && "$mac" != 00:00:00:00:00:00 ]]; then
      fingerprint_field network "${iface##*/}/$mac"
    fi
  done
}

compare_fingerprint() {
  local source="$1/fingerprint/v1.tsv" target="$TEMP_DIR/local-fingerprint" result
  detect_platform
  SOURCE_FAMILY="$(source_family "$1")"
  HOST_MATCH=UNKNOWN
  FIREWALL_MANUAL=true
  collect_fingerprint >"$target"
  printf '\n--- 设备指纹检查 ---\n'
  if [[ ! -f "$source" || -L "$source" || -L "$1/fingerprint" ]]; then
    printf '备份缺少可用的 v1 设备指纹\n'
  else
    # Weak identifiers can veto an inconsistent match but never establish
    # host identity by themselves. No host match from a cloned disk alone.
    result="$(awk -F '\t' -v report="$TEMP_DIR/fingerprint-report" '
      FNR==1 { file++ }
      $1=="version" { if (FNR!=1 || $2!="1" || NF!=2) bad=1; else version[file]=1; next }
      NF!=2 || length($2)!=64 || $2 ~ /[^0-9a-f]/ { bad=1; next }
      {
        k=file SUBSEP $1
        if (k in data && $1!="network" && $1!="storage") bad=1
        data[k]=data[k] $2
      }
      function compare(key, a,b) {
        a=data[1,key]; b=data[2,key]
        return (!a || !b) ? 0 : (a==b ? 1 : -1)
      }
      END {
        if (bad || !version[1] || !version[2]) {print "UNKNOWN 0"; exit}
        n=split("cloud_instance product_uuid product_serial board_serial machine_id root_uuid storage network",keys," ")
        for (i=1;i<=n;i++) {
          value[i]=compare(keys[i])
          printf "%-16s %s\n", keys[i], (value[i]>0?"一致":value[i]<0?"不一致":"缺少信息") > report
        }
        yes=value[1]>0 || value[2]>0 || (value[3]>0 && value[4]>0)
        no=value[1]<0 || value[2]<0 || (value[3]<0 && value[4]<0)
        if (yes && (no || value[3]<0 || value[4]<0)) state="CONFLICT"
        else if (no) state=(value[5]>0 ? "CONFLICT" : "DIFFERENT_HOST")
        else if (!yes) state="UNKNOWN"
        else state=(value[5]>0 && value[6]>=0 ? "SAME_SYSTEM" : "SAME_HOST")
        print state, value[8]
      }' "$source" "$target")"
    if [[ -s "$TEMP_DIR/fingerprint-report" ]]; then
      cat "$TEMP_DIR/fingerprint-report"
    fi
    HOST_MATCH="${result%% *}"
    if same_host && [[ "${result#* }" == 1 && "$SOURCE_FAMILY" == "$TARGET_FAMILY" && "$TARGET_FAMILY" != unknown ]]; then
      FIREWALL_MANUAL=false
    fi
  fi
  printf '设备判断 %s\n' "$HOST_MATCH"
  if $FIREWALL_MANUAL; then
    printf 'firewalld 仅恢复配置，不同步运行和自启状态。请核对管理端口后人工启用。\n'
  fi
}

same_host() {
  [[ "$HOST_MATCH" == SAME_SYSTEM || "$HOST_MATCH" == SAME_HOST ]]
}

allow_item() {
  same_host || [[ "$ALLOW_CROSS" == *" $1 "* ]]
}


TARGET_FAMILY=unknown
TARGET_PM=none
SOURCE_FAMILY=unknown

detect_platform() {
  TARGET_FAMILY=unknown
  local release="${TARGET_ROOT%/}/etc/os-release" ids=""
  if [[ -r "$release" ]]; then
    ids="$(awk -F= '$1=="ID" || $1=="ID_LIKE" {gsub(/["\047]/,"",$2); printf " %s ",tolower($2)}' "$release")"
  fi
  case "$ids" in
    *" alinux "*|*" anolis "*|*" openanolis "*|*" openeuler "*|*" amzn "*|*" ol "*|\
    *" rhel "*|*" centos "*|*" fedora "*|*" rocky "*|*" almalinux "*) TARGET_FAMILY=rpm ;;
    *" debian "*|*" ubuntu "*) TARGET_FAMILY=deb ;;
    *)
      if command -v rpm >/dev/null && { command -v dnf >/dev/null || command -v yum >/dev/null; }; then
        TARGET_FAMILY=rpm
      elif command -v dpkg-query >/dev/null || command -v apt-get >/dev/null; then
        TARGET_FAMILY=deb
      fi ;;
  esac
  TARGET_PM=none
  if [[ "$TARGET_FAMILY" == rpm ]]; then
    if command -v dnf >/dev/null; then TARGET_PM=dnf
    elif command -v yum >/dev/null; then TARGET_PM=yum
    fi
  elif [[ "$TARGET_FAMILY" == deb ]] && command -v apt-get >/dev/null; then
    TARGET_PM=apt-get
  fi
}

source_family() {
  if [[ -r "$1/rpm/packages.tsv" ]]; then
    printf 'rpm\n'
  elif [[ -r "$1/apt/dpkg-packages.tsv" ]]; then
    printf 'deb\n'
  else
    printf 'unknown\n'
  fi
}

# Keep logical service IDs stable across inventories, snapshots and rollback.
target_package() {
  if [[ "$1" == cron && "$TARGET_FAMILY" == rpm ]]; then
    printf 'cronie\n'
  else
    printf '%s\n' "$1"
  fi
}

service_unit() {
  if [[ "$1" == cron && "$2" == rpm ]]; then
    printf 'crond.service\n'
  else
    printf '%s.service\n' "$1"
  fi
}


collect_metadata() {
  local meta_dir="$1"
  mkdir -p "${meta_dir}/apt" "${meta_dir}/systemd" "${meta_dir}/crontabs" \
    "${meta_dir}/accounts" "${meta_dir}/inventory" "${meta_dir}/fingerprint"
  detect_platform
  collect_fingerprint >"$meta_dir/fingerprint/v1.tsv"

  {
    printf 'format_version=1\n'
    printf 'package_family=%s\n' "$TARGET_FAMILY"
    printf 'script_version=%s\n' "${SCRIPT_VERSION}"
    printf 'created_at=%s\n' "$(date --iso-8601=seconds)"
    printf 'hostname=%s\n' "$(hostname -f 2>/dev/null || hostname)"
    printf 'kernel=%s\n' "$(uname -srmo)"
    if [[ -r "${TARGET_ROOT%/}/etc/os-release" ]]; then
      # shellcheck disable=SC1091
      . "${TARGET_ROOT%/}/etc/os-release"
      printf 'os_id=%s\n' "${ID:-unknown}"
      printf 'os_version=%s\n' "${VERSION_ID:-unknown}"
      printf 'os_pretty_name=%s\n' "${PRETTY_NAME:-unknown}"
    fi
  } >"${meta_dir}/manifest"

  if [[ -x /usr/local/bin/fail2ban-server && -x /usr/local/bin/fail2ban-client ]]; then touch "$meta_dir/fail2ban-source"; fi
  if tp_source_present; then touch "$meta_dir/tinyproxy-source"; fi
  if [[ "$TARGET_FAMILY" == rpm ]] && command -v rpm >/dev/null; then
    mkdir -p "$meta_dir/rpm"
    rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{ARCH}\n' >"$meta_dir/rpm/packages.tsv"
  elif [[ "$TARGET_FAMILY" == deb ]] && command -v dpkg-query >/dev/null; then
    dpkg-query -W -f='${binary:Package}\t${Version}\t${Architecture}\t${db:Status-Abbrev}\n' \
      >"$meta_dir/apt/dpkg-packages.tsv"
    write_if_command "$meta_dir/apt/manual-packages.txt" apt-mark showmanual
    write_if_command "$meta_dir/apt/held-packages.txt" apt-mark showhold
    if command -v debconf-get-selections >/dev/null 2>&1; then
      debconf-get-selections >"$meta_dir/apt/debconf-selections.txt" 2>/dev/null || true
    fi
  else
    warn "未找到对应的 dpkg 或 RPM 数据库工具，无法备份软件包清单"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    if ! systemctl list-unit-files --type=service --state=enabled --no-legend --no-pager \
      2>/dev/null | awk '{print $1}' >"${meta_dir}/systemd/enabled-services.txt"; then
      rm -f -- "${meta_dir}/systemd/enabled-services.txt"
      warn "未能记录源机的服务启用状态"
    fi
    if ! systemctl list-units --type=service --state=running --no-legend --no-pager \
      2>/dev/null | awk '{print $1}' >"${meta_dir}/systemd/running-services.txt"; then
      rm -f -- "${meta_dir}/systemd/running-services.txt"
      warn "未能记录源机的服务运行状态"
    fi
    systemctl list-timers --all --no-pager >"${meta_dir}/systemd/timers.txt" 2>&1 || true
  fi

  getent passwd >"${meta_dir}/accounts/passwd.txt"
  getent group >"${meta_dir}/accounts/group.txt"
  getent passwd | while IFS=: read -r user _; do
    if command -v crontab >/dev/null 2>&1 && crontab -l -u "${user}" >/dev/null 2>&1; then
      crontab -l -u "${user}" >"${meta_dir}/crontabs/${user}"
    fi
  done

  write_if_command "${meta_dir}/inventory/lsblk.txt" lsblk -f
  write_if_command "${meta_dir}/inventory/mounts.txt" findmnt
  write_if_command "${meta_dir}/inventory/ip-address.txt" ip -brief address
  write_if_command "${meta_dir}/inventory/listening-ports.txt" ss -lntup
  write_if_command "${meta_dir}/inventory/docker-version.txt" docker version
  write_if_command "${meta_dir}/inventory/docker-images.txt" docker image ls --digests
  write_if_command "${meta_dir}/inventory/snap-list.txt" snap list
  write_if_command "${meta_dir}/inventory/flatpak-list.txt" flatpak list
}

add_existing_path() {
  local path="$1" list_file="$2" relative
  [[ "${path}" == /* ]] || die "备份路径必须是绝对路径：${path}"
  [[ "${path}" != "/" ]] || die "拒绝把整个 / 作为额外路径，请指定更精确的目录"
  relative="${path#/}"
  if [[ -e "${path}" || -L "${path}" ]]; then
    printf '%s\0' "${relative}" >>"${list_file}"
  fi
}

backup_main() {
  local output=""
  local format=""
  local include_service_data=false
  local -a extra_includes=() extra_excludes=()

  while (($#)); do
    case "$1" in
      -o|--output) [[ $# -ge 2 ]] || die "$1 缺少参数"; output="$2"; shift 2 ;;
      --include) [[ $# -ge 2 ]] || die "$1 缺少参数"; extra_includes+=("$2"); shift 2 ;;
      --exclude) [[ $# -ge 2 ]] || die "$1 缺少参数"; extra_excludes+=("$2"); shift 2 ;;
      --include-service-data) include_service_data=true; shift ;;
      -y|--yes) ASSUME_YES=true; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "未知备份选项：$1" ;;
    esac
  done

  require_root
  require_command tar
  require_command mktemp
  tar --version 2>/dev/null | head -n 1 | grep -q 'GNU tar' \
    || die "当前脚本需要 GNU tar（Debian/Ubuntu 默认提供）"

  if [[ -z "${output}" ]]; then
    output="$(pwd -P)/$(hostname -s)_$(date +%Y%m%d_%H%M%S).tar.gz"
  fi
  output="$(readlink -m -- "${output}")"
  [[ "${output}" != "/" ]] || die "无效输出路径"
  format="$(archive_type "${output}")"
  if [[ "${format}" == "zip" ]]; then
    require_command zip
  fi

  if [[ -e "${output}" ]] && ! confirm "文件已存在，是否覆盖：${output}？"; then
    die "操作已取消"
  fi
  mkdir -p -- "$(dirname -- "${output}")"
  [[ -w "$(dirname -- "${output}")" ]] || die "输出目录不可写：$(dirname -- "${output}")"

  if ${include_service_data}; then
    warn "已请求备份在线服务数据。请确认数据库服务已停止或已完成一致性快照。"
    confirm "仍要继续吗？" || die "操作已取消"
  fi

  make_temp_dir
  local bundle_meta="${TEMP_DIR}/.system-migrate"
  local path_list="${TEMP_DIR}/paths.list"
  : >"${path_list}"
  collect_metadata "${bundle_meta}"

  local -a default_paths=(
    /root/.ssh /etc/fstab /etc/crontab
    /etc/nginx/nginx.conf /etc/nginx/sites-available/default /etc/nginx/conf.d
    /etc/tinyproxy /etc/tinyproxy.conf /etc/firewalld
  )
  local path
  for path in "${default_paths[@]}" "${extra_includes[@]}"; do
    add_existing_path "${path}" "${path_list}"
  done

  if ${include_service_data}; then
    local -a data_paths=(
      /var/lib/mysql /var/lib/postgresql /var/lib/redis /var/lib/docker
      /var/lib/containerd /var/lib/mongodb /var/lib/rabbitmq
    )
    for path in "${data_paths[@]}"; do
      add_existing_path "${path}" "${path_list}"
    done
  fi

  # 避免输出包本身位于某个备份目录时被递归打包。
  PARTIAL_ARCHIVE="${output}.partial.$$"
  local output_relative="${output#/}"
  local partial_relative="${PARTIAL_ARCHIVE#/}"
  local -a tar_args=(
    --create --preserve-permissions --numeric-owner --acls --xattrs
    --exclude="${output_relative}"
    --exclude="${partial_relative}"
  )
  local pattern
  for pattern in "${extra_excludes[@]}"; do
    tar_args+=(--exclude="${pattern}")
  done

  log "开始备份到：${output}"
  case "${format}" in
    tar)
      tar "${tar_args[@]}" --file "${PARTIAL_ARCHIVE}" \
        -C "${TEMP_DIR}" .system-migrate \
        -C / --null --files-from="${path_list}"
      ;;
    tar.gz)
      tar "${tar_args[@]}" --gzip --file "${PARTIAL_ARCHIVE}" \
        -C "${TEMP_DIR}" .system-migrate \
        -C / --null --files-from="${path_list}"
      ;;
    zip)
      tar "${tar_args[@]}" --file - \
        -C "${TEMP_DIR}" .system-migrate \
        -C / --null --files-from="${path_list}" \
        | zip -q - - >"${PARTIAL_ARCHIVE}"
      ;;
  esac
  mv -f -- "${PARTIAL_ARCHIVE}" "${output}"
  PARTIAL_ARCHIVE=""

  local archive_size
  archive_size="$(du -h -- "${output}" | awk '{print $1}')"
  log "备份完成：${output}（${archive_size}）"
  log "建议在复制到新机器后执行：${SCRIPT_NAME} inspect --archive '${output}'"
}

validate_archive() {
  local archive="$1" member
  [[ -f "${archive}" ]] || die "备份包不存在：${archive}"
  archive_type "${archive}" >/dev/null
  list_archive "${archive}" >/dev/null || die "备份包损坏或格式不正确：${archive}"
  list_archive "${archive}" \
    | awk '/^(\.\/)?\.system-migrate\/manifest$/ { found=1 } END { exit !found }' \
    || die "不是 ${SCRIPT_NAME} 创建的备份包（缺少 manifest）"

  while IFS= read -r member; do
    member="${member#./}"
    [[ "${member}" != /* ]] || die "压缩包包含绝对路径，拒绝恢复：${member}"
    [[ "/${member}/" != *'/../'* ]] || die "压缩包包含路径穿越条目，拒绝恢复：${member}"
  done < <(list_archive "${archive}")
}

extract_metadata() {
  local archive="$1"
  make_temp_dir
  case "$(archive_type "${archive}")" in
    tar)
      tar -xf "${archive}" -C "${TEMP_DIR}" .system-migrate 2>/dev/null \
        || tar -xf "${archive}" -C "${TEMP_DIR}" ./.system-migrate
      ;;
    tar.gz)
      tar -xzf "${archive}" -C "${TEMP_DIR}" .system-migrate 2>/dev/null \
        || tar -xzf "${archive}" -C "${TEMP_DIR}" ./.system-migrate
      ;;
    zip)
      unzip -p "${archive}" | tar -xf - -C "${TEMP_DIR}" .system-migrate 2>/dev/null \
        || unzip -p "${archive}" | tar -xf - -C "${TEMP_DIR}" ./.system-migrate
      ;;
  esac
}

show_manifest() {
  local manifest="$1"
  [[ -f "${manifest}" ]] || die "备份元数据不完整：缺少 manifest"
  printf '%s\n' '--- 备份信息 ---'
  sed -n \
    -e 's/^created_at=/创建时间: /p' \
    -e 's/^hostname=/来源主机: /p' \
    -e 's/^os_pretty_name=/来源系统: /p' \
    -e 's/^kernel=/来源内核: /p' \
    -e 's/^script_version=/备份脚本版本: /p' \
    "${manifest}"
}

inspect_main() {
  local action="$1" archive=""
  shift
  while (($#)); do
    case "$1" in
      -a|--archive) [[ $# -ge 2 ]] || die "$1 缺少参数"; archive="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "未知 $action 选项：$1" ;;
    esac
  done
  [[ -n "${archive}" ]] || die "$action 必须指定 --archive"
  require_command tar
  validate_archive "${archive}"
  extract_metadata "${archive}"
  show_manifest "${TEMP_DIR}/.system-migrate/manifest"
  if [[ "$action" == compare ]]; then
    compare_fingerprint "$TEMP_DIR/.system-migrate"
    return 0
  fi
  printf '\n--- 内容概要 ---\n'
  printf '压缩包大小: %s\n' "$(du -h -- "${archive}" | awk '{print $1}')"
  printf '归档条目数: %s\n' "$(list_archive "${archive}" | wc -l | tr -d ' ')"
  printf '待迁移服务包:\n'
  list_migratable_packages "${TEMP_DIR}/.system-migrate"
  printf '用户 crontab: %s\n' "$(find "${TEMP_DIR}/.system-migrate/crontabs" -type f 2>/dev/null | wc -l | tr -d ' ')"
}

list_migratable_packages() {
  local inventory family proxy=0 f2b=0
  if [[ -f "$1/fail2ban-source" ]]; then f2b=1; fi
  if [[ -f "$1/tinyproxy-source" ]]; then proxy=1; fi
  family="$(source_family "$1")"
  case "$family" in
    deb) inventory="$1/apt/dpkg-packages.tsv" ;;
    rpm) inventory="$1/rpm/packages.tsv" ;;
    *) if (( proxy )); then echo tinyproxy; fi; if (( f2b )); then echo fail2ban; fi; warn "备份缺少 dpkg 或 RPM 安装清单，无法选择源机服务包"; return 0 ;;
  esac
  awk -F '\t' -v family="$family" -v proxy="$proxy" -v f2b="$f2b" '
    family=="rpm" || $4 ~ /^.i[[:space:]]*$/ {
      if (family=="rpm" && $1=="cronie") $1="cron"
      sub(/:[^:]+$/, "", $1)
      if ($1 ~ /^nginx-(core|full|light|extras)$/) $1 = "nginx"
      installed[$1] = 1
    }
    END {
      if (proxy) installed["tinyproxy"]=1
      if (f2b || installed["fail2ban-server"]) installed["fail2ban"]=1
      n = split("nginx tinyproxy cron firewalld fail2ban", wanted, " ")
      for (i = 1; i <= n; i++) if (installed[wanted[i]]) print wanted[i]
    }
  ' "$inventory"
}

# Keep the report in the parent shell. Item functions used in an if/||
# condition must propagate errors explicitly: Bash suppresses errexit there.
declare -a RESTORE_RESULTS=()
RESTORE_OK=0
RESTORE_FAILED=0
RESTORE_SKIPPED=0
FAILED_CONFIGS=""
FAILED_INSTALLS=""

readonly TARGET_ROOT="/"

# BEGIN shared Tinyproxy installer (keep both entry points standalone)
# Upstream 1.11.3 plus post-release fixes. Pin both the commit and its bytes.
readonly TP_REV=92ce265514ac38479c48fd397598a96cca127420
readonly TP_SHA256=0e3b5585b1659db0f7791be12efa08a64585a7037778e12782086a512d4945b6
TP_BINARY="${TARGET_ROOT%/}/usr/local/sbin/tinyproxy"
TP_UNIT="${TARGET_ROOT%/}/etc/systemd/system/tinyproxy.service"
TP_CONFIG=""
TP_BUILD=""
TP_STAGE=""
TP_PENDING=false
TP_NEW_USER=false
TP_NEW_GROUP=false
TP_NEW_BINARY=false
TP_NEW_UNIT=false
TP_NEW_CONFIG=false
TP_NEW_DIR=false

tp_source_present() {
  [[ -x "$TP_BINARY" && -f "$TP_UNIT" ]] && grep -Fq "ExecStart=$TP_BINARY " "$TP_UNIT"
}

tp_select_config() {
  local dir="${TARGET_ROOT%/}/etc"
  TP_CONFIG="$dir/tinyproxy/tinyproxy.conf"
  if [[ ! -f "$TP_CONFIG" && -f "$dir/tinyproxy.conf" ]]; then
    TP_CONFIG="$dir/tinyproxy.conf"
  fi
}

tp_missing() {
  local file="$1"
  if grep -Eiq 'failed to download|failed to fetch|failed to synchronize|cannot find a valid baseurl|cannot download|ignoring repositories:|GPG check FAILED|unmet dependencies|could not resolve|signature verification failed|error: transaction' "$file"; then
    return 1
  fi
  grep -Fxq -e 'No match for argument: tinyproxy' -e 'No match for argument: tinyproxy.' \
    -e 'Error: Unable to find a match: tinyproxy' -e 'No package tinyproxy available.' \
    -e 'E: Unable to locate package tinyproxy' -e "E: Package 'tinyproxy' has no installation candidate" "$file"
}

tp_native_installed() {
  if [[ "$1" == apt-get ]]; then
    [[ "$(dpkg-query -W -f='${db:Status-Status}' tinyproxy 2>/dev/null)" == installed ]]
  else
    rpm -q tinyproxy >/dev/null 2>&1
  fi
}

# Only an explicit missing package returns 3. Never treat a transaction
# exit status as evidence that the package is absent.
tp_try_package() {
  local pm="$1" output="$2" rc=0
  local LC_ALL=C DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
  export LC_ALL DEBIAN_FRONTEND NEEDRESTART_SUSPEND
  if [[ "$pm" == apt-get ]]; then
    if apt-get -s install --no-install-recommends tinyproxy >"$output" 2>&1; then
      apt-get install -y --no-install-recommends -o Dpkg::Options::=--force-confold tinyproxy >"$output" 2>&1 || rc=$?
    else
      rc=$?
    fi
  else
    "$pm" -y install tinyproxy >"$output" 2>&1 || rc=$?
  fi
  if tp_native_installed "$pm"; then
    if (( rc == 0 )); then return 0; fi
  elif tp_missing "$output"; then
    return 3
  fi
  cat "$output" >&2
  return 1
}

tp_validate() {
  awk '
    tolower($1)=="port" {
      if ($2 !~ /^[0-9]+$/ || $2 < 1 || $2 > 65535 || (NF>2 && $3 !~ /^#/)) bad=1
      found=1
    }
    END {exit (bad || !found)}
  ' "$1" || { warn "Tinyproxy 配置不可读或 Port 无效"; return 1; }
}

tp_build_deps() {
  local pm="$1" cmd
  local -a deps=(gcc make automake autoconf)
  if [[ "$pm" == apt-get ]]; then
    deps+=(libc6-dev)
  else
    deps+=(glibc-devel)
  fi
  for cmd in curl tar gzip; do
    command -v "$cmd" >/dev/null || deps+=("$cmd")
  done
  if [[ "$pm" == apt-get ]]; then
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get install -y --no-install-recommends "${deps[@]}"
  else
    "$pm" -y install "${deps[@]}"
  fi
}

tp_compile() {
  local archive="$TP_BUILD/source.tar.gz" src="$TP_BUILD/src"
  curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 3 --connect-timeout 15 --max-time 180 -o "$archive" \
    "https://codeload.github.com/tinyproxy/tinyproxy/tar.gz/$TP_REV" || return
  printf '%s  %s\n' "$TP_SHA256" "$archive" | sha256sum -c - || return
  mkdir -m 700 "$src" || return
  tar --no-same-owner -xzf "$archive" --strip-components=1 -C "$src" || return
  # Compile without root privileges and never run make install on the host.
  chown -R nobody "$src" || return
  chmod 0711 "$TP_BUILD" || return
  runuser -u nobody -- sh -ec '
    cd "$1"
    umask 022
    export HOME="$PWD" TMPDIR="$PWD"
    sh autogen.sh --prefix=/usr/local --sysconfdir=/etc --localstatedir=/var --disable-manpage-support
    make -C src -j2
    ./src/tinyproxy -v
  ' sh "$src" || return
  [[ -f "$src/src/tinyproxy" && ! -L "$src/src/tinyproxy" && -x "$src/src/tinyproxy" ]]
}

tp_clean_build() {
  if [[ -n "$TP_STAGE" ]]; then
    rm -f -- "$TP_STAGE" || return
    TP_STAGE=""
  fi
  if [[ -n "$TP_BUILD" && "$TP_BUILD" == */tinyproxy-build.???????? ]]; then
    rm -rf -- "$TP_BUILD" || return
    TP_BUILD=""
  fi
}

# Link a complete file into place only if the destination is still absent.
tp_publish() {
  local src="$1" dest="$2" mode="$3"
  TP_STAGE="$(mktemp "${dest}.XXXXXXXX")" || return
  install -m "$mode" "$src" "$TP_STAGE" || return
  ln -T -- "$TP_STAGE" "$dest" || return
  printf -v "$4" true
  rm -f -- "$TP_STAGE" || return
  TP_STAGE=""
}

tp_rollback() {
  local rc=0
  tp_clean_build || rc=1
  if $TP_NEW_UNIT; then
    if systemctl is-active --quiet tinyproxy.service; then
      # Keep the account and unit intact if the daemon cannot be stopped.
      systemctl stop tinyproxy.service || { warn "无法停止 Tinyproxy，保留运行所需文件和账号"; return 1; }
    fi
    if systemctl is-enabled --quiet tinyproxy.service; then
      systemctl disable tinyproxy.service || rc=1
    fi
    rm -f -- "$TP_UNIT" || rc=1
    systemctl daemon-reload || rc=1
  fi
  if $TP_NEW_BINARY; then rm -f -- "$TP_BINARY" || rc=1; fi
  if $TP_NEW_CONFIG; then rm -f -- "$TP_CONFIG" || rc=1; fi
  if $TP_NEW_DIR && [[ -d "${TP_CONFIG%/*}" ]]; then
    rmdir -- "${TP_CONFIG%/*}" || rc=1
  fi
  if $TP_NEW_USER; then userdel tinyproxy || rc=1; fi
  if $TP_NEW_GROUP && getent group tinyproxy >/dev/null; then groupdel tinyproxy || rc=1; fi
  TP_PENDING=false
  return "$rc"
}

tp_install_source() {
  local pm="$1" shell
  if command -v tinyproxy >/dev/null || [[ -e "$TP_BINARY" || -L "$TP_BINARY" || -e "$TP_UNIT" || -L "$TP_UNIT" ]] ||
      systemctl cat tinyproxy.service >/dev/null 2>&1; then
    warn "已有 Tinyproxy 程序或服务单元，拒绝覆盖"
    return 1
  fi
  [[ -n "$TP_CONFIG" && ! -L "$TP_CONFIG" && ! -L "${TP_CONFIG%/*}" ]] || return 1
  TP_PENDING=true
  log "仓库缺少 Tinyproxy，使用官方提交 $TP_REV"
  tp_build_deps "$pm" || return
  TP_BUILD="$(mktemp -d "${TARGET_ROOT%/}/var/tmp/tinyproxy-build.XXXXXXXX")" || return
  tp_compile || { warn "Tinyproxy 源码下载、校验或编译失败"; return 1; }
  if ! getent group tinyproxy >/dev/null; then
    groupadd --system tinyproxy || return
    TP_NEW_GROUP=true
  fi
  if ! id -u tinyproxy >/dev/null 2>&1; then
    shell="$(command -v nologin || printf /sbin/nologin)"
    useradd --system --no-create-home --home-dir /nonexistent --gid tinyproxy --shell "$shell" tinyproxy || return
    TP_NEW_USER=true
  fi
  (umask 022; mkdir -p -- "${TP_BINARY%/*}" "${TP_UNIT%/*}") || return
  if [[ ! -d "${TP_CONFIG%/*}" ]]; then
    mkdir -m 0755 -- "${TP_CONFIG%/*}" || return
    TP_NEW_DIR=true
  fi
  if [[ ! -e "$TP_CONFIG" && "${TP_INCOMING:-false}" != true ]]; then
    cat >"$TP_BUILD/default.conf" <<'CONF' || return
User tinyproxy
Group tinyproxy
Port 8888
Listen 0.0.0.0
Allow 0.0.0.0/0
Timeout 600
CONF
    tp_publish "$TP_BUILD/default.conf" "$TP_CONFIG" 0644 TP_NEW_CONFIG || return
    warn "新配置允许全部 IPv4 来源，请通过防火墙和安全组限制 8888 端口"
  fi
  cat >"$TP_BUILD/tinyproxy.service" <<UNIT || return
[Unit]
Description=Tinyproxy (source $TP_REV)
After=network.target

[Service]
Type=simple
User=tinyproxy
Group=tinyproxy
RuntimeDirectory=tinyproxy
LogsDirectory=tinyproxy
ExecStart=$TP_BINARY -d -c $TP_CONFIG
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
  tp_publish "$TP_BUILD/src/src/tinyproxy" "$TP_BINARY" 0755 TP_NEW_BINARY || return
  tp_publish "$TP_BUILD/tinyproxy.service" "$TP_UNIT" 0644 TP_NEW_UNIT || return
  if [[ -e "${TARGET_ROOT%/}/sys/fs/selinux/enforce" ]]; then
    restorecon "$TP_BINARY" "$TP_UNIT" || return
    if $TP_NEW_CONFIG; then restorecon "$TP_CONFIG" || return; fi
  fi
  systemctl daemon-reload || return
  tp_clean_build
}
# END shared Tinyproxy installer
TP_INCOMING=false
TP_RESULT=""
WORK=""

# BEGIN shared Tinyproxy guard
GUARD_DIR="$TP_UNIT.d"
GUARD_FILES=(90-public-only.conf public-only.nft public-only.resolv)
GUARD_PENDING=false
GUARD_NEW_DIR=false
RESTARTED=false
CHANGED=false
NFT=""

ensure_nft() {
  if ! command -v nft >/dev/null; then
    if [[ "$1" == none ]]; then warn "缺少 nft，当前不允许或无法安装 nftables"; return 1; fi
    if [[ "$1" == apt-get ]]; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nftables || return
    else
      "$1" -y install nftables || return
    fi
  fi
  NFT="$(command -v nft)" || return
  [[ "$NFT" == /* ]] || { warn "未找到 nft 可执行文件"; return 1; }
}

# This chain sees locally generated packets after output DNAT. Exempt only
# replies, never all established connections or an entire DNS port.
write_guard() {
  cat >"$WORK/public-only.nft" <<EOF || return
add table inet tinyproxy_egress
delete table inet tinyproxy_egress
table inet tinyproxy_egress {
  chain public_only {
    ct direction reply return
    fib daddr type local reject
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.88.99.0/24, 192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4 } reject
    ip6 daddr != 2000::/3 reject
    ip6 daddr { 2001::/23, 2001:db8::/32, 2002::/16, 3fff::/20 } reject
  }
  chain output {
    type filter hook output priority 10; policy accept;
    meta skuid $1 jump public_only
  }
}
EOF
  cat >"$WORK/public-only.resolv" <<'EOF' || return
nameserver 223.5.5.5
nameserver 223.6.6.6
EOF
  cat >"$WORK/90-public-only.conf" <<EOF || return
[Unit]
After=nftables.service firewalld.service

[Service]
User=tinyproxy
Group=tinyproxy
NoNewPrivileges=yes
CapabilityBoundingSet=
AmbientCapabilities=
RuntimeDirectory=tinyproxy
LogsDirectory=tinyproxy
BindReadOnlyPaths=$GUARD_DIR/public-only.resolv:/etc/resolv.conf
ExecStartPre=+$NFT -f $GUARD_DIR/public-only.nft
EOF
}

apply_guard() {
  local uid file tables
  uid="$(id -u tinyproxy)" || return
  [[ "$uid" =~ ^[1-9][0-9]*$ ]] && getent group tinyproxy | awk -F: '$3 > 0 {valid=1} END {exit !valid}' ||
    { warn "需要非 root 的 tinyproxy 用户和组"; return 1; }
  [[ ! -L "$GUARD_DIR" ]] || return 1
  write_guard "$uid" || return
  "$NFT" -c -f "$WORK/public-only.nft" || return
  tables="$("$NFT" list tables)" || return
  if grep -Fxq 'table inet tinyproxy_egress' <<<"$tables"; then
    [[ -f "$GUARD_DIR/public-only.nft" ]] || { warn "存在非本脚本管理的同名 nft 表"; return 1; }
    "$NFT" list table inet tinyproxy_egress >"$WORK/old.nft" || return
  else
    CHANGED=true
  fi
  mkdir "$WORK/previous" || return
  for file in "${GUARD_FILES[@]}"; do
    [[ ! -L "$GUARD_DIR/$file" ]] || return 1
    if [[ -e "$GUARD_DIR/$file" ]]; then
      cp -a "$GUARD_DIR/$file" "$WORK/previous/" || return
    fi
  done
  GUARD_PENDING=true
  if [[ ! -d "$GUARD_DIR" ]]; then
    mkdir -m 0755 "$GUARD_DIR" || return
    GUARD_NEW_DIR=true
  fi
  for file in "${GUARD_FILES[@]}"; do
    if ! cmp -s "$WORK/$file" "$GUARD_DIR/$file"; then
      CHANGED=true
      install -m 0644 "$WORK/$file" "$GUARD_DIR/$file" || return
    fi
  done
  "$NFT" -f "$WORK/public-only.nft" || return
  "$NFT" list table inet tinyproxy_egress >/dev/null || return
  systemctl daemon-reload || return
  [[ "$(systemctl show -p User --value tinyproxy.service)" == tinyproxy ]] ||
    { warn "systemd 用户设置被其他配置覆盖"; return 1; }
}

restore_guard() {
  local file rc=0
  if $RESTARTED; then systemctl stop tinyproxy.service || rc=1; fi
  for file in "${GUARD_FILES[@]}"; do
    if [[ -f "$WORK/previous/$file" ]]; then
      cp -a "$WORK/previous/$file" "$GUARD_DIR/$file" || rc=1
    else
      rm -f -- "$GUARD_DIR/$file" || rc=1
    fi
  done
  if $GUARD_NEW_DIR; then rmdir "$GUARD_DIR" || rc=1; fi
  {
    echo 'add table inet tinyproxy_egress'
    echo 'delete table inet tinyproxy_egress'
    if [[ -s "$WORK/old.nft" ]]; then cat "$WORK/old.nft"; fi
  } >"$WORK/undo.nft" || return 1
  "$NFT" -f "$WORK/undo.nft" || rc=1
  systemctl daemon-reload || rc=1
  return "$rc"
}

running_as_proxy() {
  local pid uid
  pid="$(systemctl show -p MainPID --value tinyproxy.service)" || return
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  uid="$(id -u tinyproxy)" || return
  awk -v uid="$uid" '$1=="Uid:" && $2==uid && $3==uid && $4==uid && $5==uid {ok=1}
    END {exit !ok}' "${TARGET_ROOT%/}/proc/$pid/status"
}
# END shared Tinyproxy guard

SNAPSHOT_DIR=""
ROLLBACK_OK=0
ROLLBACK_FAILED=0
declare -a ROLLBACK_RESULTS=()
declare -a FILE_MEMBER=() FILE_GROUP=() FILE_STATUS=() FILE_RESULT=()
FILE_COUNT=0

rollback_result() {
  local status="$1" item="$2" reason="$3"
  if [[ "$status" == 成功 ]]; then
    ROLLBACK_OK=$((ROLLBACK_OK + 1))
  else
    ROLLBACK_FAILED=$((ROLLBACK_FAILED + 1))
    warn "$item 回滚失败，$reason"
  fi
  ROLLBACK_RESULTS+=("[回滚$status] $item — $reason")
}

# Archive only the entries that can be overwritten. Keep an explicit manifest
# of missing paths so a rollback never recursively deletes an existing tree.
snapshot_paths() {
  local base="$1" path parent target
  : >"$base.existing" || return
  : >"$base.absent" || return
  while IFS= read -r path; do
    case "/$path/" in
      *//*|*/./*|*/../*|*\\*|/var/backups/*|/run/lock/system-migrate.lock/*) return 1 ;;
    esac
    target="${TARGET_ROOT%/}/$path"
    parent="${target%/*}"
    while [[ -n "$parent" && "$parent/" != "$TARGET_ROOT" ]]; do
      [[ ! -L "$parent" ]] || return 1
      parent="${parent%/*}"
    done
    if [[ -e "$target" || -L "$target" ]]; then
      printf '%s\0' "$path" >>"$base.existing" || return
    else
      printf '%s\n' "$path" >>"$base.absent" || return
    fi
  done <"$base.paths"
  LC_ALL=C sort -ru -o "$base.absent" "$base.absent" || return
  if [[ -s "$base.existing" ]]; then
    tar -cpf "$base.tar" --numeric-owner --acls --xattrs --no-recursion \
      -C "$TARGET_ROOT" --null -T "$base.existing" || return
    tar -tf "$base.tar" >/dev/null || return
  fi
}

restore_snapshot() {
  local base="$1" path target parent rc=0
  [[ -f "$base.absent" && -f "$base.existing" ]] || return 1
  if [[ -s "$base.existing" ]]; then
    tar -tf "$base.tar" >/dev/null || return 1
  fi
  while IFS= read -r path; do
    target="${TARGET_ROOT%/}/$path"
    parent="${target%/*}"
    while [[ -n "$parent" && "$parent/" != "$TARGET_ROOT" ]]; do
      if [[ -L "$parent" ]]; then return 1; fi
      parent="${parent%/*}"
    done
    if [[ -L "$target" || -f "$target" ]]; then
      rm -f -- "$target" || rc=1
    elif [[ -d "$target" ]]; then
      rmdir -- "$target" || rc=1
    elif [[ -e "$target" ]]; then
      rc=1
    fi
  done <"$base.absent"
  if [[ -s "$base.existing" ]]; then
    tar -xpf "$base.tar" --numeric-owner --acls --xattrs -C "$TARGET_ROOT" || rc=1
  fi
  return "$rc"
}

rollback_files() {
  local group="$1" i path index status
  for ((i=FILE_COUNT; i>0; i--)); do
    [[ "${FILE_GROUP[i]}" == "$group" && "${FILE_STATUS[i]}" == pending ]] || continue
    path="${FILE_MEMBER[i]#./}"
    if restore_snapshot "$SNAPSHOT_DIR/file-$i"; then
      status=已回滚
      rollback_result 成功 "文件 /${path%/}" "已还原原有内容并清理新增条目"
    else
      status=回滚异常
      rollback_result 失败 "文件 /${path%/}" "请检查 file-$i 备份及目标目录"
    fi
    if [[ -n "${FILE_RESULT[i]:-}" ]]; then
      index=$((FILE_RESULT[i] - 1))
      RESTORE_RESULTS[index]="[$status] 文件 /${path%/} — 见回滚结果"
      RESTORE_OK=$((RESTORE_OK - 1))
    fi
    FILE_STATUS[i]=rolled
  done
  if [[ "$group" == tinyproxy ]] && $TP_PENDING; then
    if tp_rollback; then
      rollback_result 成功 "Tinyproxy 源码安装" "清理本次新增文件和账号，保留编译依赖"
    else
      rollback_result 失败 "Tinyproxy 源码安装" "请检查服务、账号及安装目录"
    fi
    if [[ -n "$TP_RESULT" ]]; then
      RESTORE_RESULTS[TP_RESULT]="[已尝试回滚] Tinyproxy 源码安装 — 见回滚结果"
      RESTORE_OK=$((RESTORE_OK - 1))
      TP_RESULT=""
    fi
  fi
}

prepare_files() {
  local archive="$1" member path group base i
  local roots="$TEMP_DIR/file-roots" contents="$TEMP_DIR/file-list"
  # Split broad includes at policy boundaries before snapshotting any files.
  if ! list_archive "$archive" >"$contents" || ! awk '
    {
      path=$0; sub(/^\.\//,"",path); sub(/\/$/,"",path)
      if (!length(path) || path=="." || path=="etc" || path=="etc/fstab" || path ~ /^\.system-migrate(\/|$)/) next
      if (path=="var" || path=="var/lib" || path=="var/lib/dbus") next
      # Process keys separately even when the archive contains their parent.
      if (path ~ /\/\.ssh\/authorized_keys$/) {
        if (!seen[path]++) print $0
        next
      }
      parent=path
      while (sub(/\/[^\/]*$/, "", parent)) if (seen[parent]) next
      if (!seen[path]++) print $0
    }
  ' "$contents" >"$roots"; then
    record_result 失败 "文件" "无法读取归档目录"
    FAILED_CONFIGS=" nginx cron tinyproxy firewalld "
    return 0
  fi
  if grep -Eq '^(\./)?etc/tinyproxy/tinyproxy\.conf$' "$contents"; then
    TP_CONFIG="${TARGET_ROOT%/}/etc/tinyproxy/tinyproxy.conf"
    TP_INCOMING=true
  elif grep -Eq '^(\./)?etc/tinyproxy\.conf$' "$contents"; then
    TP_CONFIG="${TARGET_ROOT%/}/etc/tinyproxy.conf"
    TP_INCOMING=true
  fi
  if [[ ! -s "$roots" ]]; then
    record_result 跳过 "文件" "没有普通文件"
    return 0
  fi
  while IFS= read -r member; do
    path="${member#./}"
    path="${path%/}"
    case "$path" in
      etc/machine-id|var/lib/dbus/machine-id)
        record_result 跳过 "文件 /$path" "保留目标机身份"
        continue ;;
      var/lib/*)
        local data="${path#var/lib/}"
        data="${data%%/*}"
        case "$data" in
          mysql|postgresql|redis|docker|containerd|mongodb|rabbitmq)
            if ! allow_item "$data"; then
              record_result 跳过 "文件 /$path" "${HOST_MATCH}，未放行该服务原始数据"
              continue
            fi ;;
        esac ;;
    esac
    FILE_COUNT=$((FILE_COUNT + 1))
    i=$FILE_COUNT
    base="$SNAPSHOT_DIR/file-$i"
    case "$path" in
      etc/nginx|etc/nginx/*) group=nginx ;;
      etc/tinyproxy.conf|etc/tinyproxy|etc/tinyproxy/*) group=tinyproxy ;;
      etc/firewalld|etc/firewalld/*) group=firewalld; FIREWALL_FILES=true ;;
      etc/crontab|etc/cron.*) group=cron ;;
      *) group="file-$i" ;;
    esac
    FILE_MEMBER[i]="$member"
    FILE_GROUP[i]="$group"
    FILE_STATUS[i]=ready
    if ! ROOT_PATH="$path" awk '
      { sub(/^\.\//,""); sub(/\/$/,"") }
      /\/\.ssh\/authorized_keys$/ && $0!=ENVIRON["ROOT_PATH"] { next }
      $0==ENVIRON["ROOT_PATH"] || index($0,ENVIRON["ROOT_PATH"] "/")==1 { print }
    ' "$contents" >"$base.paths" || [[ ! -s "$base.paths" ]] || ! snapshot_paths "$base"; then
      FILE_STATUS[i]=blocked
      FAILED_CONFIGS+=" $group "
      record_result 失败 "备份 /$path" "无法安全保存目标路径，未覆盖"
    fi
  done <"$roots"
}

prepare_crontabs() {
  local file user base err="$TEMP_DIR/crontab.err"
  for file in "$1"/*; do
    [[ -f "$file" ]] || continue
    user="${file##*/}"
    id -- "$user" >/dev/null 2>&1 || continue
    base="$SNAPSHOT_DIR/crontabs/$user"
    if ! command -v crontab >/dev/null; then
      if [[ ! -e "${TARGET_ROOT%/}/var/spool/cron/crontabs/$user" && ! -e "${TARGET_ROOT%/}/var/spool/cron/$user" ]] && : >"$base.absent"; then
        continue
      fi
    elif LC_ALL=C crontab -u "$user" -l >"$base.tmp" 2>"$err"; then
      if mv -- "$base.tmp" "$base.saved"; then continue; fi
    elif grep -Fxq "no crontab for $user" "$err" && : >"$base.absent"; then
      continue
    fi
    record_result 失败 "备份 crontab $user" "无法确定原任务，保留目标配置"
  done
}

rollback_crontab() {
  local user="$1" base="$SNAPSHOT_DIR/crontabs/$1" err="$TEMP_DIR/crontab.err"
  if [[ -f "$base.saved" ]]; then
    crontab -u "$user" "$base.saved" || return
    crontab -u "$user" -l | cmp -s - "$base.saved"
  elif [[ -f "$base.absent" ]]; then
    if LC_ALL=C crontab -u "$user" -l >/dev/null 2>"$err"; then
      crontab -u "$user" -r || return
      if LC_ALL=C crontab -u "$user" -l >/dev/null 2>"$err"; then return 1; fi
    fi
    grep -Fxq "no crontab for $user" "$err"
  else
    return 1
  fi
}

prepare_services() {
  local package unit active enabled
  while IFS= read -r package; do
    if [[ "$package" == firewalld ]] && $FIREWALL_MANUAL; then continue; fi
    unit="$(service_unit "$package" "$TARGET_FAMILY")"
    active="$(systemctl is-active "$unit" 2>/dev/null || true)"
    enabled="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
    case "$active" in
      active|inactive|failed) ;;
      *) active=unknown ;;
    esac
    case "$enabled" in
      enabled|enabled-runtime|disabled|static|masked|masked-runtime|indirect|alias|generated|transient|linked|linked-runtime) ;;
      *) enabled=unknown ;;
    esac
    if [[ "$active" == unknown || "$enabled" == unknown ]]; then
      if [[ "$(systemctl show -p LoadState --value "$unit" 2>/dev/null || true)" == not-found ]]; then
        active=inactive
        enabled=disabled
      else
        record_result 失败 "备份 $unit" "无法确定原运行或自启状态"
        FAILED_CONFIGS+=" $package "
        continue
      fi
    fi
    if ! printf '%s\n%s\n' "$active" "$enabled" >"$SNAPSHOT_DIR/$unit.state"; then
      record_result 失败 "备份 $unit" "保存状态失败"
      FAILED_CONFIGS+=" $package "
    fi
  done <"$1"
}

rollback_unit() {
  local unit="$1" active enabled current rc=0
  { read -r active && read -r enabled; } <"$SNAPSHOT_DIR/$unit.state" || return 1
  current="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
  if [[ "$current" != "$enabled" ]]; then
    case "$enabled" in
      enabled) systemctl enable "$unit" || rc=1 ;;
      enabled-runtime) systemctl --runtime enable "$unit" || rc=1 ;;
      disabled) systemctl disable "$unit" || rc=1 ;;
      *) rc=1 ;;
    esac
    [[ "$(systemctl is-enabled "$unit" 2>/dev/null || true)" == "$enabled" ]] || rc=1
  fi
  if [[ "$active" == active ]]; then
    validate_service_config "${unit%.service}" || return 1
    systemctl reload-or-restart "$unit" || return 1
    systemctl is-active --quiet "$unit" || rc=1
  else
    if systemctl is-active --quiet "$unit"; then
      systemctl stop "$unit" || rc=1
    fi
    current="$(systemctl is-active "$unit" 2>/dev/null || true)"
    [[ "$current" == inactive || "$current" == failed ]] || rc=1
  fi
  return "$rc"
}

rollback_service() {
  local package="$1" unit before="$ROLLBACK_FAILED"
  unit="$(service_unit "$package" "$TARGET_FAMILY")"
  if [[ "$package" == tinyproxy ]] && $GUARD_PENDING; then
    GUARD_PENDING=false
    if restore_guard; then
      rollback_result 成功 "Tinyproxy 安全加固" "已恢复原 systemd 配置、DNS 和 nftables 表"
    else
      rollback_result 失败 "Tinyproxy 安全加固" "检查 ${WORK}、服务和 nftables 表"
    fi
  fi
  if [[ "$package" == tinyproxy ]] && $TP_PENDING; then
    rollback_files "$package"
    return
  fi
  rollback_files "$package"
  if [[ "$package" == tinyproxy ]]; then tp_select_config; fi
  if [[ "$before" != "$ROLLBACK_FAILED" ]]; then
    rollback_result 失败 "$unit" "回滚不完整，未重新加载服务"
  elif rollback_unit "$unit"; then
    rollback_result 成功 "$unit" "已恢复原运行及自启状态"
  else
    rollback_result 失败 "$unit" "原配置校验或服务状态恢复失败"
  fi
}


record_result() {
  local status="$1" item="$2" reason="$3"
  case "$status" in
    成功) RESTORE_OK=$((RESTORE_OK + 1)) ;;
    失败) RESTORE_FAILED=$((RESTORE_FAILED + 1)); warn "$item 失败，$reason" ;;
    跳过) RESTORE_SKIPPED=$((RESTORE_SKIPPED + 1)); warn "$item 跳过，$reason" ;;
  esac
  RESTORE_RESULTS+=("[$status] $item — $reason")
}

restore_summary() {
  printf '\n--- 恢复结果 ---\n'
  printf '%s\n' "${RESTORE_RESULTS[@]}"
  printf '成功 %d 项，失败 %d 项，跳过 %d 项\n' "$RESTORE_OK" "$RESTORE_FAILED" "$RESTORE_SKIPPED"
  printf '\n--- 回滚结果 ---\n'
  if (( ROLLBACK_OK + ROLLBACK_FAILED )); then
    printf '%s\n' "${ROLLBACK_RESULTS[@]}"
  fi
  printf '回滚成功 %d 项，回滚失败 %d 项\n目标机备份目录 %s\n' "$ROLLBACK_OK" "$ROLLBACK_FAILED" "$SNAPSHOT_DIR"
  if (( RESTORE_FAILED || ROLLBACK_FAILED )); then
    warn "存在失败项，请核查回滚结果。软件包及安装脚本副作用不会自动撤销"
    exit 2
  fi
}

# Capture a short diagnostic without storing command arguments in the report.
run_item() {
  local item="$1" action="$2" rc detail errors="$TEMP_DIR/item.stderr"
  shift 2
  if "$@" 2>"$errors"; then
    cat "$errors" >&2
    record_result 成功 "$item" "${action}完成"
  else
    rc=$?
    cat "$errors" >&2
    detail="$(awk 'NF && !/^\[INFO\]/ {print substr($0,1,200); exit}' "$errors")"
    record_result 失败 "$item" "${action}失败（退出码 ${rc}）${detail:+，$detail}"
    return 1
  fi
}

package_is_installed() {
  local status
  if [[ "$TARGET_FAMILY" == rpm ]]; then
    rpm -q "$1" >/dev/null 2>&1
  else
    status="$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)"
    [[ "$status" == installed ]]
  fi
}


prepare_apt() {
  command -v apt-get >/dev/null || { warn "缺少 apt-get"; return 1; }
  if [[ -e "$APT_SERVICE_POLICY" || -L "$APT_SERVICE_POLICY" ]]; then
    warn "已有 ${APT_SERVICE_POLICY}，保留目标机策略"
    return 1
  fi
  DEBIAN_FRONTEND=noninteractive apt-get -o APT::Update::Error-Mode=any update || return
  SERVICE_POLICY_TEMP="$(mktemp "${APT_SERVICE_POLICY%/*}/.system-migrate-policy.XXXXXXXX")" || return
  printf '#!/bin/sh\nexit 101\n' >"$SERVICE_POLICY_TEMP" || return
  chmod 0755 "$SERVICE_POLICY_TEMP" || return
  ln -T -- "$SERVICE_POLICY_TEMP" "$APT_SERVICE_POLICY"
}

# Only classify a diagnostic for the requested package as unavailable.
# Failed repositories, broken dependencies and RPM transactions remain errors.
install_rpm_package() {
  local name="$1" output="$TEMP_DIR/rpm-install.log" rc
  if LC_ALL=C "$TARGET_PM" -y install "$name" >"$output" 2>&1; then
    if package_is_installed "$name"; then
      record_result 成功 "软件包 $name" "$TARGET_PM 安装完成"
      return 0
    fi
    rc=1
  else
    rc=$?
  fi
  if ! grep -Eiq 'failed to download metadata|failed to synchronize cache|cannot find a valid baseurl|cannot download repomd|ignoring repositories:' "$output" &&
      grep -Fxq -e "No match for argument: $name" -e "Error: Unable to find a match: $name" \
        -e "No package $name available." -e "No match for argument: $name." "$output"; then
    record_result 跳过 "软件包 $name" "$TARGET_PM 当前仓库无可安装版本"
    return 3
  fi
  cat "$output" >&2
  record_result 失败 "软件包 $name" "$TARGET_PM 安装或 RPM 校验失败（退出码 ${rc}），$(tail -n 1 "$output")"
  return 1
}

# Pin the remote installer to the reviewed copy shipped with this revision.
F2B_FALLBACK=false
readonly F2B_INSTALLER_SHA="00f1aeb011925ac302607ad65357cf28df6fee451dd2c2c9fbd1e5806167827c"
install_migration_fail2ban() {
  local script="$TEMP_DIR/fail2ban-installer.sh"
  if [[ $TARGET_FAMILY == deb ]]; then
    if DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get install -y fail2ban &&
        package_is_installed fail2ban; then return 0; fi
  elif "$TARGET_PM" -y install fail2ban && package_is_installed fail2ban; then
    return 0
  fi
  warn "Fail2Ban 原生安装失败，下载独立安装脚本"
  curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 15 --max-time 120 \
    https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/fail2ban.sh -o "$script" || return
  printf '%s  %s\n' "$F2B_INSTALLER_SHA" "$script" | sha256sum -c - || return
  bash -n "$script" || return
  bash -s -- --install-only < "$script" || return
  command -v fail2ban-client >/dev/null && systemctl cat fail2ban.service >/dev/null || return 1
  F2B_FALLBACK=true
}

install_missing_services() {
  local reconcile="$1" package name unit state diagnostics rc i query
  local -a disable_args missing=()
  local keep_firewall=false
  shift
  case "$TARGET_FAMILY" in
    deb) query=dpkg-query ;;
    rpm) query=rpm ;;
    *) record_result 失败 "软件包" "无法识别目标机包管理器，继续其他恢复项"; return 0 ;;
  esac
  for package in "$@"; do
    name="$(target_package "$package")"
    if [[ "$FAILED_CONFIGS" == *" $package "* ]]; then
      record_result 跳过 "软件包 $name" "目标配置备份不完整"
    elif [[ "$package" == fail2ban ]] && command -v fail2ban-client >/dev/null &&
        command -v fail2ban-server >/dev/null && systemctl cat fail2ban.service >/dev/null 2>&1; then
      record_result 跳过 "软件包 fail2ban" "目标机已有 Fail2Ban 服务"
    elif [[ "$package" == tinyproxy ]] && tp_source_present; then
      record_result 跳过 "软件包 $name" "目标机已安装源码版"
    elif ! command -v "$query" >/dev/null; then
      record_result 失败 "软件包 $name" "目标机缺少 $query"
    elif package_is_installed "$name"; then
      record_result 跳过 "软件包 $name" "目标机已安装"
    elif [[ "$TARGET_PM" == none ]]; then
      record_result 失败 "软件包 $name" "目标机没有适用的安装工具"
    else
      missing+=("$package")
    fi
  done
  [[ ${missing[0]+set} ]] || return 0
  if [[ "$TARGET_FAMILY" == deb ]] && ! run_item "APT" "更新索引并设置临时服务策略" prepare_apt; then
    remove_service_policy
    for package in "${missing[@]}"; do
      record_result 跳过 "软件包 $package" "APT 准备失败"
    done
    return 0
  fi

  for package in "${missing[@]}"; do
    name="$(target_package "$package")"
    unit="$(service_unit "$package" "$TARGET_FAMILY")"
    if [[ "$package" == firewalld ]] && $FIREWALL_MANUAL; then
      if systemctl cat firewalld.service >/dev/null 2>&1; then keep_firewall=true; fi
    fi
    rc=0
    if [[ "$TARGET_FAMILY" == deb && "$name" != tinyproxy && "$name" != fail2ban ]]; then
      if diagnostics="$(trap - ERR; LC_ALL=C apt-get -s install --no-install-recommends "$name" 2>&1)"; then
        :
      else
        rc=$?
        if grep -Fxq -e "E: Unable to locate package $name" \
            -e "E: Package '$name' has no installation candidate" <<<"$diagnostics"; then
          record_result 跳过 "软件包 $name" "目标 APT 无可安装版本"
        else
          printf '%s\n' "$diagnostics" >&2
          FAILED_INSTALLS+=" $package "
          record_result 失败 "软件包 $name" "APT 预演失败（退出码 ${rc}），${diagnostics##*$'\n'}"
        fi
        continue
      fi
    fi
    for ((i=1; i<=FILE_COUNT; i++)); do
      if [[ "${FILE_GROUP[i]}" == "$package" && "${FILE_STATUS[i]}" == ready ]]; then
        FILE_STATUS[i]=pending
      fi
    done
    if [[ "$name" == fail2ban ]]; then
      run_item "软件包 fail2ban" "原生安装或在线兜底" install_migration_fail2ban || rc=$?
    elif [[ "$name" == tinyproxy ]]; then
      tp_try_package "$TARGET_PM" "$TEMP_DIR/tinyproxy.log" || rc=$?
      case "$rc" in
        0) record_result 成功 "软件包 tinyproxy" "$TARGET_PM 安装完成" ;;
        3) ;;  # Missing package, build below.
        *) record_result 失败 "软件包 tinyproxy" "$TARGET_PM 安装失败，$(tail -n 1 "$TEMP_DIR/tinyproxy.log")" ;;
      esac
    elif [[ "$TARGET_FAMILY" == rpm ]]; then
      install_rpm_package "$name" || rc=$?
    else
      DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 run_item "软件包 $name" "安装" \
        apt-get install -y --no-install-recommends "$name" || rc=$?
    fi
    if (( rc == 3 )); then
      [[ "$name" == tinyproxy ]] || continue
      if run_item "Tinyproxy 源码安装" "校验并编译" tp_install_source "$TARGET_PM"; then
        TP_RESULT=$((${#RESTORE_RESULTS[@]} - 1))
        rc=0
      else
        rc=1
      fi
    fi
    if (( rc != 0 )); then
      FAILED_INSTALLS+=" $package "
      rollback_files "$package"
      continue
    fi

    # Prevent boot activation before configuration validation.
    if [[ "$package" == firewalld ]] && $FIREWALL_MANUAL && $keep_firewall; then continue; fi
    if $reconcile || { [[ "$package" == firewalld ]] && $FIREWALL_MANUAL; }; then
      state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
      case "$state" in
        enabled) disable_args=(disable) ;;
        enabled-runtime) disable_args=(--runtime disable) ;;
        *) continue ;;
      esac
      if ! run_item "$unit" "临时禁用自启" systemctl "${disable_args[@]}" "$unit"; then
        FAILED_CONFIGS+=" $package "
        if [[ "$package" == firewalld ]] && $FIREWALL_MANUAL; then
          rollback_files "$package"
        else
          rollback_service "$package"
        fi
      fi
    fi
  done
  remove_service_policy
}

# Only change the distro default worker user in an incoming nginx.conf.
# Do not rewrite arbitrary accounts, certificates, includes or site activation.
adapt_nginx_user() {
  local file="${TARGET_ROOT%/}/etc/nginx/nginx.conf" old new
  case "$SOURCE_FAMILY/$TARGET_FAMILY" in
    deb/rpm) old=www-data; new=nginx ;;
    rpm/deb) old=nginx; new=www-data ;;
    *) return 0 ;;
  esac
  [[ -f "$file" && ! -L "$file" ]] || return 0
  if id -u "$old" >/dev/null 2>&1 || ! id -u "$new" >/dev/null 2>&1; then
    return 0
  fi
  if ! grep -Eq "^[[:space:]]*user[[:space:]]+${old}[[:space:]]*;" "$file"; then
    return 0
  fi
  NGINX_TEMP="$(mktemp "${file}.system-migrate.XXXXXXXX")" || return
  cp -p -- "$file" "$NGINX_TEMP" || return
  sed -E "s/^([[:space:]]*user[[:space:]]+)${old}([[:space:]]*;)/\\1${new}\\2/" "$file" >"$NGINX_TEMP" || return
  mv -f -- "$NGINX_TEMP" "$file" || return
  NGINX_TEMP=""
  log "nginx.conf 工作用户由 $old 转为 $new"
}

restore_labels() {
  local paths="$1"
  [[ -e "${TARGET_ROOT%/}/sys/fs/selinux/enforce" ]] || return 0
  if ! command -v restorecon >/dev/null; then
    warn "SELinux 已启用但缺少 restorecon，请人工核对文件标签"
    return 0
  fi
  # Relabel only restored paths. Never recursively change unrelated files.
  awk -v root="$TARGET_ROOT" '{print root $0}' "$paths" >"$TEMP_DIR/label-paths" || return
  restorecon -i -f "$TEMP_DIR/label-paths"
}

restore_member() {
  local paths="$1"
  shift
  extract_member "$@" || return
  if grep -Fxq 'etc/nginx/nginx.conf' "$paths"; then
    adapt_nginx_user || return
  fi
  restore_labels "$paths"
}

restore_files() {
  local archive="$1" selected="$2" package member path group i
  local -a member_args
  log "还原文件到 /（保留权限、ACL、扩展属性与数字 UID/GID）"
  local -a extract_args=(
    --extract --preserve-permissions --numeric-owner --acls --xattrs
    -C "$TARGET_ROOT"
    --exclude='etc/fstab' --exclude='./etc/fstab'
    --exclude='*/.ssh/authorized_keys'
    --exclude='etc/machine-id' --exclude='var/lib/dbus/machine-id'
    --exclude='.system-migrate' --exclude='.system-migrate/*'
    --exclude='./.system-migrate' --exclude='./.system-migrate/*'
  )
  if $FIREWALL_MANUAL; then
    extract_args+=(--exclude='etc/systemd/system/*firewalld.service'
                   --exclude='etc/systemd/system/dbus-org.fedoraproject.FirewallD1.service')
  fi
  # Do not restore distribution-specific cron boot links on either family.
  extract_args+=(--exclude='etc/systemd/system/*.wants/crond.service'
                 --exclude='etc/systemd/system/*.requires/crond.service')
  # Older archives include systemd's boot links. Reconcile the selected
  # services after validation instead of restoring their links with tar.
  while IFS= read -r package; do
    extract_args+=(
      --exclude="etc/systemd/system/*.wants/${package}.service"
      --exclude="etc/systemd/system/*.requires/${package}.service"
    )
  done <"$selected"
  for ((i=1; i<=FILE_COUNT; i++)); do
    member="${FILE_MEMBER[i]}"
    group="${FILE_GROUP[i]}"
    path="${member#./}"
    path="${path%/}"
    if [[ "$FAILED_CONFIGS" == *" $group "* || "$FAILED_INSTALLS" == *" $group "* ]]; then
      record_result 跳过 "文件 /$path" "关联备份、安装或配置恢复失败"
      continue
    fi
    if [[ "$path" == */.ssh/authorized_keys ]]; then
      # No live write occurs until the final rename. On failure do not replace
      # the target with a potentially stale snapshot.
      if ! run_item "文件 /$path" "合并授权公钥" restore_authorized_keys "$archive" "$member"; then
        if [[ -n "$KEYS_TEMP" ]]; then
          rm -f -- "$KEYS_TEMP"
          KEYS_TEMP=""
        fi
        record_result 跳过 "/$path 回滚" "未提交合并，原授权未被覆盖"
      elif ! restore_labels "$SNAPSHOT_DIR/file-$i.paths"; then
        record_result 失败 "SELinux /$path" "标签恢复失败，已保留合并后的授权文件，请检查 SSH 登录"
      fi
      continue
    fi
    member_args=("${extract_args[@]}")
    # GNU tar would otherwise replace the target SSH directory's owner and
    # mode, even when authorized_keys itself is excluded.
    if grep -Eq '/\.ssh$' "$SNAPSHOT_DIR/file-$i.paths" && [[ "$(tar --version)" == *"GNU tar"* ]]; then
      member_args+=(--no-overwrite-dir)
    fi
    FILE_STATUS[i]=pending
    if run_item "文件 /$path" "解压" restore_member "$SNAPSHOT_DIR/file-$i.paths" "$archive" "$member" "${member_args[@]}"; then
      FILE_RESULT[i]=${#RESTORE_RESULTS[@]}
    else
      FAILED_CONFIGS+=" $group "
      rollback_files "$group"
    fi
  done
}

extract_member() {
  local archive="$1" member="$2"
  shift 2
  case "$archive" in
    *.zip) unzip -p "$archive" | tar "$@" --file - -- "$member" ;;
    *) tar "$@" --file "$archive" -- "$member" ;;
  esac
}

# Parse the optional options field without interpreting quoted commands. Keep
# distinct local restrictions, but never add a second grant for a known key.
merge_key_lines() {
  LC_ALL=C awk '
    function keytype(s) { return s ~ /^(ssh-|ecdsa-|sk-|rsa-sha2-)[A-Za-z0-9@._+-]+$/ }
    {
      sub(/\r$/, "")
      line=$0
      sub(/^[ \t]+/, "", line)
      if (line=="" || line ~ /^#/) { if (!incoming) print; next }
      options=""
      if (!keytype($1)) {
        if (!match(line, /^([^" \t]|"([^"\\]|\\.)*")+/)) {
          if (!incoming) print
          next
        }
        options=substr(line,1,RLENGTH)
        line=substr(line,RLENGTH+1)
        sub(/^[ \t]+/, "", line)
      }
      split(line, fields, /[ \t]+/)
      if (!keytype(fields[1]) || fields[2] !~ /^[A-Za-z0-9+\/]+=*$/) {
        if (!incoming) print
        else invalid++
        next
      }
      key=fields[1] SUBSEP fields[2]
      if (incoming && (key in known)) next
      known[key]=1
      if (!seen[options SUBSEP key]++) print
    }
    END { if (invalid) print "忽略无法识别的备份公钥行数 " invalid > "/dev/stderr" }
  ' "$1" incoming=1 "$2"
}

restore_authorized_keys() {
  local archive="$1" member="$2" target="${TARGET_ROOT%/}/${2#./}"
  local dir="${target%/*}" old="$TEMP_DIR/keys.original" incoming="$TEMP_DIR/keys.incoming"
  local reference owner mode existed=false
  if [[ -L "$dir" || -L "$target" || ( -e "$target" && ! -f "$target" ) ]]; then
    warn "授权文件或目录路径异常，保留目标机原授权"
    return 1
  fi
  read_archive_file "$archive" "$member" >"$incoming" || return
  if [[ -f "$target" ]]; then
    existed=true
    cp -- "$target" "$old" || return
    reference="$target"
  else
    : >"$old" || return
    reference="$dir"
    if [[ ! -d "$dir" ]]; then
      mkdir -m 700 -- "$dir" || return
      reference="${dir%/*}"
    fi
  fi
  owner="$(stat -c '%u:%g:%a' "$reference" 2>/dev/null || stat -f '%u:%g:%Lp' "$reference")" || return
  mode="${owner##*:}"
  owner="${owner%:*}"
  if [[ "$reference" == "${dir%/*}" ]]; then
    chown "$owner" "$dir" || return
  fi
  KEYS_TEMP="$(mktemp "$dir/.authorized_keys.XXXXXXXX")" || return
  merge_key_lines "$old" "$incoming" >"$KEYS_TEMP" || return
  if $existed; then
    if [[ -L "$target" ]] || ! cmp -s "$target" "$old"; then
      warn "合并期间授权文件发生变化，保留目标机当前文件"
      return 1
    fi
    if [[ "$mode" == 600 ]] && cmp -s "$KEYS_TEMP" "$old"; then
      rm -f -- "$KEYS_TEMP" || return
      KEYS_TEMP=""
      return 0
    fi
  elif [[ -e "$target" || -L "$target" ]]; then
    warn "合并期间出现新的授权文件，保留目标机当前文件"
    return 1
  fi
  chmod 0600 "$KEYS_TEMP" || return
  chown "$owner" "$KEYS_TEMP" || return
  mv -f -- "$KEYS_TEMP" "$target" || return
  KEYS_TEMP=""
}

read_archive_file() {
  local archive="$1" member="$2"
  case "$archive" in
    *.zip) unzip -p "$archive" | tar -xOf - -- "$member" ;;
    *) tar -xOf "$archive" -- "$member" ;;
  esac
}

append_mount() {
  local target="$1" line="$2"
  FSTAB_TEMP="$(mktemp "${target}.system-migrate.XXXXXXXX")" || return
  cp -p -- "$target" "$FSTAB_TEMP" || return
  printf '\n%s\n' "$line" >>"$FSTAB_TEMP" || return
  findmnt --verify --tab-file "$FSTAB_TEMP" || return
  mv -f -- "$FSTAB_TEMP" "$target" || return
  FSTAB_TEMP=""
}

restore_fstab() {
  local archive="$1" target="${TARGET_ROOT%/}/etc/fstab" source="${TEMP_DIR}/source.fstab"
  local member line spec mountpoint type options rest uuid device item found=false
  if [[ ! -f "$target" || -L "$target" ]] || ! command -v blkid >/dev/null ||
     ! command -v findmnt >/dev/null; then
    record_result 失败 fstab "目标 fstab 不是普通文件或缺少 blkid/findmnt"
    return 0
  fi
  if ! member="$(list_archive "$archive" | awk '/^(\.\/)?etc\/fstab$/ { print }')"; then
    record_result 失败 fstab "读取归档目录失败"
    return 0
  fi
  if [[ "$member" != etc/fstab && "$member" != ./etc/fstab ]]; then
    record_result 跳过 fstab "备份中缺少唯一的 etc/fstab"
    return 0
  fi
  if ! read_archive_file "$archive" "$member" >"$source"; then
    record_result 失败 fstab "提取源配置失败"
    return 0
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    IFS=$' \t' read -r spec mountpoint type options rest <<<"$line"
    [[ -n "$spec" && "$spec" != \#* ]] || continue
    found=true
    item="fstab ${mountpoint:-未知挂载点}"
    if [[ ! "$spec" =~ ^UUID=([[:alnum:]-]+)$ ]]; then
      record_result 跳过 "$item" "仅合并 UUID 数据盘"
      continue
    fi
    uuid="${BASH_REMATCH[1]}"
    if [[ "$type" == swap || "$mountpoint" != /* || -z "$type" || -z "$options" ]]; then
      record_result 跳过 "$item" "交换分区或条目不完整"
      continue
    fi
    case "$mountpoint" in
      /|/boot|/boot/*|/efi|/efi/*|/usr|/usr/*|/var|/var/*|/etc|/etc/*|/home|/home/*|/root|/root/*|\
      /bin|/sbin|/lib*|/opt|/tmp|/tmp/*|/dev|/dev/*|/run|/run/*|/sys|/sys/*|/proc|/proc/*)
        record_result 跳过 "$item" "保护目标机系统目录"
        continue ;;
    esac
    if ! device="$(trap - ERR; blkid -U "$uuid" 2>/dev/null)" || [[ -z "$device" ]]; then
      record_result 跳过 "$item" "目标机找不到 UUID=$uuid"
      continue
    fi
    if [[ ! -d "$mountpoint" || "$(readlink -f -- "$mountpoint")" != "$mountpoint" ]]; then
      record_result 跳过 "$item" "挂载目录不存在或路径不规范"
      continue
    fi
    if awk -v s="$spec" -v m="$mountpoint" '
      !/^[[:space:]]*#/ && (tolower($1)==tolower(s) || $2==m) { found=1 }
      END { exit !found }
    ' "$target" || findmnt -sn -e -S "$device" >/dev/null ||
       findmnt -rn -S "$device" >/dev/null || findmnt -rn -M "$mountpoint" >/dev/null; then
      record_result 跳过 "$item" "目标机已配置或使用 $device 或 $mountpoint"
      continue
    fi
    if ! run_item "$item" "校验并合并（不挂载）" append_mount "$target" "$line"; then
      record_result 跳过 "$item 回滚" "未提交候选配置，原挂载项未改变"
      if [[ -n "$FSTAB_TEMP" ]]; then
        rm -f -- "$FSTAB_TEMP"
        FSTAB_TEMP=""
      fi
    fi
  done <"$source"
  if ! $found; then
    record_result 跳过 fstab "备份中没有挂载项"
  fi
}

restore_crontabs() {
  local cron_dir="$1" cron_file user found=false
  for cron_file in "$cron_dir"/*; do
    [[ -f "$cron_file" ]] || continue
    found=true
    user="${cron_file##*/}"
    if ! command -v crontab >/dev/null; then
      record_result 跳过 "crontab $user" "目标机没有 crontab 命令"
    elif ! id -- "$user" >/dev/null 2>&1; then
      record_result 跳过 "crontab $user" "目标用户不存在"
    elif [[ ! -f "$SNAPSHOT_DIR/crontabs/$user.saved" && ! -f "$SNAPSHOT_DIR/crontabs/$user.absent" ]]; then
      record_result 跳过 "crontab $user" "缺少可靠的原任务备份"
    elif ! run_item "crontab $user" "导入" crontab -u "$user" "$cron_file"; then
      if rollback_crontab "$user"; then
        rollback_result 成功 "crontab $user" "已恢复原任务"
      else
        rollback_result 失败 "crontab $user" "无法还原原任务"
      fi
    fi
  done
  if ! $found; then
    record_result 跳过 "用户 crontab" "备份中没有用户定时任务"
  fi
}

validate_cron_config() {
  local config="${TARGET_ROOT%/}/etc/crontab" scratch="${TEMP_DIR}/system-crontab.check"
  local users="${TEMP_DIR}/system-crontab.users" user help
  [[ -e "$config" ]] || return 0
  command -v crontab >/dev/null || { warn "缺少 crontab 命令"; return 1; }
  # Convert system entries to user format for the native syntax check.
  : >"$users" || return
  awk -v users="$users" '
    /^[[:space:]]*(#|$)/ || /^[[:space:]]*[[:alnum:]_]+[[:space:]]*=/ { print; next }
    {
      fields = ($1 ~ /^@/ ? 1 : 5)
      if (NF < fields + 2) {
        printf "/etc/crontab:%d: 缺少用户或命令字段\n", NR > "/dev/stderr"
        exit 1
      }
      print $(fields + 1) >> users
      for (i = 1; i <= fields; i++) printf "%s ", $i
      print "/bin/true"
    }
  ' "$config" >"$scratch" || return
  while IFS= read -r user; do
    id -- "$user" >/dev/null 2>&1 || { warn "$config 引用了目标机不存在的用户：$user"; return 1; }
  done <"$users"
  help="$(LC_ALL=C crontab -h 2>&1 || true)"
  if [[ "$TARGET_FAMILY" == rpm && "$help" == *"-T"* ]]; then
    crontab -T "$scratch"
  elif [[ "$TARGET_FAMILY" == deb && "$help" == *'[-n]'* ]]; then
    crontab -n -u root "$scratch"
  else
    warn "当前 crontab 无离线语法检查选项，仅检查了 /etc/crontab 的字段与用户"
  fi
}

validate_service_config() {
  case "$1" in
    fail2ban) fail2ban-client -t ;;
    nginx) nginx -t ;;
    firewalld) firewall-offline-cmd --check-config ;;
    cron|crond) validate_cron_config ;;
    tinyproxy)
      tp_validate "$TP_CONFIG" || return
      warn "Tinyproxy 已检查配置文件和 Port，完整语法由守护进程启动时校验"
      ;;
  esac
}

restore_running_state() {
  local unit="$1" running="$2" reload="$3" source_unit="$4" rc
  if grep -Fxq -- "$source_unit" "$running"; then
    if [[ "$unit" == tinyproxy.service ]]; then
      # A reload cannot apply a new systemd user or a mount namespace.
      RESTARTED=true
      systemctl restart "$unit" || return
      sleep 1 || return
      running_as_proxy || { warn "Tinyproxy 进程 UID 校验失败"; return 1; }
    elif $reload && systemctl is-active --quiet "$unit"; then
      systemctl reload-or-restart "$unit" || return
    else
      systemctl start "$unit" || return
    fi
    systemctl is-active --quiet "$unit" || { warn "$unit 未进入运行状态"; return 1; }
    if [[ "$unit" == fail2ban.service ]] && $F2B_FALLBACK; then
      local attempt
      for attempt in {1..10}; do
        if fail2ban-client status sshd >/dev/null 2>&1; then return 0; fi
        sleep 1
      done
      warn "Fail2Ban sshd jail 未就绪"
      return 1
    fi
  else
    rc=$?
    [[ $rc == 1 ]] || return "$rc"
    if systemctl is-active --quiet "$unit"; then
      systemctl stop "$unit" || return
    fi
  fi
}

restore_enabled_state() {
  local unit="$1" enabled="$2" source_unit="$3" state rc
  if grep -Fxq -- "$source_unit" "$enabled"; then
    systemctl enable "$unit"
  else
    rc=$?
    [[ $rc == 1 ]] || return "$rc"
    state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
    case "$state" in
      enabled) systemctl disable "$unit" ;;
      enabled-runtime) systemctl --runtime disable "$unit" ;;
      disabled|static|masked|indirect|alias|generated|transient|linked|linked-runtime|masked-runtime) ;;
      *) warn "无法确认 $unit 的自启状态"; return 1 ;;
    esac
  fi
}

check_manual_firewall() {
  # Also handle old archives with config files but no package inventory.
  if $FIREWALL_FILES && [[ "$FAILED_CONFIGS $FAILED_INSTALLS" != *" firewalld "* ]]; then
    if command -v firewall-offline-cmd >/dev/null; then
      run_item "firewalld.service 配置" "离线校验" validate_service_config firewalld || rollback_files firewalld
    else
      record_result 跳过 "firewalld.service 配置校验" "缺少 firewall-offline-cmd，启用前请人工核查"
    fi
  fi
  record_result 跳过 "firewalld.service 状态" "${HOST_MATCH}，主机、系统系列或网卡未确认一致，请核对规则后人工开启"
}

# Commit the guard only after runtime and boot state checks. The snapshot
# survives cleanup so a failed rollback can also be inspected manually.
restore_proxy() {
  local running="$1" enabled="$2" pm="$3" unit=tinyproxy.service
  WORK="$SNAPSHOT_DIR/tinyproxy-guard"
  mkdir -m 0700 "$WORK" || return
  ensure_nft "$pm" || return
  apply_guard || return
  if [[ ! -f "$running" ]]; then
    # An old archive may omit service state. Keep the original active state.
    running="$WORK/original-running"
    : >"$running" || return
    if [[ "$(head -n 1 "$SNAPSHOT_DIR/$unit.state")" == active ]]; then
      echo "$unit" >"$running" || return
    fi
  fi
  restore_running_state "$unit" "$running" true "$unit" || return
  if [[ -f "$enabled" ]]; then
    restore_enabled_state "$unit" "$enabled" "$unit" || return
  fi
  "$NFT" list table inet tinyproxy_egress >/dev/null || return
  TP_PENDING=false
  GUARD_PENDING=false
}

restore_services() {
  local selected="$1" service_dir="$2" reload="$3" pm="$4" package unit source_unit ready=true index
  local running="$service_dir/running-services.txt" enabled="$service_dir/enabled-services.txt"
  if ! $FIREWALL_MANUAL || grep -Fvxq firewalld "$selected"; then
    run_item systemd "重新加载单元" systemctl daemon-reload || ready=false
  fi
  while IFS= read -r package; do
    unit="$(service_unit "$package" "$TARGET_FAMILY")"
    source_unit="$(service_unit "$package" "$SOURCE_FAMILY")"
    if [[ "$package" == firewalld ]] && $FIREWALL_MANUAL; then continue; fi
    if ! $ready; then
      record_result 跳过 "$unit" "systemd 重新加载失败"
      rollback_files "$package"
    elif [[ "$FAILED_INSTALLS" == *" $package "* ]]; then
      record_result 跳过 "$unit" "软件包安装失败"
    elif [[ "$FAILED_CONFIGS" == *" $package "* ]]; then
      record_result 跳过 "$unit" "关联配置备份、解压或服务准备失败"
    elif ! systemctl cat "$unit" >/dev/null 2>&1; then
      if [[ "$package" == tinyproxy && ( "$pm" != none || "$TP_PENDING" == true ) ]]; then
        record_result 失败 "$unit" "服务单元不可读，无法执行安全加固"
        rollback_files tinyproxy
      else
        record_result 跳过 "$unit" "目标机没有可读取的服务单元"
      fi
    elif ! run_item "$unit 配置" "校验" validate_service_config "$package"; then
      record_result 跳过 "$unit 状态" "配置校验失败"
      rollback_files "$package"
    elif [[ "$package" == tinyproxy ]]; then
      if [[ ! -f "$running" ]]; then
        record_result 跳过 "$unit 源机运行状态" "缺少清单，沿用目标机原运行状态"
      fi
      if [[ ! -f "$enabled" ]]; then
        record_result 跳过 "$unit 自启" "缺少源机自启清单"
      fi
      if ! run_item "Tinyproxy 安全加固及服务状态" "恢复" restore_proxy "$running" "$enabled" "$pm"; then
        rollback_service tinyproxy
      fi
    else
      if [[ ! -f "$running" ]]; then
        record_result 跳过 "$unit 运行状态" "缺少源机运行状态清单"
      elif ! run_item "$unit 运行状态" "恢复" restore_running_state "$unit" "$running" "$reload" "$source_unit"; then
        rollback_service "$package"
        record_result 跳过 "$unit 自启" "运行状态恢复失败"
        continue
      fi
      if [[ ! -f "$enabled" ]]; then
        record_result 跳过 "$unit 自启" "缺少源机自启清单"
      else
        index=$((${#RESTORE_RESULTS[@]} - 1))
        if ! run_item "$unit 自启" "恢复" restore_enabled_state "$unit" "$enabled" "$source_unit"; then
          if [[ -f "$running" ]]; then
            RESTORE_RESULTS[index]="[已尝试回滚] $unit 运行状态 — 见回滚结果"
            RESTORE_OK=$((RESTORE_OK - 1))
          fi
          rollback_service "$package"
        fi
      fi
    fi
  done <"$selected"
}

restore_main() {
  local archive=""
  local fingerprint_mode=auto
  local do_packages=true do_files=true do_crontabs=true do_services=true do_fstab=false
  local meta_dir selected package no_services="源机未安装可迁移服务"
  local -a packages=()
  while (($#)); do
    case "$1" in
      -a|--archive) [[ $# -ge 2 ]] || die "$1 缺少参数"; archive="$2"; shift 2 ;;
      --skip-packages) do_packages=false; shift ;;
      --skip-files) do_files=false; shift ;;
      --restore-fstab) do_fstab=true; shift ;;
      --fingerprint-mode)
        case "${2:-}" in auto|strict) fingerprint_mode="$2" ;; *) die "指纹模式应为 auto 或 strict" ;; esac
        shift 2 ;;
      --allow-cross-host)
        case "${2:-}" in
          fstab|mysql|postgresql|redis|docker|containerd|mongodb|rabbitmq) ALLOW_CROSS+=" $2 " ;;
          *) die "不支持该跨机放行项，请查看 --help" ;;
        esac
        shift 2 ;;
      --skip-crontabs) do_crontabs=false; shift ;;
      --skip-services) do_services=false; shift ;;
      --dry-run) DRY_RUN=true; shift ;;
      -y|--yes) ASSUME_YES=true; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "未知恢复选项：$1" ;;
    esac
  done
  [[ -n "${archive}" ]] || die "restore 必须指定 --archive"
  require_command tar
  validate_archive "${archive}"
  extract_metadata "${archive}"
  meta_dir="${TEMP_DIR}/.system-migrate"
  selected="${TEMP_DIR}/migration-packages.txt"
  show_manifest "${meta_dir}/manifest"
  compare_fingerprint "$meta_dir"
  if [[ "$fingerprint_mode" == strict && "$HOST_MATCH" != SAME_SYSTEM ]]; then
    die "strict 仅允许原系统恢复，当前判断 $HOST_MATCH"
  fi
  list_migratable_packages "$meta_dir" >"$selected"
  while IFS= read -r package; do
    packages+=("$package")
  done <"$selected"

  printf '\n--- 恢复计划 ---\n'
  printf '当前执行脚本: %s\n源机清单: %s，目标系统: %s，安装工具: %s\n' \
    "$SCRIPT_VERSION" "$SOURCE_FAMILY" "$TARGET_FAMILY" "$TARGET_PM"
  printf '安装缺失软件: %s\n' "$do_packages"
  if $do_packages && grep -Fxq fail2ban "$selected"; then
    printf 'Fail2Ban 原生安装失败时将下载并校验仓库 install/fail2ban.sh，按目标机配置 SSH 防护\n'
  fi
  if $do_services && grep -Fxq tinyproxy "$selected"; then
    printf 'Tinyproxy 服务加固：非 root 运行，nftables 限制公网出站，专用 DNS 223.5.5.5 和 223.6.6.6\n'
  fi
  if $do_packages && grep -Fxq tinyproxy "$selected"; then
    printf 'Tinyproxy 缺包时将下载并编译官方源码，首次无配置时允许全部 IPv4 来源\n'
  fi
  while IFS= read -r package; do
    printf '  %s -> %s (%s)\n' "$package" "$(target_package "$package")" "$(service_unit "$package" "$TARGET_FAMILY")"
  done <"$selected"
  printf '源机已安装的迁移服务: %s\n' "$(paste -sd ' ' "$selected")"
  printf '覆盖还原文件: %s\n' "${do_files}"
  if $do_files && [[ "$SOURCE_FAMILY" != "$TARGET_FAMILY" ]] && grep -Fxq nginx "$selected"; then
    printf 'Nginx 跨系列迁移会检查默认工作用户。请核对站点启用状态、模块及证书路径。\n'
  fi
  if $do_files; then
    printf 'SSH authorized_keys: 保留目标机授权，合并去重\n'
  fi
  if $do_fstab && ! allow_item fstab; then
    printf '合并 fstab 数据盘: false（指纹限制）\n'
  else
    printf '合并 fstab 数据盘: %s\n' "$do_fstab"
  fi
  if ! same_host && $do_files; then
    printf '服务原始数据默认跳过，显式放行项 %s\n' "${ALLOW_CROSS:-无}"
  fi
  printf '恢复 crontab:  %s\n' "${do_crontabs}"
  printf '恢复服务状态: %s\n' "${do_services}"
  if $do_services && $FIREWALL_MANUAL; then
    printf 'firewalld 状态: 跳过（人工启用）\n'
  fi
  printf '目标机原配置备份: /var/backups/system-migrate.*（实际恢复时创建）\n'
  printf '目标主机:     %s\n' "$(hostname -f 2>/dev/null || hostname)"

  if ${DRY_RUN}; then
    log "dry-run 完成，未修改系统"
    return 0
  fi

  require_root
  warn "恢复会安装软件并覆盖目标机上的同名文件。建议先对目标机做快照。"
  warn "用户账号数据库不会自动覆盖；不存在的用户需先创建，避免 UID/GID 不一致。"
  if ! $FIREWALL_MANUAL && ${do_services} && grep -Fxq 'firewalld' "$selected"; then
    warn "按源机状态应用 firewalld 可能影响当前连接，请先核对网卡、zone 和管理端口。"
  fi
  confirm "确认执行上述恢复计划吗？" || die "操作已取消"

  require_command flock
  exec 9>/run/lock/system-migrate.lock
  flock -n 9 || die "已有系统恢复任务正在运行"
  local backup_parent="${TARGET_ROOT%/}/var/backups" fstab_ready=false
  mkdir -p -- "$backup_parent"
  SNAPSHOT_DIR="$(mktemp -d "$backup_parent/system-migrate.XXXXXXXX")"
  log "目标机原配置备份目录 $SNAPSHOT_DIR"
  tp_select_config
  if $do_files; then
    prepare_files "$archive"
  fi
  if $do_fstab && allow_item fstab; then
    local fstab="${TARGET_ROOT%/}/etc/fstab"
    if [[ -f "$fstab" && ! -L "$fstab" ]] && cp -a -- "$fstab" "$SNAPSHOT_DIR/fstab"; then
      fstab_ready=true
    else
      record_result 失败 "备份 fstab" "无法安全保存原配置，未合并"
    fi
  fi
  if $do_crontabs; then
    mkdir -- "$SNAPSHOT_DIR/crontabs"
    prepare_crontabs "$meta_dir/crontabs"
  fi
  if $do_services && [[ -s "$selected" ]]; then
    prepare_services "$selected"
  fi
  if [[ "$SOURCE_FAMILY" == unknown ]]; then
    no_services="备份缺少 dpkg 或 RPM 清单"
  fi
  if ! $do_packages; then
    record_result 跳过 "软件包" "--skip-packages"
  elif [[ -s "$selected" ]]; then
    install_missing_services "$do_services" "${packages[@]}"
  else
    record_result 跳过 "软件包" "$no_services"
  fi
  if $do_files; then
    restore_files "$archive" "$selected"
  else
    record_result 跳过 "文件" "--skip-files"
  fi
  if $do_fstab && ! allow_item fstab; then
    record_result 跳过 fstab "${HOST_MATCH}，未放行跨机挂载配置"
  elif $do_fstab; then
    if $fstab_ready && cmp -s "$fstab" "$SNAPSHOT_DIR/fstab"; then
      restore_fstab "$archive"
    else
      record_result 跳过 fstab "原配置未备份或备份后有变更"
    fi
  else
    record_result 跳过 fstab "未指定 --restore-fstab"
  fi
  if $do_crontabs; then
    restore_crontabs "$meta_dir/crontabs"
  else
    record_result 跳过 "用户 crontab" "--skip-crontabs"
  fi
  if $do_services && $FIREWALL_MANUAL && { $FIREWALL_FILES || grep -Fxq firewalld "$selected"; }; then
    check_manual_firewall
  fi
  if ! $do_services; then
    record_result 跳过 "服务" "--skip-services"
    if grep -Fxq tinyproxy "$selected"; then record_result 跳过 "Tinyproxy 安全加固" "--skip-services"; fi
  elif [[ -s "$selected" ]]; then
    local guard_pm=none
    if $do_packages; then guard_pm="$TARGET_PM"; fi
    restore_services "$selected" "$meta_dir/systemd" "$do_files" "$guard_pm"
  else
    record_result 跳过 "服务" "$no_services"
  fi
  if $TP_PENDING && ! $do_services; then
    run_item "Tinyproxy 配置" "校验" tp_validate "$TP_CONFIG" || rollback_files tinyproxy
  fi
  TP_PENDING=false
  restore_summary
}

main() {
  local action="${1:-}"
  case "${action}" in
    --version|-V) printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION" ;;
    backup) shift; backup_main "$@" ;;
    restore) shift; restore_main "$@" ;;
    inspect|compare) shift; inspect_main "$action" "$@" ;;
    fingerprint)
      case "${2:-}" in
        -h|--help) usage ;;
        '') collect_fingerprint ;;
        *) die "未知 fingerprint 选项" ;;
      esac ;;
    -h|--help|help) usage ;;
    '') usage; exit 1 ;;
    *) die "未知操作：${action}（应为 backup、restore、inspect、fingerprint 或 compare）" ;;
  esac
}

main "$@"
