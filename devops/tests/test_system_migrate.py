"""Exercise the restore driver with a synthetic archive and no system writes."""
import hashlib
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
import zipfile


SCRIPT = Path(__file__).resolve().parents[1] / "system_migrate.sh"

# Real file operations are confined to TARGET_ROOT. Stub all system commands.
STUBS = r'''
require_root() { :; }
flock() { :; }
dpkg-query() {
  if [[ $CASE == existing && $3 == firewalld ]]; then echo installed; return 0; fi
  return 1
}
findmnt() { echo fixture-root; }
lsblk() { echo fixture-disk; }
ethtool() { return 1; }
ln() { command ln "$3" "$4"; }
apt-get() {
  if [[ $CASE == apt && $1 == install && $4 == nginx ]]; then
    echo 'partially installed' > "$TARGET_ROOT/etc/nginx/nginx.conf"
    echo 'package installation failed' >&2
    return 100
  fi
  return 0
}
extract_member() {
  if [[ $CASE == rollback_error && $2 == etc/nginx/nginx.conf ]]; then
    # Simulate loss of a snapshot after backup, before rollback.
    rm -f -- "$SNAPSHOT_DIR/file-1.tar"
  fi
  local archive="$1" member="$2"
  shift 2
  command tar "$@" --file "$archive" -- "$member" || return

  if [[ $CASE == files && $member == etc/nginx/extra.conf ]]; then
    echo 'write failed' >&2
    return 2
  fi
  return 0
}
id() { [[ $2 != missing ]]; }
crontab() {
  if [[ $3 == -l ]]; then
    cat "cron-$2"
    return
  fi
  cp "$3" "cron-$2" || return
  if [[ $CASE == mixed && $2 == alice && $3 != *.saved ]]; then
    echo 'invalid time' >&2
    return 1
  fi
  return 0
}
nginx() {
  if [[ $CASE == mixed || $CASE == rollback_error || $CASE == directory ]]; then
    echo 'invalid directive' >&2
    return 1
  fi
  return 0
}
firewall-offline-cmd() {
  echo "offline $1" >> calls
  [[ $CASE != firewall_error ]]
}
systemctl() {
  echo "$1 ${2:-}" >> calls
  if [[ $CASE == fresh && ${2:-} == firewalld.service ]]; then
    if [[ $1 == cat ]]; then return 1; fi
    if [[ $1 == is-enabled ]]; then echo enabled; return 0; fi
  fi
  if [[ $CASE == enable && $1 == enable && $2 == nginx.service ]]; then
    touch now-enabled
    return 1
  fi
  if [[ $1 == disable && $2 == nginx.service ]]; then touch now-disabled; fi
  if [[ $1 == is-enabled ]]; then
    if [[ $2 == nginx.service && -f now-enabled && ! -f now-disabled ]]; then
      echo enabled
      return 0
    fi
    echo disabled
    return 1
  fi
  if [[ $1 == is-active ]]; then echo active; return 0; fi
  if [[ $CASE == service && $1 == reload-or-restart && $2 == nginx.service && ! -f retried ]]; then
    touch retried
    return 1
  fi
  return 0
}
'''


def fingerprints(meta, target, case):
    host = "a1234567-1234-1234-1234-123456789abc"
    machine = "a" * 32
    mac = "02:00:00:00:00:01"
    dmi = target / "sys/class/dmi/id"
    dmi.mkdir(parents=True)
    (dmi / "product_uuid").write_text(host)
    (target / "etc/machine-id").write_text(machine)
    iface = target / "sys/class/net/eth0"
    (iface / "device").mkdir(parents=True)
    (iface / "addr_assign_type").write_text("0")
    (iface / "address").write_text(mac)
    if case == "legacy":
        return
    if case in ("cross", "existing", "fresh", "conflict", "firewall_error"):
        host = "b" + host[1:]
    if case in ("cross", "existing", "fresh", "reinstall", "firewall_error"):
        machine = "b" * 32
    if case == "nic":
        mac = "02:00:00:00:00:02"
    fields = {"product_uuid": host, "machine_id": machine,
              "network": f"eth0/{mac}", "root_uuid": "fixture-root"}
    if case == "weak":
        del fields["product_uuid"]
    folder = meta / "fingerprint"
    folder.mkdir()
    with (folder / "v1.tsv").open("w") as output:
        output.write("version\t1\n")
        for key, value in fields.items():
            digest = hashlib.sha256(f"system-migrate/v1/{key}\0{value}".encode()).hexdigest()
            output.write(f"{key}\t{digest}\n")
        if case == "invalid":
            output.write("bad fingerprint\n")


