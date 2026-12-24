#!/usr/bin/env bash

set -Eeuo pipefail

readonly DEFAULT_DOCKER_ROOT="${DEFAULT_DOCKER_ROOT:-/var/lib/docker}"
readonly DOCKER_CONFIG_FILE="${DOCKER_CONFIG_FILE:-/etc/docker/daemon.json}"
readonly DOCKER_COMPOSE_BIN="${DOCKER_COMPOSE_BIN:-/usr/local/bin/docker-compose}"
readonly COMPOSE_RELEASE_BASE="${COMPOSE_RELEASE_BASE:-https://github.com/docker/compose/releases}"
readonly LOCK_FILE="${LOCK_FILE:-/run/lock/hotcoin-docker-manager.lock}"
readonly OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
readonly ALINUX_DOCKER_REPO_URL="${ALINUX_DOCKER_REPO_URL:-https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo}"
readonly ALINUX_DOCKER_REPO_FILE="${ALINUX_DOCKER_REPO_FILE:-/etc/yum.repos.d/docker-ce.repo}"
CONFIG_CHANGED=false
OS_ID=""
OS_VERSION_ID=""
OS_FAMILY=""
COMPOSE_WORK_DIR=""
COMPOSE_TARGET_TMP=""
COMPOSE_ROLLBACK=""
COMPOSE_HAD_TARGET=false
COMPOSE_TARGET_REPLACED=false
COMPOSE_COMMITTED=false
REPO_ROLLBACK=""
REPO_HAD_FILE=false
REPO_CHANGED=false
REPO_COMMITTED=false

log() {
    printf '[docker.sh] %s\n' "$*"
}

die() {
    printf '[docker.sh] ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Docker 安装、配置和数据迁移工具（支持 Debian、Ubuntu、Alibaba Cloud Linux 2/3/4 RPM 版）

用法：
  docker.sh install [DATA_DIR]    安装 Docker；可选迁移数据到 DATA_DIR
  docker.sh compose [VERSION]     单独安装最新版或指定版本的 docker-compose
  docker.sh stop                  停止所有容器及 Docker 服务
  docker.sh start                 启动并设置 Docker 开机自启
  docker.sh configure             写入推荐的日志与 live-restore 配置
  docker.sh migrate DATA_DIR      迁移 Docker 数据到指定的绝对路径并启动
  docker.sh setup DATA_DIR        一键安装、自动配置、迁移并启动
  docker.sh status                显示服务状态和 Docker 数据目录
  docker.sh help                  显示本帮助

示例：
  sudo ./docker.sh install
  sudo ./docker.sh compose
  sudo ./docker.sh compose 5.1.4
  sudo ./docker.sh setup /data/docker
  sudo ./docker.sh migrate /mnt/docker-data
  curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh \
    | sudo bash -s -- setup /data/docker

说明：
  - 不传参数时只显示本帮助，不执行任何修改。
  - install/setup 使用系统 Compose 插件，缺少 docker-compose 时添加兼容入口。
  - 仅 compose 子命令下载独立版，可用 COMPOSE_RELEASE_BASE 指定可信内网发布源。
  - Alibaba Cloud Linux 4 RPM 版默认使用系统仓库的 Moby，已有 Docker CE 时沿用 CE。
  - VERSION 可写成 5.1.4 或 v5.1.4；省略时从 Docker Compose 官方最新发布解析。
  - migrate/setup 要求目标目录为空；迁移成功后不会删除原数据。
EOF
}

