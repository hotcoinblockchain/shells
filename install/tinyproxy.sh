#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
readonly TARGET_ROOT="/"
log() { printf '[INFO] %s\n' "$*" >&2; }
warn() { printf '[WARN] %s\n' "$*" >&2; }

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


WORK=""
POLICY=/usr/sbin/policy-rc.d
NATIVE_PENDING=false
WAS_ENABLED=false
WAS_ACTIVE=false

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

remove_policy() {
  if [[ -f "$WORK/policy" && "$POLICY" -ef "$WORK/policy" ]]; then
    rm -f -- "$POLICY"
  fi
}

restore_configs() {
  local path
  for path in etc/tinyproxy.conf etc/tinyproxy/tinyproxy.conf; do
    if [[ -f "$WORK/$path" ]]; then
      cp -a -- "$WORK/$path" "$TARGET_ROOT$path" || return
    fi
  done
}

finish() {
  local rc=$? failed=false
  trap - EXIT
  remove_policy || failed=true
  if $GUARD_PENDING; then restore_guard || failed=true; fi
  if $TP_PENDING; then
    tp_rollback || failed=true
  elif $NATIVE_PENDING; then
    if ! $WAS_ACTIVE && systemctl is-active --quiet tinyproxy.service; then
      systemctl stop tinyproxy.service || failed=true
    fi
    if ! $WAS_ENABLED && systemctl is-enabled --quiet tinyproxy.service; then
      systemctl disable tinyproxy.service || failed=true
    fi
    if [[ -f "$WORK/stock" ]]; then cp -a "$WORK/stock" "$TP_CONFIG" || failed=true; fi
    restore_configs || failed=true
  fi
  if (( rc != 0 )); then
    if $WAS_ACTIVE && $RESTARTED; then systemctl start tinyproxy.service || failed=true; fi
  fi
  if $failed; then
    warn "回滚或清理失败，保留现场 $WORK"
    exit 1
  fi
  rm -rf -- "$WORK"
  if (( rc != 0 )); then warn "安装或加固失败，已回滚本次改动，软件包和依赖保留。原服务可能没有出站限制"; fi
  exit "$rc"
}

install_package() {
  local pm="$1" output="$WORK/install.log" rc=0
  if [[ "$pm" == apt-get ]]; then
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
    apt-get -o APT::Update::Error-Mode=any update
    if [[ ! -e "$POLICY" && ! -L "$POLICY" ]]; then
      printf '#!/bin/sh\nexit 101\n' >"$WORK/policy"
      chmod 755 "$WORK/policy"
      ln -T -- "$WORK/policy" "$POLICY"
    fi
  fi
  tp_try_package "$pm" "$output" || rc=$?
  if (( rc == 3 )); then
    NATIVE_PENDING=false
    tp_install_source "$pm"
    return
  fi
  (( rc == 0 )) || return 1
  local original="$TP_CONFIG"
  tp_select_config
  [[ -f "$TP_CONFIG" && ! -L "$TP_CONFIG" ]] || return 1
  cp -a "$TP_CONFIG" "$WORK/stock"
  restore_configs
  if [[ -f "$WORK/${original#"$TARGET_ROOT"}" ]]; then
    if [[ "$TP_CONFIG" != "$original" ]]; then cp -a "$original" "$TP_CONFIG"; fi
  else
    awk 'tolower($1)!="allow" && tolower($1)!="listen" {print}
         END {print "Listen 0.0.0.0\nAllow 0.0.0.0/0"}' "$WORK/stock" >"$TP_CONFIG"
    warn "新配置允许全部 IPv4 来源，请通过防火墙和安全组限制代理端口"
  fi
}

main() {
  local pm path installed=false
  if [[ ${1:-} == --help ]]; then echo "sudo bash tinyproxy.sh  # 安装或复查 tinyproxy 权限与公网出站规则"; return; fi
  [[ $# == 0 && $EUID == 0 ]] || { warn "请使用 root 执行"; return 1; }
  exec 9>/run/lock/system-migrate.lock
  flock -n 9 || { warn "已有安装或恢复任务正在运行"; return 1; }
  systemctl show --property=Version >/dev/null
  tp_select_config
  if command -v rpm >/dev/null && command -v dnf >/dev/null; then pm=dnf
  elif command -v rpm >/dev/null && command -v yum >/dev/null; then pm=yum
  elif command -v apt-get >/dev/null; then pm=apt-get
  else warn "缺少 apt-get、dnf 或 yum"; return 1; fi
  if tp_source_present || tp_native_installed "$pm"; then
    installed=true
    log "Tinyproxy 已安装，复查服务权限和出站策略"
  elif systemctl cat tinyproxy.service >/dev/null 2>&1 || command -v tinyproxy >/dev/null; then
    warn "发现自定义 Tinyproxy 安装，未覆盖"
    return 1
  fi
  WORK="$(mktemp -d "${TARGET_ROOT%/}/usr/sbin/.tinyproxy.XXXXXXXX")"
  trap finish EXIT
  trap 'exit 130' INT TERM HUP
  mkdir -p "$WORK/etc/tinyproxy"
  for path in etc/tinyproxy.conf etc/tinyproxy/tinyproxy.conf; do
    [[ ! -L "$TARGET_ROOT$path" && ! -L "${TARGET_ROOT}etc/tinyproxy" ]] || return 1
    if [[ -f "$TARGET_ROOT$path" ]]; then cp -a "$TARGET_ROOT$path" "$WORK/$path"; fi
  done
  systemctl is-enabled --quiet tinyproxy.service && WAS_ENABLED=true
  systemctl is-active --quiet tinyproxy.service && WAS_ACTIVE=true
  NATIVE_PENDING=true
  if ! $installed; then install_package "$pm"; fi
  tp_validate "$TP_CONFIG"
  ensure_nft "$pm"
  remove_policy
  apply_guard
  if $CHANGED || ! systemctl is-active --quiet tinyproxy.service || ! running_as_proxy; then
    RESTARTED=true
    systemctl restart tinyproxy.service
    sleep 1
  fi
  systemctl is-active --quiet tinyproxy.service
  running_as_proxy || { warn "Tinyproxy 实际进程 UID 校验失败"; return 1; }
  "$NFT" list table inet tinyproxy_egress >/dev/null
  if ! $WAS_ENABLED; then systemctl enable tinyproxy.service; fi
  GUARD_PENDING=false
  TP_PENDING=false
  NATIVE_PENDING=false
  log "已确认 tinyproxy 用户运行，仅允许公网出站，服务专用 DNS 223.5.5.5 和 223.6.6.6"
  log "Tinyproxy 已启动，配置文件 $TP_CONFIG"
}

main "$@"
