"""Offline installer tests. Never invoke host package managers or systemd."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
INSTALL = (ROOT / "install/tinyproxy.sh").read_text()
MIGRATE = (ROOT / "devops/system_migrate.sh").read_text()
STUBS = r'''
flock() { :; }
ln() { command ln "$3" "$4"; }
sleep() { :; }
getent() { echo tinyproxy:x:987:; }
id() { echo 987; }
ensure_nft() { NFT=mock_nft; }
mock_nft() {
  case "$1" in
    -c) [[ $CASE != nft-fail ]] ;;
    list)
      if [[ -e table ]]; then
        if [[ $2 == tables ]]; then echo "table inet tinyproxy_egress"; else cat table; fi
      fi ;;
    -f)
      if grep -q '^table inet' "$2"; then sed -n '/^table inet/,$p' "$2" >table; else rm -f table; fi ;;
  esac
}
command() {
  case "$2" in
    rpm|dnf|yum|tinyproxy) return 1 ;;
    apt-get) return 0 ;;
  esac
  builtin command "$@"
}
dpkg-query() { [[ -f installed ]] && echo installed; }
apt-get() {
  [[ $1 == install ]] || return 0
  if [[ "$*" == *gcc* ]]; then touch deps; return; fi
  if [[ $CASE == native* ]]; then
    mkdir -p target/etc/tinyproxy
    printf 'Port 8888\nAllow 127.0.0.1\n' >target/etc/tinyproxy/tinyproxy.conf
    touch installed
    return
  fi
  if [[ $CASE == network ]]; then echo 'E: Failed to fetch index'; fi
  echo 'E: Unable to locate package tinyproxy'
  return 100
}
systemctl() {
  case "$1" in
    show)
      case "${3:-}" in
        User) echo tinyproxy ;;
        MainPID) echo 111 ;;
      esac ;;
    cat) return 1 ;;
    is-active) [[ -f started ]] ;;
    is-enabled) [[ -f enabled ]] ;;
    enable) touch enabled ;;
    disable) rm -f enabled ;;
    restart)
      echo restart >> restarts
      [[ $CASE != *fail && ! -f fail-restart ]] && touch started ;;
    start) touch started ;;
    stop) rm -f started ;;
  esac
}
curl() { echo corrupt >"$TP_BUILD/source.tar.gz"; }
if [[ $CASE != checksum ]]; then
  tp_compile() {
    mkdir -p "$TP_BUILD/src/src"
    echo fixture >"$TP_BUILD/src/src/tinyproxy"
  }
fi
'''

class TinyproxyTest(unittest.TestCase):
    def test_shared_installer(self):
        def block(script):
            return script.split("# BEGIN shared")[1].split("# END shared")[0]
        self.assertEqual(block(INSTALL), block(MIGRATE))
        def guard(script):
            return script.split("# BEGIN shared Tinyproxy guard")[1].split("# END shared Tinyproxy guard")[0]
        self.assertEqual(guard(INSTALL), guard(MIGRATE))

    def test_apt(self):
        for case in ("fresh", "existing", "fail", "native", "native-existing",
                     "native-fail", "network", "checksum", "nft-fail", "wrong-uid"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                target = root / "target"
                for path in ("var/tmp", "usr/sbin", "etc/systemd/system", "proc/111"):
                    (target / path).mkdir(parents=True)
                uid = 0 if case == "wrong-uid" else 987
                (target / "proc/111/status").write_text(f"Uid: {uid} {uid} {uid} {uid}\n")
                config = target / "etc/tinyproxy/tinyproxy.conf"
                original = "Listen 127.0.0.1\nPort 9999\nDeny 192.0.2.1\nAllow 10.0.0.0/8\nBasicAuth u p\n"
                if case.endswith(("existing", "fail")):
                    config.parent.mkdir()
                    config.write_text(original)
                script = INSTALL.replace('readonly TARGET_ROOT="/"', 'readonly TARGET_ROOT="$PWD/target/"')
                script = script.replace('$EUID == 0', '1 == 1').replace('/run/lock/system-migrate.lock', 'lock')
                script = script.replace('POLICY=/usr/sbin/', 'POLICY=target/usr/sbin/')
                script = script.replace('\nmain "$@"', STUBS + '\nmain "$@"')
                self.assertIn('readonly TARGET_ROOT="$PWD/target/"', script)
                self.assertIn('curl() {', script)
                def run():
                    return subprocess.run(["bash", "-c", script], cwd=root, env=dict(os.environ, CASE=case),
                                          capture_output=True, text=True, timeout=10)
                result = run()
                ok = case in ("fresh", "existing", "native", "native-existing")
                self.assertEqual(result.returncode == 0, ok, result.stderr)
                self.assertEqual((root / "enabled").exists(), ok)
                self.assertEqual((root / "started").exists(), ok)
                self.assertFalse(list((target / "usr/sbin").iterdir()))
                self.assertFalse(list((target / "var/tmp").iterdir()))
                source = ok and not case.startswith("native")
                self.assertEqual((target / "usr/local/sbin/tinyproxy").exists(), source)
                self.assertEqual((target / "etc/systemd/system/tinyproxy.service").exists(), source)
                if case.endswith(("existing", "fail")):
                    self.assertEqual(config.read_text(), original)
                elif ok:
                    self.assertIn("Listen 0.0.0.0\nAllow 0.0.0.0/0", config.read_text())
                else:
                    self.assertFalse(config.exists())
                    self.assertEqual((root / "deps").exists(), case != "network")
                guard = target / "etc/systemd/system/tinyproxy.service.d"
                self.assertEqual(guard.exists(), ok)
                self.assertEqual((root / "table").exists(), ok)
                if ok:
                    rules = (root / "table").read_text()
                    for match in ("meta skuid 987", "ct direction reply return", "fib daddr type local",
                                  "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10",
                                  "169.254.0.0/16", "127.0.0.0/8", "ip6 daddr != 2000::/3"):
                        self.assertIn(match, rules)
                    override = guard / "90-public-only.conf"
                    self.assertIn("User=tinyproxy", override.read_text())
                    self.assertIn("ExecStartPre=+", override.read_text())
                    config.write_text(original)
                    self.assertEqual(run().returncode, 0)
                    self.assertEqual((root / "restarts").read_text().count("restart"), 1)
                    override.write_text("[Service]\nUser=root\n")
                    (root / "fail-restart").touch()
                    self.assertNotEqual(run().returncode, 0)
                    self.assertIn("User=root", override.read_text())
                    self.assertTrue((root / "started").exists())
                    self.assertEqual((root / "table").read_text(), rules)
                    (root / "fail-restart").unlink()
                    (root / "table").unlink()
                    self.assertEqual(run().returncode, 0)
                    self.assertIn("User=tinyproxy", override.read_text())
                    self.assertEqual((root / "table").read_text(), rules)
                    self.assertEqual(config.read_text(), original)


if __name__ == "__main__":
    unittest.main()
