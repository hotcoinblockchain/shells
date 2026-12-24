# shells

English | [中文](README_CN.md)

Daily-use shell and Python scripts for Linux server initialization, maintenance, proxy setup, and blockchain node operations.

Most scripts are designed for Ubuntu servers, with a few scripts also detecting CentOS. Many scripts modify system files or install packages, so review the script before running it on a production machine.

## Project Structure

```text
.
├── install/
│   ├── README.MD                    # Install script usage snippets
│   ├── docker.sh                    # Install Docker and Docker Compose
│   ├── fail2ban.sh                  # Install and configure fail2ban for sshd
│   ├── git.sh                       # Install Git from git-core PPA
│   ├── go.sh                        # Install latest/specified Go version
│   ├── init_tinyproxy_cron.sh       # Add tinyproxy health-check cron job
│   ├── nodejs.sh                    # Install and manage Node.js through NVM
│   ├── pyenv.sh                     # Install pyenv and pyenv-virtualenv
│   ├── rust-cargo.sh                # Install Rust through rustup
│   ├── tinyproxy.sh                 # Install and configure tinyproxy
│   └── ubuntu-basic-dependcy.sh     # Install common Ubuntu build dependencies
├── update/
│   ├── nginx_add_proxy_config.sh    # Add nginx reverse proxy config
│   └── upgrade_apt_package.sh       # Upgrade an installed apt package
├── devops/
│   ├── README.md                    # DevOps script usage and curl examples
│   ├── auto_parted.sh               # Auto partition, format, mount data disk
│   ├── cleanup-system-logs.sh       # Rotate and clean system logs by age/size
│   ├── crontab-backup-restore.sh    # Backup and restore the current user's crontab
│   ├── rsync-dir-backup.sh          # Parallel rsync directory backup
│   ├── fastdir-backup.sh            # Fast tar/zstd directory backup and staged restore
│   ├── firewalld_rules_manager.sh   # Export and import firewalld configuration
│   ├── harden_sshd.sh               # Harden sshd password/root login settings
│   ├── mount-by-uuid.sh             # Persistently mount a block device by UUID
│   ├── ulimit_settings.sh           # Raise fd limits and network sysctl values
│   └── vim_set.sh                   # Add paste-mode helpers to ~/.vimrc
│   └── security_audit.sh            # ubuntu server audit
│   └── system_migrate.sh            # linux server bak and migrate
└── blockchains/
    └── filecoin/
        └── lotus_export_peers.py    # Export lotus peer connect commands
```

## Quick Usage

Run scripts directly from GitHub:

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/vim_set.sh | bash
```

Or clone the repository and run locally:

```bash
git clone https://github.com/hotcoinblockchain/shells.git
cd shells
bash devops/vim_set.sh
```

## Default Install

```bash
# install
apt update
apt install screen supervisor firewalld -y
apt install glances iftop vnstat -y
apt install bpytop

# vim
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/vim_set.sh | bash

# handlers
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/ulimit_settings.sh | bash

# sshd
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/harden_sshd.sh | sudo bash

# clean system logs
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash -s -- --days 90 --max-size 2G

# fail2ban
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/fail2ban.sh | bash -s

# pyenv
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/pyenv.sh | bash -s
source ~/.bashrc

# docker
# Supports Debian, Ubuntu, and Alibaba Cloud Linux 2/3/4 (RPM); new Alinux 4 hosts use Moby
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- setup /coins/docker
```

## Common Install Scripts

### System Basics

```bash
# Common Ubuntu build/runtime dependencies
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/ubuntu-basic-dependcy.sh | bash -s

# Raise ulimit/sysctl values for node workloads
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/ulimit_settings.sh | bash

# Harden sshd: disable password login, lock root password, keep public-key login
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/harden_sshd.sh | sudo bash
```

### Disk Mounting

```bash
# Auto-detect /dev/nvme1n1 or /dev/vdb, partition, format ext4, mount to /coins
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/auto_parted.sh | sudo bash

# Specify disk and mount point
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/auto_parted.sh | sudo bash -s -- /dev/vdb /coins

# Mount an existing partition by UUID and write /etc/fstab
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/mount-by-uuid.sh | sudo bash -s -- /dev/vdb1 /coins
```

### Runtime Tools

```bash
# Git
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/git.sh | bash -s

