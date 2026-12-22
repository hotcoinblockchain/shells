"""Exercise the stdin installer offline, with a temporary /usr/local and /etc."""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

INSTALL = (Path(__file__).resolve().parents[1] / "go.sh").read_text()
STUBS = r'''
need_root() { :; }
uname() { if [[ ${1:-} == -m ]]; then echo x86_64; else echo Linux; fi; }
flock() { :; }
if command -v gmv >/dev/null; then mv() { gmv "$@"; }; fi
wget() { return 99; }
curl() {
    local url="" output=""
    while (($#)); do
        case "$1" in
            -o|--output) shift; output=$1 ;;
            https://*) url=$1 ;;
        esac
        shift
    done
    case "$url" in
        *mode=json*)
            if [[ -n $output ]]; then cp "$HOME/releases.json" "$output"
            else cat "$HOME/releases.json"; fi ;;
        https://go.dev/dl/*.tar.gz)
            echo "${url##*/}" >>"$HOME/downloads"
            cp "$HOME/${url##*/}" "$output" ;;
        *) return 99 ;;
    esac
}
'''


class GoInstallerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.go = self.root / "usr/local/go/bin/go"
        self.profile = self.root / "etc/profile"
        for name in ("usr/local", "etc"):
            (self.root / name).mkdir(parents=True)
        self.profile.write_text("# user settings\n")
        self.script = INSTALL
        for path in ("/usr/local", "/etc/profile"):
            self.script = self.script.replace(path, str(self.root) + path)
        self.assertIn(f'INSTALL_DIR="{self.root}/usr/local"', self.script)
        self.assertIn(f'PROFILE_FILE="{self.profile}"', self.script)
        self.assertIn('\nmain "$@"', self.script)
        self.script = self.script.replace('\nmain "$@"', STUBS + '\nmain "$@"')
        releases = [self.release(v) for v in ("go1.26rc1", "go1.24.3", "go1.25.1", "go1.24.13")]
        # Leave more than a pipe buffer after every match, as in include=all.
        releases += [self.release("go1.23.1", "arm64")] * 3500
        (self.root / "releases.json").write_text(json.dumps(releases, indent=1))

    def release(self, version, arch="amd64"):
        archive = self.root / f"{version}.linux-{arch}.tar.gz"
        binary = f"""#!/bin/sh
if [ "$0" = "$FAIL_AT" ] && [ "{version}" = go1.24.13 ]; then touch "$HOME/failed"; exit 1; fi
echo 'go version {version} linux/{arch}'
""".encode()
        with tarfile.open(archive, "w:gz") as tar:
            for name, data in (("bin/go", binary), ("VERSION", (version + "\n").encode())):
                entry = tarfile.TarInfo("go/" + name)
                entry.size = len(data)
                entry.mode = 0o755
                tar.addfile(entry, io.BytesIO(data))
        item = dict(filename=archive.name, version=version, os="linux", arch=arch,
                    kind="archive", size=archive.stat().st_size,
                    sha256=hashlib.sha256(archive.read_bytes()).hexdigest())
        return dict(version=version, stable="rc" not in version, files=[item])

    def install(self, *args, success=True, fail_at=""):
        env = dict(PATH=os.environ["PATH"], HOME=str(self.root), TMPDIR=str(self.root),
                   FAIL_AT=str(fail_at))
        result = subprocess.run(["bash", "-s", *args], input=self.script, cwd=self.root,
                                env=env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertNotIn("awk: warning", result.stderr)
        self.assertFalse(list(self.go.parents[2].glob(".go-install.????????")))
        return result

    def test_minor_and_rerun(self):
        self.install("1.24")
        self.assertIn("go1.24.13 ", self.go.read_text())
        profile = self.profile.read_text()
        self.assertIn("# user settings", profile)
        self.assertIn("export PATH=$GOBIN:$GOROOT/bin:$PATH", profile)
        self.install("go1.24.13")
        self.assertEqual(self.profile.read_text(), profile)
        self.assertEqual((self.root / "downloads").read_text(), "go1.24.13.linux-amd64.tar.gz\n")
        self.assertEqual(len(list(self.profile.parent.glob("profile.go.bak.*"))), 1)

    def test_legacy_profile_and_missing_path(self):
        root = f"export GOROOT={self.go.parents[1]}\n"
        legacy = (root + "export GOPATH=$HOME/go\nexport GOBIN=$GOPATH/bin\n"
                  "export PATH=$GOBIN:$GOROOT/bin:$PATH\n")
        self.profile.write_text(legacy)
        self.install("1.24")
        self.assertEqual(self.profile.read_text(), legacy)
        self.profile.write_text(root)
        self.install("1.24")
        self.assertIn("export PATH=$GOBIN:$GOROOT/bin:$PATH", self.profile.read_text())

    def test_exact_then_latest_stable(self):
        self.install("1.24.3")
        self.assertIn("go1.24.3 ", self.go.read_text())
        self.install()
        self.assertIn("go1.25.1 ", self.go.read_text())
        backup, = self.go.parents[2].glob("go.backup.*/bin/go")
        self.assertIn("go1.24.3 ", backup.read_text())

    def test_unavailable_release_or_architecture(self):
        for version in ("1.23.1", "1.24.99", "1.2", "1x24"):
            with self.subTest(version=version):
                self.install(version, success=False)
        self.assertFalse((self.root / "downloads").exists())
        self.assertFalse(self.go.exists())
        self.assertEqual(self.profile.read_text(), "# user settings\n")

    def test_checksum_mismatch_preserves_existing_installation(self):
        self.install("1.24.3")
        archive = self.root / "go1.24.13.linux-amd64.tar.gz"
        archive.write_bytes(archive.read_bytes() + b"\0")
        result = self.install("1.24", success=False)
        self.assertRegex(result.stderr.lower(), r"sha-?256|checksum")
        self.assertIn("go1.24.3 ", self.go.read_text())

    def test_failed_final_validation_rolls_back(self):
        self.install("1.24.3")
        self.install("1.24", success=False, fail_at=self.go)
        self.assertTrue((self.root / "failed").exists())
        self.assertIn("go1.24.3 ", self.go.read_text())

    def test_invalid_profile_rolls_back(self):
        self.install("1.24.3")
        broken = self.profile.read_text() + "# BEGIN MANAGED BLOCK: hotcoin-go\n"
        self.profile.write_text(broken)
        self.install("1.24", success=False)
        self.assertEqual(self.profile.read_text(), broken)
        self.assertIn("go1.24.3 ", self.go.read_text())

    def test_failed_first_install_restores_profile(self):
        # An existing file blocks creation of $HOME/go/bin after profile activation.
        blocker = self.root / "go"
        blocker.write_text("keep this file")
        self.install("1.24", success=False)
        self.assertEqual(blocker.read_text(), "keep this file")
        self.assertFalse(self.go.parents[1].exists())
        self.assertEqual(self.profile.read_text(), "# user settings\n")
        self.assertFalse(list(self.profile.parent.glob("profile.go.*")))


if __name__ == "__main__":
    unittest.main()
