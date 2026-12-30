"""#63: exercise both macOS audit entry points with a simulated sing-box TUN."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
GUARD = "/Library/Application Support/claude-switcher/claude-bodyguard.sh"
STUB = r"""#!/bin/bash
case "${0##*/}" in
  pgrep) [[ "$*" == '-x sing-box' || "$*" == '-f sing-box' ]] && echo 1234 ;;
  ifconfig)
    echo 'utun8: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 9000'
    echo '    inet 172.18.0.1 --> 172.18.0.1 netmask 0xfffffffc' ;;
  netstat)
    echo 'Active kernel control sockets'
    header='process:pid'
    owner='sing-box:1234'
    unit=9
    case "$CASE" in
      oldnet) header='pid epid'; owner='1234 0' ;;
      otherpid) owner='other:9876' ;;
      otherunit) unit=8 ;;
    esac
    echo "Proto Recv-Q Send-Q rxbytes txbytes rhiwat shiwat $header state options gencnt flags flags1 usecnt rtncnt fltrs unit id name"
    echo "kctl 0 0 0 0 0 0 $owner 0 0 0 0 0 1 0 0 $unit 5 com.apple.net.utun_control" ;;
  route)
    iface=utun8
    case "$CASE:${!#}" in
      split:149.112.112.112) iface=utun7 ;;
      dns:172.18.0.2|supplement:172.18.0.3|mixed:93.184.216.37) iface=en0 ;;
    esac
    echo "  interface: $iface"
    echo '      flags: <UP,GATEWAY,DONE>' ;;
  scutil)
    echo scutil >> "$HOME/dns-calls"
    printf 'DNS configuration\n\nresolver #1\n  nameserver[0] : 172.18.0.2\n  flags    : Request A records\n  reach    : 0x00000002 (Reachable)\n'
    if [ "$CASE" = supplement ]; then
        printf 'resolver #2\n  domain : anthropic.com\n  nameserver[0] : 172.18.0.3\n'
    fi ;;
  dig)
    echo "$*" >> "$HOME/dns-calls"
    case "$CASE" in
      nodns) exit 0 ;;
      badanswer) echo '0.0.0.0' ;;
      *) echo '93.184.216.34' ;;
    esac ;;
  dscacheutil)
    case "${!#}" in
      claude.ai) echo 'ip_address: 93.184.216.34' ;;
      api.anthropic.com)
        [ "$CASE" = empty ] && exit 0
        echo 'ip_address: 93.184.216.35'
        if [ "$CASE" = mixed ]; then echo 'ip_address: 93.184.216.37'; fi ;;
      claudeusercontent.com) echo 'ip_address: 93.184.216.36' ;;
      *) exit 1 ;;
    esac ;;
  curl)
    case "$*" in
      *cdn-cgi/trace*) echo 'ip=203.0.113.10'; echo "loc=$COUNTRY" ;;
      *ipinfo.io*) printf '{"org":"Comcast Cable"}\n200\n' ;;
      *) echo 200 ;;
    esac ;;
  networksetup) echo 'IPv6: Off' ;;
  readlink) echo /var/db/timezone/zoneinfo/America/New_York ;;
  defaults) if [[ "$*" == *AppleLocale* ]]; then echo en_US; else echo en-US; fi ;;
  launchctl) exit 0 ;;
  *) exit 1 ;;
