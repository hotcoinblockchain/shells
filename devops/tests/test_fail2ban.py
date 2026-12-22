"""Offline tests. No real package installs, service changes or downloads."""
import hashlib
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "install/fail2ban.sh"
MIGRATE = ROOT / "devops/system_migrate.sh"


class Fail2BanTests(unittest.TestCase):
    def shell(self, script, body):
        source = script.read_text().rsplit('\nmain "$@"', 1)[0]
        with tempfile.TemporaryDirectory() as folder:
            result = subprocess.run(["bash", "-c", source + "\n" + body],
                                    cwd=folder, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_digest(self):
        digest = hashlib.sha256(INSTALL.read_bytes()).hexdigest()
        self.assertIn(f'F2B_INSTALLER_SHA="{digest}"', MIGRATE.read_text())

    def test_anolis_order(self):
        self.shell(INSTALL, r'''
PACKAGE_MANAGER=dnf
dnf() { echo "$*" >> calls; return 1; }
has_server() { return 1; }
install_source() { echo source >> calls; exit 0; }
trap 'grep -Fxq -- "-y install fail2ban" calls && grep -Fxq -- "-y install fail2ban-server" calls && [[ $(tail -1 calls) == source ]] || exit 1' EXIT
install_anolis
''')

    def test_inventory(self):
        self.shell(MIGRATE, r'''
mkdir rpm
source_family() { echo rpm; }
printf 'fail2ban-server\\t1.1.1\\n' > rpm/packages.tsv
[[ $(list_migratable_packages .) == fail2ban ]]
: > rpm/packages.tsv
touch fail2ban-source
[[ $(list_migratable_packages .) == fail2ban ]]
''')

    def test_fallback(self):
        self.shell(MIGRATE, r'''
trap - EXIT ERR
TEMP_DIR=$PWD
TARGET_FAMILY=rpm
TARGET_PM=dnf
dnf() { [[ $MODE == native ]]; }
package_is_installed() { return 0; }
systemctl() { return 0; }
fail2ban-client() { return 0; }
curl() { echo downloaded >> calls; printf 'echo installed' > "${!#}"; }
sha256sum() { cat >/dev/null; [[ $MODE == ok ]]; }
bash() {
  if [[ $1 == -n ]]; then command bash "$@"; return; fi
  [[ $1 == -s && $3 == --install-only ]] || return 1
  cat > invoked
}
MODE=native
install_migration_fail2ban
[[ ! -e calls ]]
MODE=reject
if install_migration_fail2ban; then exit 1; fi
[[ ! -e invoked ]]
MODE=ok
install_migration_fail2ban
[[ $(cat invoked) == 'echo installed' && $F2B_FALLBACK == true ]]
''')
