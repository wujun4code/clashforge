# ClashForge Hyper-V 零风险本地虚拟路由器实验室 — 架构与关键设计决策

本文档记录在 `wujun4code/clashforge` 中构建 **Hyper-V 零风险本地虚拟路由器实验室**（含 OpenWrt 24.10 定制镜像流水线、GitHub Pages `/clashforge/hyperv/` 本地离线定制器、Windows PowerShell 5.1 一键启动脚本，以及与 PR #209 Claude Cage 1:1 模式的联动）所做的所有自主决策、技术权衡及原因。

---

## 一、总体架构与安全边界

实验室采用 **“双轨分离”** 架构：

1. **轨道 A（公开可复现底座镜像）**：GitHub Actions 通过官方 OpenWrt x86/64 `ImageBuilder` 编译产出统一、不含任何用户隐私信息的 `.vhdx` 镜像，同时发布到固定滚动 Release 标签 **`hyperv-router-latest`**（带 `.vhdx`、`.sha256`、`hyperv-latest.json`）并兼容镜像至 Cloudflare R2（`https://dl.wei1xuan.com/hyperv-latest.json`）。
2. **轨道 B（浏览器 100% 本地生成启动包）**：用户在 `https://wujun4code.github.io/clashforge/hyperv/` 填写订阅地址与虚拟路由器参数后，所有脚本渲染均在浏览器本地内存完成，**0 字节上传**至 GitHub Actions 或任何远端服务，0.1 秒生成 `Start-ClashForge-HyperV.ps1`（UTF-8 BOM + CRLF）与 `一键启动ClashForge路由器.bat`。

---

## 二、自主决策清单与详细原因

