#!/usr/bin/env python3
"""Offline upgrade transaction. Only harmless utilities exist on the router PATH."""
import os
import gzip
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PROBE = 'ip -N -d -o rule show'


class RouterUpgrade(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.getenv('TMPDIR'))
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for name in ('awk', 'grep', 'cat', 'rm', 'mkdir', 'touch', 'find', 'mktemp', 'gunzip', 'gzip', 'readlink'):
            path = shutil.which(name)
            assert path is not None, name
            (self.bin / name).symlink_to(path)
        for directory in ('etc/init.d', 'etc/metaclash', 'dev', 'tmp', 'usr/share/metaclash'):
            (self.root / directory).mkdir(parents=True)
        (self.root / 'dev/null').symlink_to('/dev/null')
        self.calls = self.root / 'calls'
        self.calls.touch()
        self.old = self.root / 'etc/metaclash/config.toml'
        self.old.write_bytes(b'[network]\nmode="tun"\n')
        self.running = self.root / 'running'
        self.running.touch()
        self.ipk = self.root / 'tmp/clashforge_candidate.ipk'
        self.ipk.write_bytes(b'recording-only IPK')
        self.env = dict(os.environ, PATH=str(self.bin), ROOT=str(self.root), FAIL='')
        def stub(path, body):
            path.write_text('#!/bin/sh\necho "${0##*/} $*" >> "$ROOT/calls"\n' + body)
            path.chmod(0o755)
        stub(self.bin / 'ip', '''case "$*" in
 '-N -d -o rule show') [ -f "$ROOT/capable" ] ;;
 *) exit 1 ;;
esac''')
        stub(self.bin / 'opkg', '''case "$1" in
 status) [ -f "$ROOT/$2" ] || exit 1; printf 'Package: %s\\nStatus: install ok installed\\n' "$2"; [ "$2" != clashforge ] || cat "$ROOT/pkg-version" ;;
 update) [ "$FAIL" != update ] ;;
 install) shift; for arg do case "$arg" in
   ip-full|ca-bundle) [ "$FAIL" != install ] || exit 9
     [ "$arg:$FAIL" = ca-bundle:missing-ca ] || touch "$ROOT/$arg"
     [ "$arg:$FAIL" != ip-full:shadowed ] && [ "$arg" != ca-bundle ] && touch "$ROOT/capable" ;;
   *) : ;;
 esac; done; exit 0 ;;
 --noaction) [ "$FAIL" != solver ] ;;
 files) printf 'Package clashforge files:\\n'; cat "$ROOT/inventory" ;;
 *) exit 1 ;;
esac''')
        (self.root / 'usr/share/metaclash/preflight.sh').touch()
        (self.root / 'inventory').write_text(str(self.root / 'usr/share/metaclash/preflight.sh') + '\n')
        (self.root / 'pkg-version').write_text('Version: 0.1.0-beta.65\n')
        (self.root / 'clashforge').touch()
        stub(self.bin / 'pgrep', '[ -f "$ROOT/running" ]')  # never provide real PIDs
        stub(self.root / 'etc/init.d/clashforge', '''case "$1" in
 stop) rm -f "$ROOT/running" ;; start) touch "$ROOT/running" ;; *) exit 0 ;; esac''')
        stub(self.bin / 'uname', 'echo x86_64')
        stub(self.bin / 'wget', '''[ -f "$ROOT/mirror.ipk" ] || exit 4
while [ "$#" -gt 0 ]; do
    if [ "$1" = -qO ]; then cat "$ROOT/mirror.ipk" > "$2"; exit; fi
    shift
done; exit 1''')
        for name in ('nft', 'uci', 'sleep'):
            stub(self.bin / name, 'exit 1')
        self.cli = self.root / 'script'
        src = Path(os.getenv('CLASHFORGECTL_TEST_SOURCE', ROOT / 'scripts/clashforgectl.sh'))
        self.cli.write_text(re.sub(r'/(etc|usr|var|dev|sys|proc|tmp)/',
                                   lambda m: str(self.root) + m[0], src.read_text()))

    def upgrade(self, *args, failure='', local=True):
        cmd = ['/bin/sh', str(self.cli), 'upgrade', '--yes', *args]
        if local:
            cmd += ['--local-ipk', str(self.ipk)]
        res = subprocess.run(cmd, env=dict(self.env, FAIL=failure), text=True,
                             capture_output=True, timeout=5)
        self.log = self.calls.read_text().splitlines()
        return res

    def assert_preserved(self, res):
        self.assertNotEqual(res.returncode, 0, res.stderr)
        self.assertNotIn('clashforge stop', self.log)
        self.assertNotIn('opkg remove clashforge', self.log)
        self.assertFalse(any(str(self.ipk) in x and x.startswith('opkg install') for x in self.log))
        self.assertTrue(self.running.exists())
        self.assertEqual(self.old.read_bytes(), b'[network]\nmode="tun"\n')
        self.assertEqual(self.ipk.read_bytes(), b'recording-only IPK')
        self.assert_no_broad_cleanup()

    def assert_no_broad_cleanup(self):
        for line in self.log:
            self.assertNotRegex(line, r'^(?:uci |nft delete |ip .*?(?:flush|del) )')

    def test_acquisition_failure_preserves_running_service(self):
        self.assert_preserved(self.upgrade(failure='install'))
        self.assertIn('opkg update', self.log)

    def test_purge_feed_failure_preserves_running_service(self):
        self.assert_preserved(self.upgrade('--purge', failure='update'))

    def test_purge_refuses_to_guess_ownership_without_package_status(self):
        (self.root / 'clashforge').unlink()
        self.assert_preserved(self.upgrade('--purge'))

    def test_purge_refuses_to_erase_caller_owned_ipk(self):
        path = self.old.parent / 'clashforge_candidate.ipk'
        self.ipk.rename(path)
        self.ipk = path
        self.assert_preserved(self.upgrade('--purge'))

    def test_installed_ip_full_still_shadowed(self):
        (self.root / 'ip-full').touch()
        self.assert_preserved(self.upgrade('--purge', failure='shadowed'))
        self.assertIn(PROBE, self.log)

    def test_solver_rejection_preserves_running_service(self):
        self.assert_preserved(self.upgrade(failure='solver'))

    def test_opkg_success_without_ca_bundle_preserves_old_service(self):
        self.assert_preserved(self.upgrade(failure='missing-ca'))

    def test_busybox_only_router_acquires_then_reprobes_before_stop(self):
        res = self.upgrade()
        self.assertEqual(res.returncode, 0, res.stderr)
        install = next(i for i, x in enumerate(self.log) if x.startswith('opkg install') and 'ip-full' in x)
        self.assertIn(PROBE, self.log[install + 1:self.log.index('clashforge stop')])
        self.assertTrue((self.root / 'ca-bundle').exists())
        self.assertIn('opkg install --force-downgrade ' + str(self.ipk), self.log)
        self.assertTrue(self.running.exists())
        self.assert_no_broad_cleanup()

    def test_ready_router_needs_no_feed_and_preserves_local_ipk(self):
        for name in ('ip-full', 'ca-bundle', 'capable'):
            (self.root / name).touch()
        res = self.upgrade(failure='update')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(PROBE, self.log)
        self.assertNotIn('opkg update', self.log)
        self.assertTrue(self.ipk.exists())
        self.assert_no_broad_cleanup()

    def test_router_download_failure_is_nondestructive(self):
        res = self.upgrade('--version', 'v0.1.0-test', '--base-url', 'https://offline.invalid', local=False)
        self.assert_preserved(res)
        self.assertTrue(any(x.startswith('wget ') for x in self.log))
        self.assertFalse(list((self.root / 'tmp').glob('cf-upgrade.*')))

    def test_router_download_works_without_od_and_releases_only_owned_staging(self):
        (self.root / 'mirror.ipk').write_bytes(gzip.compress(b'package bytes for mock solver'))
        res = self.upgrade('--version', 'v0.1.0-test', '--base-url', 'https://offline.invalid', local=False)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertLess(next(i for i, x in enumerate(self.log) if x.startswith('wget ')), self.log.index('clashforge stop'))
        self.assertFalse(list((self.root / 'tmp').glob('cf-upgrade.*')))
        self.assertTrue(self.ipk.exists())

    def test_same_version_purge_preserves_package_assets_and_local_ipk(self):
        res = self.upgrade('--purge')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn('opkg remove clashforge', self.log)
        self.assertIn('mode = "none"', self.old.read_text())
        self.assertTrue((self.root / 'usr/share/metaclash/preflight.sh').exists())
        self.assertTrue(self.ipk.exists())
        self.assert_no_broad_cleanup()

    def test_beta63_purge_accepts_real_old_layout_but_not_incomplete_inventory(self):
        (self.root / 'usr/share/metaclash/preflight.sh').unlink()
        (self.root / 'pkg-version').write_text('Version: 0.1.0-beta.63\n')
        files = [self.root / p for p in ('etc/init.d/clashforge', 'usr/bin/clashforge', 'usr/bin/mihomo-clashforge', 'usr/share/metaclash/country.mmdb', 'usr/share/metaclash/GeoIP.dat', 'usr/share/metaclash/GeoSite.dat')]
        for p in files[1:]:
            p.parent.mkdir(parents=True, exist_ok=True); p.write_text('package owned'); p.chmod(0o755)
        (self.root / 'inventory').write_text('\n'.join(map(str, files[:-1])) + '\n')
        self.assert_preserved(self.upgrade('--purge'))
        (self.root / 'inventory').write_text('\n'.join(map(str, files)) + '\n')
        res = self.upgrade('--purge')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertTrue(all(p.is_file() for p in files))
        self.assertIn('mode = "none"', self.old.read_text())

    def test_dry_run_does_not_install_dependencies_or_touch_old_service(self):
        res = self.upgrade('--dry-run', '--purge')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.log, [])
        self.assertTrue(self.running.exists())
        self.assertTrue(self.old.exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
