# ClashForge Phase 1：Claude Cage 模式架构实现与关键设计决策

本文档记录 ClashForge 1:1 复刻 [Claude Cage (Lee-xeo/Claude-Cage)](https://github.com/Lee-xeo/Claude-Cage) 路由器侧严格隔离模式（Phase 1）的完整架构设计、自主决策及理由、以及 OpenWrt 实机部署与验收步骤。

---

## 一、总体架构与数据流

当一台 AI Agent 虚拟机（Ubuntu / Windows / macOS）在 OS 级别**完全关闭**本地代理与 DoH 客户端，仅通过桥接模式接入运行 ClashForge 的 OpenWrt 路由器时，流量隔离链路如下：

1. **DHCP 静态锁 IP（`internal/cage/dhcp.go`）**
   - ClashForge 自动在 OpenWrt UCI 中写入 `dhcp.cf_cage_<id>=host`，永久固定 `MAC → IPv4`，防止 VM 重启或租约续期后 IP 漂移导致隔离失效。
2. **独立 Cage DNS Gate（`internal/cage/dns_gate.go`，默认 `:1054`）**
   - OpenWrt `nftables` 在 `priority dstnat - 10`（高于 `metaclash` 共享 DNS 与 `fw4`）将所有来自 `@cage_vms_all` 的 `53/udp,tcp` 流量重定向到 `:1054`。
   - `Cage DNS Gate` 完全绕开 Mihomo 共享 DNS（`:1053` / `:17874`），绝不返回 `fake-ip`，绝不触碰 `geosite:cn -> doh.pub#DIRECT`。
   - 对 `AAAA` 查询直接返回空 `NOERROR`（1:1 复刻 Claude Cage `Egress.ExchangeDNS`，从源头阻断 IPv6）。
   - 对所有其余查询（`A`/`TXT`/`SRV`/`HTTPS`/`.cn` 等），通过 RFC 8484 DoH POST（主 `https://1.1.1.1/dns-query`，备 `https://8.8.8.8/dns-query`）**严格经由该设备专属的 Mihomo 本地回环 listener（`127.0.0.1:18100+`）发往锁定出口节点解析**，返回出口侧真实 IP。
   - **家庭其他普通设备完全不受影响**：未进入 `@cage_vms_all` 的设备仍走原有的共享 DNS（`fake-ip` + 国内直连解析）。
3. **Router 侧 `Cage EgressGate` 状态机（`internal/cage/gate.go`）**
   - 每台 Cage 设备默认 `closed`；租约制（默认 30s 自检周期 / 90s 租约有效期）定期执行 4 项强制校验：
     1. 锁定节点连通性（mihomo 运行中且专属回环 listener 可达）
     2. 隧道 DoH 解析校验（经锁定隧道 DoH 解析得到非 `fake-ip`、非私网的真实公网 IPv4）
     3. 出口 IP / 地区一致性校验（经锁定隧道请求 `https://1.1.1.1/cdn-cgi/trace`，拒绝 `CN` 出口并拦截地区漂移）
     4. 防火墙 Fail-Closed 就绪校验（`table inet clashforge_cage` 已生效）
   - 仅全部通过才进入 `open` 并原子刷新 `@cage_vms_open`；节点切换、mihomo 停止/崩溃/重启、租约过期或任一自检失败，**立即切回 `closed` 并清空 `@cage_vms_open`**。
4. **独立 `nftables` 防火墙表（`internal/netfilter/cage_nftables.go`）**
   - 维护独立表 `table inet clashforge_cage`（含 `@cage_vms_all`、`@cage_vms_open`、`@cage_macs_all`、`@cage_private_ipv4`）：
     - `cage_prerouting_guard`（`mangle - 10`）：放行 `established,related`（宿主机单向 SSH/VNC 连入 VM）、放行 DHCP `68→67`、为 `:53` 打标 `0x1a5` 绕过 `metaclash` TProxy、丢弃 IPv6（按 MAC）、ICMP、非 DNS/DHCP UDP，以及所有不在 `@cage_vms_open` 的出站流量。
     - `cage_dns_redirect`（`dstnat - 10`）：将 `@cage_vms_all` 的 `53/udp,tcp` 全部重定向到 `:1054`。
     - `cage_input`（`filter - 10`）：禁止 `@cage_vms_all` 访问路由器管理面（`22` SSH、`80/443` LuCI、`7777` ClashForge、`9090/19090` Mihomo API、共享 DNS 端口），仅放行 DHCP、`established,related`、`:1054` 及已通过审批的 TProxy 标记包（`0x1a3`）。
     - `cage_forward`（`filter - 10`）：放行 `established,related`（保证宿主机单向连入 VM），丢弃主动访问 RFC1918/CGNAT/链路本地网段（单向内网隔离），丢弃 IPv6/UDP/ICMP，丢弃不在 `@cage_vms_open` 的流量，并显式丢弃发往 WAN 接口的直出转发（**真 Fail-Closed**）。
5. **Mihomo 配置顶置注入（`internal/config/cage_devices.go`、`internal/publish/merge.go`、`internal/runtimecfg/generate.go`）**
   - 自动强制 `ipv6: false`、`sniffer.enable: true`。
   - 为每台 Cage 设备生成锁定策略组 `🔒 Cage-<name>`（`type: select`，仅 `[<LockedProxy>, REJECT-DROP]`，严禁 `DIRECT` 和 `url-test`），且当锁定节点缺失时自动降级为 `[REJECT-DROP]`。
   - 在 `rules:` **最顶部（索引 0）** 注入单设备完整隔离规则（禁私网/局域网、禁 UDP、禁 IPv6、禁 853 与国内 DoH/DNS、禁 25/135/139/445 高危端口、单设备 `SRC-IP-CIDR,<ip>/32,🔒 Cage-<name>,no-resolve`），位于一切 `private`/`apple`/`CN`/`LAN`/`DIRECT` 规则之前。

---

## 二、自主做出的关键设计决策与理由

| # | 决策主题 | 做了什么决定 | 为什么这么做 |
|---|---|---|---|
| 1 | **Per-Cage 独立 DoH 出口隔离方案** | 在生成的 mihomo 配置中使用 `listeners:` 为每台 Cage 设备分配独立本地回环 `mixed` 端口（`127.0.0.1:18100+`），并直接绑定 `proxy: "🔒 Cage-<name>"`；`Cage DNS Gate` 和 `EgressGate` 均通过 `http://127.0.0.1:<ListenerPort>` 拨号。 | 1) Mihomo v1.18+（ClashForge 内置 v1.19.32）原生支持 `listeners[].proxy`，连接会**完全绕开全局规则表**直接进入指定锁定策略组，天然杜绝多台 Cage VM 锁定不同节点时的串流问题；2) DoH 端点使用纯 IP 字面量（`1.1.1.1` / `8.8.8.8`），Go `http.Transport` 无需任何路由器本地 DNS 解析即可直接经 `HTTP CONNECT` 穿透到出口节点并完成 TLS IP-SAN 校验；3) 绑定 `127.0.0.1` 确保 LAN 设备无法越权直连这些内部端口。 |
| 2 | **Cage DNS Gate 零外部依赖实现（纯 Go 标准库 RFC 1035 + RFC 8484）** | 使用纯 Go 标准库实现 UDP+TCP DNS 报文解析、AAAA 空 `NOERROR` 构造、错误码响应（`REFUSED`/`SERVFAIL`/`FORMERR`）及 RFC 8484 DoH POST 透传，未额外引入 `github.com/miekg/dns`。 | 1) 保持 `go.mod` / `go.sum` 精简，无需额外第三方依赖且在离线/CI 环境零拉取风险；2) 非 AAAA 查询（`A`/`TXT`/`SRV`/`HTTPS`/EDNS0/DNSSEC 等）采用原样 wire-format 透传至 DoH 并仅还原 2 字节 Transaction ID，100% 完整保留所有 DNS 记录类型而不丢弃任何扩展字段。 |
| 3 | **独立的 `table inet clashforge_cage` 与 `0x1a5` 标记协同** | 将 Cage 防火墙放入独立表 `table inet clashforge_cage`（而非混入 `table inet metaclash`），并在 `cage_prerouting_guard`（`mangle - 10`）为 Cage VM 的 `:53` 包打标 `0x1a5`，`metaclash` 仅增加一行 `meta mark 0x1a5 return`。 | 1) **真 Fail-Closed 保障**：当 mihomo 崩溃/停止触发 `metaclash` 表清理时，`table inet clashforge_cage` **继续存在并锁死 WAN 转发**，VM 绝不会在核心停止瞬间泄漏到直连 WAN；2) 解耦运维：增删 Cage 设备或切换 Gate 状态只需原子操作 `clashforge_cage` 集合（`flush set` + `add element`），无需重启或重建 `metaclash` 透明代理表，完全不打断普通家庭设备连接；3) 在默认的 `dnsmasq_mode=upstream` 模式下，也能拦截 VM 直连 `8.8.8.8:53` 等公网 DNS 并强制重定向到 `:1054`。 |
| 4 | **通过 `@cage_macs_all` 按 MAC 阻断 VM 的 IPv6 流量** | 除 IPv4 集合 `@cage_vms_all` 外，额外维护 `set cage_macs_all { type ether_addr; }`，在 `prerouting` / `input` / `forward` 中执行 `meta nfproto ipv6 ether saddr @cage_macs_all drop`。 | 仅用 IPv4 源地址集无法匹配 VM 自行通过 SLAAC 生成的 IPv6 链路本地/公网地址；结合二层源 MAC 匹配可在内核层彻底掐断该 VM 的一切 IPv6 包，同时不影响局域网其他设备的 IPv6。 |
| 5 | **OpenWrt 静态 DHCP 采用命名 UCI Section (`dhcp.cf_cage_<id>=host`)** | 使用带固定前缀 `cf_cage_` 的具名 UCI section 写入静态租约，同步时只增改/清理 `cf_cage_*` 条目，并支持 `/etc/init.d/dnsmasq reload` 失败时回退 `ubus call service reload`。 | 相比匿名 `uci add dhcp host`，命名 section 完全幂等、易于追踪所有权，移除 Cage 模式时可精准清理托管条目而绝不误删用户手动配置的路由器静态租约；通过 `CommandExecutor` 接口注入在非 OpenWrt 环境下优雅返回 `ErrUCINotAvailable` 并保持单元测试 100% 覆盖。 |
| 6 | **EgressGate 租约续期不抖动策略 + 严格地区漂移拦截** | 新设备默认 `closed`；手动/初始自检经过 `checking → open/closed`；已 `open` 设备在租约有效期内做周期性续期探活时保持 `open` 直到探活失败才立刻切 `closed`；同时检测 `loc == "CN"` 或出口地区漂移立即触发 `closed`。 | 避免每隔 30 秒续期探活时把 `open` 短暂切回 `checking` 造成 VM 正在进行的长连接（如 Claude Code / SSH / 流式 API）瞬间中断；同时一旦节点断连、地区漂移、返回 Fake-IP 或租约超时，立刻回收 `@cage_vms_open` 实现严格 Fail-Closed。 |
| 7 | **API 路由双挂载（`/api/v1/cage/*` 与 `/api/cage/*`）** | 在 ClashForge 标准的 `/api/v1/cage/{devices,check,preview-rules}` 路由之外，同步挂载受相同 `authMiddleware` 保护的 `/api/cage/*` 别名。 | 前端统一复用 `/api/v1` 客户端封装，同时兼容外部脚本或验收测试直接调用 `/api/cage/devices` 与 `/api/cage/check`。 |
| 8 | **VM MAC OUI 识别与 Apple Virt 误报防护** | 在后端 `/api/v1/network/clients` 新增 `vm_vendor` 字段并在前端镜像识别逻辑：精确匹配 QEMU/KVM (`52:54:00`/`54:52:00`/`fe:54:00`)、VMware (`00:05:69`/`00:0c:29`/`00:1c:14`/`00:50:56`)、VirtualBox (`08:00:27`/`0a:00:27`)、Hyper-V (`00:15:5d`)、Parallels (`00:1c:42`)、Xen (`00:16:3e`)；对 Apple Virtualization 的本地管理 MAC（U/L bit=1）结合主机名关键字识别。 | 现代 iPhone / Android 手机连接 Wi-Fi 时同样使用本地随机 MAC（U/L bit=1），若仅凭 U/L bit 标注 Apple Virt 会把手机误标为虚拟机；结合主机名特征（`virt`/`utm`/`tart`/`orb`/`vm`/`agent`/`cage`/`claude`）可精准识别 Apple Virt 且零误报。 |
| 9 | **前端 UI 入口双落位（发布向导第 2 步 + 设备分流实时状态看板）** | 在「订阅定制 → 发布新订阅」第 2 步集成完整的局域网扫描、VM 标注、单节点锁定、自动联动说明与实时规则预览；同时在「设备分流」页顶部及「订阅定制」主页面（当存在 Cage 设备时）展示实时 `CLOSED`/`CHECKING`/`OPEN` 状态看板与「一键自检」按钮。 | 既满足在发布订阅时一站式编排和生成含 Cage 顶置规则的订阅，又让用户在日常运维时能随时观察每台 VM 的 Gate 状态、实测出口 IP/地区、DNS Gate 统计与一键触发自检。 |