# Go
# Latest stable Go
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/go.sh | bash -s

# Latest patch release for Go 1.24
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/go.sh | bash -s 1.24

# Exact Go version
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/go.sh | bash -s 1.24.3
source /etc/profile

# Rust
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/rust-cargo.sh | bash -s

# Node.js through NVM: download once, then install a version, latest, or latest LTS
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/nodejs.sh -o /tmp/nodejs.sh
bash /tmp/nodejs.sh install 20
bash /tmp/nodejs.sh latest
bash /tmp/nodejs.sh lts

# pyenv
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/pyenv.sh | bash -s
source ~/.bashrc

# Docker
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | bash -s

# Install the latest standalone docker-compose binary in /usr/local/bin
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- compose
```

### Docker and containerd storage

Check the storage driver and data directories before and after migration.

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- status
```

If Docker has moved but images are still in `/var/lib/containerd`, move only the dedicated containerd data to `/data/containerd`. **This stops running containers.** Use a maintenance window and an empty destination on the mounted data disk.

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/docker.sh | sudo bash -s -- migrate-containerd /data/containerd
```

See [Docker storage migration](install/README.MD#docker-与-containerd-数据迁移) for automatic detection and two-directory examples.

### Proxy and Security

```bash
# tinyproxy
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/tinyproxy.sh | bash -s

# tinyproxy monitor cron, requires a webhook URL
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/init_tinyproxy_cron.sh | bash -s WEBHOOK_URL

# fail2ban
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/install/fail2ban.sh | bash -s

# Download and review the script first
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/firewalld_rules_manager.sh \
  -o /tmp/firewalld_rules_manager.sh

# Export all permanent firewalld configuration to a backup directory
sudo bash /tmp/firewalld_rules_manager.sh export /coins/firewalld-backups

# Import after reinstalling the system (replace BACKUP_FILE with the exported archive)
sudo bash /tmp/firewalld_rules_manager.sh import /coins/firewalld-backups/BACKUP_FILE.tar.gz
```

## Update Scripts

```bash
# Upgrade an installed apt package
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/update/upgrade_apt_package.sh | bash -s nginx

# Install or update nginx reverse proxy config
curl -sSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/update/nginx_add_proxy_config.sh | bash -s https://wallet.cypress.klaytn.net:8651 10082 klay
```

## DevOps Scripts

### Parallel directory backup with rsync

Run on Linux with rsync 3.1.3 or later. The default command copies the contents of `/root` into `/coins/backups/root` with up to eight processes. Use absolute paths and an empty or new destination.

```bash
sudo bash devops/rsync-dir-backup.sh
sudo bash devops/rsync-dir-backup.sh --src /data/app --dest /mnt/backups/app --jobs 16
```

The backup warns and continues when source files disappear or the final pass transfers additional files or removes stale entries. Deleted files may be absent and active files may be inconsistent. Permission failures, disk errors and other transfer failures still stop the backup.

### Fast Directory Backup

The main dependencies are `zstd`, `rsync`, GNU `tar`, `flock`, and `sha256sum`. On Ubuntu/Debian, normally only the following additional packages are needed; then make the script executable:

```bash
apt update
apt install -y zstd rsync
chmod +x devops/fastdir-backup.sh
```

Back up the contents of `/root`. `--threads 0` lets zstd use all available CPU cores:

```bash
./devops/fastdir-backup.sh backup \
  --source /root \
  --output /backup/root-2026-08-12.tar.zst \
  --threads 0
```

Verify the archive and its generated `.sha256` file:

```bash
./devops/fastdir-backup.sh verify \
  --archive /backup/root-2026-08-12.tar.zst
```

Restore into an empty directory:

```bash
./devops/fastdir-backup.sh restore \
  --archive /backup/root-2026-08-12.tar.zst \
  --dest /restore/root
```

Merge into an existing `/root` directory; `--merge` is required for non-empty destinations:

```bash
./devops/fastdir-backup.sh restore \
  --archive /backup/root-2026-08-12.tar.zst \
  --dest /root \
  --merge
```

Speed-oriented backup with an exclusion:

```bash
./devops/fastdir-backup.sh backup \
  --source /root \
  --output /backup/root.tar.zst \
  --threads 0 \
  --level 1 \
  --exclude '.cache'
