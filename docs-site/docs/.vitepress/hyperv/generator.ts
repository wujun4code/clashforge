export type ProxyMode = "tproxy" | "tun";

export interface HyperVReleaseInfo {
  openwrtVersion: string;
  clashforgeVersion: string;
  clashforgeCommit: string;
  vhdxName: string;
  sizeBytes: number;
  sha256: string;
  githubVhdxUrl: string;
  githubSha256Url: string;
  r2VhdxUrl: string;
  r2Sha256Url: string;
  builtAt: string;
  includedPackages: string[];
}

export interface HyperVConfig {
  subscriptionUrl: string;
  lanIp: string;
  lanSwitchName: string;
  vmName: string;
  cpuCount: number;
  memoryMB: number;
  proxyMode: ProxyMode;
  release?: Partial<HyperVReleaseInfo>;
}

export interface ValidationResult {
  valid: boolean;
  errors: string[];
  warnings: string[];
  hostStaticIp: string;
}

export const DEFAULT_HYPERV_CONFIG: HyperVConfig = {
  subscriptionUrl: "",
  lanIp: "192.168.77.1",
  lanSwitchName: "ClashForge-LAN",
  vmName: "ClashForge-Router",
  cpuCount: 2,
  memoryMB: 1024,
  proxyMode: "tproxy"
};

export const FALLBACK_RELEASE_URLS = {
  githubApi: "https://api.github.com/repos/wujun4code/clashforge/releases/tags/hyperv-router-latest",
  r2Manifest: "https://dl.wei1xuan.com/hyperv-latest.json",
  githubReleasePage: "https://github.com/wujun4code/clashforge/releases/tag/hyperv-router-latest"
};

const COMMON_HOME_ROUTER_IPS = new Set([
  "192.168.10.1",
  "192.168.1.1",
  "192.168.0.1",
  "192.168.2.1",
  "192.168.31.1",
  "192.168.50.1",
  "10.0.0.1"
]);

const IPV4_REGEX = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
const SAFE_NAME_REGEX = /^[A-Za-z0-9][A-Za-z0-9._ -]{0,62}$/;

export function parseIPv4(ip: string): number[] | null {
  const m = IPV4_REGEX.exec(ip.trim());
  if (!m) return null;
  const parts = [Number(m[1]), Number(m[2]), Number(m[3]), Number(m[4])];
  if (parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return null;
  return parts;
}

export function isPrivateIPv4(parts: number[]): boolean {
  const [a, b] = parts;
  if (a === 10) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  return false;
}

export function isCommonHomeRouterIP(ip: string): boolean {
  return COMMON_HOME_ROUTER_IPS.has(ip.trim());
}

/**
 * Computes a deterministic static IPv4 for the Windows host's vEthernet adapter
 * on the same /24 subnet as the OpenWrt virtual router LAN IP (without default gateway).
 */
export function computeHostStaticIP(lanIp: string): string {
  const parts = parseIPv4(lanIp);
  if (!parts) return "192.168.77.2";
  const hostOctet = parts[3] === 2 ? 3 : 2;
  return `${parts[0]}.${parts[1]}.${parts[2]}.${hostOctet}`;
}

export function getSubnetPrefix24(lanIp: string): string {
  const parts = parseIPv4(lanIp);
  if (!parts) return "192.168.77";
  return `${parts[0]}.${parts[1]}.${parts[2]}`;
}

export function validateHyperVConfig(cfg: HyperVConfig): ValidationResult {
  const errors: string[] = [];
  const warnings: string[] = [];

  const sub = cfg.subscriptionUrl.trim();
  if (sub !== "") {
    if (/[\r\n]/.test(sub)) {
      errors.push("订阅地址不能包含换行符。");
    } else {
      try {
        const parsed = new URL(sub);
        if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
          errors.push("订阅地址必须以 http:// 或 https:// 开头。");
        }
      } catch {
        errors.push("订阅地址不是有效的 URL，请检查是否粘贴完整。");
      }
    }
  }

  const lanParts = parseIPv4(cfg.lanIp);
  if (!lanParts) {
    errors.push("LAN 路由器 IP 格式无效，请输入合法的 IPv4 地址（例如 192.168.77.1）。");
  } else {
    if (lanParts[3] === 0 || lanParts[3] === 255) {
      errors.push("LAN 路由器 IP 不能使用网段地址 (.0) 或广播地址 (.255)。");
    }
    if (!isPrivateIPv4(lanParts)) {
      warnings.push("建议使用私有内网段（如 192.168.77.1），避免与公网路由冲突。");
    }
    if (isCommonHomeRouterIP(cfg.lanIp)) {
      warnings.push(
        `检测到 ${cfg.lanIp.trim()} 是常见家庭主路由网段，容易与家中主路由冲突，强烈建议使用 192.168.77.1。`
      );
    }
    if (cfg.lanIp.trim() !== "192.168.77.1") {
      warnings.push(
        "修改默认 LAN IP 后，脚本将先经临时地址连接 OpenWrt 192.168.77.1 并尝试自动切换 LAN IP；使用默认 192.168.77.1 可零干预直连。"
      );
    }
  }

  const switchName = cfg.lanSwitchName.trim();
  if (!SAFE_NAME_REGEX.test(switchName)) {
    errors.push("Hyper-V LAN 交换机名称仅支持字母、数字、空格、点、下划线与连字符（1-63 字符）。");
  }

  const vmName = cfg.vmName.trim();
  if (!SAFE_NAME_REGEX.test(vmName)) {
    errors.push("虚拟机名称仅支持字母、数字、空格、点、下划线与连字符（1-63 字符）。");
  }

  if (!Number.isInteger(cfg.cpuCount) || cfg.cpuCount < 1 || cfg.cpuCount > 16) {
    errors.push("CPU 核心数必须在 1 到 16 之间。");
  }

  if (!Number.isInteger(cfg.memoryMB) || cfg.memoryMB < 512 || cfg.memoryMB > 16384) {
    errors.push("内存大小必须在 512 MB 到 16384 MB 之间。");
  }

  if (cfg.proxyMode !== "tproxy" && cfg.proxyMode !== "tun") {
    errors.push("代理接管模式必须为 tproxy 或 tun。");
  }

  return {
    valid: errors.length === 0,
    errors,
    warnings,
    hostStaticIp: computeHostStaticIP(cfg.lanIp)
  };
}

/**
 * Escapes an arbitrary string for placement inside a PowerShell single-quoted literal ('...').
 * In PowerShell, single-quoted strings expand zero variables/expressions ($, `, %, etc. are literal);
 * the only escape rule is doubling single quotes and stripping CR/LF.
 */