| # | 决策主题 | 最终决定 | 为什么这么做（权衡与根因分析） |
|---|---|---|---|
| 1 | **OpenWrt 基准版本选择（24.10.x vs 25.12.x）** | 默认自动解析最新稳定 **`24.10.x` LTS**（当前为 `24.10.8`），仍允许通过 `workflow_dispatch` 的 `openwrt_version` 参数手动覆盖。 | 实测 `downloads.openwrt.org` 发现 25.12.x 已全面切换为 `apk-mbedtls` 并移除 `opkg`，而 ClashForge 当前的自更新器（`internal/selfupdate/updater.go`）、`scripts/clashforgectl.sh` 与 OpenWrt E2E 回归体系均围绕 `opkg` 稳定运行；24.10.x 同时具备完整的 `kmod-nft-*`、`kmod-tun`、`ip-full`、`luci` 软件源，稳定性最高。 |
| 2 | **内核模块与依赖补齐方式（ImageBuilder vs 挂载原版镜像）** | 放弃旧 workflow 中“下载原版 `ext4-combined.img.gz` + `truncate/growpart` + 裸拷贝二进制”的做法，升级为**官方 OpenWrt x86/64 `ImageBuilder` 离线打包 + 构建后只读挂载硬断言**。 | 1）核查 OpenWrt 24.10.8 `profiles.json` 证实原版 `ext4-combined` **完全缺失** `kmod-nft-tproxy`、`kmod-nft-socket`、`kmod-tun`、`ip-full`、`curl`（且 `luci` 需显式指定）；2）`ImageBuilder` 直接从同版本官方源安装与内核 `vermagic` 100% 匹配的 `kmod-nft-tproxy`、`kmod-nft-socket`、`kmod-tun`、`kmod-nft-nat`（24.10 Linux 6.6 已将 `nft_redir` 并入 `kmod-nft-nat`）、`ip-full`、`ca-bundle`、`curl`、`nftables`、`luci`，自动解决全部传递依赖；3）同步修复了旧镜像中的**两处隐蔽启动 Bug**：旧流程把 mihomo 放到了 `/usr/bin/mihomo-clashforge` 却拷贝了写着 `binary = "/usr/bin/mihomo"` 的 `config.toml.example`（导致 `preflight.sh` 拒绝启动），且未把 GeoData 同步预置到 `/etc/metaclash/`。新增 `openwrt/hyperv/etc/metaclash/config.toml`（单行 `fake_ip_filter` 严格兼容 `preflight.sh` 的受限 TOML 解析器）并在构建时将 `country.mmdb`/`GeoIP.dat`/`GeoSite.dat` 同时写入 `/usr/share/metaclash` 和 `/etc/metaclash`。 |
| 3 | **Hyper-V 虚拟机代数选型（Generation 1 vs Generation 2）** | 采用 **Generation 1（BIOS/MBR + IDE 控制器 + 合成网卡）**，对应 `generic-ext4-combined.img.gz`。 | 1）无需处理 Gen 2 的 UEFI Secure Boot 关闭、EFI NVRAM 启动项丢失或部分 Windows 10/11 Hyper-V 主机的固件兼容差异；2）OpenWrt x86/64 内核已内建 Hyper-V 合成驱动（`CONFIG_HYPERV_NET=y`、`CONFIG_HYPERV_STORAGE=y`），Gen 1 同样支持高速合成网卡（`Add-VMNetworkAdapter`）而非老旧 Legacy NIC；3）与仓库现有的 `scripts/clashforgectl.ps1 hyperv` 保持 100% 向下兼容。 |
| 4 | **滚动 Release 标签 `hyperv-router-latest` 的防污染设计** | 在 `workflow_dispatch` 与 `release` 时均更新固定滚动标签 `hyperv-router-latest`，附带 `.vhdx`、`.sha256`、`hyperv-latest.json`、`clashforgectl.ps1`，并强制设置 `--latest=false` 且清理旧版 OpenWrt 的残留 `.vhdx`。 | 1）`--latest=false` 保证 GitHub `/releases/latest` 始终指向正式版本 `v0.1.0-beta.XX`，不会破坏 `clashforgectl upgrade` 与 `selfupdate` 的版本探测；2）标签名不以 `v` 开头，绝不触发 `release.yml`（监听 `v*`）；3）作业级增加 `if: github.event_name != 'release' || github.event.release.tag_name != 'hyperv-router-latest'` 防御自触发递归；4）同时保留 R2（`dl.wei1xuan.com/hyperv-latest.json`）同步，网页端自动聚合 GitHub + R2 双下载源。 |
| 5 | **宿主机防断网（绝对不抢家里主路由 `192.168.10.1`）** | `Start-ClashForge-HyperV.ps1` 将宿主机 `vEthernet (ClashForge-LAN)` **关闭 DHCP**、清除该接口残留 `0.0.0.0/0` 路由、配置纯静态 IP（如 `192.168.77.2/24`，**严格不传 `-DefaultGateway`**）、清空该接口 DNS，并附加 `InterfaceMetric 9000` 双保险。 | 旧版 `clashforgectl.ps1 hyperv` 在宿主机虚拟网卡上保留 DHCP 并依赖 `metric 9000`，在某些 Windows 网络栈或 VPN/多网卡场景下仍存在 DNS 泄漏或临时默认路由漂移风险。禁用 DHCP + 纯静态 IP（无默认网关、无 DNS）从根源上保证宿主机仅能二层直连 `192.168.77.0/24` 访问管理面板，100% 绝不干扰家庭主路由 `192.168.10.1` 的上网与 DNS。 |
| 6 | **默认透明代理模式（`tproxy` vs `tun`）** | 网页定制器默认选择 **`tproxy`**，同时保留 **`tun`** 下拉选项（镜像已预装两套全部内核模块与 `ip-full`）。 | 1）ClashForge 自身默认配置与 Cage Mode 防火墙表（`table inet clashforge_cage` 与 `metaclash` 通过 `0x1a5`/`0x1a3` fwmark 协同）均以 `tproxy` 为一等公民路径；2）`tproxy` 无 TUN 虚拟网卡初始化时序竞态、无 MTU 9000/1500 分片风险、转发 CPU 开销更低；3）用户仍可一键切到 `tun` 做双模式对比验证。 |
| 7 | **零交互自动灌入订阅的精确 API 流程** | 按真实 Go 后端路由严格分三步调用：<br>1. `POST /api/v1/subscriptions`（`{name, type: "url", url, enabled: true}`，幂等返回 `data.id`）<br>2. `POST /api/v1/subscriptions/{id}/sync-update`（同步拉取并解析节点）<br>3. `POST /api/v1/core/apply`（SSE 流式调用，传入 `source: {type: "sub_id", sub_id, sub_name, sync: false}`、`dns: {enable: true, mode: "fake-ip", strategy: "split", dnsmasq_mode: "upstream", apply_on_start: true, ipv6: false}`、`network: {mode: $ProxyMode, firewall_backend: "auto", bypass_lan: true, bypass_china: true, apply_on_start: true, ipv6: false, wan_interface: "eth0"}`）。 | 相比分散调用 `/config` + `/core/start` + `/overview/takeover`，`POST /api/v1/core/apply` 是后端统一幂等入口，自动按顺序执行冲突检测、配置保存、`dns-probe` 上游劫持探测、上游拓扑探测、配置生成、GeoData 校验、核心启动、透明代理接管与 `dnsmasq` 接管，并将每一步进度实时流式输出到 PowerShell 控制台。 |
| 8 | **Windows PowerShell 5.1 严格兼容与中文防乱码** | 生成的 `Start-ClashForge-HyperV.ps1` 强制使用 **UTF-8 with BOM + CRLF**、纯 PS 5.1 语法（禁用 `??`、`?.`、三元表达式）、单引号字面量转义（防订阅 URL 中的 `$`/`&`/`%`/`'` 被误解析）、使用 .NET 原生 `[System.Net.HttpWebRequest]` + `UTF8Encoding($false)` 处理 JSON/SSE；`.bat` 提权启动器强制 **UTF-8 无 BOM + CRLF** 并通过 `$env:SCRIPT_PATH` + `[char]34` 规避中文/空格路径转义坑。 | Windows 10/11 默认预装 Windows PowerShell 5.1：缺少 UTF-8 BOM 会把中文按系统 ANSI/GBK 解析导致语法报错；`Invoke-RestMethod` 在 PS 5.1 中发送 UTF-8 JSON 体存在编码问题；而 `.bat` 带有 UTF-8 BOM 会导致首行 `@echo off` 报错。我们在自动化测试中直接调用本机 `powershell.exe` 的 `[System.Management.Automation.Language.Parser]::ParseFile` 验证所有变体 AST 零报错。 |
| 9 | **双层 ClashForge（外层主路由 `192.168.10.1` + 内层 Hyper-V `192.168.77.1`）防冲突机制** | 1）LAN 网段锁定为 `192.168.77.1/24`（DHCP 池 `192.168.77.100–200`，禁用 LAN IPv6 RA/DHCPv6）；<br>2）`openwrt/hyperv/etc/metaclash/config.toml` 预置 `doh = ["https://doh.pub/dns-query"]` 且 `wan_interface = "eth0"`；<br>3）依赖 ClashForge 内置的 `SelectFakeIPRange` + `dns-probe` + `Cage DNS Gate (:1054)` 协同防撞。 | 详见下方「三、双层 ClashForge 运行注意事项」。 |

