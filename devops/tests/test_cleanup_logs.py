"""Run the cleanup script against a temporary filesystem and simulated services."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'cleanup-system-logs.sh'


class CleanupTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for directory in ('etc/systemd/system', 'run', 'var/log', 'bin'):
            (self.root / directory).mkdir(parents=True)
        self.config = self.root / 'etc/cleanup-system-logs.conf'
        self.timer = self.root / 'etc/systemd/system/cleanup-system-logs.timer'
        self.program = self.root / 'usr/local/sbin/cleanup-system-logs.sh'
        self.calls = self.root / 'calls'
        self.script = self.root / 'local.sh'
        code = SCRIPT.read_text().replace('EUID == 0', f'EUID == {os.geteuid()}')
        for prefix in ('/var/', '/etc/', '/usr/local/', '/run/'):
            code = code.replace(prefix, str(self.root) + prefix)
        self.script.write_text(code)
        (self.root / 'etc/logrotate.conf').write_text('weekly\n/log {\nmonthly\n}\n')
        for name, body in {
            'systemd-analyze': 'exit 0',
            'systemctl': '''case "$1" in
enable) [[ -z $FAIL ]] || exit 1; touch active ;;
disable) rm -f active ;;
is-enabled|is-active) test -f active ;;
esac''',
            'logrotate': 'cat "${!#}" >> calls',
            'journalctl': 'echo "$*" >> calls',
        }.items():
            cmd = self.root / 'bin' / name
            cmd.write_text('#!/usr/bin/env bash\n' + body + '\n')
            cmd.chmod(0o755)

    def invoke(self, *args, fail=False):
        path = os.environ['PATH']
        if Path('/opt/homebrew/opt/coreutils/libexec/gnubin').is_dir():
            path = '/opt/homebrew/opt/coreutils/libexec/gnubin:' + path
        env = dict(os.environ, PATH=str(self.root / 'bin') + ':' + path,
                   FAIL='yes' if fail else '')
        proc = subprocess.run(['bash', self.script, *args], cwd=self.root,
                              env=env, capture_output=True, text=True)
        self.assertEqual(proc.returncode != 0, fail, proc.stderr)
        return proc.stdout

    def test_settings(self):
        self.config.write_text('DAYS=10\nMAX_SIZE=2G\n')
        self.assertIn('ROTATE_INTERVAL=daily', self.invoke('--show-defaults'))
        self.invoke('--set-defaults', '--rotate-interval', 'weekly')
        self.assertEqual(self.config.read_text(), 'DAYS=10\nMAX_SIZE=2G\nROTATE_INTERVAL=weekly\n')
        self.invoke('--set-defaults', '--rotate-interval=hourly', fail=True)
        self.assertIn('monthly', self.invoke('--dry-run', '--rotate-interval=monthly'))
        self.assertIn('weekly', self.invoke('--show-defaults'))
        self.assertFalse(self.calls.exists())

    def test_rotation(self):
        self.invoke()
        self.invoke()
        calls = self.calls.read_text()
        self.assertEqual(calls.count('--rotate'), 1)
        self.assertEqual(calls.count('--vacuum-time'), 2)
        self.assertIn('daily\n/log {\nmonthly', calls)
        for stamp in (self.root / 'var/lib/cleanup-system-logs').iterdir():
            os.utime(stamp, (1000000000, 1000000000))
        self.invoke('--rotate-interval=weekly')
        self.assertEqual(self.calls.read_text().count('--rotate'), 2)
        self.assertIn('weekly', self.calls.read_text())

    def test_timer(self):
        self.invoke('--install-timer', fail=True)
        self.assertFalse(self.timer.exists())
        self.assertFalse(self.program.exists())
        self.invoke('--install-timer')
        self.invoke('--install-timer')
        self.assertIn('OnCalendar=*-*-* 03:00:00', self.timer.read_text())
        self.assertEqual(self.program.read_bytes(), self.script.read_bytes())
        self.assertTrue((self.root / 'active').exists())
        self.invoke('--disable-timer')
        self.assertFalse((self.root / 'active').exists())
        self.assertFalse(self.calls.exists())