---

## 三、OpenWrt 实机部署与验收步骤

### 1. 构建并部署到 OpenWrt
```bash
# 1) 构建前端并同步到 Go embed 目录
cd ui && npm ci && npm run build
rm -rf ../internal/api/ui_dist/* && cp -r dist/* ../internal/api/ui_dist/

# 2) 交叉编译 OpenWrt 二进制（按路由器架构选择 GOARCH=amd64 / arm64 / mipsle）
cd ..
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o bin/clashforge ./cmd/clashforge

# 3) 上传到 OpenWrt 并重启服务
scp bin/clashforge root@<router-ip>:/usr/bin/clashforge
ssh root@<router-ip> '/etc/init.d/clashforge restart'
```

### 2. 配置与启用 Cage 模式
1. 将 AI Agent VM（Ubuntu / Windows / macOS）设为**桥接网络**，彻底关闭 VM 内部一切本地代理和 DoH 客户端，使其仅使用 DHCP 获取局域网 IP 和默认网关（OpenWrt）。
2. 打开 ClashForge Web UI → **订阅定制 → 发布新订阅**：
   - 第 1 步选择模板；
   - 第 2 步勾选代理节点后，在暗紫色 **「AI Agent 虚拟机严格隔离（Cage 模式）」** 区块点击「扫描设备」，勾选目标 VM（带有 QEMU/VMware/VirtualBox/Hyper-V/Apple Virt 标识），并为其选择**单一固定出口节点**；
   - 在下方预览确认 `ipv6: false`、`sniffer.enable: true`、`🔒 Cage-<name>` 策略组与顶置规则均已紫色高亮生成；
   - 第 3 步发布订阅并同步应用到路由器（或前往「设置向导」执行应用）。