cleanup_transaction() {
    local rc=$?

    if (( rc != 0 )) && [[ ${REPO_CHANGED} == true && ${REPO_COMMITTED} != true ]]; then
        log "Docker CE 仓库配置失败，正在恢复原配置"
        if [[ ${REPO_HAD_FILE} == true && -f ${REPO_ROLLBACK} ]]; then
            mv -f -- "${REPO_ROLLBACK}" "${ALINUX_DOCKER_REPO_FILE}" || true
        else
            rm -f -- "${ALINUX_DOCKER_REPO_FILE}" || true
        fi
    fi
    if [[ -n ${REPO_ROLLBACK} && -f ${REPO_ROLLBACK} ]]; then
        rm -f -- "${REPO_ROLLBACK}" || true
    fi
    if (( rc != 0 )) && [[ ${COMPOSE_TARGET_REPLACED} == true && ${COMPOSE_COMMITTED} != true ]]; then
        log "Compose 安装失败，正在恢复原 ${DOCKER_COMPOSE_BIN}"
        if [[ ${COMPOSE_HAD_TARGET} == true && \
              ( -e ${COMPOSE_ROLLBACK} || -L ${COMPOSE_ROLLBACK} ) ]]; then
            mv -f -- "${COMPOSE_ROLLBACK}" "${DOCKER_COMPOSE_BIN}" || true
        else
            rm -f -- "${DOCKER_COMPOSE_BIN}" || true
        fi
    fi
    if [[ -n ${COMPOSE_TARGET_TMP} ]]; then
        rm -f -- "${COMPOSE_TARGET_TMP}" || true
    fi
    if [[ -n ${COMPOSE_WORK_DIR} && -d ${COMPOSE_WORK_DIR} && ! -L ${COMPOSE_WORK_DIR} && \
          ${COMPOSE_WORK_DIR} == "${TMPDIR:-/tmp}/docker-compose-install."* ]]; then
        rm -rf -- "${COMPOSE_WORK_DIR}" || true
    fi
}

trap cleanup_transaction EXIT

require_root() {
    [[ ${EUID} -eq 0 ]] || die "请使用 root 运行，例如：sudo $0 $*"
}

acquire_lock() {
    command -v flock >/dev/null 2>&1 || die "缺少 flock，请安装 util-linux"
    install -d -o root -g root -m 0755 "$(dirname "${LOCK_FILE}")"
    exec 9>"${LOCK_FILE}"
    flock -n 9 || die "已有另一个 Docker 安装或配置进程正在运行"
}

prepare_mutation() {
    require_root "$@"
    acquire_lock
}

require_supported_os() {
    local detected_id
    local detected_version
    local major_version

    [[ -r ${OS_RELEASE_FILE} ]] || die "无法识别操作系统：${OS_RELEASE_FILE} 不可读"
    # shellcheck disable=SC1091
    . "${OS_RELEASE_FILE}"
    detected_id=${ID:-}
    detected_version=${VERSION_ID:-}
    OS_ID=${detected_id}
    OS_VERSION_ID=${detected_version}

    case "${OS_ID}" in
        ubuntu|debian)
            command -v apt-get >/dev/null 2>&1 || die "${OS_ID} 系统缺少 apt-get"
            OS_FAMILY=apt
            ;;
        alinux)
            major_version=${OS_VERSION_ID%%.*}
            case "${major_version}" in
                2)
                    command -v yum >/dev/null 2>&1 || die "Alibaba Cloud Linux 2 缺少 yum"
                    OS_FAMILY=alinux2
                    ;;
                3|4)
                    command -v dnf >/dev/null 2>&1 || die "Alibaba Cloud Linux ${major_version} 需要支持 DNF 的 RPM 版"
                    OS_FAMILY="alinux${major_version}"
                    ;;
                *) die "不支持的 Alibaba Cloud Linux 版本：${OS_VERSION_ID:-unknown}" ;;
            esac
            ;;
        *) die "当前支持 Debian、Ubuntu、Alibaba Cloud Linux 2/3/4 RPM 版；检测到：${OS_ID:-unknown} ${OS_VERSION_ID}" ;;
    esac
}

package_is_installed() {
    local package=$1

    case "${OS_FAMILY}" in
        apt)
            dpkg-query -W -f='${db:Status-Abbrev}' "${package}" 2>/dev/null | grep -q '^ii'
            ;;
        alinux2|alinux3|alinux4)
            rpm -q "${package}" >/dev/null 2>&1
            ;;
        *) die "内部错误：未知包管理器 ${OS_FAMILY}" ;;
    esac
}

install_packages() {
    case "${OS_FAMILY}" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            apt-get install -y "$@"
            ;;
        alinux2)
            yum install -y "$@"
            ;;
        alinux3|alinux4)
            dnf install -y "$@"
            ;;
        *) die "内部错误：未知包管理器 ${OS_FAMILY}" ;;
    esac
}

