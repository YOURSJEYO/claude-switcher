"""The root guardian must identify the same macOS tunnel, without sourcing user files."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
GUARD = (ROOT / 'daemons/claude-bodyguard.sh').read_text(encoding='utf-8')


class SingBoxGuardTests(unittest.TestCase):
    def test_guard_and_core_have_identical_detector(self):
        core = (ROOT / 'core/claude-switch.sh').read_text(encoding='utf-8')
        detector = re.compile(r'^sing_box_tun\(\) \{\n.*?^\}', re.M | re.S)
        self.assertIsNotNone(detector.search(GUARD))
        self.assertEqual(detector.findall(core), detector.findall(GUARD))

    def test_only_an_active_owned_tunnel_prevents_shutdown(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'Library/Logs').mkdir(parents=True)
            for name in ('awk', 'date', 'grep'):
                (root / name).symlink_to(shutil.which(name))
            # No real processes, user home, network state or signal senders are accessible.
            fake = r"""
enable -n kill
id() { echo 502; }
pgrep() {
    case "$*" in
        *Claude.app*) return 0 ;;
        *sing-box*) [ "$TEST" != offline ] && echo 1234 ;;
        *) return 1 ;;
    esac
}
pkill() { echo STOP; }
ps() { :; }
ifconfig() {
    if [ "$TEST" = legacy ]; then echo 'inet 198.18.0.1'; return; fi
    flags=UP,POINTOPOINT,RUNNING
    [ "$TEST" != down ] || flags=POINTOPOINT
    echo "utun8: flags=8051<$flags> mtu 1500"
    if [ "$TEST" != noaddr ]; then echo '  inet 172.18.0.1 --> 172.18.0.1 netmask 0xfffffffc'; fi
}
netstat() {
    [ "$*" = "-anv -f systm" ] || return 2
    [ "$TEST" != unknown ] || return 1
    echo 'Proto Recv-Q Send-Q process:pid state unit id name'
    owner=sing-box:1234
    [ "$TEST" != unrelated ] || owner=other:123
    echo "kctl 0 0 $owner 0 9 5 com.apple.net.utun_control"
}
route() {
    echo 'interface: utun8'
    if [ "$TEST" = rejected ]; then echo 'flags: <UP,REJECT>'; else echo 'flags: <UP,GATEWAY>'; fi
}
"""
            script = fake + GUARD.replace('__HOME__', tmp)
            for mode, case in [('sing-box', x) for x in (
                    'online', 'legacy', 'unknown', 'down', 'offline', 'noaddr', 'unrelated', 'rejected'
            )] + [('auto', 'online'), ('clash-verge', 'online')]:
                with self.subTest(mode=mode, case=case):
                    result = subprocess.run(
                        ['/bin/bash', '-c', script.replace('__PROXY_MODE__', mode)],
                        cwd=tmp, env=dict(PATH=tmp, HOME=tmp, TEST=case),
                        timeout=5, text=True, capture_output=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    protected = mode == 'sing-box' and case in ('online', 'legacy')
                    self.assertEqual('STOP' in result.stdout, not protected, result.stderr)
