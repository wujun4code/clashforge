#!/usr/bin/env python3
"""Offline paired host CLI installer publication with real release script bytes."""
import os
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[2] / 'scripts'
TAG = 'v0.1.0-beta.987'
BASE = 'https://dl.wei1xuan.com'


class LinuxInstaller(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory(dir=os.getenv('TMPDIR'))
        self.addCleanup(t.cleanup)
        self.root = Path(t.name)
        self.logs = self.root / 'urls'
        self.meta = self.root / 'metadata'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.home = self.root / 'home'
        self.home.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), USERPROFILE=str(self.home), TMPDIR=str(self.root),
                        PATH=f'{self.bin}:{os.environ["PATH"]}', SCRIPTS=str(SCRIPTS), URLS=str(self.logs),
                        TEST_TAG=TAG, META=str(self.meta), CF_SUB='', POWERSHELL_TELEMETRY_OPTOUT='1')
        self.script = Path(os.getenv('CF_INSTALLER_SOURCE', SCRIPTS)) / 'install.sh'
        self.dest = self.home / '.local/bin'
        self.cmd = self.dest / 'clashforgectl'
        self.wrapper = 'clashforgectl'
        self.dest.mkdir(parents=True)
        curl = self.bin / 'curl'
        curl.write_text('''#!/bin/sh
while [ "$#" -gt 0 ]; do case "$1" in -o) out=$2; shift;; https://*) url=$1;; esac; shift; done
printf '%s\\n' "$url" >> "$URLS"
case "$url" in */version.txt) printf '%s\\n' "$TEST_TAG"; exit 0 ;; esac
if [ "$url" = "https://api.github.com/repos/wujun4code/clashforge/releases/tags/$TEST_TAG" ]; then cp "$META" "$out"; exit; fi
asset=${url##*/}; case "$asset" in clashforgectl|clashforgectl.sh) ;; *) exit 20;; esac
if [ "$asset" = clashforgectl.sh ] && [ "$FAIL" = fetch ]; then printf partial > "$out"; exit 22; fi
if [ "$FAIL" = "$asset" ]; then printf '<html/>\\n' > "$out"; else cp "$SCRIPTS/$asset" "$out"; fi
if [ "$asset:$FAIL" = clashforgectl.sh:tamper ]; then printf '\\nexit 7\\n# clashforgectl: upgrade-dependencies-v1\\n' >> "$out"; fi
''')
        curl.chmod(0o755)

    def make_meta(self, tag):
        self.meta.write_text(json.dumps({'tag_name': tag, 'assets': [dict(name=n, digest='sha256:' + hashlib.sha256((SCRIPTS / n).read_bytes()).hexdigest()) for n in (self.wrapper, 'clashforgectl.sh')]}))

    def install(self, fail='', tag=TAG):
        self.make_meta(tag)
        return subprocess.run(['/bin/sh', str(self.script)], env=dict(self.env, FAIL=fail, TEST_TAG=tag),
                              capture_output=True, text=True, timeout=12)

    def published(self):
        launch = self.cmd.read_text()
        bundle = re.search(r'\.clashforgectl-releases/([A-Za-z0-9._-]+)/clashforgectl', launch)
        self.assertIsNotNone(bundle, launch[:200]); assert bundle
        return self.dest / '.clashforgectl-releases' / bundle[1]

    def test_install_publishes_exact_pair_with_one_pinned_tag(self):
        res = self.install()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        pair = self.published()
        for name in (self.wrapper, 'clashforgectl.sh'):
            self.assertEqual((pair / name).read_bytes(), (SCRIPTS / name).read_bytes())
        self.assertCountEqual(self.logs.read_text().splitlines(), [f'{BASE}/version.txt',
                         f'{BASE}/releases/{TAG}/{self.wrapper}', f'{BASE}/releases/{TAG}/clashforgectl.sh',
                         f'https://api.github.com/repos/wujun4code/clashforge/releases/tags/{TAG}'])
        if self.wrapper == 'clashforgectl':
            run = subprocess.run([str(self.cmd), 'help'], env=self.env, capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn('subcommand', run.stdout)

    def test_failed_replacement_keeps_previous_launcher_and_pair(self):
        res = self.install()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        pair = self.published(); old = self.cmd.read_bytes()
        before = {p.name: p.read_bytes() for p in pair.iterdir()}
        for fail in ('fetch', self.wrapper, 'clashforgectl.sh', 'tamper'):
            with self.subTest(fail=fail):
                res = self.install(fail=fail, tag='v0.1.0-beta.988')
                self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertEqual(self.cmd.read_bytes(), old)
                self.assertEqual({p.name: p.read_bytes() for p in pair.iterdir()}, before)
                self.assertEqual(list(pair.parent.iterdir()), [pair])

    def test_invalid_version_preserves_legacy_launcher(self):
        self.cmd.write_bytes(b'old launcher')
        res = self.install(tag='../bad')
        self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.cmd.read_bytes(), b'old launcher')
        self.assertEqual(self.logs.read_text().splitlines(), [f'{BASE}/version.txt'])

    def test_update_replaces_existing_launcher(self):
        self.cmd.write_bytes(b'old launcher')
        res = self.install()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertTrue((self.published() / 'clashforgectl.sh').is_file())