remove_packages() {
    case "${OS_FAMILY}" in
        apt) apt-get remove -y "$@" ;;
        alinux2) yum remove -y "$@" ;;
        alinux3) dnf remove -y "$@" ;;
        *) die "内部错误：未知包管理器 ${OS_FAMILY}" ;;
    esac
}

ensure_alinux_docker_repo() {
    local repo_dir
    local temp_repo

    case "${OS_FAMILY}" in
        alinux2)
            yum install -y yum-plugin-releasever-adapter --disablerepo='*' --enablerepo=plus
            ;;
        alinux3)
            dnf install -y dnf-plugin-releasever-adapter --repo alinux3-plus
            ;;
        *) die "内部错误：非 Alibaba Cloud Linux 调用了 RPM 仓库配置" ;;
    esac

    repo_dir=$(dirname "${ALINUX_DOCKER_REPO_FILE}")
    install -d -o root -g root -m 0755 "${repo_dir}"
    [[ ! -L ${ALINUX_DOCKER_REPO_FILE} ]] || die "拒绝覆盖符号链接仓库文件：${ALINUX_DOCKER_REPO_FILE}"
    temp_repo=$(mktemp "${repo_dir}/.docker-ce.repo.tmp.XXXXXX")
    if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 \
        "${ALINUX_DOCKER_REPO_URL}" -o "${temp_repo}"; then
        rm -f -- "${temp_repo}"
        die "下载 Docker CE 仓库配置失败"
    fi
    if ! grep -qx '\[docker-ce-stable\]' "${temp_repo}" || \
       ! grep -q '^gpgcheck=1$' "${temp_repo}" || \
       ! grep -q 'docker-ce/linux/centos' "${temp_repo}"; then
        rm -f -- "${temp_repo}"
        die "下载的 Docker CE 仓库配置校验失败"
    fi
    chmod 0644 "${temp_repo}"
    if [[ -f ${ALINUX_DOCKER_REPO_FILE} ]] && cmp -s "${ALINUX_DOCKER_REPO_FILE}" "${temp_repo}"; then
        rm -f -- "${temp_repo}"
        log "Docker CE 仓库配置已符合要求"
    else
        if [[ -f ${ALINUX_DOCKER_REPO_FILE} ]]; then
            REPO_HAD_FILE=true
            REPO_ROLLBACK=$(mktemp "${repo_dir}/.docker-ce.repo.rollback.XXXXXX")
            cp -a -- "${ALINUX_DOCKER_REPO_FILE}" "${REPO_ROLLBACK}"
        fi
        REPO_CHANGED=true
        mv -f -- "${temp_repo}" "${ALINUX_DOCKER_REPO_FILE}"
        log "已原子更新 Docker CE 仓库：${ALINUX_DOCKER_REPO_FILE}"
    fi
}

normalize_compose_arch() {
    case "$(uname -m)" in
        x86_64|amd64) printf '%s\n' x86_64 ;;
        aarch64|arm64) printf '%s\n' aarch64 ;;
        armv7l|armv7) printf '%s\n' armv7 ;;
        ppc64le|riscv64|s390x) uname -m ;;
        *) die "Docker Compose 不支持当前架构：$(uname -m)" ;;
    esac
}