export function escapePsSingleQuoted(value: string): string {
  return value.replace(/[\r\n]/g, "").replace(/'/g, "''");
}

export function toCrlf(text: string): string {
  return text.replace(/\r?\n/g, "\r\n");
}

export function withUtf8Bom(text: string): string {
  return "\uFEFF" + text;
}

export function generateLauncherBat(ps1Filename = "Start-ClashForge-HyperV.ps1"): string {
  const safeFile = ps1Filename.replace(/[\r\n"&|<>^%]/g, "");
  const lines = [
    "@echo off",
    "chcp 65001 >nul",
    "setlocal",
    `set "SCRIPT_PATH=%~dp0${safeFile}"`,
    'if not exist "%SCRIPT_PATH%" (',
    `  echo [ERROR] Cannot find ${safeFile} in:`,
    "  echo         %~dp0",
    `  echo Please place this .bat file and ${safeFile} in the same folder.`,
    "  pause",
    "  exit /b 1",
    ")",
    "net session >nul 2>&1",
    "if %errorLevel% == 0 (",
    '  powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -NoExit -File "%SCRIPT_PATH%"',
    ") else (",
    "  echo Requesting Administrator privileges ^(UAC^)...",
    `  powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$q = [char]34; Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList ('-NoLogo -NoProfile -ExecutionPolicy Bypass -NoExit -File ' + $q + $env:SCRIPT_PATH + $q)"`,
    ")",
    "endlocal",
    ""
  ];
  return toCrlf(lines.join("\n"));
}

export function generateStartPs1(
  cfg: HyperVConfig,
  opts?: { redactSubscription?: boolean }
): string {
  const lanIp = cfg.lanIp.trim() || "192.168.77.1";
  const hostStaticIp = computeHostStaticIP(lanIp);
  const subnetPrefix = getSubnetPrefix24(lanIp);
  const lanSwitchName = cfg.lanSwitchName.trim() || "ClashForge-LAN";
  const vmName = cfg.vmName.trim() || "ClashForge-Router";
  const cpuCount = Math.max(1, Math.min(16, Math.trunc(cfg.cpuCount || 2)));
  const memoryMB = Math.max(512, Math.min(16384, Math.trunc(cfg.memoryMB || 1024)));
  const proxyMode: ProxyMode = cfg.proxyMode === "tun" ? "tun" : "tproxy";

  const rawSub = cfg.subscriptionUrl.trim();
  const subForScript =
    opts?.redactSubscription && rawSub !== ""
      ? "<已隐藏本地订阅地址 — 下载的脚本会写入完整 URL，0 字节上传>"
      : rawSub;

  const expectedVhdxName = cfg.release?.vhdxName?.trim() || "";
  const expectedSha256 = cfg.release?.sha256?.trim().toLowerCase() || "";
  const githubVhdxUrl = cfg.release?.githubVhdxUrl?.trim() || "";
  const r2VhdxUrl = cfg.release?.r2VhdxUrl?.trim() || "";
  const openwrtVer = cfg.release?.openwrtVersion?.trim() || "24.10.x";

  const lines = [
    "#Requires -Version 5.1",
    "<#",
    ".SYNOPSIS",
    "  ClashForge Hyper-V 零风险本地虚拟路由器一键启动脚本（兼容 Windows PowerShell 5.1）",
    ".DESCRIPTION",
    "  由 ClashForge GitHub Pages 在本地浏览器离线生成（0 字节上传订阅地址）。",
    "  - 不动家中主路由，宿主机 ClashForge-LAN 网卡仅设静态 IP（无默认网关、无 DNS），绝不抢宿主机默认路由。",
    "  - 严格按顺序创建 Hyper-V Generation 1 虚拟机：eth0 (WAN -> Default Switch) + eth1 (LAN -> Internal Switch)。",
    "  - 自动等待 ClashForge API 就绪；若配置了订阅地址，则自动导入订阅、拉取节点并启用透明代理。",
    "#>",
    "param(",
    "    [string]$VhdxPath = '',",
    "    [switch]$AutoDownload,",
    "    [switch]$ForceRecreate,",
    "    [switch]$SkipBrowserPrompt",
    ")",
    "",
    "Set-StrictMode -Version Latest",
    "$ErrorActionPreference = 'Stop'",
    "",
    "# ── 用户定制配置（仅保存在本机此脚本中） ────────────────────────────────────",
    `$VMName           = '${escapePsSingleQuoted(vmName)}'`,
    `$LanSwitchName    = '${escapePsSingleQuoted(lanSwitchName)}'`,
    `$LanIP            = '${escapePsSingleQuoted(lanIp)}'`,
    `$HostLanIP        = '${escapePsSingleQuoted(hostStaticIp)}'`,
    `$LanSubnetPrefix  = '${escapePsSingleQuoted(subnetPrefix)}'`,
    `$DefaultImageIP   = '192.168.77.1'`,
    `$CPUCount         = ${cpuCount}`,
    `$MemoryMB         = ${memoryMB}`,
    `$ProxyMode        = '${proxyMode}'`,
    `$SubscriptionURL  = '${escapePsSingleQuoted(subForScript)}'`,
    `$ExpectedVhdxName = '${escapePsSingleQuoted(expectedVhdxName)}'`,
    `$ExpectedSha256   = '${escapePsSingleQuoted(expectedSha256)}'`,
    `$GithubVhdxUrl    = '${escapePsSingleQuoted(githubVhdxUrl)}'`,
    `$R2VhdxUrl        = '${escapePsSingleQuoted(r2VhdxUrl)}'`,
    `$R2ManifestUrl    = '${escapePsSingleQuoted(FALLBACK_RELEASE_URLS.r2Manifest)}'`,
    `$GithubReleaseApi = '${escapePsSingleQuoted(FALLBACK_RELEASE_URLS.githubApi)}'`,
    `$TargetOpenWrtVer = '${escapePsSingleQuoted(openwrtVer)}'`,
    "",
    "try {",
    "    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12",
    "} catch { }",
    "",
    "function Write-Step([string]$Msg) { Write-Host \"`n==> $Msg\" -ForegroundColor Cyan }",
    "function Write-OK  ([string]$Msg) { Write-Host \"  [OK] $Msg\" -ForegroundColor Green }",
    "function Write-Warn([string]$Msg) { Write-Host \"  [!!] $Msg\" -ForegroundColor Yellow }",
    "function Write-Fail([string]$Msg) { Write-Host \"  [XX] $Msg\" -ForegroundColor Red }",
    "",
    "function Test-IsAdministrator {",
    "    $id = [Security.Principal.WindowsIdentity]::GetCurrent()",
    "    $principal = New-Object Security.Principal.WindowsPrincipal($id)",
    "    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)",
    "}",
    "",
    "# 若未以管理员运行，自动触发 UAC 提权重启当前脚本",
    "if (-not (Test-IsAdministrator)) {",
    "    Write-Warn '需要管理员权限以配置 Hyper-V 虚拟机与虚拟交换机，正在请求 UAC 提权...'",
    "    $q = [char]34",
    "    $argLine = '-NoLogo -NoProfile -ExecutionPolicy Bypass -NoExit -File ' + $q + $PSCommandPath + $q",
    "    if ($VhdxPath -ne '') { $argLine += ' -VhdxPath ' + $q + $VhdxPath + $q }",
    "    if ($AutoDownload)    { $argLine += ' -AutoDownload' }",
    "    if ($ForceRecreate)   { $argLine += ' -ForceRecreate' }",
    "    if ($SkipBrowserPrompt) { $argLine += ' -SkipBrowserPrompt' }",
    "    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argLine",
    "    exit 0",
    "}",
    "",
    "function Resolve-LatestReleaseMetadata {",
    "    $meta = @{",
    "        vhdxName   = $ExpectedVhdxName",
    "        sha256     = $ExpectedSha256",
    "        r2Url      = $R2VhdxUrl",
    "        githubUrl  = $GithubVhdxUrl",
    "        sha256Url  = ''",
    "    }",
    "    try {",
    "        $r2 = Invoke-RestMethod -Uri $R2ManifestUrl -TimeoutSec 10 -UseBasicParsing",
    "        if ($r2) {",
    "            if ($r2.vhdx) { $meta.vhdxName = [string]$r2.vhdx }",
    "            if ($r2.sha256) { $meta.sha256 = ([string]$r2.sha256).ToLower() }",
    "            if ($r2.r2_vhdx_url) { $meta.r2Url = [string]$r2.r2_vhdx_url }",
    "            elseif ($r2.vhdx_url) { $meta.r2Url = [string]$r2.vhdx_url }",
    "            if ($r2.github_vhdx_url) { $meta.githubUrl = [string]$r2.github_vhdx_url }",
    "            if ($r2.sha256_url) { $meta.sha256Url = [string]$r2.sha256_url }",
    "        }",
    "    } catch { }",
    "",
    "    if ($meta.githubUrl -eq '' -or $meta.vhdxName -eq '') {",
    "        try {",
    "            $gh = Invoke-RestMethod -Uri $GithubReleaseApi -TimeoutSec 12 -UseBasicParsing -Headers @{ 'Accept' = 'application/vnd.github+json' }",
    "            if ($gh -and $gh.assets) {",
    "                $vhdxAsset = $gh.assets | Where-Object { $_.name -like '*.vhdx' } | Select-Object -First 1",
    "                $shaAsset  = $gh.assets | Where-Object { $_.name -like '*.vhdx.sha256' } | Select-Object -First 1",
    "                if ($vhdxAsset) {",
    "                    $meta.vhdxName  = [string]$vhdxAsset.name",
    "                    $meta.githubUrl = [string]$vhdxAsset.browser_download_url",
    "                }",
    "                if ($shaAsset -and $meta.sha256Url -eq '') {",
    "                    $meta.sha256Url = [string]$shaAsset.browser_download_url",
    "                }",
    "            }",
    "        } catch { }",
    "    }",
    "    return $meta",
    "}",
    "",
    "function Verify-VhdxSha256([string]$FilePath, [string]$ExpectedHash) {",
    "    $hashToCheck = $ExpectedHash.Trim().ToLower()",
    "    $sidecar = $FilePath + '.sha256'",
    "    if ($hashToCheck -eq '' -and (Test-Path $sidecar)) {",
    "        $rawLine = (Get-Content -Path $sidecar -Raw -ErrorAction SilentlyContinue)",
    "        if ($rawLine -and $rawLine -match '([a-fA-F0-9]{64})') {",
    "            $hashToCheck = $Matches[1].ToLower()",
    "        }",
    "    }",
    "    if ($hashToCheck -eq '') {",
    "        Write-Warn '未找到本地 .sha256 校验文件，跳过哈希校验。'",
    "        return $true",
    "    }",
    "    Write-Host '  正在校验 VHDX SHA256...' -ForegroundColor DarkGray",
    "    $actual = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToLower()",
    "    if ($actual -eq $hashToCheck) {",
    "        Write-OK \"SHA256 校验通过: $($actual.Substring(0, 16))...\"",
    "        return $true",
    "    }",
    "    Write-Fail 'VHDX 文件 SHA256 不匹配！文件可能下载不完整或与最新清单不一致。'",
    "    Write-Host \"    期望: $hashToCheck\" -ForegroundColor Yellow",
    "    Write-Host \"    实际: $actual\" -ForegroundColor Yellow",
    "    $ans = Read-Host '  是否仍要继续使用该镜像？输入 Y 继续，回车中止 [y/N]'",
    "    return ($ans -match '^[Yy]')",
    "}",
    "",
    "function Invoke-DownloadWithProgress([string]$Url, [string]$DestPath) {",
    "    Write-Host \"  下载来源: $Url\" -ForegroundColor DarkGray",
    "    Write-Host \"  保存路径: $DestPath\" -ForegroundColor DarkGray",
    "    $sw = [System.Diagnostics.Stopwatch]::StartNew()",
    "    $oldProgress = $ProgressPreference",
    "    try {",
    "        $ProgressPreference = 'SilentlyContinue'",
    "        Invoke-WebRequest -Uri $Url -OutFile $DestPath -UseBasicParsing -TimeoutSec 600",
    "    } finally {",
    "        $ProgressPreference = $oldProgress",
    "    }",
    "    $sw.Stop()",
    "    $mb = [Math]::Round(((Get-Item $DestPath).Length / 1MB), 1)",
    "    Write-OK \"下载完成 (${mb} MB, 耗时 $($sw.Elapsed.TotalSeconds.ToString('F1')) 秒)\"",
    "}",
    "",
    "function Invoke-CFJson {",
    "    param(",
    "        [string]$BaseUrl,",
    "        [string]$Method,",
    "        [string]$Path,",
    "        [object]$Body = $null,",
    "        [int]$TimeoutSec = 30",
    "    )",
    "    $uri = $BaseUrl.TrimEnd('/') + $Path",
    "    $req = [System.Net.HttpWebRequest]::Create($uri)",
    "    $req.Method = $Method",
    "    $req.Timeout = $TimeoutSec * 1000",
    "    $req.ReadWriteTimeout = $TimeoutSec * 1000",
    "    $req.Accept = 'application/json'",
    "    if ($null -ne $Body) {",
    "        $json = $Body | ConvertTo-Json -Depth 10 -Compress",
    "        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)",
    "        $bytes = $utf8NoBom.GetBytes($json)",
    "        $req.ContentType = 'application/json; charset=utf-8'",
    "        $req.ContentLength = $bytes.Length",
    "        $reqStream = $req.GetRequestStream()",
    "        try { $reqStream.Write($bytes, 0, $bytes.Length) } finally { $reqStream.Close() }",
    "    }",
    "    $resp = $req.GetResponse()",
    "    try {",
    "        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)",
    "        try { $rawText = $reader.ReadToEnd() } finally { $reader.Close() }",
    "    } finally {",
    "        $resp.Close()",
    "    }",
    "    $parsed = $rawText | ConvertFrom-Json",
    "    if ($parsed -and $parsed.PSObject.Properties['ok']) {",
    "        if (-not $parsed.ok) {",
    "            $errMsg = 'API returned ok=false'",
    "            if ($parsed.PSObject.Properties['error'] -and $parsed.error) {",
    "                if ($parsed.error.PSObject.Properties['message']) { $errMsg = [string]$parsed.error.message }",
    "                else { $errMsg = [string]$parsed.error }",
    "            }",
    "            throw $errMsg",
    "        }",
    "        if ($parsed.PSObject.Properties['data']) { return $parsed.data }",
    "    }",
    "    return $parsed",
    "}",
    "",
    "function Invoke-CFApplySSE {",
    "    param(",
    "        [string]$BaseUrl,",
    "        [object]$Body,",
    "        [int]$TimeoutSec = 180",
    "    )",
    "    $uri = $BaseUrl.TrimEnd('/') + '/api/v1/core/apply'",
    "    $req = [System.Net.HttpWebRequest]::Create($uri)",
    "    $req.Method = 'POST'",
    "    $req.Timeout = $TimeoutSec * 1000",
    "    $req.ReadWriteTimeout = $TimeoutSec * 1000",
    "    $req.Accept = 'text/event-stream'",
    "    $json = $Body | ConvertTo-Json -Depth 10 -Compress",
    "    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)",
    "    $bytes = $utf8NoBom.GetBytes($json)",
    "    $req.ContentType = 'application/json; charset=utf-8'",
    "    $req.ContentLength = $bytes.Length",
    "    $reqStream = $req.GetRequestStream()",
    "    try { $reqStream.Write($bytes, 0, $bytes.Length) } finally { $reqStream.Close() }",
    "",
    "    $doneEvent = $null",
    "    $resp = $req.GetResponse()",
    "    try {",
    "        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)",
    "        try {",
    "            while (-not $reader.EndOfStream) {",
    "                $line = $reader.ReadLine()",
    "                if ($line -match '^data:\\s*(\\{.+\\})$') {",
    "                    try { $ev = $Matches[1] | ConvertFrom-Json } catch { continue }",
    "                    if ($ev.type -eq 'step') {",
    "                        $tag = '[..]' ; $col = 'DarkGray'",
    "                        if ($ev.status -eq 'ok')    { $tag = '[OK]'; $col = 'Green' }",
    "                        elseif ($ev.status -eq 'warn')  { $tag = '[!!]'; $col = 'Yellow' }",
    "                        elseif ($ev.status -eq 'error') { $tag = '[XX]'; $col = 'Red' }",
    "                        elseif ($ev.status -eq 'skip')  { $tag = '[--]'; $col = 'DarkGray' }",
    "                        Write-Host \"  $tag $($ev.step): $($ev.message)\" -ForegroundColor $col",
    "                        if ($ev.PSObject.Properties['detail'] -and $ev.detail) {",
    "                            Write-Host \"       $($ev.detail)\" -ForegroundColor DarkGray",
    "                        }",
    "                    } elseif ($ev.type -eq 'info') {",
    "                        Write-Host \"       $($ev.message)\" -ForegroundColor DarkGray",
    "                    } elseif ($ev.type -eq 'done') {",
    "                        $doneEvent = $ev",
    "                        break",
    "                    }",
    "                }",
    "            }",
    "        } finally {",
    "            $reader.Close()",
    "        }",
    "    } finally {",
    "        $resp.Close()",
    "    }",
    "    return $doneEvent",
    "}",
    "",
    "function Test-TcpPort([string]$TargetIp, [int]$Port, [int]$TimeoutMs = 1500) {",
    "    # Invoke-WebRequest -TimeoutSec 在 PS 5.1 下无法限制连接阶段的阻塞，这里用真正受控的 TCP 探测",
    "    $client = New-Object System.Net.Sockets.TcpClient",
    "    try {",
    "        $iar = $client.BeginConnect($TargetIp, $Port, $null, $null)",
    "        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }",
    "        $client.EndConnect($iar)",
    "        return $true",
    "    } catch {",
    "        return $false",
    "    } finally {",
    "        $client.Close()",
    "    }",
    "}",
    "",
    "function Test-ClashForgeHealth([string]$HealthUrl) {",
    "    try {",
    "        $curl = Get-Command -Name 'curl.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1",
    "        if ($curl) {",
    "            $code = & $curl.Source -s -o NUL -w '%{http_code}' --noproxy '*' --max-time 3 $HealthUrl",
    "            return (\"$code\" -eq '200')",
    "        }",
    "        $resp = Invoke-WebRequest -Uri $HealthUrl -TimeoutSec 3 -UseBasicParsing -ErrorAction Stop",
    "        return ($resp.StatusCode -eq 200)",
    "    } catch {",
    "        return $false",
    "    }",
    "}",
    "",
    "function Wait-ClashForgeApi([string]$TargetIp, [int]$MaxWaitSec = 180) {",
    "    $sw = [System.Diagnostics.Stopwatch]::StartNew()",
    "    $healthUrl = 'http://' + $TargetIp + ':7777/healthz'",
    "    while ($sw.Elapsed.TotalSeconds -lt $MaxWaitSec) {",
    "        if ((Test-TcpPort -TargetIp $TargetIp -Port 7777) -and (Test-ClashForgeHealth -HealthUrl $healthUrl)) {",
    "            Write-Host ''",
    "            Write-OK \"ClashForge API 已就绪 ($healthUrl，耗时 $([int]$sw.Elapsed.TotalSeconds) 秒)\"",
    "            return $true",
    "        }",
    "        $elapsed = [int]$sw.Elapsed.TotalSeconds",
    "        Write-Host \"`r  等待 ClashForge 启动... [${elapsed}s / ${MaxWaitSec}s]   \" -NoNewline -ForegroundColor DarkGray",
    "        Start-Sleep -Seconds 2",
    "    }",
    "    Write-Host ''",
    "    return $false",
    "}",
    "",
    "function Configure-HostLanAdapterSafe([string]$SwitchName, [string]$StaticIp, [bool]$AddTempDefaultIp) {",
    "    $vEth = $null",
    "    for ($i = 0; $i -lt 15; $i++) {",
    "        $vEth = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Name -like \"*$SwitchName*\" } | Select-Object -First 1",
    "        if ($vEth) { break }",
    "        Start-Sleep -Seconds 1",
    "    }",
    "    if (-not $vEth) {",
    "        throw \"未能找到虚拟交换机 '$SwitchName' 对应的宿主机 vEthernet 网卡。\"",
    "    }",
    "    if ($vEth.Status -eq 'Disabled') {",
    "        Enable-NetAdapter -Name $vEth.Name -Confirm:$false -ErrorAction SilentlyContinue",
    "        Start-Sleep -Seconds 2",
    "    }",
    "    $idx = $vEth.InterfaceIndex",
    "",
    "    # 关闭此虚拟网卡 DHCP，彻底阻止 OpenWrt DHCP 给宿主机下发默认网关或 DNS",
    "    Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -Dhcp Disabled -ErrorAction SilentlyContinue",
    "    # 清除此网卡上可能残留的默认路由 (0.0.0.0/0)",
    "    Get-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |",
    "        Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue",
    "    # 清除此网卡上的旧 IPv4 地址",
    "    Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue |",
    "        Where-Object { $_.PrefixOrigin -ne 'WellKnown' } |",
    "        Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue",
    "    # 写入纯静态 IP（严格不设置 -DefaultGateway！）",
    "    New-NetIPAddress -InterfaceIndex $idx -IPAddress $StaticIp -PrefixLength 24 -ErrorAction Stop | Out-Null",
    "    if ($AddTempDefaultIp) {",
    "        New-NetIPAddress -InterfaceIndex $idx -IPAddress '192.168.77.250' -PrefixLength 24 -ErrorAction SilentlyContinue | Out-Null",
    "    }",
    "    # 清空此虚拟网卡上的 DNS 服务器（不抢宿主机 DNS）",
    "    Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction SilentlyContinue",
    "    # 设置超高路由跃点数作为双保险",
    "    Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -InterfaceMetric 9000 -ErrorAction SilentlyContinue",
    "    Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -InterfaceMetric 9000 -ErrorAction SilentlyContinue",
    "",
    "    Write-OK \"宿主机网卡 '$($vEth.Name)' 已设为静态 IP ${StaticIp}/24（无默认网关、无 DNS），家中主路由网络零影响\"",
    "    return $idx",
    "}",
    "",
    "# ══════════════════════════════════════════════════════════════════════════════",
    "# 主流程开始",
    "# ══════════════════════════════════════════════════════════════════════════════",
    "Write-Host ''",
    "Write-Host '======================================================================' -ForegroundColor DarkCyan",
    "Write-Host '  ClashForge Hyper-V 零风险本地虚拟路由器实验室部署工具' -ForegroundColor Cyan",
    "Write-Host '======================================================================' -ForegroundColor DarkCyan",
    "Write-Host \"  虚拟机名称   : $VMName\"",
    "Write-Host \"  CPU / 内存   : ${CPUCount} vCPU / ${MemoryMB} MB\"",
    "Write-Host \"  LAN 交换机   : $LanSwitchName (Internal)\"",
    "Write-Host \"  路由器 LAN IP: $LanIP  (宿主机侧静态 IP: $HostLanIP，无网关)\"",
    "Write-Host \"  代理接管模式 : $ProxyMode\"",
    "if ($SubscriptionURL -ne '') {",
    "    Write-Host '  订阅配置     : 已内置本地订阅地址（开机后自动导入并启动）' -ForegroundColor Green",
    "} else {",
    "    Write-Host '  订阅配置     : 留空（仅启动空路由器，稍后在 Web UI 配置）' -ForegroundColor Yellow",
    "}",
    "",
    "# ── Step 1: 检查 Hyper-V 环境 ────────────────────────────────────────────────",
    "Write-Step '1/6 检查 Windows Hyper-V 环境'",
    "$vmms = Get-Service -Name vmms -ErrorAction SilentlyContinue",
    "$hasHyperVCmd = $null -ne (Get-Command -Name 'Get-VM' -ErrorAction SilentlyContinue)",
    "if (-not $vmms -or $vmms.Status -ne 'Running' -or -not $hasHyperVCmd) {",
    "    Write-Fail '未检测到已启用的 Hyper-V 服务或 PowerShell Hyper-V 模块。'",
    "    Write-Host '  请以管理员身份执行以下命令启用 Hyper-V 并重启电脑：' -ForegroundColor Yellow",
    "    Write-Host '    Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All' -ForegroundColor White",
    "    exit 1",
    "}",
    "Write-OK 'Hyper-V 服务运行正常'",
    "",
    "# ── Step 2: 查找或下载 .vhdx 镜像 ────────────────────────────────────────────",
    "Write-Step '2/6 查找并校验 OpenWrt + ClashForge .vhdx 镜像'",
    "$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }",
    "$resolvedVhdx = ''",
    "if ($VhdxPath -ne '' -and (Test-Path $VhdxPath)) {",
    "    $resolvedVhdx = (Resolve-Path $VhdxPath).Path",
    "} else {",
    "    $candidates = @()",
    "    $candidates += Get-ChildItem -Path $scriptDir -Filter 'clashforge-openwrt-*-hyperv.vhdx' -File -ErrorAction SilentlyContinue",
    "    if ($candidates.Count -eq 0 -and ((Get-Location).Path -ne $scriptDir)) {",
    "        $candidates += Get-ChildItem -Path (Get-Location).Path -Filter 'clashforge-openwrt-*-hyperv.vhdx' -File -ErrorAction SilentlyContinue",
    "    }",
    "    if ($candidates.Count -gt 0) {",
    "        $picked = $candidates | Sort-Object LastWriteTime -Descending | Select-Object -First 1",
    "        $resolvedVhdx = $picked.FullName",
    "    }",
    "}",
    "",
    "if ($resolvedVhdx -eq '') {",
    "    Write-Warn \"在当前目录 ($scriptDir) 未找到 clashforge-openwrt-*-hyperv.vhdx 镜像文件。\"",
    "    $meta = Resolve-LatestReleaseMetadata",
    "    $targetFileName = if ($meta.vhdxName -ne '') { $meta.vhdxName } else { \"clashforge-openwrt-${TargetOpenWrtVer}-hyperv.vhdx\" }",
    "    $downloadDest = Join-Path $scriptDir $targetFileName",
    "    $dlChoice = ''",
    "    if ($AutoDownload) {",
    "        $dlChoice = if ($meta.r2Url -ne '') { '1' } else { '2' }",
    "    } else {",
    "        Write-Host '  请选择获取镜像的方式：' -ForegroundColor White",
    "        if ($meta.r2Url -ne '')     { Write-Host \"    [1] 从国内镜像自动下载 ($($meta.r2Url))\" -ForegroundColor Cyan }",
    "        if ($meta.githubUrl -ne '') { Write-Host \"    [2] 从 GitHub Release 自动下载 ($($meta.githubUrl))\" -ForegroundColor Cyan }",
    "        Write-Host '    [3] 手动输入本地已下载的 .vhdx 完整路径' -ForegroundColor White",
    "        Write-Host '    [Q] 退出脚本' -ForegroundColor DarkGray",
    "        $dlChoice = Read-Host '  请输入选项 [1/2/3/Q]'",
    "    }",
    "    if ($dlChoice -eq '1' -and $meta.r2Url -ne '') {",
    "        Invoke-DownloadWithProgress -Url $meta.r2Url -DestPath $downloadDest",
    "        $resolvedVhdx = $downloadDest",
    "        if ($meta.sha256 -ne '') { $ExpectedSha256 = $meta.sha256 }",
    "    } elseif ($dlChoice -eq '2' -and $meta.githubUrl -ne '') {",
    "        Invoke-DownloadWithProgress -Url $meta.githubUrl -DestPath $downloadDest",
    "        $resolvedVhdx = $downloadDest",
    "        if ($meta.sha256 -ne '') { $ExpectedSha256 = $meta.sha256 }",
    "    } elseif ($dlChoice -eq '3') {",
    "        $manual = (Read-Host '  请输入本地 .vhdx 文件完整路径').Trim().Trim([char]34)",
    "        if (-not (Test-Path $manual)) { Write-Fail \"文件不存在: $manual\"; exit 1 }",
    "        $resolvedVhdx = (Resolve-Path $manual).Path",
    "    } else {",
    "        Write-Host '已取消部署。请先下载 .vhdx 并放在此脚本同目录后再运行。' -ForegroundColor Yellow",
    "        exit 0",
    "    }",
    "}",
    "",
    "$vhdxSizeMB = [Math]::Round(((Get-Item $resolvedVhdx).Length / 1MB), 1)",
    "Write-OK \"使用镜像: $resolvedVhdx (${vhdxSizeMB} MB)\"",
    "if (-not (Verify-VhdxSha256 -FilePath $resolvedVhdx -ExpectedHash $ExpectedSha256)) {",
    "    Write-Host '已按用户选择中止部署。' -ForegroundColor Yellow",
    "    exit 1",
    "}",
    "",
    "# ── Step 3: 创建/复用 Internal 虚拟交换机并锁定宿主机静态 IP（防断网） ─────────",
    "Write-Step \"3/6 配置 Hyper-V Internal 交换机 '$LanSwitchName' 与宿主机安全静态 IP\"",
    "$lanSwitch = Get-VMSwitch -Name $LanSwitchName -ErrorAction SilentlyContinue",
    "if (-not $lanSwitch) {",
    "    New-VMSwitch -Name $LanSwitchName -SwitchType Internal | Out-Null",
    "    Write-OK \"已创建 Internal 虚拟交换机 '$LanSwitchName'\"",
    "} else {",
    "    if ($lanSwitch.SwitchType -ne 'Internal') {",
    "        Write-Warn \"交换机 '$LanSwitchName' 已存在但类型为 $($lanSwitch.SwitchType)（建议为 Internal）。\"",
    "    } else {",
    "        Write-OK \"复用现有 Internal 虚拟交换机 '$LanSwitchName'\"",
    "    }",
    "}",
    "",
    "$needTempDefaultIp = ($LanIP -ne $DefaultImageIP) -and ($LanSubnetPrefix -ne '192.168.77')",
    "$lanAdapterIdx = Configure-HostLanAdapterSafe -SwitchName $LanSwitchName -StaticIp $HostLanIP -AddTempDefaultIp $needTempDefaultIp",
    "",
    "# 查找 WAN 交换机（优先 Default Switch）",
    "$wanSwitch = Get-VMSwitch -Name 'Default Switch' -ErrorAction SilentlyContinue",
    "if (-not $wanSwitch) {",
    "    $wanSwitch = Get-VMSwitch -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne $LanSwitchName -and $_.SwitchType -in @('External', 'Internal') } | Select-Object -First 1",
    "}",
    "if (-not $wanSwitch) {",
    "    Write-Fail '未找到可用的 WAN 虚拟交换机（Default Switch 不存在）。'",
    "    exit 1",
    "}",
    "Write-OK \"WAN 虚拟交换机: $($wanSwitch.Name)\"",
    "",
    "# ── Step 4: 创建并启动 Hyper-V Generation 1 虚拟机（严格网卡顺序） ────────────",
    "Write-Step \"4/6 创建并启动 Hyper-V 虚拟机 '$VMName'\"",
    "$skipVmCreate = $false",
    "$existingVm = Get-VM -Name $VMName -ErrorAction SilentlyContinue",
    "if ($existingVm) {",
    "    if ($ForceRecreate) {",
    "        $choice = '1'",
    "    } else {",
    "        Write-Warn \"虚拟机 '$VMName' 已存在（当前状态: $($existingVm.State)）。\"",
    "        Write-Host '    [1] 停止并删除旧虚拟机，使用当前配置重建' -ForegroundColor White",
    "        Write-Host '    [2] 保留现有虚拟机（若关机则启动），继续执行 API 订阅配置' -ForegroundColor White",
    "        Write-Host '    [3] 退出' -ForegroundColor DarkGray",
    "        $choice = Read-Host '  请选择 [1/2/3]'",
    "    }",
    "    if ($choice -eq '1') {",
    "        if ($existingVm.State -ne 'Off') { Stop-VM -Name $VMName -TurnOff -Force }",
    "        Remove-VM -Name $VMName -Force",
    "        Write-OK \"已删除旧虚拟机 '$VMName'\"",
    "    } elseif ($choice -eq '2') {",
    "        $skipVmCreate = $true",
    "        if ($existingVm.State -ne 'Running') { Start-VM -Name $VMName }",
    "        Write-OK \"保留并启动现有虚拟机 '$VMName'\"",
    "    } else {",
    "        Write-Host '已退出。' -ForegroundColor Yellow",
    "        exit 0",
    "    }",
    "}",
    "",
    "if (-not $skipVmCreate) {",
    "    # OpenWrt ext4-combined.img 为 BIOS/MBR 引导格式，对应 Hyper-V Generation 1 + IDE 控制器",
    "    New-VM -Name $VMName -Generation 1 -MemoryStartupBytes ($MemoryMB * 1MB) -NoVHD | Out-Null",
    "    Set-VMProcessor -VMName $VMName -Count $CPUCount",
    "    Set-VMMemory -VMName $VMName -DynamicMemoryEnabled $false -StartupBytes ($MemoryMB * 1MB)",
    "    Set-VMDvdDrive -VMName $VMName -Path $null -ErrorAction SilentlyContinue",
    "    Add-VMHardDiskDrive -VMName $VMName -Path $resolvedVhdx -ControllerType IDE -ControllerNumber 0 -ControllerLocation 0",
    "    Set-VMBios -VMName $VMName -StartupOrder @('IDE', 'CD', 'LegacyNetworkAdapter', 'Floppy')",
    "",
    "    # 严格网卡挂载顺序：第 1 张网卡 = eth0 (WAN)，第 2 张网卡 = eth1 (LAN)",
    "    Get-VMNetworkAdapter -VMName $VMName | Remove-VMNetworkAdapter",
    "    Add-VMNetworkAdapter -VMName $VMName -SwitchName $wanSwitch.Name -Name 'WAN-eth0'",
    "    Add-VMNetworkAdapter -VMName $VMName -SwitchName $LanSwitchName -Name 'LAN-eth1'",
    "    Write-OK \"已创建 Gen1 VM：eth0 -> $($wanSwitch.Name) (WAN)，eth1 -> $LanSwitchName (LAN)\"",
    "",
    "    Start-VM -Name $VMName",
    "    Write-OK \"虚拟机 '$VMName' 已启动\"",
    "}",
    "",
    "# ── Step 5: 等待 ClashForge API 就绪（并处理自定义 LAN IP） ───────────────────",
    "Write-Step '5/6 等待 ClashForge API 就绪（最长 180 秒）'",
    "$activeTargetIP = $LanIP",
    "$apiReady = $false",
    "if ($LanIP -eq $DefaultImageIP) {",
    "    $apiReady = Wait-ClashForgeApi -TargetIp $LanIP -MaxWaitSec 180",
    "} else {",
    "    # 若用户自定义了非默认 LAN IP：先检查目标 IP（可能是已配置过的旧 VM），否则连 192.168.77.1 自动改 IP",
    "    $apiReady = Wait-ClashForgeApi -TargetIp $LanIP -MaxWaitSec 12",
    "    if (-not $apiReady) {",
    "        Write-Host \"  首次启动默认 LAN IP 为 $DefaultImageIP，正在等待其就绪以便切换到 $LanIP...\" -ForegroundColor Yellow",
    "        $defaultReady = Wait-ClashForgeApi -TargetIp $DefaultImageIP -MaxWaitSec 180",
    "        if ($defaultReady) {",
    "            $sshCmd = Get-Command -Name 'ssh.exe' -ErrorAction SilentlyContinue",
    "            $switched = $false",
    "            if ($sshCmd) {",
    "                Write-Host \"  尝试通过 SSH 将 OpenWrt LAN IP 切换为 $LanIP...\" -ForegroundColor Cyan",
    "                try {",
    "                    $remoteCmd = \"uci set network.lan.ipaddr='$LanIP'; uci commit network; (/etc/init.d/network reload >/dev/null 2>&1 &)\"",
    "                    & $sshCmd.Source -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o ConnectTimeout=5 -o BatchMode=yes \"root@$DefaultImageIP\" $remoteCmd 2>$null",
    "                    Start-Sleep -Seconds 5",
    "                    if (Wait-ClashForgeApi -TargetIp $LanIP -MaxWaitSec 30) {",
    "                        $switched = $true",
    "                        $apiReady = $true",
    "                        $activeTargetIP = $LanIP",
    "                        Write-OK \"OpenWrt LAN IP 已自动切换为 $LanIP\"",
    "                    }",
    "                } catch { }",
    "            }",
    "            if (-not $switched) {",
    "                Write-Warn \"未能通过免密 SSH 自动修改 LAN IP，继续使用默认地址 $DefaultImageIP 完成初始化。\"",
    "                Write-Host \"  稍后可访问 LuCI (http://$DefaultImageIP) 或 SSH 执行：\" -ForegroundColor DarkGray",
    "                Write-Host \"    uci set network.lan.ipaddr='$LanIP' && uci commit network && /etc/init.d/network reload\" -ForegroundColor DarkGray",
    "                $activeTargetIP = $DefaultImageIP",
    "                $apiReady = $true",
    "            }",
    "        }",
    "    }",
    "    if ($needTempDefaultIp -and $activeTargetIP -eq $LanIP) {",
    "        Remove-NetIPAddress -InterfaceIndex $lanAdapterIdx -IPAddress '192.168.77.250' -Confirm:$false -ErrorAction SilentlyContinue",
    "    }",
    "}",
    "",
    "if (-not $apiReady) {",
    "    Write-Fail \"在 180 秒内未能连接到 http://${activeTargetIP}:7777/healthz。\"",
    "    Write-Host '  排查建议：' -ForegroundColor Yellow",
    "    Write-Host \"    1. 在 Hyper-V 管理器中右键 '$VMName' -> 连接，查看 OpenWrt 控制台启动日志；\" -ForegroundColor White",
    "    Write-Host \"    2. 在控制台执行 'ip addr show br-lan' 与 '/etc/init.d/clashforge status'；\" -ForegroundColor White",
    "    Write-Host \"    3. 确认宿主机网卡 vEthernet ($LanSwitchName) 的 IP 为 ${HostLanIP}/24。\" -ForegroundColor White",
    "    exit 1",
    "}",
    "",
    "# ── Step 6: 自动导入订阅并启动透明代理 ──────────────────────────────────────",
    "$baseUrl = 'http://' + $activeTargetIP + ':7777'",
    "$proxyStarted = $false",
    "if ($SubscriptionURL -eq '') {",
    "    Write-Step '6/6 跳过自动订阅导入（未填写订阅地址）'",
    "    Write-OK '空路由器已启动就绪，你可直接在 Web UI 中导入订阅或节点。'",
    "} else {",
    "    Write-Step \"6/6 通过本机局域网 API 导入订阅并启动 $ProxyMode 透明代理\"",
    "    try {",
    "        Write-Host '  -> POST /api/v1/subscriptions' -ForegroundColor DarkGray",
    "        $subRes = Invoke-CFJson -BaseUrl $baseUrl -Method 'POST' -Path '/api/v1/subscriptions' -Body @{",
    "            name    = 'HyperV-Lab'",
    "            type    = 'url'",
    "            url     = $SubscriptionURL",
    "            enabled = $true",
    "        }",
    "        $subId = [string]$subRes.id",
    "        if ($subId -eq '') { throw '后端未返回有效的订阅 ID' }",
    "        Write-OK \"订阅已添加 (id=$subId)\"",
    "",
    "        Write-Host \"  -> POST /api/v1/subscriptions/$subId/sync-update（拉取节点中...）\" -ForegroundColor DarkGray",
    "        Invoke-CFJson -BaseUrl $baseUrl -Method 'POST' -Path \"/api/v1/subscriptions/$subId/sync-update\" -TimeoutSec 60 | Out-Null",
    "        $nodeCountMsg = ''",
    "        try {",
    "            $nodesData = Invoke-CFJson -BaseUrl $baseUrl -Method 'GET' -Path \"/api/v1/subscriptions/$subId/nodes\"",
    "            if ($nodesData -and $nodesData.nodes) {",
    "                $nodeCountMsg = \"（共 $($nodesData.nodes.Count) 个节点）\"",
    "            }",
    "        } catch { }",
    "        Write-OK \"订阅节点拉取完成${nodeCountMsg}\"",
    "",
    "        Write-Host \"  -> POST /api/v1/core/apply（启动 mihomo + $ProxyMode 透明代理 + DNS 接管）\" -ForegroundColor DarkGray",
    "        $applyPayload = @{",
    "            source = @{",
    "                type     = 'sub_id'",
    "                sub_id   = $subId",
    "                sub_name = 'HyperV-Lab'",
    "                sync     = $false",
    "            }",
    "            dns = @{",
    "                enable         = $true",
    "                mode           = 'fake-ip'",
    "                strategy       = 'split'",
    "                dnsmasq_mode   = 'upstream'",
    "                apply_on_start = $true",
    "                ipv6           = $false",
    "            }",
    "            network = @{",
    "                mode             = $ProxyMode",
    "                firewall_backend = 'auto'",
    "                bypass_lan       = $true",
    "                bypass_china     = $true",
    "                apply_on_start   = $true",
    "                ipv6             = $false",
    "                wan_interface    = 'eth0'",
    "            }",
    "        }",
    "        $done = Invoke-CFApplySSE -BaseUrl $baseUrl -Body $applyPayload -TimeoutSec 180",
    "        if ($done -and $done.success) {",
    "            $proxyStarted = $true",
    "            Write-OK \"ClashForge $ProxyMode 透明代理已接管 LAN ($activeTargetIP/24)！\"",
    "        } else {",
    "            $errDetail = if ($done -and $done.error) { [string]$done.error } else { '未收到成功完成事件' }",
    "            Write-Warn \"自动启动返回异常：$errDetail（请打开 Web UI 查看日志并手动重试）\"",
    "        }",
    "    } catch {",
    "        Write-Warn \"自动导入或启动失败：$($_.Exception.Message)\"",
    "        Write-Host \"  你可以直接打开 $baseUrl 手动完成向导。\" -ForegroundColor DarkGray",
    "    }",
    "}",
    "",
    "# ── 完成汇总与 Cage OS 接入指引 ──────────────────────────────────────────────",
    "Write-Host ''",
    "Write-Host '======================================================================' -ForegroundColor Green",
    "if ($proxyStarted) {",
    "    Write-Host '  部署成功！ClashForge Hyper-V 虚拟路由器正在运行且已接管 LAN 透明代理' -ForegroundColor Green",
    "} else {",
    "    Write-Host '  部署完成！ClashForge Hyper-V 虚拟路由器已启动' -ForegroundColor Yellow",
    "}",
    "Write-Host '======================================================================' -ForegroundColor Green",
    "Write-Host \"  ClashForge Web UI : http://${activeTargetIP}:7777\" -ForegroundColor Cyan",
    "Write-Host \"  OpenWrt LuCI      : http://${activeTargetIP}\" -ForegroundColor White",
    "# 实际监听端口由 ClashForge 启动时选定（7890 系列被占用时才改用 17890 系列），以路由器返回为准",
    "$ports = $null",
    "try { $ports = (Invoke-CFJson -BaseUrl $baseUrl -Method 'GET' -Path '/api/v1/config' -TimeoutSec 10).ports } catch { }",
    "if ($ports) {",
    "    Write-Host \"  代理端口          : HTTP ${activeTargetIP}:$($ports.http) | SOCKS5 ${activeTargetIP}:$($ports.socks) | Mixed ${activeTargetIP}:$($ports.mixed)\" -ForegroundColor White",
    "} else {",
    "    Write-Host \"  代理端口          : 请在 http://${activeTargetIP}:7777 的设置页查看\" -ForegroundColor White",
    "}",
    "Write-Host \"  宿主机状态        : vEthernet ($LanSwitchName) = ${HostLanIP}/24（无默认网关，家中主路由零影响）\" -ForegroundColor Green",
    "Write-Host ''",
    "Write-Host '  [下一步：接入 Ubuntu Cage OS 虚拟机并开启 1:1 Cage 严格隔离模式]' -ForegroundColor Magenta",
    "Write-Host \"    1. 在 Hyper-V 管理器中，将你的 Ubuntu Cage OS 虚拟机网络适配器连接到 '$LanSwitchName'。\" -ForegroundColor White",
    "Write-Host \"    2. Ubuntu 启动后将自动通过 DHCP 获取 ${LanSubnetPrefix}.100-200（默认网关 ${activeTargetIP}）。\" -ForegroundColor White",
    "Write-Host \"    3. 打开 http://${activeTargetIP}:7777 -> 进入「订阅定制 -> 发布新订阅」第 2 步：\" -ForegroundColor White",
    "Write-Host '       在「AI Agent 虚拟机严格隔离（Cage 模式）」区块点击「扫描设备」，' -ForegroundColor White",
    "Write-Host '       勾选该 Ubuntu 虚拟机（Hyper-V OUI 00:15:5d 自动标注），绑定单一出口节点并应用！' -ForegroundColor White",
    "Write-Host '======================================================================' -ForegroundColor DarkGray",
    "",
    "if (-not $SkipBrowserPrompt) {",
    "    Write-Host ''",
    "    Read-Host \"按回车键在浏览器打开 http://${activeTargetIP}:7777（或按 Ctrl+C 退出）\" | Out-Null",
    "    try { Start-Process \"http://${activeTargetIP}:7777\" } catch { }",
    "}",
    ""
  ];

  return toCrlf(lines.join("\n"));
}
