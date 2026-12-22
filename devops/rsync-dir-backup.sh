#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

SOURCE=/root
PARENT=""
STAGE=""

log() {
  printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2" >&2
}

fatal() {
  log ERROR "$1"
  exit 1
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM HUP
  # 中断时先等正在写入的进程退出，只清理本次创建的暂存目录。
  wait || true
  if [[ $STAGE == "$PARENT"/.rsync-dir-backup.???????? && -d $STAGE ]]; then
    rm -rf --one-file-system -- "$STAGE" || log WARN "暂存目录清理失败：$STAGE"
  fi
  exit "$rc"
}

check_parent() {
  local dir=$1 mode
  [[ -d $dir && ! -L $dir && -O $dir ]] || fatal "目标父目录必须由当前用户拥有：$dir"
  mode=$(stat -c %a -- "$dir")
  (( (8#$mode & 0022) == 0 )) || fatal "目录允许组或其他用户写入：$dir"
}

# 清单中的文件在 rsync 启动前消失会返回 23。仅放行明确的源端变动，
# 避免把混合出现的权限、读写或空间错误也当作文件消失。
run_live() {
  local label=$1 rc=0 err="$STAGE/$1.err"
  shift
  LC_ALL=C "$@" 2>"$err" || rc=$?
  [[ ! -s $err ]] || cat "$err" >&2
  (( rc != 0 )) || return 0
  [[ -d $SOURCE ]] || fatal "源目录已消失：$SOURCE"
  case "$1:$rc" in
    rsync:24) ;;
    rsync:23|find:1|du:1)
      awk '
        /^(du|find): .*: No such file or directory$/ { changed=1; next }
        /^rsync: (\[sender\] )?(link_stat|change_dir|send_files failed to open|readlink_stat|opendir) .*: No such file or directory \(2\)$/ { changed=1; next }
        /^file has vanished: / { changed=1; next }
        /^rsync error: .*\(code 23\) at / { next }
        { bad=1 }
        END { exit (bad || !changed) }
      ' "$err" || fatal "$label 失败，退出码 $rc"
      ;;
    *) fatal "$label 失败，退出码 $rc" ;;
  esac
  log WARN "$label 期间有源文件消失，跳过缺失文件并继续备份"
}

