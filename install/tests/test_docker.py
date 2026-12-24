"""Exercise Compose setup with a local CLI and no Docker daemon or network."""
import os
from pathlib import Path
import subprocess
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
