#!/usr/bin/env bash

set -Eeuo pipefail

readonly DEFAULT_DOCKER_ROOT="${DEFAULT_DOCKER_ROOT:-/var/lib/docker}"
readonly DOCKER_CONFIG_FILE="${DOCKER_CONFIG_FILE:-/etc/docker/daemon.json}"
readonly DEFAULT_CONTAINERD_ROOT="${DEFAULT_CONTAINERD_ROOT:-/var/lib/containerd}"
readonly CONTAINERD_CONFIG_FILE="${CONTAINERD_CONFIG_FILE:-/etc/containerd/config.toml}"
readonly DOCKER_COMPOSE_BIN="${DOCKER_COMPOSE_BIN:-/usr/local/bin/docker-compose}"
readonly COMPOSE_RELEASE_BASE="${COMPOSE_RELEASE_BASE:-https://github.com/docker/compose/releases}"
readonly LOCK_FILE="${LOCK_FILE:-/run/lock/hotcoin-docker-manager.lock}"
readonly OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
readonly ALINUX_DOCKER_REPO_URL="${ALINUX_DOCKER_REPO_URL:-https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo}"
readonly ALINUX_DOCKER_REPO_FILE="${ALINUX_DOCKER_REPO_FILE:-/etc/yum.repos.d/docker-ce.repo}"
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
    printf '%s [INFO] [docker.sh] %s\n' "$(date '+%FT%T%z')" "$*"
}

