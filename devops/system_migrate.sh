#!/usr/bin/env bash
# Debian/Ubuntu 系统备份与迁移脚本
# 备份：root 的 .ssh、fstab、Nginx/Tinyproxy/firewalld 配置、crontab 和迁移元数据
# 恢复：安装源机已安装的四项服务、还原并检查配置、恢复服务启用和运行状态

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_VERSION="1.0.0"
readonly APT_SERVICE_POLICY="/usr/sbin/policy-rc.d"

TEMP_DIR=""
PARTIAL_ARCHIVE=""
SERVICE_POLICY_TEMP=""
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
  remove_service_policy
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
      --skip-packages        不安装源机已安装的 nginx、tinyproxy、cron、firewalld
                             默认跳过目标 APT 找不到或没有安装候选的包，并列出清单
      --skip-files           不恢复文件
      --skip-crontabs        不恢复用户 crontab
      --skip-services        不按备份校正选定服务的启用和运行状态
      --dry-run              只显示恢复计划，不做任何更改
  -y, --yes                  不询问确认（适合自动化）

inspect 只读取备份包，显示来源机器、时间、系统版本和内容概要。

默认文件范围：
  /root/.ssh /etc/fstab /etc/crontab
  /etc/nginx/nginx.conf /etc/nginx/sites-available/default /etc/nginx/conf.d
  /etc/tinyproxy /etc/firewalld（存在时备份整个配置目录）
  用户 crontab 仍通过 crontab 命令导出并保存到备份元数据。
  其他文件或目录可用 --include 添加，例如 --include /home/alice/.ssh。
  恢复按源机安装记录选服务，校验配置后按源机记录启用和运行服务。
  firewalld 的规则可能影响管理连接，请先核对目标机的网卡与管理端口。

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

collect_metadata() {
  local meta_dir="$1"
  mkdir -p "${meta_dir}/apt" "${meta_dir}/systemd" "${meta_dir}/crontabs" \
    "${meta_dir}/accounts" "${meta_dir}/inventory"

  {
    printf 'format_version=1\n'
    printf 'script_version=%s\n' "${SCRIPT_VERSION}"
    printf 'created_at=%s\n' "$(date --iso-8601=seconds)"
    printf 'hostname=%s\n' "$(hostname -f 2>/dev/null || hostname)"
    printf 'kernel=%s\n' "$(uname -srmo)"
    if [[ -r /etc/os-release ]]; then
      # shellcheck disable=SC1091
      . /etc/os-release
      printf 'os_id=%s\n' "${ID:-unknown}"
      printf 'os_version=%s\n' "${VERSION_ID:-unknown}"
      printf 'os_pretty_name=%s\n' "${PRETTY_NAME:-unknown}"
    fi
  } >"${meta_dir}/manifest"

  if command -v dpkg-query >/dev/null 2>&1; then
    dpkg-query -W -f='${binary:Package}\t${Version}\t${Architecture}\t${db:Status-Abbrev}\n' \
      >"${meta_dir}/apt/dpkg-packages.tsv"
  fi
  write_if_command "${meta_dir}/apt/manual-packages.txt" apt-mark showmanual
  write_if_command "${meta_dir}/apt/held-packages.txt" apt-mark showhold
  if command -v debconf-get-selections >/dev/null 2>&1; then
    debconf-get-selections >"${meta_dir}/apt/debconf-selections.txt" 2>/dev/null || true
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
    /etc/tinyproxy /etc/firewalld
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
    -e 's/^script_version=/脚本版本: /p' \
    "${manifest}"
}