resolve_compose_version() {
    local requested=${1:-}
    local effective_url

    if [[ -n ${requested} ]]; then
        requested=${requested#v}
        [[ ${requested} =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || \
            die "Compose VERSION 格式无效：${requested}"
        printf 'v%s\n' "${requested}"
        return
    fi

    effective_url=$(curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 \
        --max-time 60 -o /dev/null -w '%{url_effective}' \
        "${COMPOSE_RELEASE_BASE}/latest")
    requested=${effective_url##*/}
    [[ ${requested} =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || \
        die "无法从官方 latest 地址解析 Compose 版本：${effective_url}"
    printf '%s\n' "${requested}"
}

installed_compose_version() {
    local binary=$1
    local version

    [[ -x ${binary} && ! -d ${binary} ]] || return 1
    version=$("${binary}" version --short 2>/dev/null) || return 1
    version=${version#v}
    printf '%s\n' "${version%%[[:space:]]*}"
}

compose_wrapper() {
    printf '%s\n' '#!/bin/sh' 'exec docker compose "$@"'
}

ensure_compose_command() {
    local version
    # The distro plugin works before dockerd starts, including on isolated hosts.
    if ! version=$(docker compose version --short 2>/dev/null) || [[ -z $version ]]; then
        if installed_compose_version "$DOCKER_COMPOSE_BIN" >/dev/null; then
            log "Compose 插件不可用，沿用已有独立版 $DOCKER_COMPOSE_BIN"
            return
        fi
        die "系统 Compose 插件不可用，请检查 docker compose version 或用 compose VERSION 从可信发布源安装独立版"
    fi
    log "使用系统 Docker Compose 插件 ${version}，跳过独立版下载"
    if [[ -e $DOCKER_COMPOSE_BIN || -L $DOCKER_COMPOSE_BIN ]] || command -v docker-compose >/dev/null; then
        log "保留已有 docker-compose 入口"
        return
    fi
    mkdir -p -- "$(dirname "$DOCKER_COMPOSE_BIN")"
    COMPOSE_TARGET_TMP=$(mktemp "$(dirname "$DOCKER_COMPOSE_BIN")/.docker-compose.tmp.XXXXXX")
    compose_wrapper > "$COMPOSE_TARGET_TMP"
    chmod 0755 "$COMPOSE_TARGET_TMP"
    "$COMPOSE_TARGET_TMP" version --short >/dev/null || die "docker-compose 兼容入口验证失败"
    ln -- "$COMPOSE_TARGET_TMP" "$DOCKER_COMPOSE_BIN"
    rm -f -- "$COMPOSE_TARGET_TMP"
    COMPOSE_TARGET_TMP=""
    log "已创建 docker-compose 兼容入口 $DOCKER_COMPOSE_BIN"
}

install_docker_compose() {
    local requested_version=${1:-}
    local version
    local plain_version
    local arch
    local asset
    local download_url
    local checksum_url
    local expected_hash
    local actual_hash
    local current_version=""

    require_supported_os
    if ! command -v curl >/dev/null 2>&1; then
        log "安装下载 Docker Compose 所需的 curl 和 CA 证书..."
        install_packages ca-certificates curl
    fi
    command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，请安装 coreutils"

    version=$(resolve_compose_version "${requested_version}")
    plain_version=${version#v}
    arch=$(normalize_compose_arch)
    asset="docker-compose-linux-${arch}"
    download_url="${COMPOSE_RELEASE_BASE}/download/${version}/${asset}"
    checksum_url="${download_url}.sha256"

    if current_version=$(installed_compose_version "${DOCKER_COMPOSE_BIN}"); then
        if [[ ${current_version} == "${plain_version}" ]] &&
            ! cmp -s "$DOCKER_COMPOSE_BIN" <(compose_wrapper); then
            log "docker-compose 已是目标版本：v${current_version}"
            COMPOSE_COMMITTED=true
            return
        fi
    fi

    COMPOSE_WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/docker-compose-install.XXXXXX")
    chmod 0700 "${COMPOSE_WORK_DIR}"
    log "下载 Docker Compose ${version}（linux/${arch}）..."
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 \
        "${download_url}" -o "${COMPOSE_WORK_DIR}/${asset}"
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 \
        "${checksum_url}" -o "${COMPOSE_WORK_DIR}/${asset}.sha256"

    expected_hash=$(awk 'NR == 1 { print $1 }' "${COMPOSE_WORK_DIR}/${asset}.sha256")
    expected_hash=$(printf '%s' "${expected_hash}" | tr 'A-F' 'a-f')
    actual_hash=$(sha256sum "${COMPOSE_WORK_DIR}/${asset}" | awk '{ print $1 }')
    [[ ${expected_hash} =~ ^[0-9a-fA-F]{64}$ ]] || die "官方 SHA-256 文件格式无效"
    [[ ${actual_hash} == "${expected_hash}" ]] || die "Docker Compose SHA-256 校验失败"
    chmod 0755 "${COMPOSE_WORK_DIR}/${asset}"
    [[ $(installed_compose_version "${COMPOSE_WORK_DIR}/${asset}") == "${plain_version}" ]] || \
        die "下载的 Docker Compose 版本校验失败"

    install -d -o root -g root -m 0755 "$(dirname "${DOCKER_COMPOSE_BIN}")"
    [[ ! -d ${DOCKER_COMPOSE_BIN} ]] || die "目标路径是目录，拒绝覆盖：${DOCKER_COMPOSE_BIN}"
    COMPOSE_TARGET_TMP=$(mktemp "$(dirname "${DOCKER_COMPOSE_BIN}")/.docker-compose.tmp.XXXXXX")
    install -o root -g root -m 0755 "${COMPOSE_WORK_DIR}/${asset}" "${COMPOSE_TARGET_TMP}"
    [[ $(installed_compose_version "${COMPOSE_TARGET_TMP}") == "${plain_version}" ]] || \
        die "暂存的 Docker Compose 无法运行"

    if [[ -e ${DOCKER_COMPOSE_BIN} || -L ${DOCKER_COMPOSE_BIN} ]]; then
        COMPOSE_HAD_TARGET=true
        COMPOSE_ROLLBACK="${COMPOSE_WORK_DIR}/previous-docker-compose"
        cp -a -- "${DOCKER_COMPOSE_BIN}" "${COMPOSE_ROLLBACK}"
    fi
    COMPOSE_TARGET_REPLACED=true
    mv -f -- "${COMPOSE_TARGET_TMP}" "${DOCKER_COMPOSE_BIN}"
    COMPOSE_TARGET_TMP=""
    [[ $(installed_compose_version "${DOCKER_COMPOSE_BIN}") == "${plain_version}" ]] || \
        die "Docker Compose 安装后验证失败"

    COMPOSE_COMMITTED=true
    COMPOSE_TARGET_REPLACED=false
    log "Docker Compose 已安装：${DOCKER_COMPOSE_BIN}（v${plain_version}）"
}

validate_data_dir() {
    local data_dir=${1:-}

    [[ -n ${data_dir} ]] || die "缺少 DATA_DIR"
    [[ ${data_dir} == /* ]] || die "DATA_DIR 必须是绝对路径：${data_dir}"
    [[ ${data_dir} != / ]] || die "DATA_DIR 不能是根目录 /"
    [[ ${data_dir} != "${DEFAULT_DOCKER_ROOT}" ]] || die "目标已经是默认 Docker 数据目录"
    [[ ${data_dir}/ != "${DEFAULT_DOCKER_ROOT}/"* ]] || \
        die "DATA_DIR 不能位于 ${DEFAULT_DOCKER_ROOT} 内部"
}

install_docker() {
    local package
    local arch
    local codename
    local -a conflicting_packages=()
    local -a required_packages=(
        docker-ce
        docker-ce-cli
        containerd.io
        docker-buildx-plugin
        docker-compose-plugin
    )
    local installation_complete=true

    require_supported_os

    if [[ ${OS_FAMILY} == alinux4 ]] && ! package_is_installed docker-ce && ! package_is_installed docker-ce-cli; then
        # Older Alinux 4 images packaged the native daemon as "docker".
        if package_is_installed docker; then
            required_packages=(docker docker-compose-plugin)
        else
            required_packages=(moby docker-compose-plugin)
        fi
    fi

    for package in "${required_packages[@]}"; do
        if ! package_is_installed "${package}"; then
            installation_complete=false
            break
        fi
    done
    if [[ ${installation_complete} == true ]] && command -v docker >/dev/null 2>&1; then
        log "Docker 已安装：$(docker --version)"
        return
    fi

    log "在 ${OS_ID} ${OS_VERSION_ID} 上安装 Docker Engine 和 Compose 插件..."
    case "${OS_FAMILY}" in
        apt)
            install_packages ca-certificates curl
            for package in docker.io docker-compose docker-compose-v2 docker-doc \
                podman-docker containerd runc; do
                if package_is_installed "${package}"; then
                    conflicting_packages+=("${package}")
                fi
            done
            if (( ${#conflicting_packages[@]} > 0 )); then
                log "移除与 Docker CE 冲突的软件包：${conflicting_packages[*]}"
                remove_packages "${conflicting_packages[@]}"
            fi

            install -m 0755 -d /etc/apt/keyrings
            curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 \
                "https://download.docker.com/linux/${OS_ID}/gpg" \
                -o /etc/apt/keyrings/docker.asc
            chmod a+r /etc/apt/keyrings/docker.asc

            arch=$(dpkg --print-architecture)
            codename=${VERSION_CODENAME:-}
            [[ -n ${codename} ]] || die "无法获取系统版本代号 VERSION_CODENAME"
            printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
                "${arch}" "${OS_ID}" "${codename}" > /etc/apt/sources.list.d/docker.list
            install_packages "${required_packages[@]}"
            ;;
        alinux4)
            if [[ ${required_packages[0]} == docker-ce ]]; then
                # A CE host already has an administrator-selected repository.
                install_packages "${required_packages[@]}"
            else
                dnf --disablerepo='docker-ce-*' install -y "${required_packages[@]}"
            fi
            ;;
        alinux2|alinux3)
            install_packages ca-certificates curl
            for package in docker docker-client docker-client-latest docker-common \
                docker-latest docker-latest-logrotate docker-logrotate docker-engine \
                podman-docker; do
                if package_is_installed "${package}"; then
                    conflicting_packages+=("${package}")
                fi
            done
            if (( ${#conflicting_packages[@]} > 0 )); then
                log "移除与 Docker CE 冲突的软件包：${conflicting_packages[*]}"
                remove_packages "${conflicting_packages[@]}"
            fi
            ensure_alinux_docker_repo
            install_packages "${required_packages[@]}"
            ;;
        *) die "内部错误：未知安装平台 ${OS_FAMILY}" ;;
    esac

    for package in "${required_packages[@]}"; do
        package_is_installed "${package}" || die "Docker 包安装后校验失败：${package}"
    done
    command -v docker >/dev/null 2>&1 || die "Docker CLI 安装后不可用"
    REPO_COMMITTED=true
    log "Docker 安装完成：$(docker --version)"
}

write_daemon_config() {
    local data_root=${1:-}
    local tmp_file

    command -v python3 >/dev/null 2>&1 || die "写入配置需要 python3"
    install -d -m 0755 "$(dirname "${DOCKER_CONFIG_FILE}")"
    tmp_file=$(mktemp "${DOCKER_CONFIG_FILE}.tmp.XXXXXX")

    python3 - "${DOCKER_CONFIG_FILE}" "${data_root}" > "${tmp_file}" <<'PY'
import json
import os
import sys

config_path, data_root = sys.argv[1:]
config = {}
if os.path.exists(config_path):
    try:
        with open(config_path, "r", encoding="utf-8") as file:
            config = json.load(file)
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"无法解析 {config_path}: {exc}")
    if not isinstance(config, dict):
        raise SystemExit(f"{config_path} 的顶层必须是 JSON 对象")

config["log-driver"] = "json-file"
log_options = config.setdefault("log-opts", {})
if not isinstance(log_options, dict):
    log_options = config["log-opts"] = {}
log_options.setdefault("max-size", "100m")
log_options.setdefault("max-file", "3")
config["live-restore"] = True
if data_root:
    config["data-root"] = data_root

print(json.dumps(config, ensure_ascii=False, indent=2, sort_keys=True))
PY

    chmod 0644 "${tmp_file}"
    if command -v dockerd >/dev/null 2>&1 && \
        ! dockerd --validate --config-file="${tmp_file}" >/dev/null; then
        rm -f "${tmp_file}"
        die "生成的 Docker 配置校验失败，未修改 ${DOCKER_CONFIG_FILE}"
    fi
    if [[ -f ${DOCKER_CONFIG_FILE} ]] && cmp -s "${DOCKER_CONFIG_FILE}" "${tmp_file}"; then
        rm -f "${tmp_file}"
        CONFIG_CHANGED=false
        log "${DOCKER_CONFIG_FILE} 已符合要求，无需修改"
        return
    fi
    if [[ -f ${DOCKER_CONFIG_FILE} ]]; then
        cp -a "${DOCKER_CONFIG_FILE}" "${DOCKER_CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
    fi
    mv -f "${tmp_file}" "${DOCKER_CONFIG_FILE}"
    CONFIG_CHANGED=true
    log "已原子更新 ${DOCKER_CONFIG_FILE}"
}

stop_docker() {
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        local containers
        containers=$(docker ps -q)
        if [[ -n ${containers} ]]; then
            log "停止所有运行中的容器..."
            # shellcheck disable=SC2086
            docker stop ${containers}
        fi
    fi

    if command -v systemctl >/dev/null 2>&1; then
        local unit
        log "停止 Docker 服务..."
        for unit in docker.service docker.socket containerd.service; do
            systemctl stop "${unit}" 2>/dev/null || true
            if systemctl is-active --quiet "${unit}"; then
                die "无法停止 ${unit}；为保护数据，已取消后续操作"
            fi
        done
    else
        die "当前系统不支持 systemctl"
    fi
}

start_docker() {
    command -v docker >/dev/null 2>&1 || die "Docker 未安装，请先运行 install"
    log "启动 Docker 并设置开机自启..."
    systemctl enable containerd.service docker.service || return 1
    systemctl start containerd.service docker.service || return 1
    docker info >/dev/null || return 1
    log "Docker 已启动，数据目录：$(docker info --format '{{.DockerRootDir}}')"
}

restart_docker() {
    command -v docker >/dev/null 2>&1 || die "Docker 未安装，请先运行 install"
    log "重启 Docker 以应用配置..."
    systemctl enable containerd.service docker.service || return 1
    systemctl restart containerd.service docker.service || return 1
    docker info >/dev/null || return 1
    log "Docker 配置已生效，数据目录：$(docker info --format '{{.DockerRootDir}}')"
}

apply_or_start_docker() {
    if [[ ${CONFIG_CHANGED} == true ]] && systemctl is-active --quiet docker.service; then
        restart_docker
    else
        start_docker
    fi
}

current_docker_root() {
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        docker info --format '{{.DockerRootDir}}'
        return
    fi

    python3 - "${DOCKER_CONFIG_FILE}" "${DEFAULT_DOCKER_ROOT}" <<'PY'
import json
import os
import sys

path, default = sys.argv[1:]
if os.path.exists(path):
    try:
        with open(path, "r", encoding="utf-8") as file:
            print(json.load(file).get("data-root", default))
    except (OSError, json.JSONDecodeError, AttributeError):
        print(default)
else:
    print(default)
PY
}

migrate_data() {
    local target_dir=$1
    local allow_initialization=${2:-false}
    local source_dir
    local config_backup
    local had_config=false

    validate_data_dir "${target_dir}"
    [[ ! -L ${target_dir%/} ]] || die "目标目录不能是符号链接：${target_dir}"
    target_dir=$(realpath -m -- "${target_dir}")
    validate_data_dir "${target_dir}"
    command -v docker >/dev/null 2>&1 || die "Docker 未安装，请先运行 install"
    command -v rsync >/dev/null 2>&1 || {
        log "安装迁移所需的 rsync..."
        require_supported_os
        install_packages rsync
    }

    source_dir=$(current_docker_root)
    [[ ${source_dir} == /* ]] || die "无法确定 Docker 源数据目录"
    source_dir=$(realpath -m -- "${source_dir}")
    [[ ${source_dir} != / ]] || die "拒绝将根目录用作 Docker 源数据目录"

    if [[ ${source_dir} == "${target_dir}" ]]; then
        log "Docker 已使用目标目录，无需迁移"
        write_daemon_config "${target_dir}"
        apply_or_start_docker
        return
    fi
    [[ ${target_dir}/ != "${source_dir}/"* ]] || die "目标目录不能位于源目录内部"
    if [[ -d ${target_dir} && -n $(find "${target_dir}" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
        die "目标目录不是空目录：${target_dir}"
    fi
    if [[ ! -d ${source_dir} ]]; then
        # RPM installation and Compose download can finish in separate runs.
        # Initialize only an unconfigured engine with a missing default root.
        if [[ ${allow_initialization} != true || ${source_dir} != "${DEFAULT_DOCKER_ROOT}" ||
              -e ${source_dir} || -L ${DEFAULT_DOCKER_ROOT} || -e ${DOCKER_CONFIG_FILE} || -L ${DOCKER_CONFIG_FILE} ]]; then
            die "源数据目录不存在：${source_dir}"
        fi
        log "全新安装尚无 Docker 数据，直接初始化目标目录 ${target_dir}"
        install -d -m 0711 "${target_dir}"
        write_daemon_config "${target_dir}"
        start_docker || die "Docker 无法使用目标目录启动，请检查 journalctl -u docker"
        return
    fi

    install -d -m 0711 "${target_dir}"
    stop_docker
    log "从 ${source_dir} 迁移数据到 ${target_dir}..."
    if ! rsync -aHAX --numeric-ids --info=progress2 "${source_dir}/" "${target_dir}/"; then
        start_docker || true
        die "数据复制失败；Docker 已尝试使用原目录重新启动"
    fi

    config_backup=$(mktemp)
    if [[ -f ${DOCKER_CONFIG_FILE} ]]; then
        cp -a "${DOCKER_CONFIG_FILE}" "${config_backup}"
        had_config=true
    fi
    write_daemon_config "${target_dir}"

    if ! start_docker; then
        log "新目录启动失败，恢复原 Docker 配置..."
        if [[ ${had_config} == true ]]; then
            install -m 0644 "${config_backup}" "${DOCKER_CONFIG_FILE}"
        else
            rm -f "${DOCKER_CONFIG_FILE}"
        fi
        rm -f "${config_backup}"
        start_docker || true
        die "迁移已回滚；原数据仍位于 ${source_dir}，请检查 journalctl -u docker"
    fi
    rm -f "${config_backup}"
    log "迁移完成；确认业务正常后，可自行清理原目录 ${source_dir}"
}

show_status() {
    command -v docker >/dev/null 2>&1 || die "Docker 未安装"
    systemctl --no-pager --full status docker.service || true
    if docker info >/dev/null 2>&1; then
        printf '\nDocker version: %s\n' "$(docker --version)"
        printf 'Compose plugin:  %s\n' "$(docker compose version 2>/dev/null || printf 'not installed')"
        printf 'Compose binary:  %s\n' "$("${DOCKER_COMPOSE_BIN}" version --short 2>/dev/null || printf 'not installed')"
        printf 'Docker root:    %s\n' "$(docker info --format '{{.DockerRootDir}}')"
    fi
}

main() {
    local command=${1:-}

    case "${command}" in
        ''|-h|--help|help)
            usage
            ;;
        install)
            [[ $# -le 2 ]] || die "install 最多接受一个 DATA_DIR 参数"
            prepare_mutation "$@"
            install_docker
            ensure_compose_command
            if [[ -n ${2:-} ]]; then
                migrate_data "$2" true
            else
                write_daemon_config
                apply_or_start_docker
            fi
            ;;
        compose|install-compose)
            [[ $# -le 2 ]] || die "用法：docker.sh compose [VERSION]"
            prepare_mutation "$@"
            install_docker_compose "${2:-}"
            ;;
        stop)
            [[ $# -eq 1 ]] || die "stop 不接受额外参数"
            prepare_mutation "$@"
            stop_docker
            log "Docker 已停止"
            ;;
        start)
            [[ $# -eq 1 ]] || die "start 不接受额外参数"
            prepare_mutation "$@"
            start_docker
            ;;
        configure)
            [[ $# -eq 1 ]] || die "configure 不接受额外参数；请使用 migrate DATA_DIR"
            prepare_mutation "$@"
            write_daemon_config
            apply_or_start_docker
            ;;
        migrate)
            [[ $# -eq 2 ]] || die "用法：docker.sh migrate DATA_DIR"
            prepare_mutation "$@"
            migrate_data "$2"
            ;;
        setup)
            [[ $# -eq 2 ]] || die "用法：docker.sh setup DATA_DIR"
            prepare_mutation "$@"
            install_docker
            ensure_compose_command
            migrate_data "$2" true
            ;;
        status)
            [[ $# -eq 1 ]] || die "status 不接受额外参数"
            show_status
            ;;
        *)
            usage >&2
            die "未知命令：${command}"
            ;;
    esac
}

main "$@"
