# ClashForge CLI Installer
#
# Install only:
#   irm dl.wei1xuan.com/install.ps1 | iex
#
# After install, use from any terminal:
#   clashforgectl help
#   clashforgectl hyperv -SubscriptionURL 'https://...'
#
# To also run Hyper-V setup immediately after install:
#   $env:CF_SUB='https://your-sub-url'; irm dl.wei1xuan.com/install.ps1 | iex
#
# Install (or upgrade to latest) and immediately run any clashforgectl
# command in one line — `iex` alone can't forward arguments, so wrap the
# downloaded text in a scriptblock and invoke it with `&` instead:
#   &([scriptblock]::Create((irm dl.wei1xuan.com/install.ps1))) -Router 192.168.20.1 upgrade
#
# To uninstall:
#   irm dl.wei1xuan.com/uninstall.ps1 | iex
#
# Compatible with PowerShell 5.1 and 7+.

param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RestArgs
)

$ErrorActionPreference = 'Stop'

$cdnBase    = 'https://dl.wei1xuan.com'
$installDir = Join-Path $env:USERPROFILE '.clashforge'
$cmdPath = Join-Path $installDir 'clashforgectl.cmd'
$version = (Invoke-WebRequest -Uri "$cdnBase/version.txt" -TimeoutSec 30 -UseBasicParsing).Content.Trim()
if ($version -cnotmatch '^v[0-9][0-9A-Za-z._-]*\z') { throw 'Invalid release tag' }
$store = Join-Path $installDir 'releases'
[IO.Directory]::CreateDirectory($store) | Out-Null
$generation = "$version.$([Guid]::NewGuid().ToString('N'))"
$pair = Join-Path $store $generation
$launcher = Join-Path $installDir "$generation.cmd.tmp"
$backup = Join-Path $installDir "$generation.cmd.bak"
$published = $false
try {
    [IO.Directory]::CreateDirectory($pair) | Out-Null
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/wujun4code/clashforge/releases/tags/$version" -TimeoutSec 30
    if ($release.tag_name -cne $version) { throw 'Release tag mismatch' }
    foreach ($asset in @('clashforgectl.ps1','clashforgectl.sh')) {
        $dest = Join-Path $pair $asset
        Invoke-WebRequest -Uri "$cdnBase/releases/$version/$asset" -OutFile $dest -TimeoutSec 60 -UseBasicParsing
        $marker = if ($asset -eq 'clashforgectl.ps1') { '# clashforgectl: paired-client-v1' } else { '# clashforgectl: upgrade-dependencies-v1' }
        if ((Get-Content -LiteralPath $dest -Tail 1) -cne $marker) { throw "Incomplete download: $asset" }
        $matchesForAsset = @($release.assets | Where-Object { $_.name -ceq $asset })
        $expected = 'sha256:' + (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($matchesForAsset.Count -ne 1 -or $matchesForAsset[0].digest -cne $expected) { throw "Release SHA256 mismatch: $asset" }
    }
    # A single atomic .cmd replacement publishes both files. Keep PS7 syntax
    # outside the PATH directory so Windows PowerShell 5.1 uses the shim too.
    $shim = @(
        '@echo off', 'where pwsh >nul 2>&1', 'if errorlevel 1 goto no_pwsh',
        "pwsh -NoLogo -NoProfile -File `"%~dp0releases\$generation\clashforgectl.ps1`" %*",
        'exit /b %ERRORLEVEL%', ':no_pwsh', 'echo PowerShell 7 is required: winget install Microsoft.PowerShell', 'exit /b 1'
    )
    [IO.File]::WriteAllText($launcher, ($shim -join "`r`n")+"`r`n", [Text.Encoding]::ASCII)
    if ([IO.File]::Exists($cmdPath)) { [IO.File]::Replace($launcher, $cmdPath, $backup) }
    else { [IO.File]::Move($launcher, $cmdPath) }
    $published = $true
} finally {
    if (-not $published) { Remove-Item -LiteralPath $pair -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $launcher -Force -ErrorAction SilentlyContinue
    if ($published) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
}

# ── 4. Add install directory to user PATH ─────────────────────────────────────
$userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
if ($userPath -notlike "*$installDir*") {
    $newPath = "$installDir;$userPath"
    [Environment]::SetEnvironmentVariable('PATH', $newPath, 'User')
    # Also update the current session so the user can run it immediately
    $env:PATH = "$installDir;$env:PATH"
    Write-Host "  [OK] Added to PATH" -ForegroundColor Green
} else {
    Write-Host '  [OK] PATH already contains install directory' -ForegroundColor DarkGray
}

# ── 5. Summary ────────────────────────────────────────────────────────────────
Write-Host ''
Write-Host "  Installation complete — clashforgectl $version" -ForegroundColor Green
Write-Host ''
Write-Host '  Run from any terminal (new window required for PATH to take effect):' -ForegroundColor Yellow
Write-Host '    clashforgectl help' -ForegroundColor White
Write-Host '    clashforgectl hyperv -SubscriptionURL "https://..."' -ForegroundColor White
Write-Host ''
Write-Host '  In the current session, you can run it right now:' -ForegroundColor Yellow
Write-Host "    & `"$cmdPath`" help" -ForegroundColor White
Write-Host ''
Write-Host '  To uninstall:' -ForegroundColor Yellow
Write-Host '    irm https://dl.wei1xuan.com/uninstall.ps1 | iex' -ForegroundColor White
Write-Host ''

# ── 6. Optional: run Hyper-V setup immediately ────────────────────────────────
# Invoke via $cmdPath (the .cmd shim), not $ps1Path directly — install.ps1
# itself may be running under Windows PowerShell 5.1 (e.g. `irm ... | iex`
# typed at a plain "PS >" prompt, indistinguishable from pwsh by its prompt
# alone), and a direct `& $ps1Path` call would parse the `??`-laden script
# with THAT engine instead of going through the .cmd's pwsh detection.
$subUrl = if ($env:CF_SUB) { $env:CF_SUB.Trim() } else { '' }
if ($subUrl) {
    Write-Host '  CF_SUB is set — launching Hyper-V setup now...' -ForegroundColor Cyan
    Write-Host '  (A UAC prompt will appear to request Administrator privileges)' -ForegroundColor DarkGray
    Write-Host ''
    & $cmdPath hyperv -SubscriptionURL $subUrl
    if ($LASTEXITCODE -ne 0) { throw "clashforgectl exited with code $LASTEXITCODE" }
}

# ── 7. Optional: forward any extra arguments straight to clashforgectl ────────
# Lets a single scriptblock-wrapped invocation both install (or upgrade to the
# latest ctl scripts) and run a command in one line, e.g.:
#   &([scriptblock]::Create((irm dl.wei1xuan.com/install.ps1))) -Router 192.168.20.1 upgrade
# Plain `irm ... | iex` never reaches here with arguments — iex can't forward
# them — so this only fires on the scriptblock-invocation form above.
if ($RestArgs.Count -gt 0) {
    Write-Host ''
    Write-Host "  Running: clashforgectl $($RestArgs -join ' ')" -ForegroundColor Cyan
    & $cmdPath @RestArgs
    if ($LASTEXITCODE -ne 0) { throw "clashforgectl exited with code $LASTEXITCODE" }
}