esac
"""


class SingBoxTunTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.base = self.home / ".claude-switcher"
        self.base.mkdir()
        (self.base / "stun-probe.py").write_text("print('RESULT:203.0.113.10')\n")
        self.guard = self.home / "guard.sh"
        guard = (ROOT / "daemons/claude-bodyguard.sh").read_text(encoding="utf-8")
        self.guard.write_text(guard.replace("__PROXY_MODE__", "sing-box").replace("__HOME__", tmp.name))
        self.core = self.home / "core.sh"
        core = (ROOT / "core/claude-switch.sh").read_text(encoding="utf-8")
        core = core.replace('PROXY_MODE="clash-verge"', 'PROXY_MODE="sing-box"', 1)
        self.core.write_text(core.replace(GUARD, str(self.guard)))
        self.core.chmod(0o700)

        # Only allow local text/file tools through. Missing stubs cannot hit real network tools.
        bin_dir = self.home / "bin"
        bin_dir.mkdir()
        for name in "awk cat cut date grep head mkdir mv sed sort tail tr wc".split():
            (bin_dir / name).symlink_to(shutil.which(name))
        (bin_dir / "python3").symlink_to(sys.executable)
        for name in ("pgrep ifconfig netstat route scutil dig dscacheutil curl "
                     "networksetup readlink defaults launchctl").split():
            (bin_dir / name).write_text(STUB)
            (bin_dir / name).chmod(0o700)
        self.env = dict(HOME=tmp.name, TMPDIR=tmp.name, PATH=str(bin_dir), PYTHONUTF8="1",
                        PYTHONDONTWRITEBYTECODE="1", CLAUDE_SWITCHER_PYTHON=sys.executable)

    def audit(self, case="", *, country="US", blocked=False):
        def run(command):
            return subprocess.run(["/bin/bash", str(self.core), command], cwd=self.home,
                                  env=dict(self.env, CASE=case, COUNTRY=country),
                                  text=True, capture_output=True, timeout=15)

        detail = run("checkdetail")
        silent = run("check")
        self.assertEqual(detail.returncode, 0, detail.stdout + detail.stderr)
        rows = re.findall(r"^([^=\s]+)=(ok|fail|warn|skip)\b", detail.stdout, re.M)
        self.assertEqual(len(rows), 14, detail.stdout)
        self.assertEqual(len(dict(rows)), 14, detail.stdout)
        self.assertEqual(silent.returncode, 1 if blocked else 0, silent.stdout + silent.stderr)
        return dict(rows)

    def test_private_tun_with_real_dns_answers(self):
        for case in ("current", "oldnet"):
            with self.subTest(case=case):
                self.assertEqual(set(self.audit(case).values()), {"ok"})
        self.assertIn("@172.18.0.2", (self.home / "dns-calls").read_text())

    def test_unrelated_utun_or_divergent_routes(self):
        for case in ("otherpid", "otherunit", "split"):
            with self.subTest(case=case):
                self.assertEqual(self.audit(case, blocked=True)["TUN网卡"], "fail")

    def test_dns_resolver_outside_tunnel(self):
        for case in ("dns", "supplement"):
            with self.subTest(case=case):
                self.assertEqual(self.audit(case, blocked=True)["DNS"], "fail")
                self.assertNotIn("@", (self.home / "dns-calls").read_text())

    def test_missing_or_unusable_dns_answer(self):
        for case in ("nodns", "badanswer"):
            with self.subTest(case=case):
                self.assertEqual(self.audit(case, blocked=True)["DNS"], "fail")

    def test_empty_or_mixed_destination_routes(self):
        for case in ("empty", "mixed"):
            with self.subTest(case=case):
                self.assertEqual(self.audit(case, blocked=True)["规则置顶"], "fail")

    def test_disabling_dns_does_not_disable_routing_checks(self):
        (self.base / "checks.json").write_text('{"disabled":["DNS"],"allowOptionalFailures":true}')
        rows = self.audit("mixed", blocked=True)
        self.assertEqual(rows["DNS"], "skip")
        self.assertEqual(rows["规则置顶"], "fail")
        self.assertFalse((self.home / "dns-calls").exists())

    def test_old_guard_cannot_protect_non_fake_ip_tun(self):
        self.guard.write_text('MODE="sing-box"\n')
        self.assertEqual(self.audit(blocked=True)["保镖"], "fail")

    def test_wrong_exit_country_still_blocks(self):
        self.assertEqual(self.audit(country="JP", blocked=True)["出口IP"], "fail")