class RestoreTest(unittest.TestCase):
    def restore(self, case, failures, *flags):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            meta = root / ".system-migrate"
            for sub in ("apt", "systemd", "crontabs"):
                (meta / sub).mkdir(parents=True)
            (meta / "manifest").write_text("hostname=fixture\n")
            (meta / "apt/dpkg-packages.tsv").write_text(
                "nginx\t1\tamd64\tii \nfirewalld\t1\tamd64\tii \n"
            )
            for state in ("running", "enabled"):
                (meta / f"systemd/{state}-services.txt").write_text(
                    "nginx.service\nfirewalld.service\n"
                )
            for user in ("alice", "bob", "missing"):
                (meta / "crontabs" / user).write_text("new job\n")
                (root / f"cron-{user}").write_text("old job\n")
            target = root / "target"
            conf = target / "etc/nginx/nginx.conf"
            conf.parent.mkdir(parents=True)
            conf.write_text("old config")
            conf.chmod(0o640)
            if case == "backup":
                (conf.parent / "symlink").symlink_to(conf.parent, target_is_directory=True)
            other = conf.parent / "untouched"
            other.write_text("local only")
            (target / "etc/fstab").write_text("original")
            (target / "etc/os-release").write_text("ID=ubuntu\n")
            fingerprints(meta, target, case)
            (root / "id_ed25519").write_text("fixture private key")
            (root / "id_ed25519").chmod(0o600)
            (target / "etc/firewalld").mkdir()
            (target / "etc/firewalld/config").write_text("old rules")
            with tarfile.open(root / "input.tar", "w") as archive:
                archive.add(meta, arcname=meta.name)
                for name in ("etc/nginx/nginx.conf", "etc/nginx/extra.conf", "etc/firewalld/config", "etc/fstab"):
                    archive.add(meta / "manifest", arcname=name)

                archive.add(root / "id_ed25519", arcname="root/.ssh/id_ed25519")
                archive.add(meta / "manifest", arcname="var/lib/docker/fixture")
                archive.add(meta / "manifest", arcname="etc/machine-id")
                if case == "backup":
                    archive.add(meta / "manifest", arcname="etc/nginx/symlink/blocked")
                if case == "directory":
                    (root / "conf.d").mkdir()
                    (root / "conf.d/new.conf").write_text("incoming")
                    archive.add(root / "conf.d", arcname="etc/nginx/conf.d")

            script = SCRIPT.read_text()
            for original, replacement in (
                ("/run/lock/system-migrate.lock", "fixture.lock"),
                ("/usr/sbin/policy-rc.d", str(root / "policy-rc.d")),
                ('readonly TARGET_ROOT="/"', 'readonly TARGET_ROOT="$PWD/target/"'),
                ('\nmain "$@"', STUBS + '\nmain "$@"'),
            ):
                self.assertIn(original, script)
                script = script.replace(original, replacement)
            if case == "roundtrip":
                def invoke(*args):
                    return subprocess.run(
                        ["bash", "-c", script, "fixture", *args], cwd=root,
                        env=dict(os.environ, CASE=case, TMPDIR=tmp),
                        capture_output=True, text=True, timeout=20, check=True,
                    ).stdout

                output = invoke("fingerprint")
                self.assertIn("product_uuid\t", output)
                self.assertIn("machine_id\t", output)
                self.assertNotIn("a" * 32, output)
                self.assertNotIn("02:00:00:00:00:01", output)
                (meta / "fingerprint/v1.tsv").write_text(output)
                with tarfile.open(root / "compare.tar.gz", "w:gz") as archive:
                    archive.add(meta, arcname=meta.name)
                report = invoke("compare", "-a", "compare.tar.gz")
                self.assertIn("SAME_SYSTEM", report)
                self.assertIn("product_uuid", report)
                self.assertFalse((target / "var/backups").exists())
                self.assertFalse((root / "calls").exists())
                return report, ""
            result = subprocess.run(
                ["bash", "-c", script, "fixture", "restore", "-a", "input.tar", "-y", *flags],
                cwd=root, env=dict(os.environ, CASE=case, TMPDIR=tmp),
                capture_output=True, text=True, timeout=20,
            )
            if "strict" in flags and case != "ok":
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertFalse((target / "var/backups").exists())
                return result.stdout, ""
            self.assertEqual(result.returncode, 2 if failures else 0, result.stderr)
            if "--dry-run" in flags:
                self.assertFalse((target / "var/backups").exists())
                self.assertFalse((root / "calls").exists())
                self.assertEqual(conf.read_text(), "old config")
                return result.stdout, ""
            if "--skip-files" not in flags:
                private_key = target / "root/.ssh/id_ed25519"
                self.assertEqual(private_key.read_text(), "fixture private key")
                self.assertEqual(private_key.stat().st_mode & 0o777, 0o600)
                self.assertEqual((target / "etc/machine-id").read_text(), "a" * 32)
                if case in ("cross", "existing", "fresh", "legacy", "conflict", "weak", "invalid", "firewall_error"):
                    self.assertEqual((target / "var/lib/docker/fixture").exists(), "docker" in flags)
                rules = (target / "etc/firewalld/config").read_text()
                self.assertEqual(rules, "old rules" if case == "firewall_error" else "hostname=fixture\n")
            report = result.stdout.split("--- 恢复结果 ---")[-1]
            counts = [report.count(f"[{status}]") for status in ("成功", "失败", "跳过")]
            self.assertEqual(counts[1], failures, report)
            self.assertIn("成功 %d 项，失败 %d 项，跳过 %d 项" % tuple(counts), report)
            self.assertNotIn("文件 /etc/fstab", report)
            self.assertFalse((root / "policy-rc.d").exists())
            backup, = (target / "var/backups").glob("system-migrate.*")
            self.assertEqual(backup.stat().st_mode & 0o777, 0o700)
            self.assertIn(str(backup), report)
            self.assertEqual((target / "etc/fstab").read_text(), "original")
            self.assertEqual(other.read_text(), "local only")
            if case in ("service", "mixed", "files", "apt", "backup", "enable", "directory"):
                self.assertEqual(conf.read_text(), "old config")
                self.assertEqual(conf.stat().st_mode & 0o777, 0o640)
                self.assertFalse((conf.parent / "extra.conf").exists())
                self.assertTrue((target / "etc/firewalld/config").exists())
            if case == "mixed":
                self.assertIn("[回滚成功] crontab alice", report)
                self.assertEqual((root / "cron-alice").read_text(), "old job\n")
                self.assertEqual((root / "cron-bob").read_text(), "new job\n")
            if case == "directory":
                self.assertFalse((conf.parent / "conf.d").exists())
            if case == "backup":
                self.assertFalse((conf.parent / "blocked").exists())
            if case == "ok" and "--skip-files" not in flags:
                self.assertIn("hostname=fixture", conf.read_text())
                with tarfile.open(backup / "file-1.tar") as archive:
                    self.assertEqual(archive.extractfile("etc/nginx/nginx.conf").read(), b"old config")
            if case in ("service", "enable"):
                self.assertIn("[回滚成功] nginx.service", report)
            return result.stdout, (root / "calls").read_text()

    def test_rpm_inventory_roundtrip(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "etc").mkdir()
            (root / "etc/os-release").write_text('ID="alinux"\nID_LIKE="anolis"\nVERSION_ID="4"\n')
            # Exercise real inventory creation and archive inspection. Keep all
            # host, package and user enumeration inside this fixture.
            stubs = r'''
date() { echo fixture-date; }
hostname() { echo fixture-host; }
uname() { echo fixture-kernel; }
getent() { :; }
write_if_command() { :; }
collect_fingerprint() { printf 'version\t1\n'; }
systemctl() { :; }
dpkg-query() { return 99; }
rpm() {
  [[ $1 == -qa && $2 == --qf ]] || return 1
  printf '%s\t1.0\tx86_64\n' nginx cronie firewalld unrelated
}
tp_source_present() { return 0; }
collect_metadata "$PWD/.system-migrate"
tar -cf rpm.tar .system-migrate
main inspect -a rpm.tar
'''
            script = SCRIPT.read_text().replace('readonly TARGET_ROOT="/"',
                                                'readonly TARGET_ROOT="$PWD/"')
            script = script.replace('\nmain "$@"', stubs)
            self.assertIn('collect_metadata "$PWD/.system-migrate"', script)
            result = subprocess.run(
                ["bash", "-c", script], cwd=root, env=dict(os.environ, TMPDIR=tmp),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            meta = root / ".system-migrate"
            self.assertIn("package_family=rpm", (meta / "manifest").read_text())
            self.assertTrue((meta / "rpm/packages.tsv").exists())
            self.assertFalse((meta / "apt/dpkg-packages.tsv").exists())
            self.assertIn("nginx\ntinyproxy\ncron\nfirewalld", result.stdout)
            self.assertNotIn("unrelated", result.stdout)

    def test_cross_distribution(self):
        for case in ("dnf", "yum", "inactive", "bad-nft", "bad-undo", "bad-uid", "bad-enable", "existing-guard", "bad-build", "bad-port", "bad-start", "reverse", "failed", "skip", "plan", "cron-rollback"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                target = root / "target"
                meta = root / ".system-migrate"
                for directory in (target / "etc/nginx", target / "var/tmp", target / "sys/fs/selinux",
                                  meta / "systemd", meta / "apt", meta / "crontabs"):
                    directory.mkdir(parents=True, exist_ok=True)
                (target / "sys/fs/selinux/enforce").write_text("1")
                (target / "proc/111").mkdir(parents=True)
                uid = 0 if case == "bad-uid" else 987
                (target / "proc/111/status").write_text(f"Uid: {uid} {uid} {uid} {uid}\n")
                guard = target / "etc/systemd/system/tinyproxy.service.d"
                if case == "skip":
                    guard.parent.mkdir(parents=True)
                if case == "existing-guard":
                    guard.mkdir(parents=True)
                    (guard / "public-only.nft").write_text("original")
                    (guard / "90-public-only.conf").write_text("old unit")
                    (root / "table").write_text("table inet tinyproxy_egress { }\n")
                    (root / "installed-tinyproxy").touch()
                release = 'ID="alinux"\nID_LIKE="anolis"\nVERSION_ID="4"\n'
                (meta / "manifest").write_text("os_id=ubuntu\nos_version=20.04\nscript_version=1.1.0\n")
                src_unit, dst_unit = "cron.service", "crond.service"
                if case == "reverse":
                    release = "ID=ubuntu\nID_LIKE=debian\n"
                    src_unit, dst_unit = dst_unit, src_unit
                    (meta / "rpm").mkdir()
                    (meta / "rpm/packages.tsv").write_text("cronie\t1.0\tx86_64\n")
                else:
                    (meta / "apt/dpkg-packages.tsv").write_text(
                        "".join(f"{pkg}\t1\tamd64\tii \n" for pkg in
                                ("nginx-core", "tinyproxy", "cron", "firewalld")))
                (target / "etc/os-release").write_text(release)
                for state in ("running", "enabled"):
                    (meta / f"systemd/{state}-services.txt").write_text(
                        f"{src_unit}\nnginx.service\nfirewalld.service\n" + ("" if case == "inactive" else "tinyproxy.service\n"))
                (root / "crontab").write_text("10 * * * * root /bin/true\n")
                (root / "nginx.conf").write_text("user www-data;\n# www-data\n")
                (target / "etc/crontab").write_text("# local\n")
                with tarfile.open(root / "dot.tar.gz", "w:gz") as t:
                    t.add(meta, arcname=meta.name)
                    t.add(root / "crontab", arcname="etc/crontab")
                    if case != "reverse":
                        config = "Port 8888\nAllow 10.0.0.0/8\nBasicAuth user pass\n"
                        (root / "proxy").write_text("Port 0\n" if case == "bad-port" else config)
                        (target / "etc/tinyproxy").mkdir()
                        (target / "etc/tinyproxy/tinyproxy.conf").write_text("Port 8889\n")
                        t.add(root / "proxy", arcname="etc/tinyproxy/tinyproxy.conf")
                        t.add(root / "nginx.conf", arcname="etc/nginx/nginx.conf")
                        t.add(root / "nginx.conf", arcname="etc/firewalld/fixture")
                stubs = STUBS + r'''
command() {
  if [[ $1 == -v && $2 == tinyproxy ]]; then return 1; fi
  if [[ $1 == -v && $2 == dnf && $CASE == yum ]]; then return 1; fi
  builtin command "$@"
}
rpm() {
  echo "rpm $1 $2" >> calls
  [[ -f "installed-$2" || $2 == nginx ]]
}
tp_build_deps() { echo "deps $1" >>calls; }
tp_compile() {
  if [[ $CASE == bad-build ]]; then echo "make failed" >&2; return 1; fi
  mkdir -p "$TP_BUILD/src/src"
  echo fixture > "$TP_BUILD/src/src/tinyproxy"
}
getent() { echo tinyproxy:x:987:; }
sleep() { :; }
ensure_nft() { echo "ensure_nft $1" >>calls; NFT=mock_nft; }
mock_nft() {
  echo "nft $1" >> calls
  case "$1" in
    -c) return 0 ;;
    list)
      if [[ -e table ]]; then
        if [[ $2 == tables ]]; then echo "table inet tinyproxy_egress"; else cat table; fi
      fi ;;
    -f)
      if [[ $CASE == bad-nft && $2 == */public-only.nft ]]; then return 1; fi
      if [[ $CASE == bad-undo && $2 == */undo.nft ]]; then return 1; fi
      if grep -q '^table inet' "$2"; then sed -n '/^table inet/,$p' "$2" >table; else rm -f table; fi ;;
  esac
}
mock_install() {
  echo "$1 $2 $3 $4" >> calls
  if [[ $4 == tinyproxy ]]; then
    if [[ $CASE == failed ]]; then echo 'Failed to download metadata for repo' >&2; fi
    echo 'No match for argument: tinyproxy' >&2; return 1
  fi
  touch "installed-$4"
}
dnf() { mock_install dnf "$@"; }
yum() { mock_install yum "$@"; }
apt-get() { echo "apt-get $1 ${4:-}" >> calls; }
dpkg-query() { echo "dpkg-query $3" >> calls; return 1; }
crontab() {
  echo "crontab $1" >> calls
  if [[ $1 == -h ]]; then echo "[-n] [-T]"; fi
  return 0
}
restorecon() { echo restorecon >> calls; }
id() { if [[ $2 == tinyproxy ]]; then echo 987; else [[ $2 != www-data ]]; fi; }
systemctl() {
  echo "$1 ${2:-}" >> calls
  case "$1" in
    is-enabled) echo disabled; return 1 ;;
    is-active) echo active ;;
    cat) [[ $2 != tinyproxy.service || -f "$TP_UNIT" || -f installed-tinyproxy || $CASE == skip ]] || return 1 ;;
    show)
      case "$3" in
        User) echo tinyproxy ;;
        MainPID) echo 111 ;;
      esac ;;
    restart)
      if [[ ( $CASE == bad-start || $CASE == bad-undo ) && $2 == tinyproxy.service ]]; then return 1; fi ;;
    enable)
      if [[ $2 == tinyproxy.service && ( $CASE == bad-enable || $CASE == existing-guard ) ]]; then return 1; fi ;;
    reload-or-restart)
      if [[ $CASE == cron-rollback && $2 == crond.service && ! -f retried ]]; then
        touch retried
        return 1
      fi ;;
  esac
  return 0
}
'''
                script = SCRIPT.read_text().replace('readonly TARGET_ROOT="/"',
                                                    'readonly TARGET_ROOT="$PWD/target/"')
                script = script.replace('/run/lock/system-migrate.lock', 'fixture.lock')
                script = script.replace('/usr/sbin/policy-rc.d', str(root / "policy-rc.d"))
                script = script.replace('\nmain "$@"', stubs + '\nmain "$@"')
                self.assertIn('readonly TARGET_ROOT="$PWD/target/"', script)
                self.assertIn("mock_install dnf", script)
                flags = {"plan": ["--dry-run"], "skip": ["--skip-packages"]}.get(case, [])
                result = subprocess.run(
                    ["bash", "-c", script, "fixture", "restore", "-a", "dot.tar.gz", "-y", *flags],
                    cwd=root, env=dict(os.environ, CASE=case, TMPDIR=tmp),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(result.returncode, 2 if case.startswith("bad-") or case in ("failed", "cron-rollback", "existing-guard") else 0,
                                 result.stdout + result.stderr)
                if case == "plan":
                    self.assertIn("cron -> cronie (crond.service)", result.stdout)
                    self.assertIn("安装工具: dnf", result.stdout)
                    self.assertFalse((root / "calls").exists())
                    continue
                calls = (root / "calls").read_text()
                if case != "cron-rollback":
                    self.assertIn(f"enable {dst_unit}", calls)
                else:
                    self.assertEqual((target / "etc/crontab").read_text(), "# local\n")
                    self.assertIn("[回滚成功] crond.service", result.stdout)
                self.assertIn(f"reload-or-restart {dst_unit}", calls)
                self.assertNotIn(f"enable {src_unit}", calls)
                self.assertIn("restorecon", calls)
                if case == "reverse":
                    self.assertIn("apt-get install cron", calls)
                    self.assertNotIn("rpm -q", calls)
                    self.assertIn("crontab -n", calls)
                    continue
                self.assertNotIn("apt-get", calls)
                self.assertNotIn("dpkg-query", calls)
                self.assertIn("crontab -T", calls)
                self.assertNotIn("crontab -n", calls)
                self.assertIn("offline --check-config", calls)
                self.assertNotIn("enable firewalld.service", calls)
                self.assertNotIn("reload-or-restart firewalld.service", calls)
                self.assertEqual((target / "etc/nginx/nginx.conf").read_text(), "user nginx;\n# www-data\n")
                if case == "skip":
                    self.assertIn("ensure_nft none", calls)
                    self.assertIn("[成功] Tinyproxy 安全加固", result.stdout)
                    self.assertNotIn("-y install", calls)
                    self.assertNotIn("rpm -q", calls)
                else:
                    manager = "yum" if case == "yum" else "dnf"
                    self.assertIn(f"{manager} -y install cronie", calls)
                    self.assertIn(f"{manager} -y install firewalld", calls)
                    self.assertNotIn("install nginx", calls)
                    self.assertFalse(list((target / "var/tmp").iterdir()))
                    binary = target / "usr/local/sbin/tinyproxy"
                    conf = target / "etc/tinyproxy/tinyproxy.conf"
                    if case == "existing-guard":
                        self.assertEqual((guard / "public-only.nft").read_text(), "original")
                        self.assertEqual((guard / "90-public-only.conf").read_text(), "old unit")
                        self.assertEqual((root / "table").read_text(), "table inet tinyproxy_egress { }\n")
                        self.assertEqual(conf.read_text(), "Port 8889\n")
                        self.assertIn("[回滚成功] tinyproxy.service", result.stdout)
                    elif case == "failed":
                        self.assertNotIn("deps ", calls)
                    elif case.startswith("bad-"):
                        self.assertFalse(guard.exists())
                        self.assertEqual((root / "table").exists(), case == "bad-undo")
                        if case == "bad-undo":
                            self.assertIn("[回滚失败] Tinyproxy 安全加固", result.stdout)
                        elif case not in ("bad-build", "bad-port"):
                            self.assertIn("[回滚成功] Tinyproxy 安全加固", result.stdout)
                        self.assertIn("[回滚成功] Tinyproxy 源码安装", result.stdout)
                        self.assertFalse(binary.exists())
                        self.assertFalse((target / "etc/systemd/system/tinyproxy.service").exists())
                        self.assertEqual(conf.read_text(), "Port 8889\n")
                    else:
                        self.assertIn("[成功] Tinyproxy 源码安装", result.stdout)
                        self.assertIn("[成功] Tinyproxy 安全加固", result.stdout)
                        self.assertIn("meta skuid 987", (root / "table").read_text())
                        self.assertIn("User=tinyproxy", (guard / "90-public-only.conf").read_text())
                        if case == "inactive":
                            self.assertNotIn("restart tinyproxy.service", calls)
                            self.assertNotIn("enable tinyproxy.service", calls)
                        else:
                            self.assertLess(calls.index("nft -f"), calls.index("restart tinyproxy.service"))
                        self.assertTrue(binary.exists())
                        self.assertEqual(conf.read_text(), config)

    def test_authorized_keys(self):
        # Exercise both a normal .ssh directory and an explicit --include file.
        local = ('# existing grants\n'
                 'command="echo hello world",no-pty ssh-ed25519 AAAA local\n'
                 'from="192.0.2.1" ssh-ed25519 AAAA second-policy\n'
                 'ssh-rsa BBBB retain\nssh-rsa BBBB duplicate-comment')
        incoming = ('ssh-ed25519 AAAA unrestricted\r\n'
                    'ssh-rsa BBBB changed-comment\n'
                    'from="192.0.2.2" ssh-ed25519 CCCC new\n'
                    'ssh-ed25519 CCCC duplicate\n')
        expected = local.rsplit("\n", 1)[0] + '\nfrom="192.0.2.2" ssh-ed25519 CCCC new\n'
        for fmt in ("tar", "tar.gz", "tgz", "zip"):
            with self.subTest(fmt=fmt), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                target = root / "target"
                ssh = target / "root/.ssh"
                ssh.mkdir(parents=True, mode=0o700)
                auth = ssh / "authorized_keys"
                auth.write_text(local)
                auth.chmod(0o600)
                alice = target / "home/alice"
                alice.mkdir(parents=True)
                src = root / "src"
                src.mkdir(mode=0o700)
                (src / "authorized_keys").write_text(incoming)
                (src / "id_ed25519").write_text("private fixture")
                meta = root / ".system-migrate"
                meta.mkdir()
                (meta / "manifest").write_text("hostname=ssh-test\n")
                pack = root / ("input." + fmt)
                raw = root / "inner.tar" if fmt == "zip" else pack
                with tarfile.open(raw, "w:gz" if fmt in ("tgz", "tar.gz") else "w") as t:
                    t.add(meta, arcname=meta.name)
                    t.add(src, arcname="root/.ssh")
                    t.add(src / "authorized_keys", arcname="home/alice/.ssh/authorized_keys")
                if fmt == "zip":
                    with zipfile.ZipFile(pack, "w") as z:
                        z.write(raw, "-")
                script = SCRIPT.read_text().replace('readonly TARGET_ROOT="/"',
                                                    'readonly TARGET_ROOT="$PWD/target/"')
                script = script.replace("/run/lock/system-migrate.lock", "fixture.lock")
                # Use the real archive reader, including unzip's inner tar stream.
                stubs = STUBS.split("extract_member()")[0]
                script = script.replace('\nmain "$@"', stubs + '\nmain "$@"')
                self.assertIn('readonly TARGET_ROOT="$PWD/target/"', script)
                self.assertIn('require_root() { :; }', script)

                def restore(*flags, fail=False):
                    body = script
                    if fail:
                        body = body.replace('\nmain "$@"', r"""
mv() {
  if [[ ${!#} == */root/.ssh/authorized_keys ]]; then return 1; fi
  command mv "$@"
}
main "$@" """)
                    result = subprocess.run(
                        ["bash", "-c", body, "fixture", "restore", "-a", str(pack), "-y",
                         "--skip-services", "--skip-packages", "--skip-crontabs", *flags],
                        cwd=root, env=dict(os.environ, TMPDIR=tmp, CASE="keys"),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertEqual(result.returncode, 2 if fail else 0, result.stderr)
                    self.assertNotIn("AAAA", result.stdout + result.stderr)
                    self.assertFalse(list(ssh.glob(".authorized_keys.*")))
                    return result.stdout

                restore("--skip-files")
                self.assertEqual(auth.read_text(), local)
                restore(fail=True)
                self.assertEqual(auth.read_text(), local)
                for attempt in range(2):
                    previous_inode = auth.stat().st_ino
                    self.assertIn("合并授权公钥", restore())
                    if attempt:
                        self.assertEqual(auth.stat().st_ino, previous_inode)
                    self.assertEqual(auth.read_text(), expected)
                    self.assertEqual(auth.stat().st_mode & 0o777, 0o600)
                    self.assertEqual((ssh / "id_ed25519").read_text(), "private fixture")
                    created = alice / ".ssh/authorized_keys"
                    self.assertEqual(created.read_text().count("CCCC"), 1)
                    self.assertEqual(created.stat().st_mode & 0o777, 0o600)
                protected = ssh / "local-keys"
                auth.rename(protected)
                auth.symlink_to(protected.name)
                self.assertIn("路径异常", restore(fail=True))
                self.assertTrue(auth.is_symlink())
                self.assertEqual(protected.read_text(), expected)

    def test_fingerprint_roundtrip(self):
        self.restore("roundtrip", 0)

    def test_device_policy(self):
        for case, identity in (("ok", "SAME_SYSTEM"), ("reinstall", "SAME_HOST"),
                               ("cross", "DIFFERENT_HOST"), ("conflict", "CONFLICT"),
                               ("weak", "UNKNOWN"), ("legacy", "UNKNOWN"),
                               ("invalid", "UNKNOWN"), ("nic", "SAME_SYSTEM"),
                               ("existing", "DIFFERENT_HOST"), ("fresh", "DIFFERENT_HOST")):
            with self.subTest(case=case):
                report, calls = self.restore(case, 0)
                self.assertIn("设备判断 " + identity, report)
                self.assertIn("offline --check-config", calls)
                if case in ("ok", "reinstall"):
                    self.assertIn("enable firewalld.service", calls)
                else:
                    self.assertIn("[跳过] firewalld.service 状态", report)
                    for op in ("enable", "start", "stop", "reload", "reload-or-restart", "restart"):
                        self.assertNotIn(op + " firewalld.service", calls.splitlines())
                    self.assertEqual("disable firewalld.service" in calls, case == "fresh")

    def test_cross_host_options(self):
        out, _ = self.restore("cross", 0, "--fingerprint-mode", "strict")
        self.assertIn("DIFFERENT_HOST", out)
        out, _ = self.restore("cross", 0, "--restore-fstab", "--allow-cross-host", "docker")
        self.assertIn("[跳过] fstab", out)
        out, _ = self.restore("legacy", 0, "--dry-run", "--restore-fstab")
        self.assertIn("指纹限制", out)
        out, calls = self.restore("firewall_error", 1)
        self.assertIn("[回滚成功] 文件 /etc/firewalld/config", out)
        self.assertNotIn("start firewalld.service", calls)

    def test_independent_failures(self):
        for case, failures, reason in (
            ("apt", 1, "package installation failed"),
            ("files", 1, "write failed"),
            ("mixed", 2, "invalid directive"),
            ("service", 1, "运行状态 — 恢复失败"),
        ):
            with self.subTest(case=case):
                report, calls = self.restore(case, failures)
                self.assertIn(reason, report)
                if case == "mixed":
                    self.assertIn("invalid time", report)
                self.assertIn("[成功] 软件包 firewalld", report)
                self.assertIn("[成功] 文件 /etc/firewalld/config", report)
                self.assertIn("[成功] crontab bob", report)
                self.assertIn("[跳过] crontab missing", report)
                self.assertIn("enable firewalld.service", calls)
                self.assertNotIn("enable nginx.service", calls)
                if case != "service":
                    self.assertNotIn("reload-or-restart nginx.service", calls)

    def test_backup_and_rollback_boundaries(self):
        report, _ = self.restore("ok", 0)
        self.assertIn("回滚成功 0 项，回滚失败 0 项", report)
        report, _ = self.restore("backup", 1)
        self.assertIn("无法安全保存目标路径", report)
        report, _ = self.restore("directory", 1)
        self.assertIn("[回滚成功] 文件 /etc/nginx/conf.d", report)
        report, calls = self.restore("enable", 1)
        self.assertIn("disable nginx.service", calls)
        self.assertIn("enable firewalld.service", calls)

    def test_rollback_failure_is_reported(self):
        report, calls = self.restore("rollback_error", 1)
        self.assertIn("[回滚失败] 文件 /etc/nginx/nginx.conf", report)
        self.assertIn("回滚失败 1 项", report)
        self.assertIn("enable firewalld.service", calls)

    def test_dry_run_does_not_create_snapshot(self):
        self.restore("ok", 0, "--dry-run")

    def test_skips_are_not_failures(self):
        report, _ = self.restore("ok", 0, "--skip-files", "--skip-packages")
        self.assertIn("--skip-files", report)
        self.assertIn("--skip-packages", report)
        self.assertIn("目标用户不存在", report)


if __name__ == "__main__":
    unittest.main()
