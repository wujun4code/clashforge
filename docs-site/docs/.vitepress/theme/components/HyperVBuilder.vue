<script setup lang="ts">
import { computed, onMounted, reactive, ref } from "vue";
import {
  DEFAULT_HYPERV_CONFIG,
  FALLBACK_RELEASE_URLS,
  generateLauncherBat,
  generateStartPs1,
  type HyperVConfig,
  type HyperVReleaseInfo,
  validateHyperVConfig,
  withUtf8Bom
} from "../../hyperv/generator";

const form = reactive<HyperVConfig>({
  ...DEFAULT_HYPERV_CONFIG
});

const showSubUrl = ref(false);
const showPreview = ref(false);
const previewRevealSub = ref(false);
const copiedSha = ref(false);
const copiedPreview = ref(false);
const downloadFeedback = ref("");

const loadingRelease = ref(true);
const releaseError = ref("");
const releaseSources = reactive({
  githubOk: false,
  r2Ok: false
});

const release = reactive<HyperVReleaseInfo>({
  openwrtVersion: "24.10.8",
  clashforgeVersion: "latest",
  clashforgeCommit: "",
  vhdxName: "clashforge-openwrt-24.10.8-hyperv.vhdx",
  sizeBytes: 0,
  sha256: "",
  githubVhdxUrl: "",
  githubSha256Url: "",
  r2VhdxUrl: "",
  r2Sha256Url: "",
  builtAt: "",
  includedPackages: [
    "kmod-nft-tproxy",
    "kmod-nft-socket",
    "kmod-tun",
    "kmod-nft-nat",
    "ip-full",
    "ca-bundle",
    "curl",
    "nftables",
    "luci"
  ]
});

const validation = computed(() => validateHyperVConfig(form));

const effectiveConfig = computed<HyperVConfig>(() => ({
  ...form,
  release: {
    openwrtVersion: release.openwrtVersion,
    clashforgeVersion: release.clashforgeVersion,
    clashforgeCommit: release.clashforgeCommit,
    vhdxName: release.vhdxName,
    sizeBytes: release.sizeBytes,
    sha256: release.sha256,
    githubVhdxUrl: release.githubVhdxUrl,
    githubSha256Url: release.githubSha256Url,
    r2VhdxUrl: release.r2VhdxUrl,
    r2Sha256Url: release.r2Sha256Url,
    builtAt: release.builtAt,
    includedPackages: release.includedPackages
  }
}));

const previewScript = computed(() =>
  generateStartPs1(effectiveConfig.value, {
    redactSubscription: !previewRevealSub.value
  })
);

const formattedSize = computed(() => {
  if (!release.sizeBytes || release.sizeBytes <= 0) return "约 80–120 MB";
  return `${(release.sizeBytes / (1024 * 1024)).toFixed(1)} MB`;
});

const formattedBuiltAt = computed(() => {
  if (!release.builtAt) return "等待同步";
  try {
    return new Date(release.builtAt).toLocaleString("zh-CN", {
      hour12: false
    });
  } catch {
    return release.builtAt;
  }
});

async function fetchJsonWithTimeout(url: string, timeoutMs = 8000): Promise<any> {
  const controller = new AbortController();
  const timer = window.setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      signal: controller.signal,
      headers: { Accept: "application/json" }
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return await res.json();
  } finally {
    window.clearTimeout(timer);
  }
}