copy_files() {
  local jobs=$1 data=$STAGE/data list pid failed=0
  local -a workers=()
  mkdir -- "$data"

  # 按文件轮流分组。若绑定挂载让源目录包含暂存区，禁止递归备份自身。
  (cd "$SOURCE" && run_live scan find . \
    -type d -samefile "$STAGE" -exec touch "$STAGE/overlap" \; -quit -o \
    -type f -links 1 -print0) |
    split -t '\0' -n "r/$jobs" - "$STAGE/list."
  [[ ! -e $STAGE/overlap ]] || fatal "源目录包含备份暂存区，请检查绑定挂载"

  # 先建目录，避免多个进程同时创建相同的父目录或修改其权限。
  run_live directories rsync -r --include='*/' --exclude='*' -- "$SOURCE/" "$data/"

  log INFO "并行复制普通文件，最多 $jobs 个进程"
  for list in "$STAGE"/list.*; do
    [[ -s $list ]] || continue
    run_live "${list##*/}" rsync -tS --no-implied-dirs --from0 --files-from="$list" -- "$SOURCE/" "$data/" &
    workers+=("$!")
  done
  if (( ${#workers[@]} )); then
    for pid in "${workers[@]}"; do
      wait "$pid" || failed=1
    done
  fi
  (( failed == 0 )) || fatal "并行复制失败，未发布备份"

  log INFO "同步硬链接、软链接、权限、ACL 和扩展属性，补齐变更"
  # 仅在本次私有暂存区内清除复制期间已删除或改名的文件。
  run_live sync rsync -aHAXS --numeric-ids --modify-window=-1 --delete-delay \
    --out-format='%i' -- "$SOURCE/" "$data/" |
    awk '/^>f|^\*deleting/ { n++ } END { print n+0 }' > "$STAGE/changes"
  if (( $(<"$STAGE/changes") > 0 )); then
    log WARN "最终同步补传了文件或清理了已删除的条目，备份期间内容可能发生变化"
  fi
  chown "$EUID" -- "$data"
  chmod 0700 -- "$data"
}

main() {
  local jobs=8 dest=/coins/backups/root cmd used free
  while (( $# )); do
    case $1 in
      -h|--help)
        printf '用法：%s [--src /root] [--dest /coins/backups/root] [--jobs 8]\n' "$0"
        printf '将源目录内容复制到空目录或新目录。路径须为绝对路径，并发数为 1–64。\n'
        return ;;
      --src|--dest|--jobs)
        (( $# >= 2 )) || fatal "$1 缺少参数"
        case $1 in
          --src) SOURCE=$2 ;;
          --dest) dest=$2 ;;
          --jobs) jobs=$2 ;;
        esac
        shift 2 ;;
      *) fatal "未知参数：$1，请使用 --help 查看用法" ;;
    esac
  done
  [[ $jobs =~ ^([1-9]|[1-5][0-9]|6[0-4])$ ]] || fatal "并发数必须为 1 到 64 的整数"
  for cmd in awk cat chmod chown date df dirname du find flock mkdir mktemp mv realpath rm rsync split stat touch; do
    command -v "$cmd" >/dev/null || fatal "缺少命令：$cmd"
  done
  [[ $SOURCE == /* && $dest == /* ]] || fatal "源目录和目标目录必须使用绝对路径"
  [[ $SOURCE != *$'\n'* && $dest != *$'\n'* ]] || fatal "目录参数不能包含换行"
  SOURCE=$(realpath -e -- "$SOURCE")
  [[ -d $SOURCE && $SOURCE != / ]] || fatal "源目录不可用或为根目录"
  [[ $dest != */../* && $dest != */.. ]] || fatal "目标路径不能包含 .."
  dest=$(realpath -ms -- "$dest")
  [[ $dest != / && $dest == "$(realpath -m -- "$dest")" ]] || fatal "目标不能为根目录或经过符号链接"
  [[ $dest != "$SOURCE" && $dest != "$SOURCE"/* && $SOURCE != "$dest"/* ]] ||
    fatal "源和目标不能相同或互相包含"
  PARENT=$(dirname -- "$dest")
  if [[ $dest == /coins/* ]]; then
    [[ -d /coins ]] || fatal "请先检查 /coins 是否已挂载"
    if command -v mountpoint >/dev/null && ! mountpoint -q /coins; then
      log WARN "/coins 不是独立挂载点，备份会写入它所在的文件系统"
    fi
  fi
  mkdir -p -- "$PARENT"
  check_parent "$PARENT"
  exec 9<"$PARENT"
  flock -n 9 || fatal "已有备份任务运行中"

  [[ ! -L $dest ]] || fatal "拒绝写入符号链接：$dest"
  if [[ -e $dest ]]; then
    [[ -d $dest ]] || fatal "目标不是目录：$dest"
    local entry
    entry=$(find "$dest" -mindepth 1 -maxdepth 1 -print -quit)
    [[ -z $entry ]] || fatal "目标非空，已保留原备份，请用 --dest 指定新目录"
  fi

  log INFO "检查可用空间，准备备份 $SOURCE 到 $dest"
  STAGE=$(mktemp -d "$PARENT/.rsync-dir-backup.XXXXXXXX")
  used=$(run_live space du -sk -- "$SOURCE" | awk 'NR == 1 {print $1}')
  free=$(df -Pk -- "$PARENT" | awk 'NR == 2 {print $4}')
  (( free > used )) || fatal "可用空间不足，预计需要 $used KiB，剩余 $free KiB"
  copy_files "$jobs"
  mv -T -- "$STAGE/data" "$dest"
  log INFO "备份完成：${dest}（耗时 ${SECONDS} 秒）"
}

trap 'log ERROR "第 $LINENO 行执行失败，退出码 $?"' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap cleanup EXIT
main "$@"
