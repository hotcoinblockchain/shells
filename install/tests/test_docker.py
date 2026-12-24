"""Exercise the stdin installer offline with temporary roots and stub services."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = (Path(__file__).resolve().parents[1] / 'docker.sh').read_text()
STUBS = '''
prepare_mutation() { :; }
install_docker() { :; }
install_docker_compose() { echo "release $*"; exit 42; }
migrate_data() { echo "migrate $*"; }
write_daemon_config() { :; }
apply_or_start_docker() { echo started; }
main "$@"
'''


class DockerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.binary = self.root / 'docker-compose'
        docker = self.root / 'docker'
        docker.write_text('''#!/bin/sh
[ "$1" = compose ] || exit 1
if [ "$2" = version ]; then echo 2.26.1; else printf '<%s>' "$@"; fi
''')
        docker.chmod(0o755)
        self.env = dict(os.environ, PATH=f'{self.root}:/usr/bin:/bin',
                        DOCKER_COMPOSE_BIN=str(self.binary))

    def invoke(self, *args, expected=0):
        result = subprocess.run(['bash', '-s', '--', *args], env=self.env, text=True,
                                input=SCRIPT.rsplit('main "$@"', 1)[0] + STUBS,
                                capture_output=True)
        self.assertEqual(result.returncode, expected, result.stderr)
        return result.stdout

    def test_offline_setup(self):
        self.assertIn('migrate /data/docker true', self.invoke('setup', '/data/docker'))
        result = subprocess.check_output([self.binary, '-f', 'two words.yml', 'up'],
                                         text=True, env=self.env)
        self.assertEqual(result, '<compose><-f><two words.yml><up>')
        self.assertIn('started', self.invoke('install'))

    def test_preserve_existing(self):
        self.binary.write_text('existing')
        self.invoke('install')
        self.assertEqual(self.binary.read_text(), 'existing')

    def test_explicit_release(self):
        self.assertIn('release 5.8.1', self.invoke('compose', '5.8.1', expected=42))


class StorageTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.daemon = self.root / "daemon.json"
        self.config = self.root / "config.toml"
        self.src = self.root / "system/docker"
        self.images = self.root / "system/containerd"
        self.target = self.root / "data/docker"
        self.destination = self.root / "data/containerd"
        self.calls = self.root / "calls"
        self.src.mkdir(parents=True)
        self.images.mkdir()
        (self.src / "volume").write_text("volume")
        (self.images / "blob").write_text("blob")
        self.daemon.write_text(json.dumps({"registry-mirrors": ["a", "b", "a"], "features": {"test": True}}))
        self.config.write_text(f'''version = 2
root = '{self.images}'  # persistent
state = "/run/custom"
[plugins."test"]
root = "/untouched"
''')
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                        DOCKER_CONFIG_FILE=str(self.daemon), DEFAULT_DOCKER_ROOT=str(self.src),
                        CONTAINERD_CONFIG_FILE=str(self.config), DEFAULT_CONTAINERD_ROOT=str(self.images),
                        DOCKER_COMPOSE_BIN=str(self.root / "docker-compose"))
        self.script = SCRIPT.rsplit('main "$@"', 1)[0] + '''
prepare_mutation() { :; }
install_docker() { :; }
ensure_compose_command() { :; }
main "$@"
'''
        # The host may be macOS. Keep all process and mount checks isolated.
        self.script = self.script.replace('"/proc/self/mountinfo"', repr(str(self.root / "mountinfo")))
        self.script = self.script.replace('"/sys/fs/selinux/enforce"', repr(str(self.root / "selinux")))
        (self.root / "mountinfo").touch()
        for unit in ("docker.service", "docker.socket", "containerd.service", "jobs"):
            (self.root / unit).touch()
        self.stub("systemctl", r'''
case "$1" in
    show)
        case "$4" in
            docker.service) echo "/usr/bin/dockerd --containerd=/run/containerd/containerd.sock $DOCKER_ARGS" ;;
            containerd.service) echo "/usr/bin/containerd $EXTRA_ARGS" ;;
        esac ;;
    is-active) test -f "$3" ;;
    stop) shift; rm -f -- "$@" ;;
    start|restart)
        if [ "$2" = docker.service ] && [ -f fail_start ]; then
            rm fail_start
            exit 42
        fi
        if test "$2" = docker.service; then mkdir -p "$DEFAULT_DOCKER_ROOT"; fi
        if test "$2" = containerd.service; then mkdir -p "$DEFAULT_CONTAINERD_ROOT"; fi
        touch "$2" ;;
esac
''')
        self.stub("docker", r'''
case "$1" in
    info)
        if test -e daemon.json; then
            root=$(python3 -c 'import json, os; print(json.load(open("daemon.json")).get("data-root", os.environ["DEFAULT_DOCKER_ROOT"]))')
        else
            root=$DEFAULT_DOCKER_ROOT
        fi
        if test -f classic; then
            printf '{"DockerRootDir":"%s","Driver":"overlay2"}' "$root"
        else
            printf '{"DockerRootDir":"%s","Driver":"overlayfs","DriverStatus":[["driver-type","io.containerd.snapshotter.v1"]]}' "$root"
        fi ;;
    ps)
        if test "$2" = -aq; then printf 'A\nB\nC\n'
        elif test -e jobs; then printf 'A\nB\n'; fi ;;
    image) if test ! -e lose_images || test -f jobs; then echo image1; fi ;;
    inspect) if test -f auto_remove; then echo true; else echo false; fi; echo false ;;
    stop) rm -f jobs ;;
    start) if test -f fail_resume; then exit 33; fi; touch jobs ;;
    *) echo version ;;
esac
''')
        self.stub("containerd", r'''
if test "$1" = --version; then
    echo "containerd version"
elif test "$1" = --config; then
    if test -f reject && test "$2" != "$CONTAINERD_CONFIG_FILE"; then exit 41; fi
    if ! sed '/^\[/,$d' "$2" | grep -q '^root ='; then echo "root = '$DEFAULT_CONTAINERD_ROOT'"; fi
    cat "$2"
else
    printf 'version = 3\nroot = "%s"\nstate = "/run/containerd"\n' "$DEFAULT_CONTAINERD_ROOT"
fi
''')
        self.stub("dockerd", 'test "$1" = --validate')
        self.stub("ctr", 'echo moby; if test -f shared; then echo k8s.io; fi')
        self.stub("ps", 'if test -f shim; then echo containerd-shim; fi')
        self.stub("rsync", r'''
test "$1" = -aHAXS && test "$2" = --numeric-ids || exit 55
if test -f fail_copy; then exit 44; fi
cp -a "$4." "$5"
''')
        self.stub("du", 'echo 1')
        (self.root / "python3").symlink_to(sys.executable)

    def stub(self, name, body):
        path = self.root / name
        path.write_text(f'#!/bin/sh\nset -e\necho "{name} $*" >> calls\n' + body + "\n")
        path.chmod(0o755)

    def invoke(self, *args, success=True):
        result = subprocess.run(["bash", "-s", "--", *args], env=self.env, cwd=self.root,
                                text=True, input=self.script, capture_output=True, timeout=20)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def test_combined_and_rerun(self):
        self.invoke("setup", self.target)
        self.assertEqual((self.target / "volume").read_text(), "volume")
        self.assertEqual((self.destination / "blob").read_text(), "blob")
        self.assertTrue((self.images / "blob").is_file())
        self.assertIn(f'root = "{self.destination}"  # persistent', self.config.read_text())
        self.assertIn('root = "/untouched"', self.config.read_text())
        self.assertIn('state = "/run/custom"', self.config.read_text())
        config = json.loads(self.daemon.read_text())
        self.assertEqual(config["features"], {"test": True})
        self.assertEqual(config["registry-mirrors"], ["a", "b"])
        calls = self.calls.read_text()
        self.assertLess(calls.index("docker stop A B"), calls.index("systemctl stop docker.socket"))
        self.assertLess(calls.index("systemctl stop containerd.service"), calls.index("rsync "))
        self.assertIn("docker start A B\n", calls)
        self.assertEqual(len(list(self.root.glob("*.bak.*"))), 2)
        self.calls.write_text("")
        self.invoke("setup", self.target)
        self.assertNotRegex(self.calls.read_text(), r"rsync|systemctl (?:stop|restart|start) ")
        self.assertEqual(len(list(self.root.glob("*.bak.*"))), 2)

    def test_docker_already_moved(self):
        self.target.mkdir(parents=True)
        self.daemon.write_text(json.dumps({"data-root": str(self.target)}))
        self.invoke("migrate", self.target)
        self.assertEqual(self.calls.read_text().count("rsync "), 1)
        self.assertTrue((self.destination / "blob").exists())

    def test_only_containerd_and_missing_config(self):
        self.config.unlink()
        old = self.daemon.read_bytes()
        self.invoke("migrate-containerd", self.destination)
        self.assertEqual(self.daemon.read_bytes(), old)
        self.assertIn(str(self.destination), self.config.read_text())
        self.assertIn("/run/containerd", self.config.read_text())
        self.assertEqual(self.calls.read_text().count("rsync "), 1)
        self.invoke("migrate-containerd", self.destination)
        self.assertEqual(self.calls.read_text().count("rsync "), 1)
        self.assertNotIn("systemctl enable", self.calls.read_text())

    def test_resume_failure_keeps_verified_store(self):
        (self.root / "fail_resume").touch()
        result = self.invoke("migrate-containerd", self.destination, success=False)
        self.assertIn("新目录已生效", result.stderr)
        self.assertIn(str(self.destination), self.config.read_text())
        self.assertTrue((self.destination / "blob").exists())
        self.assertTrue((self.root / "docker.service").exists())

    def test_configure_only(self):
        original = self.config.read_bytes()
        self.invoke("configure")
        self.assertEqual(json.loads(self.daemon.read_text())["registry-mirrors"], ["a", "b"])
        self.assertEqual(self.config.read_bytes(), original)
        self.assertNotIn("rsync ", self.calls.read_text())
        self.invoke("configure")
        self.assertEqual(self.calls.read_text().count("systemctl restart docker.service"), 1)

    def test_classic_and_custom(self):
        (self.root / "classic").touch()
        old = self.config.read_bytes()
        self.invoke("migrate", self.target)
        self.assertEqual(self.config.read_bytes(), old)
        self.assertFalse(self.destination.exists())
        (self.root / "classic").unlink()
        custom = self.root / "other disk/images"
        self.invoke("migrate", self.target, custom)
        self.invoke("migrate", self.target)
        self.assertIn(str(custom), self.config.read_text())
        self.assertFalse(self.destination.exists())

    def test_status(self):
        out = self.invoke("status").stdout
        for token in ("overlayfs", str(self.src), str(self.images), "/run/custom"):
            self.assertIn(token, out)
        self.assertNotIn("systemctl stop", self.calls.read_text())

    def test_preflight(self):
        for marker in ("shared", "reject", "auto_remove"):
            (self.root / marker).touch()
            self.invoke("migrate", self.target, success=False)
            (self.root / marker).unlink()
        for path in (self.target, self.images / "inside", self.src, self.root / "data", "/"):
            self.invoke("migrate", self.target, path, success=False)
        self.destination.mkdir(parents=True)
        (self.destination / ".important").touch()
        self.invoke("migrate", self.target, success=False)
        self.assertNotRegex(self.calls.read_text(), r"docker stop|systemctl stop|rsync ")

    def test_service_overrides(self):
        for key, option in (("EXTRA_ARGS", "--root=/srv/data"), ("EXTRA_ARGS", "-c /etc/other.toml"),
                            ("DOCKER_ARGS", "--data-root /apps"), ("DOCKER_ARGS", "--containerd=/tmp/other")):
            self.env[key] = option
            self.invoke("migrate", self.target, success=False)
            del self.env[key]
        self.assertNotIn("docker stop", self.calls.read_text())
        self.env["EXTRA_ARGS"] = "--config " + str(self.config)
        self.invoke("migrate-containerd", self.destination)

    def test_fresh_setup(self):
        for unit in ("docker.service", "containerd.service", "docker.socket", "jobs"):
            (self.root / unit).unlink()
        shutil.rmtree(self.src)
        shutil.rmtree(self.images)
        self.daemon.unlink()
        self.config.unlink()
        (self.root / "reject").touch()
        self.invoke("setup", self.target, success=False)
        self.assertFalse((self.root / "docker.service").exists())
        self.assertFalse((self.root / "containerd.service").exists())
        (self.root / "reject").unlink()
        self.invoke("setup", self.target)
        self.assertEqual(json.loads(self.daemon.read_text())["data-root"], str(self.target))
        self.assertIn(str(self.destination), self.config.read_text())

    def test_offline_explicit_roots(self):
        for unit in ("docker.service", "containerd.service", "docker.socket", "jobs"):
            (self.root / unit).unlink()
        self.config.write_text('version = 2\nstate = "/run/custom"\n[plugins.test]\nroot = "/nested"\n')
        self.invoke("migrate", self.target, self.destination)
        self.assertTrue((self.destination / "blob").exists())
        self.assertIn('root = "/nested"', self.config.read_text())
        self.assertIn('state = "/run/custom"', self.config.read_text())

    def test_child_mount(self):
        (self.root / "mountinfo").write_text(f"10 11 0:9 / {self.images}/mount rw - tmpfs tmpfs rw\n")
        result = self.invoke("migrate-containerd", self.destination, success=False)
        self.assertIn("仍有子挂载", result.stderr)
        self.assertNotIn("rsync ", self.calls.read_text())
        self.assertTrue((self.root / "jobs").exists())

    @unittest.skipUnless(shutil.which("rsync"), "requires rsync")
    def test_real_rsync(self):
        rsync = shutil.which("rsync")
        if subprocess.call([rsync, "-aHAXS", "--version"], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL):
            self.skipTest("rsync lacks ACL or xattr support")
        (self.root / "rsync").unlink()
        os.link(self.images / "blob", self.images / "hardlink")
        (self.images / "link").symlink_to("blob")
        self.invoke("migrate-containerd", self.destination)
        self.assertTrue((self.destination / "link").is_symlink())
        self.assertEqual((self.destination / "link").read_text(), "blob")
        self.assertTrue((self.destination / "hardlink").samefile(self.destination / "blob"))
        self.assertFalse((self.destination / "blob").samefile(self.images / "blob"))

    def test_rollback(self):
        old = self.daemon.read_bytes(), self.config.read_bytes()
        for marker in ("shim", "fail_copy", "fail_start", "lose_images"):
            with self.subTest(marker=marker):
                (self.root / marker).touch()
                result = self.invoke("migrate", self.target, success=False)
                self.assertIn("恢复原配置", result.stdout)
                self.assertEqual(old, (self.daemon.read_bytes(), self.config.read_bytes()))
                for state in ("jobs", "docker.service", "containerd.service"):
                    self.assertTrue((self.root / state).exists())
                (self.root / marker).unlink(missing_ok=True)
                for path in (self.target, self.destination):
                    if path.exists():
                        shutil.rmtree(path)