inspect_main() {
  local archive=""
  while (($#)); do
    case "$1" in
      -a|--archive) [[ $# -ge 2 ]] || die "$1 缺少参数"; archive="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "未知 inspect 选项：$1" ;;
    esac
  done
  [[ -n "${archive}" ]] || die "inspect 必须指定 --archive"
  require_command tar
  validate_archive "${archive}"
  extract_metadata "${archive}"
  show_manifest "${TEMP_DIR}/.system-migrate/manifest"
  printf '\n--- 内容概要 ---\n'
  printf '压缩包大小: %s\n' "$(du -h -- "${archive}" | awk '{print $1}')"
  printf '归档条目数: %s\n' "$(list_archive "${archive}" | wc -l | tr -d ' ')"
  printf '待迁移服务包:\n'
  list_migratable_packages "${TEMP_DIR}/.system-migrate/apt/dpkg-packages.tsv"
  printf '用户 crontab: %s\n' "$(find "${TEMP_DIR}/.system-migrate/crontabs" -type f 2>/dev/null | wc -l | tr -d ' ')"
}

list_migratable_packages() {
  local inventory="$1"
  if [[ ! -r "$inventory" ]]; then
    warn "备份缺少 dpkg 安装清单，无法确认源机安装的服务包"
    return 0
  fi
  awk -F '\t' '
    $4 ~ /^.i[[:space:]]*$/ {
      sub(/:[^:]+$/, "", $1)
      if ($1 ~ /^nginx-(core|full|light|extras)$/) $1 = "nginx"
      installed[$1] = 1
    }
    END {
      n = split("nginx tinyproxy cron firewalld", wanted, " ")
      for (i = 1; i <= n; i++) if (installed[wanted[i]]) print wanted[i]
    }
  ' "$inventory"
}

install_apt_batch() {
  local skipped_file="$1"
  shift
  local -a packages=("$@") remaining=() missing=()
  local diagnostics rc line name package unavailable

  while ((${#packages[@]})); do
    # Let APT resolve aliases and virtual packages before deciding what to skip.
    # Handle simulation errors here. The subshell must not run restore cleanup.
    if diagnostics="$(trap - ERR EXIT; LC_ALL=C apt-get -s install --no-install-recommends "${packages[@]}" 2>&1)"; then
      DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
        apt-get install -y --no-install-recommends "${packages[@]}"
      return
    else
      rc=$?
    fi

    missing=()
    while IFS= read -r line; do
      case "$line" in
        'E: Unable to locate package '*) name="${line#E: Unable to locate package }" ;;
        "E: Package '"*"' has no installation candidate")
          name="${line#E: Package \'}"
          name="${name%\' has no installation candidate}"
          ;;
        E:*)
          printf '%s\n' "$diagnostics" >&2
          return "$rc"
          ;;
        *) continue ;;
      esac

      # Only skip packages explicitly requested in this batch.
      unavailable=false
      for package in "${packages[@]}"; do
        if [[ "$package" == "$name" ]]; then
          unavailable=true
          break
        fi
      done
      if ! ${unavailable}; then
        printf '%s\n' "$diagnostics" >&2
        return "$rc"
      fi
      missing+=("$name")
    done <<< "$diagnostics"

    if ((${#missing[@]} == 0)); then
      printf '%s\n' "$diagnostics" >&2
      return "$rc"
    fi

    remaining=()
    for package in "${packages[@]}"; do
      unavailable=false
      for name in "${missing[@]}"; do
        if [[ "$package" == "$name" ]]; then
          unavailable=true
          break
        fi
      done
      if ${unavailable}; then
        warn "目标 APT 无可安装版本，跳过：${package}"
        printf '%s\n' "$package" >>"$skipped_file"
      else
        remaining+=("$package")
      fi
    done
    [[ ${remaining[0]+set} ]] || return 0
    packages=("${remaining[@]}")
  done
}

package_is_installed() {
  local status
  status="$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)"
  [[ "$status" == installed ]]
}

install_missing_services() {
  local reconcile_services="$1" package unit state
  shift
  local skipped_file="${TEMP_DIR}/apt-skipped-packages.txt"
  local -a missing=()
  for package in "$@"; do
    if ! package_is_installed "$package"; then
      missing+=("$package")
    fi
  done
  [[ ${missing[0]+set} ]] || return 0
  require_command apt-get
  [[ ! -e "$APT_SERVICE_POLICY" && ! -L "$APT_SERVICE_POLICY" ]] \
    || die "已存在 ${APT_SERVICE_POLICY}。请先按目标机策略安装所需服务，再用 --skip-packages 恢复。"

  log "更新 APT 索引"
  DEBIAN_FRONTEND=noninteractive apt-get -o APT::Update::Error-Mode=any update

  # Ubuntu package hooks use policy-rc.d to check whether a service may start.
  # Publish the executable atomically without overwriting an administrator's policy.
  SERVICE_POLICY_TEMP="$(mktemp "${APT_SERVICE_POLICY%/*}/.system-migrate-policy.XXXXXXXX")"
  printf '#!/bin/sh\nexit 101\n' >"$SERVICE_POLICY_TEMP"
  chmod 0755 "$SERVICE_POLICY_TEMP"
  ln -T -- "$SERVICE_POLICY_TEMP" "$APT_SERVICE_POLICY" || die "无法创建临时 APT 服务策略"
  install_apt_batch "$skipped_file" "${missing[@]}"
  remove_service_policy

  # Maintainer scripts can create boot links independently of policy-rc.d.
  # Clear the new defaults until the restored configuration has been checked.
  if ${reconcile_services}; then
    for package in "${missing[@]}"; do
      package_is_installed "$package" || continue
      unit="${package}.service"
      state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
      case "$state" in
        enabled) systemctl disable "$unit" ;;
        enabled-runtime) systemctl --runtime disable "$unit" ;;
      esac
    done
  fi

  if [[ -s "$skipped_file" ]]; then
    warn "以下 APT 包在目标系统无可安装版本，已跳过："
    LC_ALL=C sort -u "$skipped_file" >&2
  fi
}

restore_files() {
  local archive="$1" selected="$2" package
  log "还原文件到 /（保留权限、ACL、扩展属性与数字 UID/GID）"
  local -a extract_args=(
    --extract --preserve-permissions --numeric-owner --acls --xattrs
    -C /
    --exclude='.system-migrate' --exclude='.system-migrate/*'
    --exclude='./.system-migrate' --exclude='./.system-migrate/*'
  )
  # Older archives include systemd's boot links. Reconcile the selected
  # services after validation instead of restoring their links with tar.
  while IFS= read -r package; do
    extract_args+=(
      --exclude="etc/systemd/system/*.wants/${package}.service"
      --exclude="etc/systemd/system/*.requires/${package}.service"
    )
  done <"$selected"
  case "$(archive_type "${archive}")" in
    tar)    tar "${extract_args[@]}" --file "${archive}" ;;
    tar.gz) tar "${extract_args[@]}" --gzip --file "${archive}" ;;
    zip)    unzip -p "${archive}" | tar "${extract_args[@]}" --file - ;;
  esac
}

restore_crontabs() {
  local cron_dir="$1" cron_file user
  [[ -d "${cron_dir}" ]] || return 0
  command -v crontab >/dev/null 2>&1 || { warn "目标系统没有 crontab 命令，跳过用户定时任务"; return 0; }
  for cron_file in "${cron_dir}"/*; do
    [[ -f "${cron_file}" ]] || continue
    user="${cron_file##*/}"
    if id "${user}" >/dev/null 2>&1; then
      crontab -u "${user}" "${cron_file}"
      log "已恢复用户 crontab：${user}"
    else
      warn "目标系统不存在用户 ${user}，跳过其 crontab"
    fi
  done
}

validate_cron_config() {
  local config="/etc/crontab" scratch="${TEMP_DIR}/system-crontab.check"
  local users="${TEMP_DIR}/system-crontab.users" user help
  [[ -e "$config" ]] || return 0
  require_command crontab
  # Convert system entries to user format for the native syntax check.
  : >"$users"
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
  ' "$config" >"$scratch"
  while IFS= read -r user; do
    id -- "$user" >/dev/null 2>&1 || die "$config 引用了目标机不存在的用户：$user"
  done <"$users"
  help="$(LC_ALL=C crontab -h 2>&1 || true)"
  if [[ "$help" == *'[-n]'* ]]; then
    crontab -n -u root "$scratch"
  else
    warn "当前 crontab 无离线语法检查选项，仅检查了 /etc/crontab 的字段与用户"
  fi
}

validate_service_configs() {
  local selected="$1" validated="$2" package unit
  : >"$validated"
  while IFS= read -r package; do
    unit="${package}.service"
    if ! systemctl cat "$unit" >/dev/null 2>&1; then
      warn "目标机没有 ${unit}，跳过配置校验和状态恢复"
      continue
    fi
    log "校验 $unit 的配置"
    case "$package" in
      nginx) nginx -t ;;
      firewalld) firewall-offline-cmd --check-config ;;
      cron) validate_cron_config ;;
      tinyproxy)
        # The Ubuntu build has no offline test mode. Never launch a listener here.
        if ! awk '
          tolower($1) == "port" {
            if (NF != 2 || $2 !~ /^[0-9]+$/ || $2 < 1 || $2 > 65535) bad = 1
            found = 1
          }
          END { exit (bad || !found) }
        ' /etc/tinyproxy/tinyproxy.conf; then
          die "Tinyproxy 配置不可读或 Port 无效"
        fi
        warn "Tinyproxy 已检查配置文件和 Port，完整语法由守护进程启动时校验"
        ;;
    esac
    printf '%s\n' "$unit" >>"$validated"
  done <"$selected"
}

restore_services() {
  local validated="$1" service_dir="$2" reload_configs="$3" unit state
  [[ -s "$validated" ]] || return 0
  if [[ ! -f "$service_dir/enabled-services.txt" ]]; then
    warn "备份缺少源机服务启用状态，保留目标机的启用状态"
  fi
  if [[ ! -f "$service_dir/running-services.txt" ]]; then
    warn "备份缺少源机服务运行状态，保留目标机的运行状态"
  fi
  while IFS= read -r unit; do
    if [[ -f "$service_dir/running-services.txt" ]]; then
      if grep -Fxq -- "$unit" "$service_dir/running-services.txt"; then
        if ${reload_configs} && systemctl is-active --quiet "$unit"; then
          systemctl reload-or-restart "$unit"
        else
          systemctl start "$unit"
        fi
        systemctl is-active --quiet "$unit" || die "$unit 未进入运行状态"
      elif systemctl is-active --quiet "$unit"; then
        systemctl stop "$unit"
      fi
    fi
    if [[ -f "$service_dir/enabled-services.txt" ]]; then
      if grep -Fxq -- "$unit" "$service_dir/enabled-services.txt"; then
        systemctl enable "$unit"
      else
        state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
        case "$state" in
          enabled) systemctl disable "$unit" ;;
          enabled-runtime) systemctl --runtime disable "$unit" ;;
        esac
      fi
    fi
  done <"$validated"
}

