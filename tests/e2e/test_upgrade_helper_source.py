#!/usr/bin/env python3
"""Exercise release/legacy-download helper selection without SSH or HTTP."""
from pathlib import Path
import os
import hashlib
import json
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
TAG = 'v0.1.0-beta.987'
MARK = '# clashforgectl: upgrade-dependencies-v1'


class HelperSource(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.getenv('TMPDIR'))
        self.addCleanup(tmp.cleanup)
        self.r = Path(tmp.name)
        self.bin = self.r / 'bin'
        self.bin.mkdir()
        (self.r / 'uploaded').mkdir()
        for name in ('bash', 'dirname', 'basename', 'mkdir', 'mktemp', 'rm', 'wc', 'tr', 'grep', 'awk', 'head', 'tail', 'cut', 'cat', 'cp', 'sed', 'python3'):
            path = shutil.which(name)
            assert path is not None, name
            (self.bin / name).symlink_to(path)
        self.scripts = Path(os.getenv('CLASHFORGECTL_CLIENT_DIR', ROOT / 'scripts'))
        self.cli = self.r / 'clashforgectl'
        shutil.copy(self.scripts / 'clashforgectl', self.cli)
        self.sidecar = self.r / 'clashforgectl.sh'
        self.sidecar.write_text('#!/bin/sh\n# stale\n')
        body = f'#!/bin/sh\n# candidate\n{MARK}\n'.encode()
        (self.r / 'release.json').write_text(json.dumps({'tag_name': TAG, 'assets': [{'name': 'clashforgectl.sh', 'digest': 'sha256:' + hashlib.sha256(body).hexdigest()}]}))
        for prog, script in {'ssh': '''case "$*" in
 *'mktemp -d /tmp/cf-ctl.XXXXXX') echo /tmp/cf-ctl.abc123 ;;
 *'rm -rf /tmp/cf-ctl.abc123') exit 0 ;;
 *'uname -m') echo x86_64 ;;
 *'mmdb=1'*) printf 'mmdb=1\\nGeoIP=1\\nGeoSite=1\\n' ;;
 *) echo "$*" >> "$ROOT/remote" ;; esac''',
                             'scp': '''for x do case "$x" in "$ROOT"/*) [ -f "$x" ] && cp "$x" "$ROOT/uploaded/$(basename "${!#}")" ;; esac; done
exit 0''',
                             'curl': '''out=''; while [ "$#" -gt 0 ]; do case "$1" in
 -o) out="$2"; shift ;; http*) url="$1" ;; esac; shift; done
printf '%s\\n' "$url" >> "$ROOT/requests"
case "$url" in
 https://api.github.com/repos/wujun4code/clashforge/releases/tags/"$TAG") cat "$ROOT/release.json" ;;
 */version.txt) echo "$TAG" ;;
 */clashforgectl.sh) [ "$FAIL" != fetch ] || exit 22; printf '#!/bin/sh\\n# candidate\\n' > "$out"; [ "$FAIL" != tamper ] || echo 'exit 7' >> "$out"; [ "$FAIL" != stale ] && echo "$MARK" >> "$out"; exit 0 ;;
 *.ipk) printf 'recorded candidate IPK' > "$out" ;;
 *) exit 2 ;; esac''',
                             'mktemp': r'''exec /usr/bin/mktemp "${@/\/tmp\//$TMPDIR/}"'''
                             }.items():
            path = self.bin / prog
            if path.is_symlink():
                path.unlink()
            path.write_text('#!/bin/bash\n' + script)
            path.chmod(0o755)

    def run_cli(self, *args, failure=''):
        env = dict(os.environ, ROOT=str(self.r), PATH=str(self.bin), TMPDIR=str(self.r),
                   TAG=TAG, MARK=MARK, FAIL=failure)
        return subprocess.run(['/bin/bash', str(self.cli), '--router', 'offline.invalid', 'upgrade',
                               '--base-url', 'https://release.invalid', *args], env=env,
                              capture_output=True, text=True, timeout=5)

    def assert_candidate(self, res):
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('# candidate', (self.r / 'uploaded/clashforgectl.sh').read_text())
        requests = (self.r / 'requests').read_text().splitlines()
        self.assertIn(f'https://release.invalid/releases/{TAG}/clashforgectl.sh', requests)
        self.assertIn('sh /tmp/cf-ctl.abc123/clashforgectl.sh upgrade', (self.r / 'remote').read_text())
        return requests

    def test_release_upgrade_ignores_stale_sibling(self):
        requests = self.assert_candidate(self.run_cli('--version', TAG))
        self.assertIn(f'https://release.invalid/releases/{TAG}/clashforge_{TAG[1:]}_x86_64.ipk', requests)

    def test_remote_download_latest_uses_one_tag_for_helper_and_router(self):
        self.sidecar.unlink()  # stock Linux install.sh installed just the wrapper
        requests = self.assert_candidate(self.run_cli('--remote-download'))
        self.assertIn('https://release.invalid/version.txt', requests)
        self.assertIn(TAG, (self.r / 'remote').read_text())
        self.assertFalse(any(url.endswith('.ipk') for url in requests))

    def test_stale_or_unavailable_release_helper_never_invokes_upgrade(self):
        for failure in ('fetch', 'stale', 'tamper'):
            with self.subTest(failure=failure):
                res = self.run_cli('--version', TAG, failure=failure)
                self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertFalse((self.r / 'remote').exists())

    def test_explicit_local_ipk_uses_current_companion_offline(self):
        self.sidecar.write_text('#!/bin/sh\n# local\n' + MARK + '\n')
        ipk = self.r / 'local.ipk'
        ipk.write_bytes(b'local fixture')
        res = self.run_cli('--local-ipk', str(ipk))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertFalse((self.r / 'requests').exists())
        self.assertTrue(ipk.exists())
        self.assertTrue((self.r / 'remote').exists())

    def test_explicit_local_ipk_refuses_stale_companion(self):
        ipk = self.r / 'local.ipk'
        ipk.write_bytes(b'fixture')
        res = self.run_cli('--local-ipk', str(ipk))
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse((self.r / 'remote').exists())


