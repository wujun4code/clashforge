import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

import {
  DEFAULT_HYPERV_CONFIG,
  computeHostStaticIP,
  escapePsSingleQuoted,
  generateLauncherBat,
  generateStartPs1,
  isCommonHomeRouterIP,
  validateHyperVConfig,
  withUtf8Bom
} from "../docs/.vitepress/hyperv/generator.ts";

test("computeHostStaticIP avoids colliding with router IP and stays on same /24", () => {
  assert.equal(computeHostStaticIP("192.168.77.1"), "192.168.77.2");
  assert.equal(computeHostStaticIP("192.168.77.2"), "192.168.77.3");
  assert.equal(computeHostStaticIP("10.77.0.1"), "10.77.0.2");
});

test("validateHyperVConfig flags common home router IPs and invalid inputs", () => {
  const okDefault = validateHyperVConfig(DEFAULT_HYPERV_CONFIG);
  assert.equal(okDefault.valid, true);
  assert.equal(okDefault.errors.length, 0);
  assert.equal(okDefault.hostStaticIp, "192.168.77.2");

  const homeWarn = validateHyperVConfig({
    ...DEFAULT_HYPERV_CONFIG,
    lanIp: "192.168.10.1"
  });
  assert.equal(homeWarn.valid, true);
  assert.equal(isCommonHomeRouterIP("192.168.10.1"), true);
  assert.ok(homeWarn.warnings.some((w) => w.includes("192.168.10.1")));

  const badSub = validateHyperVConfig({
    ...DEFAULT_HYPERV_CONFIG,
    subscriptionUrl: "ftp://invalid.example/sub"
  });
  assert.equal(badSub.valid, false);
  assert.ok(badSub.errors.some((e) => e.includes("http://")));

  const badIp = validateHyperVConfig({
    ...DEFAULT_HYPERV_CONFIG,
    lanIp: "192.168.77.255"
  });
  assert.equal(badIp.valid, false);
});

test("escapePsSingleQuoted neutralizes single quotes and strips line breaks", () => {
  const raw = "https://sub.example.com/api?token=a'b$c`d%e&x=1\r\nmalicious";
  const escaped = escapePsSingleQuoted(raw);
  assert.equal(escaped, "https://sub.example.com/api?token=a''b$c`d%e&x=1malicious");
  assert.equal(/[\r\n]/.test(escaped), false);
});

test("generateStartPs1 emits CRLF, PS5.1-safe syntax, real API paths, and safe static host IP", () => {
  const ps1 = generateStartPs1({
    ...DEFAULT_HYPERV_CONFIG,
    subscriptionUrl: "https://provider.example/sub?token=sec'ret&flag=1&x=$foo",
    proxyMode: "tproxy"
  });

  // Must use CRLF line endings
  assert.ok(ps1.includes("\r\n"));
  assert.equal(/(?<!\r)\n/.test(ps1), false, "all newlines must be CRLF");

  // Must include UTF-8 BOM via helper
  const bomWrapped = withUtf8Bom(ps1);
  assert.equal(bomWrapped.charCodeAt(0), 0xfeff);

  // Must NOT contain PowerShell 7+ only null-coalescing / null-conditional operators
  assert.equal(ps1.includes("??"), false, "must not use PS7 ?? operator");
  assert.equal(ps1.includes("?."), false, "must not use PS7 ?. operator");

  // Must configure host static IP WITHOUT -DefaultGateway on any executable line
  assert.ok(ps1.includes("New-NetIPAddress -InterfaceIndex $idx -IPAddress $StaticIp -PrefixLength 24"));
  const executableLines = ps1
    .split("\r\n")
    .filter((line) => !line.trimStart().startsWith("#"))
    .join("\r\n");
  assert.equal(executableLines.includes("-DefaultGateway"), false, "host LAN adapter must never set a default gateway");
  assert.ok(ps1.includes("Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -Dhcp Disabled"));
  assert.ok(ps1.includes("Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses"));

  // Must create Gen 1 VM with strict NIC order: WAN-eth0 before LAN-eth1
  assert.ok(ps1.includes("New-VM -Name $VMName -Generation 1"));
  const wanIdx = ps1.indexOf("Add-VMNetworkAdapter -VMName $VMName -SwitchName $wanSwitch.Name -Name 'WAN-eth0'");
  const lanIdx = ps1.indexOf("Add-VMNetworkAdapter -VMName $VMName -SwitchName $LanSwitchName -Name 'LAN-eth1'");
  assert.ok(wanIdx > 0 && lanIdx > wanIdx, "WAN-eth0 must be attached strictly before LAN-eth1");

  // Must call the exact ClashForge API endpoints and JSON schema
  assert.ok(ps1.includes("'/api/v1/subscriptions'"));
  assert.ok(ps1.includes('"/api/v1/subscriptions/$subId/sync-update"'));
  assert.ok(ps1.includes("'/api/v1/core/apply'"));
  assert.ok(ps1.includes("type     = 'sub_id'"));
  assert.ok(ps1.includes("wan_interface    = 'eth0'"));
  assert.ok(ps1.includes("mode             = $ProxyMode"));

  // Escaped subscription URL appears verbatim inside single quotes
  assert.ok(ps1.includes("$SubscriptionURL  = 'https://provider.example/sub?token=sec''ret&flag=1&x=$foo'"));
});