async function loadReleaseMetadata() {
  loadingRelease.value = true;
  releaseError.value = "";

  const [ghResult, r2Result] = await Promise.allSettled([
    fetchJsonWithTimeout(FALLBACK_RELEASE_URLS.githubApi, 9000),
    fetchJsonWithTimeout(FALLBACK_RELEASE_URLS.r2Manifest, 9000)
  ]);

  if (r2Result.status === "fulfilled" && r2Result.value) {
    const r2 = r2Result.value;
    releaseSources.r2Ok = true;
    if (r2.openwrt_version) release.openwrtVersion = String(r2.openwrt_version);
    if (r2.clashforge_version) release.clashforgeVersion = String(r2.clashforge_version);
    if (r2.clashforge_commit) release.clashforgeCommit = String(r2.clashforge_commit).slice(0, 7);
    if (r2.vhdx) release.vhdxName = String(r2.vhdx);
    if (typeof r2.size_bytes === "number" && r2.size_bytes > 0) release.sizeBytes = r2.size_bytes;
    if (r2.sha256) release.sha256 = String(r2.sha256);
    if (r2.r2_vhdx_url || r2.vhdx_url) release.r2VhdxUrl = String(r2.r2_vhdx_url || r2.vhdx_url);
    if (r2.r2_sha256_url || r2.sha256_url) release.r2Sha256Url = String(r2.r2_sha256_url || r2.sha256_url);
    if (r2.github_vhdx_url) release.githubVhdxUrl = String(r2.github_vhdx_url);
    if (r2.github_sha256_url) release.githubSha256Url = String(r2.github_sha256_url);
    if (r2.built_at) release.builtAt = String(r2.built_at);
    if (Array.isArray(r2.included_packages) && r2.included_packages.length > 0) {
      release.includedPackages = r2.included_packages.map(String);
    }
  }

  if (ghResult.status === "fulfilled" && ghResult.value) {
    const gh = ghResult.value;
    releaseSources.githubOk = true;
    const assets: any[] = Array.isArray(gh.assets) ? gh.assets : [];
    const vhdxAsset = assets.find((a) => typeof a?.name === "string" && a.name.endsWith(".vhdx"));
    const shaAsset = assets.find((a) => typeof a?.name === "string" && a.name.endsWith(".vhdx.sha256"));
    const manifestAsset = assets.find((a) => a?.name === "hyperv-latest.json");

    if (vhdxAsset) {
      release.vhdxName = String(vhdxAsset.name);
      release.githubVhdxUrl = String(vhdxAsset.browser_download_url || "");
      if (typeof vhdxAsset.size === "number" && vhdxAsset.size > 0) {
        release.sizeBytes = vhdxAsset.size;
      }
      const verMatch = /clashforge-openwrt-([0-9.]+)-hyperv\.vhdx/i.exec(release.vhdxName);
      if (verMatch) {
        release.openwrtVersion = verMatch[1];
      }
    }
    if (shaAsset) {
      release.githubSha256Url = String(shaAsset.browser_download_url || "");
    }
    if (gh.published_at && !release.builtAt) {
      release.builtAt = String(gh.published_at);
    }
    if (typeof gh.body === "string") {
      const shaMatch = /SHA256\**[：:]\s*`?([a-fA-F0-9]{64})`?/i.exec(gh.body);
      if (shaMatch && !release.sha256) {
        release.sha256 = shaMatch[1].toLowerCase();
      }
      const cfMatch = /ClashForge 版本\**[：:]\s*`?([^`\s（(]+)`?/i.exec(gh.body);
      if (cfMatch) {
        release.clashforgeVersion = cfMatch[1];
      }
      const commitMatch = /提交\s*`?([a-fA-F0-9]{7,40})`?/i.exec(gh.body);
      if (commitMatch) {
        release.clashforgeCommit = commitMatch[1].slice(0, 7);
      }
      const r2Match = /https:\/\/dl\.wei1xuan\.com\/[^\s)]+\.vhdx/i.exec(gh.body);
      if (r2Match && !release.r2VhdxUrl) {
        release.r2VhdxUrl = r2Match[0];
        release.r2Sha256Url = `${r2Match[0]}.sha256`;
      }
    }
    if (manifestAsset && !release.sha256) {
      // GitHub asset browser_download_url redirects across domains; metadata above already parses body reliably.
      if (!release.clashforgeCommit && typeof gh.target_commitish === "string" && /^[a-f0-9]{7,40}$/i.test(gh.target_commitish)) {
        release.clashforgeCommit = gh.target_commitish.slice(0, 7);
      }
    }
  }

  if (!releaseSources.githubOk && !releaseSources.r2Ok) {
    releaseError.value =
      "实时读取 GitHub Releases 与 R2 清单失败（可能是网络受限或镜像仍在首次构建中）。你仍可前往 GitHub Release 页面手动下载，或先本地生成一键启动脚本。";
  }

  loadingRelease.value = false;
}

function triggerDownload(filename: string, content: string, mime = "text/plain;charset=utf-8") {
  const blob = new Blob([content], { type: mime });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function downloadPs1() {
  if (!validation.value.valid) return;
  const content = withUtf8Bom(generateStartPs1(effectiveConfig.value));
  triggerDownload("Start-ClashForge-HyperV.ps1", content);
  downloadFeedback.value = "已本地生成并下载 Start-ClashForge-HyperV.ps1（UTF-8 BOM + CRLF，0 字节上传）";
}

function downloadBat() {
  if (!validation.value.valid) return;
  const content = generateLauncherBat("Start-ClashForge-HyperV.ps1");
  triggerDownload("一键启动ClashForge路由器.bat", content);
  downloadFeedback.value = "已下载 一键启动ClashForge路由器.bat（与 .ps1 放在同一目录，双击即可 UAC 提权运行）";
}

function downloadBoth() {
  if (!validation.value.valid) return;
  downloadPs1();
  window.setTimeout(() => {
    downloadBat();
    downloadFeedback.value =
      "已下载完整启动包（Start-ClashForge-HyperV.ps1 + 一键启动ClashForge路由器.bat），放入与 .vhdx 相同的文件夹即可双击启动！";
  }, 220);
}

async function copyText(text: string, target: "sha" | "preview") {
  if (!text) return;
  try {
    await navigator.clipboard.writeText(text);
    if (target === "sha") {
      copiedSha.value = true;
      window.setTimeout(() => (copiedSha.value = false), 1800);
    } else {
      copiedPreview.value = true;
      window.setTimeout(() => (copiedPreview.value = false), 1800);
    }
  } catch {
    // ignore clipboard failures on insecure origins
  }
}

onMounted(() => {
  loadReleaseMetadata();
});
</script>

<template>
  <div class="hv-studio">
    <!-- Hero Header -->
    <section class="hv-hero">
      <div class="hv-badge-row">
        <span class="hv-pill hv-pill-teal">Hyper-V 本地虚拟路由器实验室</span>
        <span class="hv-pill hv-pill-purple">内置 PR #209 Claude Cage 1:1 隔离模式</span>
        <span class="hv-pill hv-pill-emerald">零风险：不动家里主路由</span>
      </div>
      <h1 class="hv-title">ClashForge Hyper-V 虚拟路由器定制器</h1>
      <p class="hv-subtitle">
        在 Windows 本机 Hyper-V 中 2 分钟拉起一台完整 OpenWrt + ClashForge 虚拟软路由，专用于测试透明代理与
        <strong>Ubuntu Cage OS</strong> 严格隔离联动。宿主机网卡自动锁定无网关静态 IP，绝不抢占家中主路由网络。
      </p>

      <div class="hv-security-banner">
        <span class="hv-sec-icon">🔒</span>
        <div>
          <strong>本地离线安全承诺（方案 ①）：</strong>
          你的订阅地址（含私密 Token）<strong>100% 留在当前浏览器内存中</strong>，仅写入你本地下载的
          <code>Start-ClashForge-HyperV.ps1</code>，<strong>0 字节上传</strong>至 GitHub Actions 或任何后端服务器。
        </div>
      </div>
    </section>

    <!-- Main 2-column Grid -->
    <div class="hv-grid">
      <!-- Track A: Base Image Download -->
      <section class="hv-card hv-card-track-a">
        <div class="hv-card-head">
          <div>
            <span class="hv-step-tag">轨道 A</span>
            <h2>最新 OpenWrt + ClashForge 底座镜像</h2>
          </div>
          <button type="button" class="hv-btn-ghost" :disabled="loadingRelease" @click="loadReleaseMetadata">
            {{ loadingRelease ? "刷新中..." : "刷新元数据" }}
          </button>
        </div>

        <p class="hv-desc">
          官方 OpenWrt x86_64 <code>ImageBuilder</code> 构建（Generation 1 / MBR），已预装完整透明代理 / TUN / Cage
          <code>nftables</code> 内核模块与最新嵌入式 Web UI，开机即用。
        </p>

        <div v-if="releaseError" class="hv-alert hv-alert-warn">
          {{ releaseError }}
        </div>

        <div class="hv-meta-grid">
          <div class="hv-meta-item">
            <span class="hv-meta-label">OpenWrt 版本</span>
            <strong class="hv-meta-val">{{ release.openwrtVersion }}</strong>
          </div>
          <div class="hv-meta-item">
            <span class="hv-meta-label">ClashForge 提交</span>
            <strong class="hv-meta-val">
              {{ release.clashforgeVersion }}
              <span v-if="release.clashforgeCommit" class="hv-mono-dim">({{ release.clashforgeCommit }})</span>
            </strong>
          </div>
          <div class="hv-meta-item">
            <span class="hv-meta-label">镜像体积</span>
            <strong class="hv-meta-val">{{ formattedSize }}</strong>
          </div>
          <div class="hv-meta-item">
            <span class="hv-meta-label">构建时间</span>
            <strong class="hv-meta-val hv-meta-small">{{ formattedBuiltAt }}</strong>
          </div>
        </div>

        <div class="hv-file-box">
          <div class="hv-file-row">
            <span class="hv-meta-label">文件名</span>
            <code class="hv-code-inline">{{ release.vhdxName }}</code>
          </div>
          <div class="hv-file-row">
            <span class="hv-meta-label">SHA256</span>
            <div class="hv-sha-wrap">
              <code class="hv-code-inline hv-sha">{{ release.sha256 || "请下载 .sha256 校验文件查看" }}</code>
              <button
                v-if="release.sha256"
                type="button"
                class="hv-btn-mini"
                @click="copyText(release.sha256, 'sha')"
              >
                {{ copiedSha ? "已复制" : "复制" }}
              </button>
            </div>
          </div>
        </div>

        <div class="hv-pkg-chips">
          <span v-for="pkg in release.includedPackages" :key="pkg" class="hv-chip">{{ pkg }}</span>
        </div>

        <div class="hv-dl-actions">
          <a
            :href="release.githubVhdxUrl || FALLBACK_RELEASE_URLS.githubReleasePage"
            target="_blank"
            rel="noopener"
            class="hv-btn hv-btn-primary"
          >
            GitHub 直链下载 .vhdx
          </a>
          <a
            v-if="release.r2VhdxUrl"
            :href="release.r2VhdxUrl"
            target="_blank"
            rel="noopener"
            class="hv-btn hv-btn-secondary"
          >
            国内高速镜像 (dl.wei1xuan.com)
          </a>
          <a
            v-else
            :href="FALLBACK_RELEASE_URLS.r2Manifest"
            target="_blank"
            rel="noopener"
            class="hv-btn hv-btn-secondary"
          >
            查看 R2 镜像清单
          </a>
        </div>

        <div class="hv-sub-links">
          <a
            v-if="release.githubSha256Url"
            :href="release.githubSha256Url"
            target="_blank"
            rel="noopener"
          >
            下载 GitHub .sha256
          </a>
          <a
            v-if="release.r2Sha256Url"
            :href="release.r2Sha256Url"
            target="_blank"
            rel="noopener"
          >
            下载 R2 .sha256
          </a>
          <a :href="FALLBACK_RELEASE_URLS.githubReleasePage" target="_blank" rel="noopener">
            查看 hyperv-router-latest Release 详情 ↗
          </a>
        </div>
      </section>

      <!-- Track B: Configuration & Instant Local Generator -->
      <section class="hv-card hv-card-track-b">
        <div class="hv-card-head">
          <div>
            <span class="hv-step-tag hv-step-tag-purple">轨道 B</span>
            <h2>0.1 秒本地生成一键启动包</h2>
          </div>
          <span class="hv-status-dot" :class="validation.valid ? 'ok' : 'err'">
            {{ validation.valid ? "配置就绪" : "请修正表单" }}
          </span>
        </div>

        <div class="hv-form">
          <!-- Subscription URL -->
          <div class="hv-field">
            <div class="hv-label-row">
              <label for="hv-sub">订阅地址（Subscription URL，可选）</label>
              <span class="hv-local-badge">仅本地写入脚本 · 0 字节上传</span>
            </div>
            <div class="hv-input-with-btn">
              <input
                id="hv-sub"
                v-model="form.subscriptionUrl"
                :type="showSubUrl ? 'text' : 'password'"
                autocomplete="off"
                spellcheck="false"
                placeholder="https://your-provider.example/sub?token=...（留空则仅启动空路由器）"
              />
              <button type="button" class="hv-btn-mini" @click="showSubUrl = !showSubUrl">
                {{ showSubUrl ? "隐藏" : "显示" }}
              </button>
            </div>
            <p class="hv-hint">
              填入 Clash / Mihomo 订阅链接后，启动脚本将在本机局域网调用 ClashForge API 自动添加订阅、拉取节点并启用透明代理；留空则仅启动空路由器。
            </p>
          </div>

          <!-- LAN IP + Switch -->
          <div class="hv-row-2">
            <div class="hv-field">
              <label for="hv-lanip">虚拟路由器 LAN IP</label>
              <input id="hv-lanip" v-model="form.lanIp" type="text" placeholder="192.168.77.1" />
              <p class="hv-hint">
                默认 <code>192.168.77.1</code> 以避开常见主路由 <code>192.168.10.1</code> / <code>192.168.1.1</code>。
                宿主机虚拟网卡将自动设为静态 <code>{{ validation.hostStaticIp }}/24</code>（无默认网关/无 DNS）。
              </p>
            </div>
            <div class="hv-field">
              <label for="hv-switch">Hyper-V LAN 交换机名称（Internal）</label>
              <input id="hv-switch" v-model="form.lanSwitchName" type="text" placeholder="ClashForge-LAN" />
              <p class="hv-hint">
                下游 Ubuntu Cage OS 虚拟机接入此交换机，即可自动获发 <code>192.168.77.100–200</code> DHCP 地址。
              </p>
            </div>
          </div>

          <!-- VM Name + Proxy Mode -->
          <div class="hv-row-2">
            <div class="hv-field">
              <label for="hv-vmname">Hyper-V 虚拟机名称</label>
              <input id="hv-vmname" v-model="form.vmName" type="text" placeholder="ClashForge-Router" />
            </div>
            <div class="hv-field">
              <label for="hv-mode">透明代理接管模式</label>
              <select id="hv-mode" v-model="form.proxyMode">
                <option value="tproxy">tproxy（推荐 · 内核直通 + Cage 模式最稳）</option>
                <option value="tun">tun（虚拟网卡模式 · 需 kmod-tun，镜像已预装）</option>
              </select>
            </div>
          </div>

          <!-- CPU + Memory -->
          <div class="hv-row-2">
            <div class="hv-field">
              <label for="hv-cpu">vCPU 核心数</label>
              <select id="hv-cpu" v-model.number="form.cpuCount">
                <option :value="1">1 vCPU</option>
                <option :value="2">2 vCPU（推荐）</option>
                <option :value="4">4 vCPU</option>
              </select>
            </div>
            <div class="hv-field">
              <label for="hv-mem">内存分配</label>
              <select id="hv-mem" v-model.number="form.memoryMB">
                <option :value="512">512 MB</option>
                <option :value="1024">1024 MB（推荐，含 GeoData + Cage DNS Gate）</option>
                <option :value="2048">2048 MB</option>
              </select>
            </div>
          </div>

          <!-- Errors / Warnings -->
          <div v-if="validation.errors.length" class="hv-alert hv-alert-err">
            <ul>
              <li v-for="e in validation.errors" :key="e">{{ e }}</li>
            </ul>
          </div>
          <div v-if="validation.warnings.length" class="hv-alert hv-alert-warn">
            <ul>
              <li v-for="w in validation.warnings" :key="w">{{ w }}</li>
            </ul>
          </div>

          <!-- Download buttons -->
          <div class="hv-gen-actions">
            <button
              type="button"
              class="hv-btn hv-btn-accent"
              :disabled="!validation.valid"
              @click="downloadBoth"
            >
              一键下载全部启动包（.ps1 + .bat）
            </button>
            <button
              type="button"
              class="hv-btn hv-btn-secondary"
              :disabled="!validation.valid"
              @click="downloadPs1"
            >
              仅下载 Start-ClashForge-HyperV.ps1
            </button>
            <button
              type="button"
              class="hv-btn hv-btn-secondary"
              :disabled="!validation.valid"
              @click="downloadBat"
            >
              仅下载 一键启动ClashForge路由器.bat
            </button>
          </div>

          <p v-if="downloadFeedback" class="hv-feedback">{{ downloadFeedback }}</p>

          <!-- Script Audit Preview -->
          <div class="hv-preview-bar">
            <button type="button" class="hv-btn-ghost" @click="showPreview = !showPreview">
              {{ showPreview ? "收起脚本源码预览" : "展开审计生成的 PowerShell 脚本" }}
            </button>
            <div v-if="showPreview" class="hv-preview-tools">
              <label v-if="form.subscriptionUrl.trim()" class="hv-checkbox">
                <input v-model="previewRevealSub" type="checkbox" />
                <span>在预览中显示明文订阅 URL</span>
              </label>
              <button type="button" class="hv-btn-mini" @click="copyText(previewScript, 'preview')">
                {{ copiedPreview ? "已复制" : "复制脚本" }}
              </button>
            </div>
          </div>

          <pre v-if="showPreview" class="hv-code-preview"><code>{{ previewScript }}</code></pre>
        </div>
      </section>
    </div>

    <!-- Topology & Cage OS Lab Guide -->
    <section class="hv-card hv-guide-card">
      <h2>3 步跑通 Hyper-V 虚拟路由器 + Ubuntu Cage OS 隔离实验</h2>
      <div class="hv-steps-grid">
        <div class="hv-step-box">
          <div class="hv-step-num">01</div>
          <h3>放入同一目录并双击启动</h3>
          <p>
            把轨道 A 下载的 <code>clashforge-openwrt-*-hyperv.vhdx</code> 与轨道 B 生成的
            <code>Start-ClashForge-HyperV.ps1</code>、<code>一键启动ClashForge路由器.bat</code>
            放在同一个文件夹，双击 <code>.bat</code> 同意 UAC 提权即可（全自动创建 Gen1 VM、绑定网卡、设宿主机安全静态 IP、灌入订阅）。
          </p>
        </div>
        <div class="hv-step-box">
          <div class="hv-step-num">02</div>
          <h3>确认宿主机零影响 + 进入控制台</h3>
          <p>
            脚本将 Windows 宿主机 <code>vEthernet ({{ form.lanSwitchName || "ClashForge-LAN" }})</code> 锁定为静态
            <code>{{ validation.hostStaticIp }}/24</code>（无默认网关、无 DNS），家中主路由完全不受影响。
            浏览器访问 <code>http://{{ form.lanIp || "192.168.77.1" }}:7777</code> 即可管理虚拟路由器。
          </p>
        </div>
        <div class="hv-step-box">
          <div class="hv-step-num">03</div>
          <h3>接入 Ubuntu Cage OS 开启 1:1 隔离笼</h3>
          <p>
            在 Hyper-V 管理器中将 Ubuntu 24.04 Cage OS 虚拟机网卡挂到 <code>{{ form.lanSwitchName || "ClashForge-LAN" }}</code>。
            打开 Web UI → <strong>订阅定制 → 发布新订阅</strong> 第 2 步，在
            <strong>「AI Agent 虚拟机严格隔离（Cage 模式）」</strong> 点击扫描设备并勾选该 VM（自动识别 Hyper-V MAC <code>00:15:5d</code>），锁定单一节点并应用即可！
          </p>
        </div>
      </div>
    </section>
  </div>
</template>

<style scoped>
.hv-studio {
  max-width: 1240px;
  margin: 0 auto;
  padding: 28px 20px 72px;
  color: var(--vp-c-text-1);
}

.hv-hero {
  background:
    radial-gradient(circle at 12% 18%, rgba(20, 184, 166, 0.22), transparent 42%),
    radial-gradient(circle at 86% 12%, rgba(139, 92, 246, 0.22), transparent 42%),
    linear-gradient(150deg, #0b1426 0%, #101d34 56%, #0c172b 100%);
  border: 1px solid rgba(45, 212, 191, 0.24);
  border-radius: 24px;
  padding: 32px 32px 28px;
  color: #eef6ff;
  box-shadow: 0 24px 60px rgba(3, 10, 24, 0.32);
  margin-bottom: 24px;
}

.hv-badge-row {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  margin-bottom: 14px;
}

.hv-pill {
  font-size: 12px;
  font-weight: 600;
  padding: 4px 12px;
  border-radius: 999px;
  letter-spacing: 0.01em;
}

.hv-pill-teal {
  background: rgba(20, 184, 166, 0.18);
  border: 1px solid rgba(45, 212, 191, 0.45);
  color: #5eead4;
}

.hv-pill-purple {
  background: rgba(139, 92, 246, 0.2);
  border: 1px solid rgba(167, 139, 250, 0.45);
  color: #ddd6fe;
}

.hv-pill-emerald {
  background: rgba(16, 185, 129, 0.18);
  border: 1px solid rgba(52, 211, 153, 0.45);
  color: #6ee7b7;
}

.hv-title {
  margin: 0 0 10px;
  font-size: clamp(26px, 3.6vw, 38px);
  line-height: 1.2;
  font-weight: 700;
  letter-spacing: -0.025em;
  background: linear-gradient(120deg, #f8fafc 0%, #5eead4 55%, #c4b5fd 100%);
  -webkit-background-clip: text;
  background-clip: text;
  color: transparent;
}

.hv-subtitle {
  margin: 0 0 20px;
  max-width: 860px;
  font-size: 15.5px;
  line-height: 1.72;
  color: #cbd5e1;
}

.hv-security-banner {
  display: flex;
  align-items: flex-start;
  gap: 12px;
  background: rgba(16, 185, 129, 0.12);
  border: 1px solid rgba(52, 211, 153, 0.38);
  border-radius: 14px;
  padding: 13px 16px;
  font-size: 13.5px;
  line-height: 1.65;
  color: #d1fae5;
}

.hv-security-banner code {
  background: rgba(15, 23, 42, 0.65);
  color: #6ee7b7;
  padding: 1px 6px;
  border-radius: 6px;
  font-size: 12.5px;
}

.hv-sec-icon {
  font-size: 18px;
  line-height: 1.3;
}

.hv-grid {
  display: grid;
  grid-template-columns: minmax(0, 1fr) minmax(0, 1.22fr);
  gap: 22px;
  margin-bottom: 24px;
}

@media (max-width: 960px) {
  .hv-grid {
    grid-template-columns: 1fr;
  }
}

.hv-card {
  background: linear-gradient(180deg, #0d1729 0%, #09111f 100%);
  border: 1px solid rgba(148, 163, 184, 0.2);
  border-radius: 20px;
  padding: 24px;
  color: #e2e8f0;
  box-shadow: 0 18px 44px rgba(2, 8, 23, 0.24);
}

.hv-card-head {
  display: flex;
  justify-content: space-between;
  align-items: flex-start;
  gap: 12px;
  margin-bottom: 14px;
}

.hv-card-head h2 {
  margin: 6px 0 0;
  font-size: 20px;
  font-weight: 700;
  color: #f8fafc;
  border: none;
  padding: 0;
}

.hv-step-tag {
  display: inline-block;
  font-size: 11px;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  color: #2dd4bf;
  background: rgba(45, 212, 191, 0.14);
  border: 1px solid rgba(45, 212, 191, 0.35);
  padding: 2px 9px;
  border-radius: 999px;
}

.hv-step-tag-purple {
  color: #c4b5fd;
  background: rgba(139, 92, 246, 0.18);
  border-color: rgba(167, 139, 250, 0.4);
}

.hv-desc {
  margin: 0 0 16px;
  font-size: 13.5px;
  line-height: 1.65;
  color: #94a3b8;
}

.hv-desc code,
.hv-hint code,
.hv-step-box code {
  background: rgba(30, 41, 59, 0.9);
  color: #7dd3fc;
  padding: 1px 6px;
  border-radius: 6px;
  font-size: 12px;
}

.hv-meta-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 10px;
  margin-bottom: 14px;
}

.hv-meta-item {
  background: rgba(15, 23, 42, 0.72);
  border: 1px solid rgba(148, 163, 184, 0.16);
  border-radius: 12px;
  padding: 10px 12px;
}

.hv-meta-label {
  display: block;
  font-size: 11.5px;
  color: #94a3b8;
  margin-bottom: 3px;
}

.hv-meta-val {
  font-size: 14.5px;
  color: #f8fafc;
  word-break: break-all;
}

.hv-meta-small {
  font-size: 13px;
}

.hv-mono-dim {
  font-family: var(--vp-font-family-mono);
  font-size: 12px;
  color: #94a3b8;
}

.hv-file-box {
  background: rgba(15, 23, 42, 0.72);
  border: 1px solid rgba(148, 163, 184, 0.16);
  border-radius: 12px;
  padding: 12px;
  margin-bottom: 14px;
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.hv-file-row {
  display: flex;
  flex-direction: column;
  gap: 3px;
}

.hv-sha-wrap {
  display: flex;
  align-items: center;
  gap: 8px;
}

.hv-code-inline {
  font-family: var(--vp-font-family-mono);
  font-size: 12px;
  color: #5eead4;
  background: rgba(2, 6, 23, 0.65);
  padding: 4px 8px;
  border-radius: 8px;
  word-break: break-all;
}

.hv-sha {
  flex: 1;
  color: #cbd5e1;
}

.hv-pkg-chips {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-bottom: 18px;
}

.hv-chip {
  font-family: var(--vp-font-family-mono);
  font-size: 11.5px;
  color: #a5f3fc;
  background: rgba(14, 116, 144, 0.22);
  border: 1px solid rgba(56, 189, 248, 0.26);
  padding: 3px 8px;
  border-radius: 8px;
}

.hv-dl-actions,
.hv-gen-actions {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
}

.hv-sub-links {
  margin-top: 14px;
  display: flex;
  flex-wrap: wrap;
  gap: 14px;
  font-size: 12.5px;
}

.hv-sub-links a {
  color: #7dd3fc;
  text-decoration: none;
}

.hv-sub-links a:hover {
  text-decoration: underline;
}

.hv-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-height: 40px;
  padding: 0 16px;
  border-radius: 12px;
  font-size: 13.5px;
  font-weight: 600;
  text-decoration: none !important;
  cursor: pointer;
  border: 1px solid transparent;
  transition: transform 160ms ease, filter 160ms ease, background 160ms ease;
}

.hv-btn:hover:not(:disabled) {
  transform: translateY(-1px);
  filter: brightness(1.08);
}

.hv-btn:disabled {
  opacity: 0.45;
  cursor: not-allowed;
}

.hv-btn-primary {
  background: linear-gradient(135deg, #0d9488, #0284c7);
  color: #ffffff !important;
}

.hv-btn-accent {
  background: linear-gradient(135deg, #7c3aed, #0d9488);
  color: #ffffff !important;
  width: 100%;
}

.hv-btn-secondary {
  background: rgba(30, 41, 59, 0.85);
  border-color: rgba(148, 163, 184, 0.3);
  color: #e2e8f0 !important;
}

.hv-btn-ghost {
  background: transparent;
  border: 1px solid rgba(148, 163, 184, 0.28);
  color: #cbd5e1;
  border-radius: 10px;
  padding: 6px 12px;
  font-size: 12.5px;
  cursor: pointer;
}

.hv-btn-mini {
  background: rgba(30, 41, 59, 0.9);
  border: 1px solid rgba(148, 163, 184, 0.3);
  color: #e2e8f0;
  border-radius: 8px;
  padding: 5px 10px;
  font-size: 12px;
  cursor: pointer;
  white-space: nowrap;
}

.hv-status-dot {
  font-size: 12px;
  font-weight: 600;
  padding: 4px 10px;
  border-radius: 999px;
}

.hv-status-dot.ok {
  background: rgba(16, 185, 129, 0.16);
  color: #6ee7b7;
  border: 1px solid rgba(52, 211, 153, 0.35);
}

.hv-status-dot.err {
  background: rgba(239, 68, 68, 0.18);
  color: #fca5a5;
  border: 1px solid rgba(248, 113, 113, 0.35);
}

.hv-form {
  display: flex;
  flex-direction: column;
  gap: 15px;
}

.hv-row-2 {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 12px;
}

@media (max-width: 640px) {
  .hv-row-2 {
    grid-template-columns: 1fr;
  }
}

.hv-field {
  display: flex;
  flex-direction: column;
  gap: 6px;
}

.hv-label-row {
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

.hv-field label {
  font-size: 13px;
  font-weight: 600;
  color: #e2e8f0;
}

.hv-local-badge {
  font-size: 11px;
  color: #6ee7b7;
  background: rgba(16, 185, 129, 0.14);
  border: 1px solid rgba(52, 211, 153, 0.32);
  border-radius: 999px;
  padding: 1px 8px;
}

.hv-field input[type="text"],
.hv-field input[type="password"],
.hv-field select {
  width: 100%;
  background: rgba(2, 6, 23, 0.72);
  border: 1px solid rgba(148, 163, 184, 0.28);
  border-radius: 10px;
  padding: 9px 12px;
  color: #f8fafc;
  font-size: 13.5px;
  font-family: var(--vp-font-family-mono);
  outline: none;
  transition: border-color 150ms ease;
}

.hv-field input:focus,
.hv-field select:focus {
  border-color: #2dd4bf;
}

.hv-input-with-btn {
  display: flex;
  gap: 8px;
}

.hv-input-with-btn input {
  flex: 1;
}

.hv-hint {
  margin: 0;
  font-size: 12px;
  line-height: 1.55;
  color: #94a3b8;
}

.hv-alert {
  border-radius: 12px;
  padding: 10px 14px;
  font-size: 12.5px;
  line-height: 1.6;
}

.hv-alert ul {
  margin: 0;
  padding-left: 18px;
}

.hv-alert-warn {
  background: rgba(245, 158, 11, 0.14);
  border: 1px solid rgba(251, 191, 36, 0.35);
  color: #fde68a;
}

.hv-alert-err {
  background: rgba(239, 68, 68, 0.14);
  border: 1px solid rgba(248, 113, 113, 0.4);
  color: #fecaca;
}

.hv-feedback {
  margin: 0;
  font-size: 13px;
  color: #6ee7b7;
}

.hv-preview-bar {
  display: flex;
  justify-content: space-between;
  align-items: center;
  flex-wrap: wrap;
  gap: 10px;
  padding-top: 4px;
}

.hv-preview-tools {
  display: flex;
  align-items: center;
  gap: 10px;
}

.hv-checkbox {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 12px !important;
  color: #cbd5e1 !important;
  cursor: pointer;
}

.hv-code-preview {
  margin: 0;
  max-height: 360px;
  overflow: auto;
  background: #020617;
  border: 1px solid rgba(148, 163, 184, 0.22);
  border-radius: 12px;
  padding: 14px;
  font-family: var(--vp-font-family-mono);
  font-size: 12px;
  line-height: 1.55;
  color: #cbd5e1;
}

.hv-guide-card h2 {
  margin: 0 0 18px;
  font-size: 20px;
  color: #f8fafc;
  border: none;
  padding: 0;
}

.hv-steps-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 16px;
}

@media (max-width: 860px) {
  .hv-steps-grid {
    grid-template-columns: 1fr;
  }
}

.hv-step-box {
  background: rgba(15, 23, 42, 0.68);
  border: 1px solid rgba(148, 163, 184, 0.18);
  border-radius: 14px;
  padding: 16px;
}

.hv-step-num {
  font-family: var(--vp-font-family-mono);
  font-size: 12px;
  font-weight: 700;
  color: #2dd4bf;
  margin-bottom: 6px;
}

.hv-step-box h3 {
  margin: 0 0 8px;
  font-size: 15.5px;
  color: #f8fafc;
}

.hv-step-box p {
  margin: 0;
  font-size: 13px;
  line-height: 1.65;
  color: #cbd5e1;
}
</style>