@unittest.skipUnless(os.getenv('PWSH') or shutil.which('pwsh'), 'requires PowerShell 7')
class WindowsHelperSource(HelperSource):
    def setUp(self):
        super().setUp()
        shutil.copy(self.scripts / 'clashforgectl.ps1', self.r / 'clashforgectl.ps1')
        self.harness = self.r / 'invoke.ps1'
        self.harness.write_text('''
$ErrorActionPreference = 'Stop'
function Invoke-WebRequest {
    param($Uri, $OutFile, $TimeoutSec, [switch]$UseBasicParsing, $ErrorAction)
    Add-Content "$env:ROOT/requests" $Uri
    if ($Uri -like '*/version.txt') { return @{Content=$env:TEST_TAG} }
    if ($Uri -like '*/clashforgectl.sh') {
        if ($env:FAIL -eq 'fetch') { throw 'offline: helper unavailable' }
        $body = "#!/bin/sh`n# candidate`n"
        if ($env:FAIL -eq 'tamper') { $body += "exit 7`n" }
        if ($env:FAIL -ne 'stale') { $body += "$env:MARK`n" }
        [IO.File]::WriteAllText($OutFile, $body); return
    }
    if ($Uri -like '*.ipk') { [IO.File]::WriteAllBytes($OutFile,[byte[]](31,139)); return }
    throw 'unexpected URL'
}
function Invoke-RestMethod { param($Uri,$TimeoutSec,$ErrorAction)
 if ($Uri -cne "https://api.github.com/repos/wujun4code/clashforge/releases/tags/$env:TEST_TAG") { throw 'untrusted metadata URL' }
 Get-Content "$env:ROOT/release.json" -Raw | ConvertFrom-Json
}
$p = @{Router='offline.invalid'; Action='upgrade'; BaseUrl='https://release.invalid'}
if ($env:PIN) {$p.Version=$env:PIN}
if ($env:REMOTE_DL) {$p.RemoteDownload=$true}
if ($env:IPK) {$p.LocalIpkFile=$env:IPK}
& "$env:ROOT/clashforgectl.ps1" @p
exit $LASTEXITCODE
''')

    def run_cli(self, *args, failure=''):
        def arg(key):
            return args[args.index(key) + 1] if key in args else ''
        env = dict(os.environ, ROOT=str(self.r), PATH=str(self.bin), TMPDIR=str(self.r),
                   TEST_TAG=TAG, MARK=MARK, FAIL=failure, PIN=arg('--version'),
                   REMOTE_DL='1' if '--remote-download' in args else '', IPK=arg('--local-ipk'),
                   POWERSHELL_TELEMETRY_OPTOUT='1', HOME=str(self.r), USERPROFILE=str(self.r))
        pwsh = os.getenv('PWSH') or shutil.which('pwsh')
        assert pwsh
        return subprocess.run([pwsh, '-NoProfile', '-NonInteractive', '-File', str(self.harness)],
                              env=env, capture_output=True, text=True, timeout=20)


if __name__ == '__main__':
    unittest.main(verbosity=2)
