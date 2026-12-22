# DevOps Scripts

服务器初始化、配置维护、备份恢复和日志清理脚本。

这些脚本可能修改磁盘分区、挂载配置、SSH、firewalld、内核参数或用户配置。生产环境执行前请先检查脚本内容，并确认命令中的设备和文件路径。

## 跨发行版恢复系统配置

`system_migrate.sh` 1.3.0 支持读取旧版 Ubuntu 的 dpkg 清单和新版 RPM 清单。把新版脚本和备份包放到目标机，先查看当前脚本版本和恢复计划。

```bash
./system_migrate.sh --version
sudo ./system_migrate.sh restore -a dot.tar.gz --dry-run
```

恢复计划会分别显示备份脚本版本和当前执行版本。以 Ubuntu 20.04 迁移到 Alibaba Cloud Linux 4 为例，源机清单应为 `deb`，目标系统为 `rpm`，安装工具优先使用 `dnf`，其次使用 `yum`。已有软件包不会重装，优先使用已配置的软件源。确认主机、服务和覆盖范围后执行恢复。

```bash
sudo ./system_migrate.sh restore -a dot.tar.gz
```

- 源机清单含 `fail2ban`、`fail2ban-server` 或新版备份的本地安装标记时，优先使用目标包管理器。安装失败后从 [main 分支下载独立脚本](https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/fail2ban.sh)，校验 SHA-256 后执行 `bash -s -- --install-only`。更新安装脚本时同步更新迁移脚本的 `F2B_INSTALLER_SHA`，校验不匹配时该项失败，不执行下载内容。需要 curl。
- Fail2Ban 按源机恢复运行及自启状态，在线兜底启动后检查 sshd jail。不会复制源机自定义 jail、封禁数据库或防火墙规则到 Fail2Ban。原生安装使用目标发行版默认配置，请另行检查 `fail2ban-client status sshd`。`--skip-packages` 和 `--dry-run` 不触发下载。
- 仅当 APT、DNF 或 YUM 明确找不到 Tinyproxy 时，自动安装编译依赖，下载固定的 [Tinyproxy 官方源码](https://github.com/tinyproxy/tinyproxy/commit/92ce265514ac38479c48fd397598a96cca127420)，校验 SHA-256 后以非 root 用户编译。需要能访问 `codeload.github.com`。仓库或签名错误会报告失败。使用 `--skip-packages` 跳过安装。
- 源码版使用 `/usr/local/sbin/tinyproxy` 和 `tinyproxy.service`，再次备份时会记录源码安装标记。恢复备份里的监听、认证和访问控制。源码安装时仅在本机和待恢复文件均无配置时生成允许全部 IPv4 来源的 8888 端口配置，请提前设置防火墙和安全组。
- 恢复 Tinyproxy 服务时自动应用与 `install/tinyproxy.sh` 相同的加固。通过 systemd 指定非 root 的 `tinyproxy` 用户和组，使用专用公网 DNS（223.5.5.5 和 223.6.6.6），通过 nftables 的 `inet tinyproxy_egress` 表按 UID 限制访问内网、本机及云元数据地址。允许响应入站客户端。依赖内网 DNS 或私网上游的代理配置将无法使用。
- 按源机状态重启或停止服务，运行时核对进程 UID。缺少运行状态清单时沿用目标机原运行状态。`--skip-services` 跳过加固。`--skip-packages` 下仍检查已有服务，缺少 nft 时单项失败，不安装依赖。
- 发生加固或服务恢复失败时，单独回滚 Tinyproxy 的配置、systemd 覆盖文件、专用 DNS、出站规则和服务状态，继续其他项。旧服务可能未加固，请检查回滚汇总和快照目录中的 `tinyproxy-guard/`。保留包管理器已安装的软件和依赖。未启动服务时仅检查配置可读性和端口，完整语法由启动时验证。
- Debian 系列的 `cron.service` 与 RPM 系列的 `crond.service` 双向映射，对应软件包为 `cron` 和 `cronie`。
- 跨系列恢复只转换缺失的 Nginx 默认工作用户。请核对站点、模块、证书和文件权限，脚本不会自动启用 `sites-available` 中的站点。
- 跨系列恢复保留目标机已有 firewalld 状态。先核对网卡、zone 和 SSH 管理端口，再决定是否启用或重载服务。
- 目标机原配置保存在 `/var/backups/system-migrate.*`。退出码 `0` 可能包含跳过项，`2` 表示存在失败项，需检查恢复及回滚汇总。软件包安装产生的副作用无法完整回滚。

## Ubuntu 无交互升级

以下命令适用于 Ubuntu。当前版本的软件包升级与跨 Ubuntu 发行版升级是两个独立步骤。跨版本升级前先备份业务数据和系统配置，并准备云盘快照或控制台访问。

### 当前版本的软件包升级

刷新软件包索引，然后无交互升级当前发行版的软件包：

```bash
sudo apt-get update && \
sudo env DEBIAN_FRONTEND=noninteractive apt-get \
  -o Dpkg::Options::="--force-confdef" \
  -o Dpkg::Options::="--force-confold" \
  -y full-upgrade
```

`DEBIAN_FRONTEND=noninteractive` 让 debconf 使用默认答案；`-y` 自动确认 apt 提示。`--force-confdef` 在配置文件冲突时采用默认策略；没有默认策略时，`--force-confold` 保留现有配置。`full-upgrade` 可能为解决依赖关系移除软件包。

升级后先预览不再需要的软件包，再按需清理：

```bash
sudo apt-get --simulate autoremove
sudo env DEBIAN_FRONTEND=noninteractive apt-get -y autoremove
```

### 跨 Ubuntu 发行版升级

先完成上面的软件包升级，并安装发行版升级器。`do-release-upgrade: command not found` 通常可通过安装此包解决：

```bash
sudo env DEBIAN_FRONTEND=noninteractive apt-get \
  -o Dpkg::Options::="--force-confdef" \
  -o Dpkg::Options::="--force-confold" \
  -y install ubuntu-release-upgrader-core

do-release-upgrade --help
cat /etc/update-manager/release-upgrades
```

LTS 服务器应确认 `/etc/update-manager/release-upgrades` 中设置为 `Prompt=lts`。检查是否需要先重启，以及当前可用的升级目标：

```bash
if [ -f /var/run/reboot-required ]; then
  cat /var/run/reboot-required
fi
sudo do-release-upgrade --check-dist-upgrade-only
```

如当前系统要求重启，先安排重启并重新登录，再开始下一步。执行非交互发行版升级：

```bash
sudo env DEBIAN_FRONTEND=noninteractive \
  do-release-upgrade -f DistUpgradeViewNonInteractive
```

上面 apt 命令的 `Dpkg::Options` 仅作用于各自的 apt 调用，不会自动传递到 `do-release-upgrade`。非交互前端也不能保证所有软件包安装脚本都不会提示；升级可能重启服务并中断 SSH 连接。不要为了消除提示盲目添加 `-d`，它用于检查开发版升级。

LTS 跨版本升级按相邻版本逐级进行，例如 `18.04 → 20.04 → 22.04 → 24.04 → 26.04`；实际可用目标以升级器检查结果为准。每一级成功后安排重启，确认版本和业务服务正常，再继续下一级：

```bash
# 确认升级成功并安排好维护窗口后执行
sudo reboot

# 重启后重新登录检查
cat /etc/os-release
uname -r
systemctl --failed
```

### 升级故障排查

出现失败或 `Segmentation fault` 时先查看升级日志和内核日志：

```bash
sudo tail -n 100 /var/log/dist-upgrade/main.log
sudo tail -n 100 /var/log/dist-upgrade/apt.log
sudo journalctl -k -n 100 --no-pager
sudo dpkg --audit
apt-mark showhold
df -h / /tmp
df -i / /tmp
```

参考：[分享中的 Ubuntu 无交互升级讨论](https://chatgpt.com/share/6ac8a76d-7ddc-83ec-b742-7837409fb8a3)、[Ubuntu Server 升级指南](https://documentation.ubuntu.com/server/how-to/software/upgrade-your-release/)。

## Disk Partition and Mount

自动识别 `/dev/nvme1n1` 或 `/dev/vdb`，分区、格式化为 ext4，并挂载到 `/coins`：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/auto_parted.sh | sudo bash
```

指定磁盘和挂载点：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/auto_parted.sh | sudo bash -s -- /dev/vdb /coins
```

`--force` 会重新分区并破坏目标磁盘上的现有数据，使用前必须确认设备：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/auto_parted.sh | sudo bash -s -- /dev/vdb /coins --force
```

将已有文件系统的分区按 UUID 持久挂载，并更新 `/etc/fstab`：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/mount-by-uuid.sh | sudo bash -s -- /dev/vdb1 /coins
```

## Firewalld Rules

导出永久 firewalld 配置：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/firewalld_rules_manager.sh | sudo bash -s -- export /coins/firewalld-backups
```

先将 runtime 规则保存为 permanent，再导出：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/firewalld_rules_manager.sh | sudo bash -s -- export /coins/firewalld-backups --runtime-to-permanent
```

导入备份文件：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/firewalld_rules_manager.sh | sudo bash -s -- import /coins/firewalld-backups/BACKUP_FILE.tar.gz
```

## SSH Hardening

预览 SSH 加固变更：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/harden_sshd.sh | sudo bash -s -- --dry-run
```

应用 SSH 加固：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/harden_sshd.sh | sudo bash
```

执行前应确认公钥登录正常，避免禁用密码登录后失去服务器访问权限。

## System Limits

配置文件描述符限制及节点常用网络内核参数：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/ulimit_settings.sh | bash
```

## Vim Settings

为当前用户的 `~/.vimrc` 添加粘贴模式设置：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/vim_set.sh | bash
```

## 使用 rsync 并行备份目录

适用于 Linux，需要 Bash、GNU coreutils、GNU find、`flock` 和 rsync 3.1.3 或更高版本。请先确认目标磁盘已挂载。

```bash
sudo bash rsync-dir-backup.sh
sudo bash rsync-dir-backup.sh --src /data/app --dest /mnt/backups/app --jobs 16
```

检测到源文件消失，或最终同步需要补传文件、清理已删除条目时，脚本打印警告并继续备份。已删除的文件可能不在副本中，持续写入的文件可能不一致。权限不足、磁盘写入失败等其他错误仍会中止备份。

`--src` 和 `--dest` 使用绝对路径，默认将 `/root/` 下的内容直接复制到 `/coins/backups/root/`。目标路径不能经过符号链接，目标父目录应归执行用户所有，且组和其他用户均无写权限。脚本自动创建缺失的父目录。目标非空时退出，可另选新的 `--dest` 保留旧备份。`--jobs` 指定并发进程数，范围为 1–64，默认 8。

普通文件按文件分组复制，单个大文件不会拆分。脚本最后同步硬链接、软链接、权限、ACL 和扩展属性，成功后才将同盘暂存目录改名为目标目录，顶层权限为 `0700`。失败时清理本次暂存文件。备份期间仍在写入的文件可能处于不同时间点，需要一致性时请先暂停写入。

## Fast Directory Backup

主要依赖 `zstd`、`rsync`、GNU `tar`、`flock` 和 `sha256sum`。Ubuntu/Debian 通常只需额外安装以下软件包，然后赋予脚本执行权限：

```bash
apt update
apt install -y zstd rsync
chmod +x fastdir-backup.sh
```

备份 `/root` 目录中的内容。`--threads 0` 表示让 zstd 自动使用全部 CPU 核心：

```bash
./fastdir-backup.sh backup \
  --source /root \
  --output /backup/root-2026-08-12.tar.zst \
  --threads 0
```

校验备份及自动生成的 `.sha256` 文件：

```bash
./fastdir-backup.sh verify \
  --archive /backup/root-2026-08-12.tar.zst
```

恢复到空目录：

```bash
./fastdir-backup.sh restore \
  --archive /backup/root-2026-08-12.tar.zst \
  --dest /restore/root
```

覆盖或合并到已有的 `/root`，必须显式指定 `--merge`：

```bash
./fastdir-backup.sh restore \
  --archive /backup/root-2026-08-12.tar.zst \
  --dest /root \
  --merge
```

偏重备份速度并排除缓存目录：

```bash
./fastdir-backup.sh backup \
  --source /root \
  --output /backup/root.tar.zst \
  --threads 0 \
  --level 1 \
  --exclude '.cache'
```

脚本自动创建缺失的归档父目录。备份期间文件发生变化时（GNU tar 退出码 1），脚本打印警告，继续测试压缩包并生成 SHA-256 校验文件。变动文件的内容可能不一致。tar 致命错误、压缩失败或压缩包测试失败仍会终止备份。

PM2 运行时，可按需用以下命令跳过持续写入的日志和套接字，保留 `.pm2/dump.pm2`。如需完整保留日志，请先暂停写入。

```bash
sudo ./fastdir-backup.sh backup --source /root \
  --output "/coins/backups/root-$(date +%Y%m%d-%H%M%S).tar.zst" \
  --threads 0 --level 1 --exclude './.pm2/pm2.log' \
  --exclude './.pm2/logs' --exclude './.pm2/*.sock'
```

常用参数：

- `--threads 16`：使用 16 个 zstd 压缩线程；`0` 表示自动使用全部 CPU 核心。
- `--level 1`：压缩速度最快；支持 `1` 到 `19`，数值越高通常压缩率越高。
- `--exclude '.cache'` 或 `--exclude '*.log'`：排除文件或目录，可重复使用。
- `--one-file-system`：备份时不跨越其他挂载点。
- `--staging-dir /data/tmp`：恢复时在另一块大容量磁盘上临时解压。

安全行为：备份的是源目录中的内容，不额外嵌套源目录名；备份完成后生成 `.sha256`，校验和恢复时必须通过 SHA-256、zstd 和 tar 路径检查；默认禁止恢复到非空目录；恢复会先解压到 staging，再通过 rsync 同步；保留权限、UID/GID、软链接、硬链接、ACL、xattr 和稀疏文件；使用 `flock` 避免并发任务；拒绝将 `/` 作为源目录或恢复目标；输出先写入临时文件，成功后再原子移动。

该实现使用 tar 顺序读取文件、zstd 多线程压缩，不是多个 worker 同时并行读取不同文件。

## Crontab Backup and Restore

将当前用户的 crontab 备份到 `/coins`：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/crontab-backup-restore.sh | bash -s -- backup
```

指定备份目录：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/crontab-backup-restore.sh | bash -s -- backup /data/backups
```

恢复当前用户的 crontab：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/crontab-backup-restore.sh | bash -s -- restore /coins/crontab-USER.backup
```

使用 `sudo` 执行时，操作对象是 root 的 crontab。

## System Log Cleanup

保存或查看默认值不会清理日志，也不会创建定时任务。配置保存在 `/etc/cleanup-system-logs.conf`，只指定一项时另一项保持不变。未配置时使用 30 天和 5G。超过容量上限时可能提前删除旧归档。

```bash
sudo bash cleanup-system-logs.sh --set-defaults --days 7 --max-size 2G --rotate-interval daily
bash cleanup-system-logs.sh --show-defaults
```

轮转周期支持 `daily`（默认）、`weekly` 和 `monthly`。旧配置自动使用每天轮转。单独传入 `--rotate-interval` 只影响本次执行，加上 `--set-defaults` 才会持久化。将脚本保存到本地后，执行以下命令安装或更新定时器。

```bash
sudo bash cleanup-system-logs.sh --install-timer
systemctl list-timers --all cleanup-system-logs.timer
journalctl -u cleanup-system-logs.service -n 50
```

定时器每天按服务器本地时间 03:00 运行，关机错过后会补跑。安装副本位于 `/usr/local/sbin/cleanup-system-logs.sh`，每次读取最新配置。即使选择每周或每月轮转，过期和容量清理仍每天执行。脚本按自然日、周一开始的自然周或自然月记录 journal 轮转及 logrotate 检查时间。各服务独立的轮转规则和系统原有定时器仍然生效，超出容量上限可能提前强制轮转普通日志。停用定时器并保留配置可执行 `sudo bash cleanup-system-logs.sh --disable-timer`。

按当前默认值执行清理：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash
```

仅本次指定保留天数及 `/var/log` 大小上限：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash -s -- --days 90 --max-size 2G
```

仅预览，不删除日志：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash -s -- --dry-run
```

直接通过网络执行脚本很方便，但生产环境建议先下载并审查，再以固定提交版本运行。