3. 前往 **设备分流** 页面顶部查看 **「AI Agent 隔离笼（Cage 模式）实时状态」**，确认：
   - `Cage DNS Gate` 显示 `0.0.0.0:1054` 运行中；
   - `nftables Fail-Closed` 显示已生效；
   - 目标 VM 显示 `DHCP 已锁 IP`、状态为 `OPEN`，且「实测出口」为非 CN 的目标节点出口 IP。

### 3. 关键验收测试项
- **路由器侧检查**：
  - `uci show dhcp | grep cf_cage_`：确认已生成静态 `MAC → IP` 绑定。
  - `nft list table inet clashforge_cage`：确认 `@cage_vms_all`、`@cage_vms_open`、`cage_dns_redirect`（`:53 → :1054`）、`cage_input`、`cage_forward` 均已就位。
- **VM 内部零泄漏验证**：
  - `dig AAAA anthropic.com`：返回空 `NOERROR`（无 IPv6 记录），路由器侧 `Cage DNS Gate` 计数器 `aaaa_blocked` +1。
  - `dig A baidu.com` / `dig TXT cloudflare.com`：返回真实公网 IP / TXT（非 `198.18.x.x` fake-ip），且通过锁定节点出口解析。
  - `curl https://1.1.1.1/cdn-cgi/trace`：返回的 `ip=` 与 `loc=` 与锁定节点完全一致。
  - `curl -m 3 http://<router-ip>:7777` / `ssh <router-ip>` / `curl -m 3 http://<lan-other-host>`：全部被防火墙丢弃超时（管理面与内网单向隔离生效）。
  - **从宿主机 SSH / VNC 连入 VM**：正常连通（`ct state established,related` 放行回包）。
  - **真 Fail-Closed 验证**：在 ClashForge 中停止 mihomo 核心后，VM 内 `curl -m 5 https://1.1.1.1` 立即彻底断网（绝不泄漏至直连 WAN），同时家庭其他普通设备可正常恢复直连或按普通策略工作。