```

Missing archive directories are created automatically. If files change during creation (GNU tar exit code 1), the script prints a warning, tests the compressed archive and generates its SHA-256 checksum. Changed files may be inconsistent. Fatal tar errors, compression failures and failed archive tests still stop the backup.

If PM2 is running, optionally use these exclusions to skip active logs and sockets while retaining `.pm2/dump.pm2`. Pause writes first if the logs must be included.

```bash
sudo ./devops/fastdir-backup.sh backup --source /root \
  --output "/coins/backups/root-$(date +%Y%m%d-%H%M%S).tar.zst" \
  --threads 0 --level 1 --exclude './.pm2/pm2.log' \
  --exclude './.pm2/logs' --exclude './.pm2/*.sock'
```

Additional options include `--threads 16`, repeatable `--exclude` patterns, `--one-file-system`, compression levels `1` through `19`, and `--staging-dir /data/tmp` for restore extraction on another disk.

The script archives the source directory's contents, generates and requires a SHA-256 sidecar, validates zstd and tar paths before restoring, stages extraction before rsync, preserves ownership, permissions, links, ACLs, xattrs, and sparse files, prevents concurrent jobs with `flock`, rejects `/` as a source or destination, and atomically publishes completed backup files. It uses sequential tar reads with multi-threaded zstd compression; it does not perform parallel file reads.

### Crontab Backup and Restore

Back up the current user's crontab to `/coins/crontab-USER.backup` by default:

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/crontab-backup-restore.sh | bash -s -- backup
```

Specify another backup directory:

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/crontab-backup-restore.sh | bash -s -- backup /data/backups
```

Restore the current user's crontab from a backup file:

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/crontab-backup-restore.sh | bash -s -- restore /coins/crontab-USER.backup
```

The commands above execute the current `main` branch directly. For production systems, download and inspect the script first. Do not use `sudo` unless you intend to back up or restore root's crontab.

### System Log Cleanup

Save or inspect defaults without cleaning logs. Settings persist in `/etc/cleanup-system-logs.conf`. Omitted values stay unchanged. Without a config file the defaults are 30 days and 5G. The size limit may remove archives earlier. This does not schedule cleanup.

```bash
sudo bash devops/cleanup-system-logs.sh --set-defaults --days 7 --max-size 2G --rotate-interval daily
bash devops/cleanup-system-logs.sh --show-defaults
```

Use `--rotate-interval daily` (default), `weekly` or `monthly`. Add `--set-defaults` to persist the choice. Existing two-field configurations default to daily. Install or update the timer from a local script file.

```bash
sudo bash devops/cleanup-system-logs.sh --install-timer
systemctl list-timers --all cleanup-system-logs.timer
journalctl -u cleanup-system-logs.service -n 50
```

The timer runs cleanup daily at 03:00 local time and catches up after downtime. The installed copy at `/usr/local/sbin/cleanup-system-logs.sh` reads the saved defaults each time. Journal rotation and logrotate checks use calendar days, ISO weeks or months. Per-service logrotate rules and independent OS timers still apply. Going over the size cap can force an earlier rotation. To stop scheduling without losing settings, run `sudo bash devops/cleanup-system-logs.sh --disable-timer`.

Run with the saved defaults:

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash
```

Override retention and size for one run:

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash -s -- --days 90 --max-size 2G
```

Preview the cleanup without deleting anything:

```bash
curl -fsSL https://raw.githubusercontent.com/hotcoinblockchain/shells/main/devops/cleanup-system-logs.sh | sudo bash -s -- --dry-run
```

## Blockchain Scripts

### Filecoin

`blockchains/filecoin/lotus_export_peers.py` reads `lotus net peers` and prints `lotus net connect ...` commands.

```bash
python3 blockchains/filecoin/lotus_export_peers.py
```

## Notes

- Scripts that install packages or write to `/etc`, `/usr/local`, `/coins`, crontab, nginx, sshd, or firewalld usually require root privileges.
- `auto_parted.sh --force` can repartition a disk. Use it only after confirming the target device.
- `harden_sshd.sh` disables password authentication. Confirm public-key login works before disconnecting from the server.
- `install/README.MD` contains software installation snippets; `devops/README.md` documents server operations and configuration scripts.
