#!/usr/bin/env bash
# Run as root: bash install/go.sh [1.24 | 1.24.3 | go1.24.3]
# With no argument, install the latest stable release. Then source /etc/profile.

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

readonly GO_DL_API="https://go.dev/dl/?mode=json&include=all"
readonly INSTALL_DIR="/usr/local"
readonly GO_ROOT="${INSTALL_DIR}/go"
readonly PROFILE_FILE="/etc/profile"

work_dir=""
go_backup=""
profile_tmp=""
profile_backup=""
activating=false
committed=false

log() {
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" "$2" >&2
}

die() {
    log ERROR "$1"
    exit 1
}

cleanup() {
    local status=$?
    trap - ERR INT TERM
    # A cleanup error must not prevent restoration of the previous Go tree.
    set +e
    if [[ $committed == false ]]; then
        if [[ -n $profile_backup ]]; then
            if [[ -e $profile_tmp ]]; then
                rm -f -- "$profile_backup"
            else
                mv -f -- "$profile_backup" "$PROFILE_FILE" || log ERROR "Restore $profile_backup manually."
            fi
        fi
        if [[ $activating == true && ! -e $work_dir/go ]]; then
            mv -T -- "$GO_ROOT" "$work_dir/go" || log ERROR "Cannot move failed installation aside."
        fi
        if [[ -n $go_backup && ( -e $go_backup || -L $go_backup ) ]]; then
            mv -T -- "$go_backup" "$GO_ROOT" || log ERROR "Restore $go_backup manually."
        fi
    fi
    [[ -z $profile_tmp ]] || rm -f -- "$profile_tmp"
    if [[ $work_dir == "$INSTALL_DIR"/.go-install.???????? && -d $work_dir ]]; then
        rm -rf -- "$work_dir"
    fi
    return "$status"
}

need_root() {
    [[ $EUID -eq 0 ]] || die "Please run as root."
}

detect_arch() {
    case "$(uname -m)" in
        x86_64 | amd64) printf 'amd64\n' ;;
        aarch64 | arm64) printf 'arm64\n' ;;
        armv6l | armv7l) printf 'armv6l\n' ;;
        i386 | i686) printf '386\n' ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac
}

download_file() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --connect-timeout 15 --max-time 600 --proto '=https' -o "$2" "$1"
    else
        wget --tries=3 --timeout=30 -O "$2" "$1"
    fi
}

resolve_release() {
    # Read the file directly. An early exit from grep/awk in a pipe can give
    # the producer SIGPIPE and make a successful lookup fail under pipefail.
    # Use the private working directory for imports on older RHEL systems.
    cd "$work_dir" || exit 1
    "$python" -EsS - "$1" "$2" <<'PY'
import json
import re
import sys

requested, arch = sys.argv[1:]
try:
    with open("releases.json") as source:
        releases = json.load(source)
    matches = {}
    for release in releases:
        version = release["version"]
        if release["stable"] is not True or not re.match(r"^go[0-9]+[.][0-9]+([.][0-9]+)?\Z", version):
            continue
        number = version[2:]
        if requested and number != requested and not number.startswith(requested + "."):
            continue
        matches[tuple(map(int, number.split(".")))] = release
    if not matches:
        sys.exit("No stable Go release found for " + (requested or "latest"))
    release = matches[max(matches)]
    version = release["version"]
    filename = version + ".linux-" + arch + ".tar.gz"
    archives = [f for f in release["files"] if f["filename"] == filename]
    if len(archives) != 1:
        sys.exit("Release archive not found or ambiguous: " + filename)
    checksum = archives[0]["sha256"]
    if not re.match(r"^[0-9a-f]{64}\Z", checksum):
        sys.exit("Invalid SHA-256 for " + filename)
    print(version + "\t" + checksum)
except (ValueError, KeyError, TypeError):
    sys.exit("Invalid Go release metadata.")
PY
}

check_go() {
    local root=$1 actual
    [[ -x $root/bin/go ]] || return 1
    actual=$(GOROOT="$root" GOTOOLCHAIN=local "$root/bin/go" version) || return 1
    [[ $actual == "go version $version linux/${arch/armv6l/arm}" ]]
}