test("Wait-ClashForgeApi bounds every probe so a booting router cannot eat the wait budget", () => {
  const ps1 = generateStartPs1(DEFAULT_HYPERV_CONFIG);
  const body = (name) => {
    const start = ps1.indexOf(`function ${name}(`);
    assert.ok(start >= 0, `${name} must exist`);
    return ps1.slice(start, ps1.indexOf("\r\n}\r\n", start));
  };

  const tcp = body("Test-TcpPort");
  assert.ok(tcp.includes("[int]$TimeoutMs = 1500"));
  assert.ok(tcp.includes("$client.BeginConnect($TargetIp, $Port, $null, $null)"));
  assert.ok(tcp.includes("AsyncWaitHandle.WaitOne($TimeoutMs, $false)"));

  const health = body("Test-ClashForgeHealth");
  assert.ok(health.includes("curl.exe") && health.includes("--max-time 3"));

  // HTTP is only attempted once the port accepts connections
  const wait = body("Wait-ClashForgeApi");
  assert.ok(wait.includes("[int]$MaxWaitSec = 180"));
  assert.ok(wait.includes("(Test-TcpPort -TargetIp $TargetIp -Port 7777) -and (Test-ClashForgeHealth"));
  assert.equal(wait.includes("Invoke-WebRequest"), false);

  assert.ok(ps1.includes("Wait-ClashForgeApi -TargetIp $LanIP -MaxWaitSec 180"));
  assert.equal(/120 秒|MaxWaitSec 1[12]0/.test(ps1), false);
});

test("summary banner reports the router's own ports instead of hardcoded ones", () => {
  const ps1 = generateStartPs1(DEFAULT_HYPERV_CONFIG);
  assert.ok(ps1.includes("-Path '/api/v1/config' -TimeoutSec 10).ports"));
  assert.ok(ps1.includes("HTTP ${activeTargetIP}:$($ports.http) | SOCKS5 ${activeTargetIP}:$($ports.socks) | Mixed ${activeTargetIP}:$($ports.mixed)"));
  assert.equal(/:1789[013]/.test(ps1), false);
});

test("generateStartPs1 supports subscription redaction for UI preview", () => {
  const secret = "https://secret-provider.example/sub?token=topsecret123";
  const redacted = generateStartPs1(
    { ...DEFAULT_HYPERV_CONFIG, subscriptionUrl: secret },
    { redactSubscription: true }
  );
  assert.equal(redacted.includes("topsecret123"), false);
  assert.ok(redacted.includes("0 字节上传"));
});

test("generateLauncherBat uses CRLF, no BOM, and safe UAC elevation", () => {
  const bat = generateLauncherBat("Start-ClashForge-HyperV.ps1");
  assert.notEqual(bat.charCodeAt(0), 0xfeff, ".bat must not start with UTF-8 BOM");
  assert.ok(bat.includes("\r\n"));
  assert.equal(/(?<!\r)\n/.test(bat), false);
  assert.ok(bat.includes("Start-ClashForge-HyperV.ps1"));
  assert.ok(bat.includes("-Verb RunAs"));
  assert.ok(bat.includes("$env:SCRIPT_PATH"));
});

test("Windows PowerShell 5.1 AST parser accepts all generated PS1 variants with zero errors", (t) => {
  if (process.platform !== "win32") {
    t.skip("Windows PowerShell 5.1 AST verification only runs on Windows");
    return;
  }

  const variants = [
    { name: "default-empty-sub", cfg: DEFAULT_HYPERV_CONFIG },
    {
      name: "special-chars-sub-tproxy",
      cfg: {
        ...DEFAULT_HYPERV_CONFIG,
        subscriptionUrl: "https://sub.example.com/v1?token=a'b$c`d%20&a=1&b=(2)#frag",
        proxyMode: "tproxy"
      }
    },
    {
      name: "custom-lan-tun",
      cfg: {
        subscriptionUrl: "https://example.org/clash.yaml",
        lanIp: "192.168.88.1",
        lanSwitchName: "Lab-LAN-01",
        vmName: "CF-Router-Test",
        cpuCount: 4,
        memoryMB: 2048,
        proxyMode: "tun",
        release: {
          openwrtVersion: "24.10.8",
          vhdxName: "clashforge-openwrt-24.10.8-hyperv.vhdx",
          sha256: "a".repeat(64),
          githubVhdxUrl: "https://github.com/wujun4code/clashforge/releases/download/hyperv-router-latest/clashforge-openwrt-24.10.8-hyperv.vhdx",
          r2VhdxUrl: "https://dl.wei1xuan.com/clashforge-openwrt-24.10.8-hyperv.vhdx"
        }
      }
    }
  ];

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "cf-hyperv-ast-"));
  try {
    for (const v of variants) {
      const file = path.join(tmpDir, `${v.name}.ps1`);
      fs.writeFileSync(file, withUtf8Bom(generateStartPs1(v.cfg)), "utf8");

      const checker = `
        $errors = $null
        $tokens = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($env:CF_PS1_FILE, [ref]$tokens, [ref]$errors)
        if ($errors -and $errors.Count -gt 0) {
          $errors | ForEach-Object { Write-Error ($_.Extent.StartLineNumber.ToString() + ': ' + $_.Message) }
          exit 2
        }
        Write-Output ('OK:' + $tokens.Count)
      `;
      const out = execFileSync(
        "powershell.exe",
        ["-NoLogo", "-NoProfile", "-Command", checker],
        {
          env: { ...process.env, CF_PS1_FILE: file },
          encoding: "utf8"
        }
      ).trim();
      assert.match(out, /^OK:\d+$/, `PowerShell 5.1 AST failed for ${v.name}: ${out}`);
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