---

## 四、CI 排查与附带修复：TUN 模式 `Meta` 网卡初始化竞态

在 PR #209 的 GitHub Actions 中，13/14 项检查全部绿灯，仅 `OpenWrt E2E — Full Lifecycle` 在 `[TUN-02]` 出现偶发失败：
- `core-start` 返回成功（`PID 11785`）的同一秒内，`applyTUN()` 立即单次调用 `checkTunRoute("Meta")`，返回 `Device "Meta" does not exist.`；
- 8 秒后 `[TUN-04]` 与 `[TUN-08]` 证实 `Meta` 虚拟网卡与 table `2022` 默认路由均已由 mihomo 正常创建。

**根因分析**：
- 该问题与 Cage 模式改动无直接因果关系（E2E 未启用 Cage 设备，且 `handler_setup_launch.go` 未被 PR 修改）。
- 真正根因是原有 `CoreManager.Start()` 仅等待 mihomo HTTP API `/version`（上限 5s），而在 QEMU/低算力 OpenWrt 上 `sing-tun` 创建 `Meta` 网卡与写入路由表 `2022` 可能晚于 API 监听几百毫秒至数秒，原有 `applyTUN()` 仅做一次无重试检查，导致竞态失败。

**修复方案**：
- 在 `netfilter.Config` 新增 `TunReadyTimeout`（默认 `0` 保持单测零延迟；生产运行时在 `refreshNetfilterManager` 与 `startupNetfilterConfig` 中设为 `10s`）与 `TunPollInterval`（默认 `250ms`）；
- 在 `applyTUN()` 新增 `waitForTunReady()`，仅对瞬态初始化错误（`does not exist` / `is not UP` / `has no default route via` / `no such network interface` / `has no IPv4 address` / `no managed TCP listener bound to the TUN IPv4 address`）进行有界轮询；对冲突路由、核心退出或注入失败等非瞬态错误依然立即失败返回，不拖慢单测且保留严格 Fail-Fast 语义。

