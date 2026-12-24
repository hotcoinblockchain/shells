# Usage

本目录只保留软件安装脚本。磁盘、挂载、SSH、firewalld、系统限制和 Vim 配置脚本已移至 [`devops/`](../devops/README.md)。

## software

```shell
apt install screen supervisor firewalld -y
apt install glances iftop vnstat -y
apt install bpytop -y

# sudo vnstat -u -i eth0  # 替换 eth0 为你的网络接口
systemctl start vnstat
systemctl enable vnstat


apt install nginx -y
```

## ubuntu basic dependcy

```shell
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/ubuntu-basic-dependcy.sh | bash -s 
```

## tinyproxy

使用 root 在 systemd 主机上运行。已安装时重复执行会检查并修复运行权限、启动状态和出站规则。首次安装保留已有配置及访问规则，完全没有配置时监听 `0.0.0.0` 并允许全部 IPv4 来源，请提前通过安全组和防火墙限制访问。脚本不开放入站端口。

- 运行 `sudo bash install/tinyproxy.sh` 会启用并启动服务，通过 systemd 强制使用非 root 的 `tinyproxy` 用户和组，清空服务进程能力集，检查实际进程 UID。已有配置必须允许该用户读取，默认端口为 8888。
- 自动安装 nftables，只管理 `inet tinyproxy_egress` 表。限制该 UID 主动连接本机、内网、共享地址、云元数据、链路本地及其他特殊地址。允许对入站连接的回包。实际目标地址由内核检查，包含域名解析和 CONNECT 请求。公网中继或其他代理的后续转发不在本机规则控制范围内。
- Tinyproxy 单独使用阿里云公共 DNS（223.5.5.5 和 223.6.6.6），需要允许出站 DNS。不会覆盖主机的 `/etc/resolv.conf`。依赖私网 DNS 或私网上游代理的配置将无法使用。
- 启动前强制加载规则，加载失败会阻止本次启动。脚本失败会尝试恢复原有规则、配置和服务状态，原服务可能仍未加固。全局清空 nftables 规则后请立即重新运行脚本。`system_migrate.sh` 恢复 Tinyproxy 服务时会自动执行同一套加固，使用 `--skip-services` 时跳过。

```bash
sudo bash install/tinyproxy.sh
sudo systemctl show tinyproxy.service -p User -p Group -p MainPID
sudo nft list table inet tinyproxy_egress
```

APT、DNF 或 YUM 明确缺包时自动安装编译依赖，下载固定的 Tinyproxy 官方源码并校验 SHA-256，安装到 `/usr/local/sbin/tinyproxy`。失败时清理本次源码安装、还原配置和服务状态，保留包管理器已安装的软件及依赖。

```shell
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/tinyproxy.sh | bash -s
```

## fail2ban

```shell
# 在仓库根目录检查软件源和候选包，不安装软件或修改服务
bash install/fail2ban.sh --check
sudo bash install/fail2ban.sh
sudo fail2ban-client status sshd
```

