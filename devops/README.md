# DevOps Scripts

服务器初始化、配置维护、备份恢复和日志清理脚本。

这些脚本可能修改磁盘分区、挂载配置、SSH、firewalld、内核参数或用户配置。生产环境执行前请先检查脚本内容，并确认命令中的设备和文件路径。

## 跨发行版恢复系统配置

`system_migrate.sh` 1.2.0 支持读取旧版 Ubuntu 的 dpkg 清单和新版 RPM 清单。把新版脚本和备份包放到目标机，先查看当前脚本版本和恢复计划。

```bash
./system_migrate.sh --version
sudo ./system_migrate.sh restore -a dot.tar.gz --dry-run
```

恢复计划会分别显示备份脚本版本和当前执行版本。以 Ubuntu 20.04 迁移到 Alibaba Cloud Linux 4 为例，源机清单应为 `deb`，目标系统为 `rpm`，安装工具优先使用 `dnf`，其次使用 `yum`。已有软件包不会重装，脚本只使用已配置的软件源。确认主机、服务和覆盖范围后执行恢复。

```bash
sudo ./system_migrate.sh restore -a dot.tar.gz
```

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

按默认策略清理系统日志：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash
```

指定保留天数及 `/var/log` 大小上限：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash -s -- --days 90 --max-size 2G
```

仅预览，不删除日志：

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash -s -- --dry-run
```

直接通过网络执行脚本很方便，但生产环境建议先下载并审查，再以固定提交版本运行。