---

## 三、双层 ClashForge 运行注意事项

当家里外层主路由（如 `192.168.10.1`）同样运行 ClashForge（`fake-ip` 模式），而 Windows 宿主机通过 Hyper-V `Default Switch`（WinNAT，通常为 `172.x.x.1`）为内层虚拟路由器（`192.168.77.1`）提供 WAN 出口时：

1. **Fake-IP 网段防撞**：
   - ClashForge 的 `SelectFakeIPRange`（`internal/config/fakeip.go`）在冷启动时会依据 `IANARanges` 自动跳过历史默认段 `198.18.0.0/15`，选用 `28.18.0.1/16`；
   - 由于中间隔了一层 Hyper-V `Default Switch` NAT，内层虚拟路由器发出的普通域名流量会在内层 Mihomo 就地通过 SNI/域名匹配并经由内层代理节点封装出站，**绝不会把内层的 fake-ip 目的地址直接路由到外层主路由**；
   - 唯一可能被外层主路由 `fake-ip` 干扰的环节是**内层 Mihomo 解析代理节点自身域名**（明文 UDP 53 查询经 `Default Switch` 发往 `223.5.5.5` 时可能被外层主路由劫持返回 `28.18.x.x`）。为此：
     - 镜像默认 `config.toml` 已预置 `doh = ["https://doh.pub/dns-query"]`；
     - `POST /api/v1/core/apply` 的 Step 2.5（`dns-probe`）会自动探测 UDP nameserver 是否对节点域名返回 fake-ip，一旦检出劫持会自动追加可用 DoH 到 `proxy-server-nameserver`（HTTPS 443 流量穿透外层路由不受 UDP DNS 劫持）。
2. **Cage OS 虚拟机零 Fake-IP 特性**：
   - 接入 `ClashForge-LAN` 并启用 PR #209 **Cage 模式** 的 Ubuntu 24.04 虚拟机，其所有 `:53` 查询都会被 `table inet clashforge_cage` 重定向到独立 **`Cage DNS Gate (:1054)`**，严格经由锁定节点走 RFC 8484 DoH 解析真实公网 IPv4（永不返回 fake-ip，且所有 `AAAA` 返回空 `NOERROR`），彻底免疫任何双层 fake-ip 问题。
3. **防火墙与管理端口放行**：
   - 镜像首启脚本 `/etc/uci-defaults/99-clashforge-hyperv` 自动向 `/etc/config/firewall` 写入 LAN 侧放行规则（`:7777` ClashForge、`:80` LuCI、`:22` SSH、`:53` DNS、`:1054` Cage DNS Gate、`:17890/17891/17893` 代理端口）；
   - 当某台 Ubuntu VM 被纳入 Cage 模式时，`table inet clashforge_cage`（`priority filter - 10`，优先于 `fw4`）会自动封锁该 VM 访问路由器 `:7777`/`:80`/`:22` 及其他局域网主机，同时仍允许宿主机（`192.168.77.2`）单向管理路由器与 SSH/VNC 连入该 VM。

---

## 四、自定义 LAN IP 处理说明

- 默认 `192.168.77.1`：开机后零干预直连 `http://192.168.77.1:7777`。
- 若用户在网页定制器中修改了 LAN IP（如 `192.168.88.1`）：
  1. `Start-ClashForge-HyperV.ps1` 会先为宿主机 `vEthernet` 网卡配置目标同网段静态 IP（如 `192.168.88.2/24`，无网关），同时临时附加 `192.168.77.250/24`（无网关）以连通全新镜像的默认地址 `192.168.77.1`；
  2. 待 `192.168.77.1:7777` 就绪后，尝试通过免密 SSH 执行 `uci set network.lan.ipaddr='<目标IP>'; uci commit network; /etc/init.d/network reload` 自动切换，切换成功后自动移除临时地址；
  3. 若当前环境未启用免密 SSH，则自动回退到 `192.168.77.1` 完成后续订阅导入，并输出清晰命令提示用户按需在 LuCI 或 SSH 中切换。
