#!/usr/bin/env python3
"""Exercise the VM probe with no host network tools in PATH."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


class TransparentHTTPS(unittest.TestCase):
    def run_probe(self, mode='tun', **changes):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for cmd in ('awk', 'grep', 'cat'):
                tool = (shutil.which('busybox') if cmd == 'awk' else None) or shutil.which(cmd)
                assert tool, cmd
                (root / cmd).symlink_to(tool)
            tools = {
                'jsonfilter': 'cat',  # curl fixture returns the selected field value
                'dig': '[ "$*" = "+short +time=3 +tries=2 @127.0.0.1 -p 15353 api.ipify.org A" ] && echo "$FAKE"',
                'ip': '[ "$*" = "-4 route get $FAKE" ] && echo "$FAKE dev $IFACE"',
                'curl': '''case "${1:-}" in -q) shift ;; *) exit 91 ;; esac
[ "$1:$2:$3:$4" = '--proxy::--noproxy:*' ] || exit 92
shift 4
case "$*" in
 '-fsS --max-time 5 http://127.0.0.1:7777/api/v1/config') echo 15353 ;;
 '-fsS --max-time 5 http://127.0.0.1:7777/api/discovery/dns-topology') echo "$POOL" ;;
 "-4fsS --max-time 20 --retry 1 --resolve api.ipify.org:443:$FAKE https://api.ipify.org/")
     [ "$TLS_OK" = 1 ] && echo "$EXIT_IP" ;;
 *) exit 93 ;;
esac'''}
            for name, source in tools.items():
                p = root / name
                p.write_text('#!/bin/sh\n' + source + '\n')
                p.chmod(0o700)
            (root / 'direct-ip').write_text('203.0.113.8\n')
            script = Path(__file__).with_name('transparent-https.sh').read_text().replace(
                '/tmp/cf-snapshot/direct-ip', str(root / 'direct-ip'))
            env = dict(PATH=str(root), FAKE='28.18.4.6', POOL='28.18.0.1/16', IFACE='Meta',
                       TLS_OK='1', EXIT_IP='198.51.100.9')
            env.update(changes)
            return subprocess.run(['/bin/sh', '-s', mode], input=script, env=env,
                                  capture_output=True, text=True, timeout=3)

    def test_both_modes(self):
        for mode in ('tproxy', 'tun'):
            with self.subTest(mode=mode):
                result = self.run_probe(mode=mode)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertNotIn('198.51.100.9', result.stdout)

    def test_reject_false_positives(self):
        for failure in ({'TLS_OK': '0'}, {'EXIT_IP': '203.0.113.8'}, {'EXIT_IP': 'html'},
                        {'IFACE': 'eth0'}, {'FAKE': '198.51.100.99'}, {'POOL': ''},
                        {'POOL': '28.18.0.1/0'}, {'FAKE': '28.18.0.256'}):
            with self.subTest(failure=failure):
                self.assertNotEqual(0, self.run_probe(**failure).returncode)


if __name__ == '__main__':
    unittest.main(verbosity=2)
