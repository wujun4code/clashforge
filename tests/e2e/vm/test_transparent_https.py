#!/usr/bin/env python3
"""Exercise the VM probe with no host network tools in PATH."""
from pathlib import Path
import os
import shutil
import socket
import subprocess
import tempfile
import unittest


class TransparentHTTPS(unittest.TestCase):
    def test_continuity_requires_live_core_and_its_own_listener(self):
        # Read only this test process's procfs identity/socket. Do not start
        # a proxy or touch any host route, firewall or OpenWrt service.
        text = Path(__file__).with_name('upgrade-beta63.sh').read_text()
        functions = text[text.index('identity() {'):text.index('service_traffic() {')]
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen(1)
            code = functions + '''
identity "$1" "$2" >/dev/null || exit 1
if identity 0 "$2" || identity "$1" /nonexistent/core; then exit 2; fi
owns_mixed_listener "$1" "$3" || exit 3
if owns_mixed_listener "$$" "$3" || owns_mixed_listener "$1" 0; then exit 4; fi
'''
            res = subprocess.run(['/bin/sh', '-s', str(os.getpid()), os.readlink('/proc/self/exe'),
                                  str(listener.getsockname()[1])], input=code, capture_output=True, text=True, timeout=5)
            self.assertEqual(0, res.returncode, res.stderr)

    def run_probe(self, mode='tun', **changes):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for cmd in ('awk', 'grep', 'cat', 'sh'):
                tool = (shutil.which('busybox') if cmd == 'awk' else None) or shutil.which(cmd)
                assert tool, cmd
                (root / cmd).symlink_to(tool)
            tools = {
                'e2e-lan-link.sh': 'case "$1" in check) [ "$ZONE_OK" = 1 ];; relay-count) if [ -e "$CALL" ]; then echo "$LAN_RELAY"; elif [ -e "$CALL.router" ]; then echo "$ROUTER_RELAY"; else echo 0; fi;; tun-count) if [ -e "$CALL" ]; then echo "$AFTER"; else echo 4; fi;; *) exit 2;; esac',
                'e2e-lan-client': 'if [ "$1" = router-witness ]; then [ "$2" = "$FAKE" ] && [ "$WITNESS_OK" = 1 ]; else [ "$E2E_FAKE_POOL" = "$POOL" ] && [ "$LAN_OK" = 1 ] && : >"$CALL"; fi',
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
     : >"$CALL.router"; [ "$TLS_OK" = 1 ] && echo "$EXIT_IP" ;;
 *) exit 93 ;;
esac'''}
            for name, source in tools.items():
                p = root / name
                p.write_text('#!/bin/sh\n' + source + '\n')
                p.chmod(0o700)
            (root / 'direct-ip').write_text('203.0.113.8\n')
            script = Path(__file__).with_name('transparent-https.sh').read_text().replace(
                '/tmp/cf-snapshot/direct-ip', str(root / 'direct-ip')).replace('/tmp/e2e-lan-', str(root / 'e2e-lan-'))
            env = dict(PATH=str(root), FAKE='28.18.4.6', POOL='28.18.0.1/16', IFACE='Meta',
                       TLS_OK='1', EXIT_IP='198.51.100.9', ZONE_OK='1', LAN_OK='1', WITNESS_OK='1', AFTER='8', ROUTER_RELAY='1', LAN_RELAY='2', CALL=str(root / 'call'))
            env.update(changes)
            return subprocess.run(['/bin/sh', '-s', mode], input=script, env=env,
                                  capture_output=True, text=True, timeout=3)

    def test_both_modes(self):
        for mode in ('tproxy', 'tun'):
            with self.subTest(mode=mode):
                result = self.run_probe(mode=mode)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertNotIn('198.51.100.9', result.stdout)

    def test_distinct_private_egress_diagnostics(self):
        for response, reason in [('203.0.113.8', 'equals the direct baseline'), ('html', 'not one valid IPv4')]:
            with self.subTest(reason=reason):
                result = self.run_probe(mode='tproxy', EXIT_IP=response)
                self.assertNotEqual(0, result.returncode)
                self.assertIn(reason, result.stderr)
                self.assertNotIn(response, result.stderr)

    def test_reject_false_positives(self):
        for failure in ({'TLS_OK': '0'}, {'EXIT_IP': '203.0.113.8'}, {'EXIT_IP': 'html'},
                        {'IFACE': 'eth0'}, {'FAKE': '198.51.100.99'}, {'POOL': ''}, {'WITNESS_OK':'0'},
                        {'POOL': '28.18.0.1/0'}, {'FAKE': '28.18.0.256'}, {'ZONE_OK': '0'}, {'LAN_OK': '0'}, {'AFTER': '4'},
                        {'ROUTER_RELAY':'0'}, {'LAN_RELAY':'1'},
                        {'EXIT_IP': '203.0.113.8', 'E2E_PROXY_NODE_IP': '203.0.113.8', 'WITNESS_OK': '0'}):
            with self.subTest(failure=failure):
                self.assertNotEqual(0, self.run_probe(**failure).returncode)

    def test_shared_upstream_exit_allowed_only_with_witness_and_proxy_ip(self):
        result = self.run_probe(mode='tproxy', EXIT_IP='203.0.113.8', E2E_PROXY_NODE_IP='203.0.113.8', WITNESS_OK='1')
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('live controller witness confirmed', result.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