install_go() {
    local filename="$version.linux-$arch.tar.gz" backup="$INSTALL_DIR/go.backup.${work_dir##*.}" actual
    log INFO "Downloading $filename"
    download_file "https://go.dev/dl/$filename" "$work_dir/$filename"
    actual=$(sha256sum "$work_dir/$filename")
    [[ ${actual%% *} == "$checksum" ]] || die "SHA-256 mismatch for $filename."

    # Extract a clean, world-readable tree on the destination filesystem.
    (umask 022; tar --no-same-owner -xzf "$work_dir/$filename" -C "$work_dir")
    check_go "$work_dir/go" || die "Staged Go failed version verification."

    if [[ -e $GO_ROOT || -L $GO_ROOT ]]; then
        [[ ! -e $backup && ! -L $backup ]] || die "Go backup path is already in use."
        go_backup=$backup
        mv -T -- "$GO_ROOT" "$go_backup"
    fi
    activating=true
    mv -T -- "$work_dir/go" "$GO_ROOT"
    check_go "$GO_ROOT" || die "Installed Go failed version verification."
}

ensure_profile() {
    local begin='# BEGIN MANAGED BLOCK: hotcoin-go' end='# END MANAGED BLOCK: hotcoin-go'
    profile_tmp=$(mktemp "$PROFILE_FILE.go.XXXXXXXX")
    cp -a -- "$PROFILE_FILE" "$profile_tmp"
    awk -v begin="$begin" -v end="$end" -v root="$GO_ROOT" '
        function render() {
            print begin
            print "export GOROOT=" root
            print "export GOPATH=$HOME/go"
            print "export GOBIN=$GOPATH/bin"
            print "export PATH=$GOBIN:$GOROOT/bin:$PATH"
            print end
        }
        $0 == begin { if (seen++) exit 1; block = 1; render(); next }
        $0 == end { if (!block) exit 1; block = 0; next }
        !block {
            if ($0 == "export GOROOT=" root) old_root = 1
            if ($0 == "export GOPATH=$HOME/go") old_path = 1
            if ($0 == "export GOBIN=$GOPATH/bin") old_bin = 1
            if ($0 == "export PATH=$GOBIN:$GOROOT/bin:$PATH") old_export = 1
            print
        }
        END {
            if (block) exit 1
            if (!seen && !(old_root && old_path && old_bin && old_export)) { print ""; render() }
        }
    ' "$PROFILE_FILE" > "$profile_tmp" || die "Cannot safely update Go settings in $PROFILE_FILE."
    if cmp -s "$PROFILE_FILE" "$profile_tmp"; then
        return
    fi
    bash -n "$profile_tmp"
    profile_backup=$(mktemp "$PROFILE_FILE.go.bak.XXXXXXXX")
    cp -a -- "$PROFILE_FILE" "$profile_backup"
    mv -f -- "$profile_tmp" "$PROFILE_FILE"
    log INFO "Updated $PROFILE_FILE. Backup: $profile_backup"
}

main() {
    local requested=${1:-} arch python cmd release version checksum
    [[ $# -le 1 && ( -z $requested || $requested =~ ^(go)?[0-9]+[.][0-9]+([.][0-9]+)?$ ) ]] ||
        die "Usage: bash go.sh [1.24 | 1.24.3 | go1.24.3]"
    need_root
    [[ $(uname -s) == Linux ]] || die "This installer supports Linux only."
    arch=$(detect_arch)
    for cmd in awk cmp cp flock gzip mktemp mv rm sha256sum tar; do
        command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
    done
    command -v curl >/dev/null || command -v wget >/dev/null || die "Missing curl or wget."
    for python in python3 /usr/libexec/platform-python python; do
        command -v "$python" >/dev/null && break
    done
    command -v "$python" >/dev/null || die "Install Python 3 to read the Go release list."
    [[ -d $INSTALL_DIR && -f $PROFILE_FILE && ! -L $PROFILE_FILE ]] ||
        die "Expected $INSTALL_DIR and a regular $PROFILE_FILE."
    [[ ${HOME:-} == /* && -d $HOME ]] || die "Invalid HOME."

    exec 9>>"$INSTALL_DIR/.go-install.lock"
    flock -n 9 || die "Another Go installation is running."
    work_dir=$(mktemp -d "$INSTALL_DIR/.go-install.XXXXXXXX")
    log INFO "Fetching Go release list from official API..."
    download_file "$GO_DL_API" "$work_dir/releases.json"
    release=$(resolve_release "${requested#go}" "$arch")
    read -r version checksum <<< "$release"

    if check_go "$GO_ROOT"; then
        log INFO "$version linux/$arch is already installed."
    else
        install_go
    fi
    ensure_profile
    mkdir -p -- "$HOME/go/bin"
    committed=true
    [[ -z $go_backup ]] || log INFO "Previous installation: $go_backup"
    log INFO "Ready: $version linux/$arch. Run 'source /etc/profile' or open a new shell."
}

trap 'log ERROR "Command failed at line $LINENO (exit $?)"' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
trap cleanup EXIT
main "$@"