die() {
    printf '%s [ERROR] [docker.sh] %s\n' "$(date '+%FT%T%z')" "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Docker 安装、配置和数据迁移工具（支持 Debian、Ubuntu、Alibaba Cloud Linux 2/3/4 RPM 版）

用法：
  docker.sh install [DATA_DIR [CONTAINERD_DIR]]  安装 Docker，可选迁移数据
  docker.sh compose [VERSION]     单独安装最新版或指定版本的 docker-compose
  docker.sh stop                  停止所有容器及 Docker 服务
  docker.sh start                 启动并设置 Docker 开机自启
  docker.sh configure             写入推荐的日志与 live-restore 配置
  docker.sh migrate DATA_DIR [CONTAINERD_DIR]    迁移已有数据并启动
  docker.sh setup DATA_DIR [CONTAINERD_DIR]      安装、配置、迁移并启动
  docker.sh migrate-containerd CONTAINERD_DIR   单独迁移系统 containerd 数据
  docker.sh status                查看存储驱动、Docker 和 containerd 目录
  docker.sh help                  显示本帮助

示例：
  sudo ./docker.sh install
  sudo ./docker.sh compose
  sudo ./docker.sh compose 5.1.4
  sudo ./docker.sh setup /data/docker
  sudo ./docker.sh migrate-containerd /data/containerd
  sudo ./docker.sh migrate /data/docker /mnt/images/containerd
  sudo ./docker.sh migrate /mnt/docker-data
  curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh \
    | sudo bash -s -- setup /data/docker

说明：
  - 不传参数时只显示本帮助，不执行任何修改。
  - install/setup 使用系统 Compose 插件，缺少 docker-compose 时添加兼容入口。
  - 仅 compose 子命令下载独立版，可用 COMPOSE_RELEASE_BASE 指定可信内网发布源。
  - Alibaba Cloud Linux 4 RPM 版默认使用系统仓库的 Moby，已有 Docker CE 时沿用 CE。
  - VERSION 可写成 5.1.4 或 v5.1.4；省略时从 Docker Compose 官方最新发布解析。
  - 指定 DATA_DIR 时，检测到独立 containerd 镜像存储会将其默认目录迁至同级 containerd。
  - 已有 Docker 停机时无法自动检测，需联动迁移时请显式指定两个目录。
  - 已自定义的 containerd root 需显式指定新目录。state 和存储驱动保持原设置。
  - 迁移需要维护窗口和空目标目录。保留源数据，验证后恢复原先运行的容器。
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
trap 'exit 130' INT
trap 'exit 143' TERM

require_root() {
    [[ ${EUID} -eq 0 ]] || die "请使用 root 运行，例如：sudo $0 $*"
}

acquire_lock() {
    command -v flock >/dev/null 2>&1 || die "缺少 flock，请安装 util-linux"
    mkdir -p -- "$(dirname "${LOCK_FILE}")"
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

stop_docker() {
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        local containers
        containers=$(docker ps -q)
        if [[ -n ${containers} ]]; then
            log "停止所有运行中的容器..."
            # One container ID per line.
            local IFS=$'\n'
            # shellcheck disable=SC2086
            docker stop ${containers}
        fi
    fi

    if command -v systemctl >/dev/null 2>&1; then
        local unit
        log "停止 Docker 服务..."
        for unit in docker.socket docker.service containerd.service; do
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

# Keep the installer self-contained for bash -s. The same renderer and
# transaction handle both a single root and a combined move.
manage_storage() {
    command -v python3 >/dev/null || die "迁移和配置需要 python3"
    python3 - "$DOCKER_CONFIG_FILE" "$DEFAULT_DOCKER_ROOT" \
        "$CONTAINERD_CONFIG_FILE" "$DEFAULT_CONTAINERD_ROOT" "$@" <<'PY'
import contextlib
import datetime
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile

docker_conf, docker_default, ctr_conf, ctr_default = map(Path, sys.argv[1:5])
action, docker_arg, ctr_arg, initialize = sys.argv[5:]
docker_unit = "docker.service"
ctr_unit = "containerd.service"
socket_unit = "docker.socket"
os.umask(0o027)
# All filesystem and service operations are local, even with a remote CLI context.
os.environ.pop("DOCKER_CONTEXT", None)
os.environ["DOCKER_HOST"] = "unix:///var/run/docker.sock"


def log(message):
    print(datetime.datetime.now().isoformat(timespec="seconds"), "[INFO] [docker.sh]", message, flush=True)


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def output(*cmd):
    return subprocess.check_output(cmd, universal_newlines=True).strip()


def active(unit):
    return subprocess.call(["systemctl", "is-active", "--quiet", unit]) == 0


def load_docker():
    if not docker_conf.exists():
        return {}
    data = json.loads(docker_conf.read_text())
    check(isinstance(data, dict), "daemon.json 顶层必须是对象")
    check(isinstance(data.get("features", {}), dict), "features 必须是对象")
    return data


def render_docker(config, target):
    config["log-driver"] = "json-file"
    opts = config.setdefault("log-opts", {})
    check(isinstance(opts, dict), "log-opts 必须是对象")
    opts.setdefault("max-size", "100m")
    opts.setdefault("max-file", "3")
    config["live-restore"] = True
    if target:
        config["data-root"] = str(target)
    if "registry-mirrors" in config:
        mirrors = config["registry-mirrors"]
        check(isinstance(mirrors, list) and all(isinstance(m, str) for m in mirrors),
              "registry-mirrors 必须是字符串数组")
        config["registry-mirrors"] = list(dict.fromkeys(mirrors))
    return json.dumps(config, ensure_ascii=False, indent=2, sort_keys=True) + "\n"


def containerd_config(path):
    if path.exists():
        return output("containerd", "--config", str(path), "config", "dump")
    return output("containerd", "config", "default")


def top_value(dump, key):
    # Parse only the canonical scalar emitted by containerd, never nested keys.
    header = re.split(r"(?m)^[ \t]*\[", dump, maxsplit=1)[0]
    match = re.search(r"(?m)^[ \t]*" + key + r"""\s*=\s*('[^'\n]*'|"(?:\\.|[^"\\\n])*")[ \t]*(?:#.*)?$""", header)
    check(match, "无法读取 containerd 顶层 " + key)
    value = match.group(1)
    return value[1:-1] if value.startswith("'") else json.loads(value)


def render_containerd(target):
    # Keep comments, table order, disabled_plugins, state and imports verbatim.
    original = ctr_conf.read_bytes().decode() if ctr_conf.exists() else containerd_config(ctr_conf) + "\n"
    key = re.compile(r"""^([ \t]*(?:root|"root"|'root')[ \t]*=[ \t]*)('[^']*'|"(?:\\.|[^"\\])*")([ \t]*(?:#.*)?)$""")
    value = json.dumps(str(target), ensure_ascii=False)
    lines = original.splitlines(keepends=True)
    for i, line in enumerate(lines):
        if line.lstrip().startswith("["):
            break
        match = key.fullmatch(line.rstrip("\r\n"))
        if match:
            lines[i] = line[:match.start(2)] + value + line[match.end(2):]
            return "".join(lines)
    return "root = " + value + "\n" + original


def inspect_docker():
    info = json.loads(output("docker", "info", "--format", "{{json .}}"))
    check(info.get("DockerRootDir") and info.get("Driver"), "无法获取 Docker 存储信息")
    return info


def image_store(info):
    return ["driver-type", "io.containerd.snapshotter.v1"] in (info.get("DriverStatus") or [])


def show_storage():
    if active(docker_unit):
        info = inspect_docker()
        log("Docker Engine = " + (info.get("ServerVersion") or "未知"))
        log("Docker root = " + info["DockerRootDir"])
        log("Storage driver = {}，containerd Image Store = {}".format(
            info["Driver"], "已启用" if image_store(info) else "未检测到"))
        log("containerd socket = " + ((info.get("Containerd") or {}).get("Address") or "未知"))
    else:
        log("Docker 已停止，配置目录 = " + load_docker().get("data-root", str(docker_default)))
    if shutil.which("containerd"):
        log(output("containerd", "--version"))
        dump = containerd_config(ctr_conf)
        log("containerd 配置 root = {}，state = {}".format(top_value(dump, "root"), top_value(dump, "state")))


def directory(value):
    check(isinstance(value, (str, Path)), "目录必须是路径字符串")
    path = Path(value)
    check(path.is_absolute() and ".." not in path.parts and str(path) != path.anchor
          and not any(c in str(path) for c in "*?[]\n\r\t"), "目录必须为非根绝对路径 " + str(path))
    check(Path(os.path.realpath(str(path))) == path and not path.is_symlink(), "拒绝符号链接路径 " + str(path))
    check(not path.exists() or path.is_dir(), "路径不是目录 " + str(path))
    return path


def overlap(a, b):
    return a == b or a in b.parents or b in a.parents


def check_paths(docker_src, docker_dst, ctr_src, ctr_dst, state):
    for docker_path in (docker_src, docker_dst):
        for ctr_path in (ctr_src, ctr_dst, state):
            check(not overlap(docker_path, ctr_path), "目录重叠 {} 与 {}".format(docker_path, ctr_path))
    for root in (ctr_src, ctr_dst):
        check(not overlap(root, state), "containerd 持久化目录与 state 重叠")
    pending = {}
    for src, dst in ((docker_src, docker_dst), (ctr_src, ctr_dst)):
        check(src.is_dir(), "源数据目录不存在 " + str(src))
        if src == dst:
            continue
        check(not overlap(src, dst), "源目录与目标目录相互嵌套")
        check(not dst.exists() or not any(dst.iterdir()), "目标目录不是空目录 " + str(dst))
        parent = dst
        while not parent.exists():
            parent = parent.parent
        device = parent.stat().st_dev
        size = int(output("du", "-skx", "--", str(src)).split()[0]) * 1024
        pending[device] = pending.get(device, 0) + size
        check(shutil.disk_usage(parent).free >= pending[device], "目标空间不足 " + str(dst))


def check_containerd_service(info):
    # A service flag overrides the TOML. Refuse a different daemon or root.
    sockets = []
    for unit, daemon, config, flags in (
        (ctr_unit, "containerd", ctr_conf, r"--root|--state|--address|-a"),
        (docker_unit, "dockerd", docker_conf, r"--data-root|-g"),
    ):
        args = output("systemctl", "show", "-p", "ExecStart", unit)
        custom = re.findall(r"(?:^|\s)(?:--config-file|--config|-c)[=\s]+([^\s;]+)", args)
        check(daemon in args and all(path == str(config) for path in custom)
              and not re.search(r"(?:^|\s)(?:" + flags + r")(?:[=\s]|$)", args),
              unit + " 使用自定义启动参数，请先核对 systemctl cat " + unit)
        if unit == docker_unit:
            sockets = re.findall(r"(?:^|\s)--containerd[=\s]+([^\s;]+)", args)
    address = (info.get("Containerd") or {}).get("Address")
    for sock in sockets + ([address] if address else []):
        check(re.sub("^unix://", "", sock) in ("/run/containerd/containerd.sock", "/var/run/containerd/containerd.sock"),
              "Docker 连接了其他 containerd 实例 " + sock)
    if active(ctr_unit):
        check(shutil.which("ctr"), "缺少 ctr，无法确认 containerd 是否与其他服务共享")
        namespaces = output("ctr", "--address", "/run/containerd/containerd.sock", "namespaces", "list", "-q")
        others = set(namespaces.splitlines()) - {"moby", "plugins.moby"}
        check(not others, "containerd 存在其他命名空间，请先确认共享服务 " + ", ".join(sorted(others)))


def check_quiescent(sources):
    for unit in (socket_unit, docker_unit, ctr_unit):
        check(not active(unit), "服务尚未停止 " + unit)
    processes = output("ps", "-eo", "comm=").splitlines()
    check(not any(name.strip() in ("dockerd", "containerd") or name.strip().startswith("containerd-shim")
                  for name in processes), "仍有 Docker、containerd 或 shim 进程")
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        mount = Path(re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), line.split()[4]))
        check(not any(src in mount.parents for src in sources), "仍有子挂载 " + str(mount))


def inventory():
    images = output("docker", "image", "ls", "--all", "--no-trunc", "-q")
    containers = output("docker", "ps", "-aq", "--no-trunc")
    return set(images.splitlines()), set(containers.splitlines())


def start_services(restore_socket=False):
    subprocess.check_call(["systemctl", "start", ctr_unit])
    if restore_socket and not active(socket_unit):
        subprocess.check_call(["systemctl", "start", socket_unit])
    subprocess.check_call(["systemctl", "start", docker_unit])
    check(active(ctr_unit) and active(docker_unit), "服务未成功启动")


def resume(ids):
    if ids:
        running = set(output("docker", "ps", "-q", "--no-trunc").splitlines())
        missing = sorted(ids - running)
        if missing:
            subprocess.check_call(["docker", "start", *missing])
            running = set(output("docker", "ps", "-q", "--no-trunc").splitlines())
            check(ids <= running, "以下容器未恢复运行，请手动检查 " + ", ".join(sorted(ids - running)))


def stage_config(stack, path, content):
    check(not path.is_symlink() and (not path.exists() or path.is_file()),
          "配置路径无效 " + str(path))
    if path.is_file() and path.read_bytes() == content.encode():
        return None
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(prefix="." + path.name + ".", dir=str(path.parent),
                                     delete=False) as tmp:
        candidate = Path(tmp.name)
        stack.callback(lambda: candidate.exists() and candidate.unlink())
        tmp.write(content.encode())
    if path.exists():
        stat = path.stat()
        os.chown(str(candidate), stat.st_uid, stat.st_gid)
        shutil.copystat(str(path), str(candidate))
        os.utime(str(candidate), None)
    if path == docker_conf:
        subprocess.check_call(["dockerd", "--validate", "--config-file=" + str(candidate)])
    return candidate


def activate_config(path, candidate, restores):
    backup = None
    if path.exists():
        backup = path.with_name(path.name + ".bak." + datetime.datetime.now().strftime("%Y%m%d%H%M%S%f"))
        subprocess.check_call(["cp", "-a", "--", str(path), str(backup)])
        log("配置备份 " + str(backup))
    restores.append((path, backup))
    candidate.replace(path)
    log("已更新 " + str(path))


def copy_store(src, dst):
    check(src.is_dir(), "源数据目录已消失 " + str(src))
    check(not dst.exists() or not any(dst.iterdir()), "目标已有数据 " + str(dst))
    dst.mkdir(mode=0o711, parents=True, exist_ok=True)
    log("复制 {} 到 {}".format(src, dst))
    subprocess.check_call(["rsync", "-aHAXS", "--numeric-ids", "--", str(src) + "/", str(dst) + "/"])
    if Path("/sys/fs/selinux/enforce").exists():
        # rsync preserves existing labels. Verify the type expected at the new root too.
        expected = output("matchpathcon", "-n", str(src)).split(":")[2]
        actual = output("ls", "-Zd", "--", str(dst)).split(":")[2]
        check(expected == actual, "请核对 SELinux 上下文 " + str(dst))


def stop_units(except_units=()):
    for unit in (socket_unit, docker_unit, ctr_unit):
        if unit not in except_units and active(unit):
            subprocess.check_call(["systemctl", "stop", unit])


def rollback(restores, was_active, running, restarting):
    log("迁移中断，正在恢复配置和服务")
    if restarting:
        stop_units()
    for path, backup in reversed(restores):
        if backup:
            backup.replace(path)
        elif path.exists():
            path.unlink()
    for unit in (ctr_unit, socket_unit, docker_unit):
        if unit in was_active and not active(unit):
            subprocess.check_call(["systemctl", "start", unit])
    resume(running)
    log("已恢复原配置和服务，目标副本保留供检查")


def migrate(stack):
    config = load_docker()
    configured = directory(config.get("data-root", str(docker_default)))
    target = directory(docker_arg) if docker_arg else configured
    explicit = directory(ctr_arg) if ctr_arg else None
    initial = {u for u in (docker_unit, socket_unit, ctr_unit) if active(u)}
    info = inspect_docker() if docker_unit in initial else {}
    if info:
        check(directory(info["DockerRootDir"]) == configured,
              "运行中的 Docker 数据目录与配置不一致，请先核对 daemon.json 和服务启动参数")
    if action == "configure":
        candidate = stage_config(stack, docker_conf, render_docker(config, None))
        if candidate:
            restores = []
            try:
                activate_config(docker_conf, candidate, restores)
                if info:
                    subprocess.check_call(["systemctl", "restart", docker_unit])
            except BaseException:
                rollback(restores, initial, set(), False)
                raise
        return

    check(shutil.which("containerd"), "缺少 containerd，无法确认独立数据目录")
    dump = containerd_config(ctr_conf)
    source = directory(top_value(dump, "root"))
    state = top_value(dump, "state")
    check(os.path.isabs(state), "无法确认 containerd state")
    # RPM packages may not have started the new engine yet. Only probe an
    # unconfigured, empty engine. Never start existing workloads to guess a driver.
    fresh = (not info and initialize == "true" and configured == docker_default
             and not docker_conf.exists() and (not configured.exists() or not any(configured.iterdir())))
    if fresh:
        check(not target.exists() or not any(target.iterdir()), "目标目录不是空目录 " + str(target))
        check_containerd_service(info)
        def restore_probe(exc_type, exc, tb):
            if exc_type:
                stop_units(initial)
        stack.push(restore_probe)
        start_services()
        info = inspect_docker()
        check(directory(info["DockerRootDir"]) == configured, "Docker 启动后的数据目录与配置不一致")
    elif not info and not explicit:
        log("Docker 已停止，本次仅迁移 Docker。启动后可用 status 检查或单独运行 migrate-containerd")

    destination = explicit or source
    if not explicit and image_store(info) and source == ctr_default:
        destination = directory(target.parent / "containerd")
    check_paths(configured, target, source, destination, directory(os.path.realpath(state)))
    moves = [(a, b) for a, b in ((configured, target), (source, destination)) if a != b]
    candidates = {}
    if docker_arg:
        candidates[docker_conf] = stage_config(stack, docker_conf, render_docker(config, target))
    if source != destination:
        check(not config.get("features", {}).get("embedded-containerd"),
              "Docker 使用内嵌 containerd，请先核对数据路径")
        check(not ctr_conf.is_symlink(), "拒绝修改符号链接 " + str(ctr_conf))
        candidate = stage_config(stack, ctr_conf, render_containerd(destination))
        check(candidate, "请检查是否有 imports 覆盖 containerd root")
        preview = containerd_config(candidate)
        check(top_value(preview, "root") == str(destination) and top_value(preview, "state") == state,
              "containerd 配置校验失败，请检查 imports 和 root/state")
        candidates[ctr_conf] = candidate
    if not moves and not any(candidates.values()):
        if not info:
            start_services()
        log("数据目录及配置已符合要求，跳过复制和重启")
        return

    if moves:
        check_containerd_service(info)
        check(shutil.which("rsync"), "缺少 rsync")
        if Path("/sys/fs/selinux/enforce").exists():
            check(shutil.which("matchpathcon"), "请安装 matchpathcon 并配置目标目录的 SELinux 上下文")
    log("Docker {} → {}，containerd {} → {}".format(configured, target, source, destination))
    restores = []
    previous = inventory() if info and moves else None
    running = set(output("docker", "ps", "-q", "--no-trunc").splitlines()) if previous else set()
    if running:
        flags = output("docker", "inspect", "--format", "{{.HostConfig.AutoRemove}}", *sorted(running))
        check(flags.splitlines() == ["false"] * len(running),
              "无法排除运行中的 --rm 容器，请先检查，以免停机时被删除")
    restarting = False
    try:
        if moves:
            if running:
                subprocess.check_call(["docker", "stop", *sorted(running)])
            stop_units()
            check_quiescent([src for src, _ in moves])
            for src, dst in moves:
                copy_store(src, dst)
        for path, candidate in candidates.items():
            if candidate:
                activate_config(path, candidate, restores)
        if moves or not info:
            restarting = True
            start_services(socket_unit in initial)
        else:
            subprocess.check_call(["systemctl", "restart", docker_unit])
        after = inspect_docker()
        check(directory(after["DockerRootDir"]) == target, "Docker 数据目录验证失败")
        if source != destination:
            check(top_value(containerd_config(ctr_conf), "root") == str(destination), "containerd root 验证失败")
        if previous:
            check(after["Driver"] == info["Driver"] and image_store(info) == image_store(after),
                  "Docker 存储驱动发生变化")
            current = inventory()
            check(previous[0] <= current[0] and previous[1] <= current[1],
                  "迁移后镜像或容器清单不完整")
    except BaseException:
        try:
            rollback(restores, initial, running, restarting)
        except Exception as error:
            raise RuntimeError("自动回滚未完成，请检查配置备份、服务和原数据目录 " + str(error)) from error
        raise
    # After validation a business container may write new data. A failed start
    # must not switch the engine back to a stale copy.
    try:
        resume(running)
    except Exception as error:
        raise RuntimeError("新目录已生效，部分容器未恢复，请检查 docker ps -a " + str(error)) from error
    log("已验证 Docker 和 containerd。迁移源目录保留供核对")


def interrupted(signum, frame):
    raise RuntimeError("收到中断信号 " + str(signum))


signal.signal(signal.SIGTERM, interrupted)
signal.signal(signal.SIGINT, interrupted)
try:
    if action == "status":
        show_storage()
    else:
        with contextlib.ExitStack() as stack:
            migrate(stack)
except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
    sys.exit("[docker.sh] ERROR: " + str(error))
PY
}

write_daemon_config() {
    manage_storage configure "" "" false
}

apply_or_start_docker() {
    start_docker
}

migrate_data() {
    local target_dir=$1 allow_initialization=$2 containerd_dir=$3
    command -v docker >/dev/null 2>&1 || die "Docker 未安装，请先运行 install"
    if ! command -v rsync >/dev/null 2>&1; then
        require_supported_os
        install_packages rsync
    fi
    manage_storage migrate "$target_dir" "$containerd_dir" "$allow_initialization"
    if [[ -n ${target_dir} ]]; then
        systemctl enable containerd.service docker.service
    fi
}

show_status() {
    command -v docker >/dev/null 2>&1 || die "Docker 未安装"
    systemctl --no-pager --full --lines=0 status docker.service containerd.service || true
    printf '\nDocker version: %s\n' "$(docker --version)"
    printf 'Compose plugin:  %s\n' "$(docker compose version 2>/dev/null || printf 'not installed')"
    printf 'Compose binary:  %s\n' "$("$DOCKER_COMPOSE_BIN" version --short 2>/dev/null || printf 'not installed')"
    manage_storage status "" "" false
}

main() {
    local command=${1:-}

    case "${command}" in
        ''|-h|--help|help)
            usage
            ;;
        install|setup|migrate|migrate-containerd)
            case "$command" in
                migrate-containerd)
                    [[ $# == 2 && $2 == /* ]] || die "用法：docker.sh migrate-containerd CONTAINERD_DIR"
                    ;;
                *)
                    [[ $# -le 3 && ( $command == install && $# == 1 || ${2:-} == /* ) &&
                       ( $# -lt 3 || ${3:-} == /* ) ]] || die "用法：docker.sh $command DATA_DIR [CONTAINERD_DIR]，目录须为绝对路径"
                    ;;
            esac
            prepare_mutation "$@"
            case "$command" in
                migrate-containerd) migrate_data "" false "$2" ;;
                migrate) migrate_data "$2" false "${3:-}" ;;
                install|setup)
                    install_docker
                    ensure_compose_command
                    if [[ -n ${2:-} ]]; then
                        migrate_data "$2" true "${3:-}"
                    else
                        write_daemon_config
                        apply_or_start_docker
                    fi
                    ;;
            esac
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