Anolis OS 和 Alibaba Cloud Linux 优先使用已启用仓库中的 `fail2ban`，缺包时尝试 `fail2ban-server`。脚本检测 Python systemd 日志绑定，按需安装后端依赖。如果缺少绑定且 rsyslog 正在运行、`/var/log/secure` 可读，则改为监视该文件，请确认 SSH 日志实际写入。两个 RPM 都无法提供服务时，通过 GitHub API 查询 [Fail2Ban 最新正式 Release](https://github.com/fail2ban/fail2ban/releases/latest)，下载对应源码与签名，使用 GPG 校验签名和预设的发布密钥指纹，再通过系统 Python 3.8+ 创建独立环境 `/opt/fail2ban-<版本>`，共享系统日志绑定。需要 venv、sqlite3、GNU tar、GnuPG，并能访问 GitHub API、GitHub 发布附件、codeload.github.com 和 keyserver.ubuntu.com。查询或验签失败会停止安装。已正常安装的实例不会自动升级。已有残缺安装时停止，避免覆盖。

优先使用运行中的 firewalld 和 rich rules，否则使用 nftables。独立运行时验证配置、启动服务并检查 sshd jail。`--install-only` 仅安装和校验配置，不主动启停服务，供迁移调用。源码安装失败时清理本次程序和服务单元，已安装的依赖和已补齐的默认配置可能保留。脚本不会在这些系统上自动安装通用 EPEL 源。

## git

```shell
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/git.sh | bash -s 
```

## GOLANG

在 Linux 上以 root 运行。需要 Bash、Python（推荐 Python 3）、`curl` 或 `wget`、`flock`、`sha256sum`、`tar` 和 `gzip`。脚本从 Go 官方发布列表中选择稳定版，支持 amd64、arm64、armv6l 和 386。

```shell
# 在仓库根目录选择一条安装命令
bash install/go.sh 1.24      # 1.24 系列的最新稳定补丁
bash install/go.sh 1.24.3    # 指定补丁版本，也接受 go1.24.3
bash install/go.sh           # 最新稳定版

source /etc/profile
go version
```

脚本校验官方 SHA-256，在临时目录验证新版本，再替换 `/usr/local/go`。版本和架构已匹配时跳过安装包下载。升级成功后旧目录保留在 `/usr/local/go.backup.*`，安装后验证失败会尝试还原。脚本还会创建 `$HOME/go/bin`，按需更新 `/etc/profile`，变更前备份到 `/etc/profile.go.bak.*`。

## Rust&Cargo

```shell
curl https://sh.rustup.rs -sSf | sh
```

## nodejs

```shell
# 默认只显示 usage
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/nodejs.sh \
  -o /tmp/nodejs.sh
bash /tmp/nodejs.sh

# 通过 NVM 安装指定 Node.js 版本或版本线
bash /tmp/nodejs.sh install 20
bash /tmp/nodejs.sh install 20.18.1

# 安装最新 Node.js 或最新 LTS
bash /tmp/nodejs.sh latest
bash /tmp/nodejs.sh lts
```

## pyenv

```shell
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/pyenv.sh | bash -s
source ~/.bashrc

# usage in crontab
# 0 8 * * * /root/.pyenv/bin/pyenvs 3.10.12 /root/apps/autosign/aliyun-auto-signin/app.py
```

## docker

支持 Debian、Ubuntu 和 Alibaba Cloud Linux 2/3/4 RPM 版。2/3 使用 Docker CE 兼容仓库。
4 默认通过 DNF 安装系统仓库的 Moby 和 Compose 插件，提供 `docker` 和 `docker compose` 命令。
在大陆内网使用 `install` 或 `setup` 时，脚本会检查 `docker compose version --short`，复用系统插件，跳过 GitHub Release 下载。缺少旧命令时创建 `/usr/local/bin/docker-compose`，将参数转交给 `docker compose`，已有入口保持不变。安装引擎和 rsync 仍需要访问对应软件源。

如果之前卡在下载 Compose，确认数据盘已挂载且目标目录为空后，可用新版脚本重新运行 `sudo bash install/docker.sh setup /data/docker`。需要独立版时，可指定可信的内网镜像和版本，例如 `sudo env COMPOSE_RELEASE_BASE=https://mirror.example.com/docker/compose/releases bash install/docker.sh compose 5.8.1`。镜像需提供 `download/v5.8.1/docker-compose-linux-<架构>` 及同名 `.sha256` 文件。

已有 Docker CE 或旧版系统 Docker 的主机会沿用原引擎。使用 `setup /data/docker` 设置 Docker 数据目录，或使用 `compose` 单独安装最新版 `/usr/local/bin/docker-compose`。

### Docker 与 containerd 数据迁移

[Docker 的 data-root 不控制独立 containerd 的镜像目录](https://docs.docker.com/engine/daemon/#daemon-data-directory)。迁移前后都可以远程查看存储驱动和数据目录。

```shell
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- status
```

如果 Docker 已在 `/data/docker`，镜像仍在 `/var/lib/containerd`，可单独迁移 Docker 专用的 containerd 数据。**迁移会停止运行中的容器**，请在维护窗口执行，并确认数据盘已挂载、目标目录为空。

```shell
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- migrate-containerd /data/containerd
```

如果已下载仓库，也可以从仓库根目录执行以下命令。

```shell
sudo bash install/docker.sh status
sudo bash install/docker.sh migrate-containerd /data/containerd
sudo bash install/docker.sh status
docker image ls
docker ps -a
```

- `status` 显示运行中的 Docker 存储驱动、Image Store 检测结果、Docker 根目录和 containerd 配置中的 `root`、`state`。迁移前请用 `systemctl cat containerd` 核对服务参数，并确认数据盘已挂载且空间充足。
- `migrate-containerd /data/containerd` 只迁移独立 containerd 的持久化目录，不改 `daemon.json`、运行时 `state` 或存储驱动。
- `setup /data/docker`、`install /data/docker` 和 `migrate /data/docker` 检测到 `driver-type=io.containerd.snapshotter.v1` 且 containerd 使用默认目录时，会把它一起迁到同级的 `/data/containerd`。传统 `overlay2` 和已有的自定义 containerd 目录保持不变。配置 Docker 时会按原顺序去重 `registry-mirrors`。
- 已有 Docker 停机时无法自动判断存储驱动。需要同时迁移两个目录时，显式运行 `sudo bash install/docker.sh migrate /data/docker /data/containerd`。第二个目录也可用于覆盖自定义路径。

迁移适用于由 systemd 管理的独立 Docker 主机，需要 Python 3、rsync 和 containerd 提供的 `ctr`。新目标必须为空，两个目录不能相同或互相嵌套。启用 SELinux 的主机请预先配置新目录的文件上下文。脚本检测到其他 containerd 命名空间或正在运行的 `--rm` 容器时会中止。

迁移期间会停止运行中的容器及相关服务，检查残留进程和挂载，然后用 rsync 复制。脚本在修改 `/etc/docker/daemon.json` 或 `/etc/containerd/config.toml` 前将原文件备份为同目录下的 `*.bak.时间戳`。启动服务后核对目录和停机前可读取的镜像、容器清单，再尝试恢复原先运行的容器。目录和配置已符合要求时，重复执行会跳过复制和重启。

配置切换或验证失败时会尝试恢复原配置和服务，保留源目录和已复制的数据。重试前请检查目标副本或改用空目录。软件包安装不参与回滚。若验证通过后业务容器启动失败，新目录可能已有写入，脚本会保留新配置并报错，请检查 `docker ps -a`。确认业务正常前请保留旧目录，脚本不会自动删除。

### 安装和服务管理

```shell
# 默认仅显示 usage
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | bash

# 安装、自动配置并启动
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- install

# 仅安装最新版 docker-compose 到 /usr/local/bin/docker-compose
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- compose

# 仅安装指定版本（VERSION 可带或不带 v）
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- compose 5.1.4

# 一键安装、配置、迁移数据到 /data/docker 并启动
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- setup /data/docker

# 关闭或启动 Docker
sudo ./docker.sh stop
sudo ./docker.sh start
```