@unittest.skipUnless(os.getenv('PWSH') or shutil.which('pwsh'), 'requires PowerShell 7')
class WindowsInstaller(LinuxInstaller):
    def setUp(self):
        super().setUp()
        self.dest = self.home / '.clashforge'; self.dest.mkdir()
        self.cmd = self.dest / 'clashforgectl.cmd'
        self.wrapper = 'clashforgectl.ps1'
        self.script = self.script.with_suffix('.ps1')
        self.driver = self.root / 'install-test.ps1'
        self.driver.write_text('''$ErrorActionPreference='Stop'
function Invoke-WebRequest {
 param($Uri,$OutFile,$ErrorAction,[switch]$UseBasicParsing,$TimeoutSec)
 Add-Content $env:URLS $Uri
 if ($Uri -like '*/version.txt') {return @{Content=$env:TEST_TAG}}
 $name=($Uri -split '/')[-1]
 if ($name -eq 'clashforgectl.sh' -and $env:FAIL -eq 'fetch') { [IO.File]::WriteAllText($OutFile,'partial'); throw 'unavailable' }
 if ($name -eq $env:FAIL) {[IO.File]::WriteAllText($OutFile,'<html/>')} else {Copy-Item "$env:SCRIPTS/$name" $OutFile}
 if ($name -eq 'clashforgectl.sh' -and $env:FAIL -eq 'tamper') {Add-Content $OutFile "exit 7`n# clashforgectl: upgrade-dependencies-v1"}
}
function Invoke-RestMethod { param($Uri,$TimeoutSec)
 Add-Content $env:URLS $Uri
 if ($Uri -cne "https://api.github.com/repos/wujun4code/clashforge/releases/tags/$env:TEST_TAG") { throw 'unexpected metadata URL' }
 Get-Content $env:META -Raw | ConvertFrom-Json
}
& $env:INSTALL_SCRIPT
''')

    def install(self, fail='', tag=TAG):
        self.make_meta(tag)
        pwsh = os.getenv('PWSH') or shutil.which('pwsh'); assert pwsh
        return subprocess.run([pwsh, '-NoProfile', '-NonInteractive', '-File', str(self.driver)],
                              env=dict(self.env, FAIL=fail, TEST_TAG=tag, INSTALL_SCRIPT=str(self.script)),
                              capture_output=True, text=True, timeout=12)

    def published(self):
        launch = self.cmd.read_text()
        self.assertIn('if errorlevel 1 goto', launch.lower()); self.assertIn('exit /b %errorlevel%', launch.lower())
        bundle = re.search(r'%~dp0releases\\([A-Za-z0-9._-]+)\\clashforgectl\.ps1', launch)
        self.assertIsNotNone(bundle, launch); assert bundle
        return self.dest / 'releases' / bundle[1]


if __name__ == '__main__':
    unittest.main(verbosity=2)