restore_main() {
  local archive=""
  local do_packages=true do_files=true do_crontabs=true do_services=true
  local meta_dir selected validated package
  local -a packages=()
  while (($#)); do
    case "$1" in
      -a|--archive) [[ $# -ge 2 ]] || die "$1 缺少参数"; archive="$2"; shift 2 ;;
      --skip-packages) do_packages=false; shift ;;
      --skip-files) do_files=false; shift ;;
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
  validated="${TEMP_DIR}/validated-services.txt"
  show_manifest "${meta_dir}/manifest"
  list_migratable_packages "${meta_dir}/apt/dpkg-packages.tsv" >"$selected"
  while IFS= read -r package; do
    packages+=("$package")
  done <"$selected"

  printf '\n--- 恢复计划 ---\n'
  printf '安装 APT 软件: %s\n' "${do_packages}"
  printf '源机已安装的迁移服务: %s\n' "$(paste -sd ' ' "$selected")"
  printf '覆盖还原文件: %s\n' "${do_files}"
  printf '恢复 crontab:  %s\n' "${do_crontabs}"
  printf '恢复服务状态: %s\n' "${do_services}"
  printf '目标主机:     %s\n' "$(hostname -f 2>/dev/null || hostname)"

  if ${DRY_RUN}; then
    log "dry-run 完成，未修改系统"
    return 0
  fi

  require_root
  warn "恢复会安装软件并覆盖目标机上的同名文件。建议先对目标机做快照。"
  warn "用户账号数据库不会自动覆盖；不存在的用户需先创建，避免 UID/GID 不一致。"
  if ${do_services} && grep -Fxq 'firewalld' "$selected"; then
    warn "按源机状态应用 firewalld 可能影响当前连接，请先核对网卡、zone 和管理端口。"
  fi
  confirm "确认执行上述恢复计划吗？" || die "操作已取消"

  require_command flock
  exec 9>/run/lock/system-migrate.lock
  flock -n 9 || die "已有系统恢复任务正在运行"
  if [[ ${packages[0]+set} ]]; then
    ${do_services} && require_command systemctl
    if ${do_packages}; then
      require_command dpkg-query
      install_missing_services "$do_services" "${packages[@]}"
    fi
  fi
  if ${do_files}; then
    restore_files "${archive}" "$selected"
  fi
  if ${do_services} && [[ -s "$selected" ]]; then
    systemctl daemon-reload
    validate_service_configs "$selected" "$validated"
  fi
  if ${do_crontabs}; then
    restore_crontabs "${meta_dir}/crontabs"
  fi
  if ${do_services} && [[ -s "$selected" ]]; then
    restore_services "$validated" "${meta_dir}/systemd" "$do_files"
  fi

  log "恢复完成。建议检查网络、用户 UID/GID、数据库一致性及服务日志后再切换流量。"
}

main() {
  local action="${1:-}"
  case "${action}" in
    backup) shift; backup_main "$@" ;;
    restore) shift; restore_main "$@" ;;
    inspect) shift; inspect_main "$@" ;;
    -h|--help|help) usage ;;
    '') usage; exit 1 ;;
    *) die "未知操作：${action}（应为 backup、restore 或 inspect）" ;;
  esac
}

main "$@"
