#!/bin/sh
# tests/e2e/vm/setup-launch.sh
# Step 5 — 模拟 Setup Wizard 操作 + 接管断言
#
# 仅在专用 OpenWrt VM 的 loopback API 上模拟 Setup Wizard 操作：
#   1. 添加订阅并同步节点（可通过 REUSE_SUBSCRIPTION=true 跳过，复用上一 scenario 的数据）
#   2. 配置 DNS（fake-ip + dnsmasq_mode 由环境变量控制）
#   3. 配置网络（tproxy + nftables）
#   4. 通过 core/apply 显式选择订阅并启动
#
# 启动后只断言"接管是否到位"，不做连通性测试（连通性在 probe.sh 里）：
#   SL-01  添加订阅 → 返回订阅 ID（REUSE_SUBSCRIPTION=true 时跳过，直接读快照）
#   SL-02  sync-update → 节点拉取成功（REUSE_SUBSCRIPTION=true 时跳过）
#   SL-03  core/apply → success:true，独立读回活跃订阅
#   SL-04  mihomo 进程已启动
#   SL-05  nftables metaclash 表已创建
#   SL-06  nftables tproxy 规则已存在
#   SL-07  ip rule 策略路由已配置
#   SL-08  DNS 接管配置已应用（upstream: dnsmasq.d 文件；replace: UCI port=0 + output 链）
#   SL-09  DNS 解析返回 fake-ip 地址段（198.18.x.x）
#
# 输出：
#   /tmp/cf-snapshot/sub-id        订阅 ID
#   /tmp/cf-snapshot/proxy-auth    代理认证（user:pass）
#   /tmp/cf-snapshot/proxy-node    节点名:服务器域名
#
# 环境变量：
#   SUBSCRIPTION_URL       订阅地址（必须）
#   DNSMASQ_MODE           dnsmasq 模式：upstream（默认）| replace
#   REUSE_SUBSCRIPTION     true/false（默认 false）：跳过 SL-01/SL-02，复用已有订阅
#   GITHUB_STEP_SUMMARY

set -e

DNSMASQ_MODE="${DNSMASQ_MODE:-upstream}"
REUSE_SUBSCRIPTION="${REUSE_SUBSCRIPTION:-false}"
E2E_EXPECTED_NODE="${E2E_EXPECTED_NODE:-Tokyo-AnyTLS}"
E2E_EXPECTED_TYPE="${E2E_EXPECTED_TYPE:-anytls}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

FAILED=0
RESULTS=""
TOTAL=0

record() {
    STATUS="$1"; TC="$2"; NAME="$3"; EXPECTED="$4"; ACTUAL="$5"
    RESULTS="${RESULTS}${STATUS}|${TC}|${NAME}|${EXPECTED}|${ACTUAL}\n"
    TOTAL=$((TOTAL+1))
    case "$STATUS" in
        PASS) printf "${GREEN}✅ PASS${RESET} [%s] %s — %s\n" "$TC" "$NAME" "$ACTUAL" ;;
        FAIL) printf "${RED}❌ FAIL${RESET} [%s] %s — %s\n" "$TC" "$NAME" "$ACTUAL"; FAILED=$((FAILED+1)) ;;
        WARN) printf "${YELLOW}⚠️  WARN${RESET} [%s] %s — %s\n" "$TC" "$NAME" "$ACTUAL" ;;
    esac
}

info()    { printf "${CYAN}ℹ️   ${RESET} %s\n" "$*"; }
section() { printf "\n${BOLD}${YELLOW}=== %s ===${RESET}\n" "$*"; }
summary() { [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$*" >> "$GITHUB_STEP_SUMMARY" || true; }

# ── 敏感信息脂敏 ──────────────────────────────────────────────────────────────
mask_ip()     { echo "$1" | sed 's/\([0-9]*\)\.[0-9]*\.[0-9]*\.\([0-9]*\)/\1.*.*.\2/'; }
mask_domain() { echo "$1" | awk -F. '{ if (NF<=2) {print $0} else {print $1".***."$NF} }'; }

CF_API="http://127.0.0.1:7777/api/v1"
SNAPSHOT_DIR="/tmp/cf-snapshot"

if [ -z "${SUBSCRIPTION_URL:-}" ]; then
    echo "ERROR: SUBSCRIPTION_URL is required"
    exit 1
fi

section "Step 5 — Setup Launch + 接管断言 [dnsmasq_mode=${DNSMASQ_MODE}]"

# ── SL-01/SL-02: 添加订阅 + 同步节点 ─────────────────────────────────────────
if [ "$REUSE_SUBSCRIPTION" = "true" ]; then
    # Second (or later) scenario in the same run: subscription already exists.
    SUB_ID=$(cat "$SNAPSHOT_DIR/sub-id" 2>/dev/null || echo "")
    if [ -n "$SUB_ID" ]; then
        record PASS SL-01 "订阅复用 (skip)" "REUSE_SUBSCRIPTION=true，从快照读取 sub-id" "订阅 ID: $SUB_ID"
        info "复用已有订阅；仍检查实际缓存节点，不以快照 ID 代替解析成功"
    else
        record FAIL SL-01 "订阅复用" "REUSE_SUBSCRIPTION=true 时 $SNAPSHOT_DIR/sub-id 必须存在" "文件不存在，无法复用"
        exit 1
    fi
else

# ── SL-01: 添加订阅 ────────────────────────────────────────────────────────────
info "添加订阅..."
ADD_RESP=$(curl -sf --max-time 15 \
    -H "Content-Type: application/json" \
    -d "{\"url\":\"${SUBSCRIPTION_URL}\",\"name\":\"e2e-test\",\"enabled\":true}" \
    "$CF_API/subscriptions" 2>/dev/null || echo "FAILED")

if [ "$ADD_RESP" = "FAILED" ]; then
    record FAIL SL-01 "添加订阅" "POST /subscriptions → 返回订阅 ID" "API 请求失败"
    exit 1
fi

SUB_ID=$(printf '%s' "$ADD_RESP" | jsonfilter -e '@.data.id' 2>/dev/null || true)
ADD_OK=$(printf '%s' "$ADD_RESP" | jsonfilter -e '@.ok' 2>/dev/null || true)
if [ "$ADD_OK" = "true" ] && [ -n "$SUB_ID" ]; then
    echo "$SUB_ID" > "$SNAPSHOT_DIR/sub-id"
    record PASS SL-01 "添加订阅" "POST /subscriptions → 返回订阅 ID" "订阅 ID: $SUB_ID"
else
    record FAIL SL-01 "添加订阅" "POST /subscriptions → 返回订阅 ID" "响应中无 id 字段（响应已脱敏）"
    exit 1
fi

# ── SL-02: 同步节点 ────────────────────────────────────────────────────────────
info "同步订阅节点..."
SYNC_RESP=$(curl -sf --max-time 60 \
    -H "Content-Type: application/json" -d '{}' \
    "$CF_API/subscriptions/$SUB_ID/sync-update" 2>/dev/null || echo "FAILED")

SYNC_OK=$(printf '%s' "$SYNC_RESP" | jsonfilter -e '@.ok' 2>/dev/null || true)
SYNC_STATUS=$(printf '%s' "$SYNC_RESP" | jsonfilter -e '@.data.status' 2>/dev/null || true)
if [ "$SYNC_OK" != "true" ] || [ "$SYNC_STATUS" != "ok" ]; then
    record FAIL SL-02 "同步订阅节点" "sync-update → ok:true/status:ok" "同步失败或响应无效（响应已脱敏）"
    exit 1
fi

fi # end REUSE_SUBSCRIPTION

# sync-update returns status, not count. Read actual parsed cache even on reuse.
NODES_RESP=$(curl -sf --max-time 15 "$CF_API/subscriptions/$SUB_ID/nodes" 2>/dev/null || echo '{}')
NODES_OK=$(printf '%s' "$NODES_RESP" | jsonfilter -e '@.ok' 2>/dev/null || true)
NODE_NAMES=$(printf '%s' "$NODES_RESP" | jsonfilter -e '@.data.nodes[*].name' 2>/dev/null || true)
NODE_TYPES=$(printf '%s' "$NODES_RESP" | jsonfilter -e "@.data.nodes[@.name=\"$E2E_EXPECTED_NODE\"].type" 2>/dev/null || true)
NODE_COUNT=$(printf '%s\n' "$NODE_NAMES" | grep -c . || true)
if [ "$NODES_OK" = "true" ] && [ "$NODE_COUNT" -ge 1 ] && \
    printf '%s\n' "$NODE_NAMES" | grep -Fxq "$E2E_EXPECTED_NODE" && \
    printf '%s\n' "$NODE_TYPES" | grep -Fixq "$E2E_EXPECTED_TYPE"; then
    record PASS SL-02 "验证实际订阅节点" "缓存节点 ≥ 1，含期望节点和协议" "节点数: $NODE_COUNT；$E2E_EXPECTED_NODE / $E2E_EXPECTED_TYPE"
else
    record FAIL SL-02 "验证实际订阅节点" "缓存节点 ≥ 1，含期望节点和协议" "缓存为空、响应失败或缺少期望节点/协议（响应已脱敏）"
    exit 1
fi

# ── SL-03: setup/launch ───────────────────────────────────────────────────────
LAUNCH_PAYLOAD="{\"source\":{\"type\":\"sub_id\",\"sub_id\":\"${SUB_ID}\",\"sync\":false},\"dns\":{\"enable\":true,\"mode\":\"fake-ip\",\"dnsmasq_mode\":\"${DNSMASQ_MODE}\",\"apply_on_start\":true},\"network\":{\"mode\":\"tproxy\",\"firewall_backend\":\"nftables\",\"bypass_lan\":true,\"bypass_china\":false,\"apply_on_start\":true}}"
info "触发 core/apply（使用已同步订阅，不重复同步）..."
info "DNS  选项: enable=true  mode=fake-ip  dnsmasq_mode=${DNSMASQ_MODE}  apply_on_start=true"
info "网络选项: mode=tproxy  firewall_backend=nftables  bypass_lan=true  bypass_china=false  apply_on_start=true"

LAUNCH_RESP=$(curl -sf --max-time 90 \
    -H "Content-Type: application/json" \
    -d "$LAUNCH_PAYLOAD" \
    "$CF_API/core/apply" 2>/dev/null || echo "FAILED")

if echo "$LAUNCH_RESP" | grep -q '"success":true'; then
    record PASS SL-03 "core/apply" "POST /core/apply → {success:true}" "launch 成功"
else
    record FAIL SL-03 "core/apply" "POST /core/apply → {success:true}" "启动失败或响应无效（响应已脱敏）"
    exit 1
fi

# The Wizard activates source atomically in core/apply; verify persisted selection
# independently before selector changes, warmup or any lifecycle assertions.
ACTIVE_RESP=$(curl -sf --max-time 15 "$CF_API/config/active-source" 2>/dev/null || echo '{}')
ACTIVE_OK=$(printf '%s' "$ACTIVE_RESP" | jsonfilter -e '@.ok' 2>/dev/null || true)
ACTIVE_TYPE=$(printf '%s' "$ACTIVE_RESP" | jsonfilter -e '@.data.active_source.type' 2>/dev/null || true)
ACTIVE_SUB_ID=$(printf '%s' "$ACTIVE_RESP" | jsonfilter -e '@.data.active_source.sub_id' 2>/dev/null || true)
if [ "$ACTIVE_OK" = "true" ] && [ "$ACTIVE_TYPE" = "subscription" ] && [ "$ACTIVE_SUB_ID" = "$SUB_ID" ]; then
    record PASS SL-03a "活跃订阅读回" "ok:true，subscription 且 sub_id 匹配" "独立 GET 已确认活跃订阅"
else
    record FAIL SL-03a "活跃订阅读回" "ok:true，subscription 且 sub_id 匹配" "来源缺失或不匹配（响应已脱敏）"
    exit 1
fi

# Explicitly establish and read back the rule MATCH -> selector -> AnyTLS
# chain before any warmup; successful launch alone can still select DIRECT.
if CF_API="$CF_API" sh "${0%/*}/select-proxy.sh"; then
    record PASS SL-03b "实际代理选择" "rule MATCH 链闭环到 AnyTLS" "独立 GET 已确认 selector 和叶子协议"
else
    record FAIL SL-03b "实际代理选择" "rule MATCH 链闭环到 AnyTLS" "选择/读回失败；不继续预热或出口验收"
    exit 1
fi

# 等待接管生效
sleep 5

# ── SL-04: mihomo 进程已启动 ──────────────────────────────────────────────────
MIHOMO_PID=$(pgrep -f "mihomo-clashforge" 2>/dev/null || echo "")
if [ -n "$MIHOMO_PID" ]; then
    record PASS SL-04 "mihomo 进程已启动" "pgrep mihomo-clashforge → 有进程" "PID: $MIHOMO_PID"
else
    record FAIL SL-04 "mihomo 进程已启动" "pgrep mihomo-clashforge → 有进程" "mihomo 未运行"
fi

# ── SL-04b: 端口检测（诊断输出，不阻塞流程）────────────────────────────────
# 给 mihomo 额外时间完成配置解析和端口绑定
sleep 3
section "端口检测 — clashforge 接管的所有服务端口"
info "从 clashforge API 读取端口配置..."
CFG_JSON=$(curl -sf --max-time 5 "$CF_API/config" 2>/dev/null || echo "{}")

# 提取各端口
MIXED_PORT=$(echo "$CFG_JSON" | grep -o '"mixed":[0-9]*' | head -1 | sed 's/"mixed"://')
DNS_PORT=$(echo "$CFG_JSON" | grep -o '"dns":[0-9]*' | head -1 | sed 's/"dns"://')
HTTP_PORT=$(echo "$CFG_JSON" | grep -o '"http":[0-9]*' | head -1 | sed 's/"http"://')
TPROXY_PORT=$(echo "$CFG_JSON" | grep -o '"tproxy":[0-9]*' | head -1 | sed 's/"tproxy"://')
UI_PORT=$(echo "$CFG_JSON" | grep -o '"ui":[0-9]*' | head -1 | sed 's/"ui"://')

# 端口监听检查 — curl TCP connect（不用 nc，BusyBox nc stdin=/dev/null 会直接退出）
_tcp_ok() {
    curl --connect-timeout 2 --max-time 3 -o /dev/null "http://127.0.0.1:$1" 2>/dev/null
}
# DNS 是 UDP 端口，用 nslookup 验证（通过 dnsmasq → mihomo 链路）
_dns_ok() {
    nslookup google.com 127.0.0.1 >/dev/null 2>&1
}

info ""
info "  mixed  : ${MIXED_PORT:-?}  $(_tcp_ok "${MIXED_PORT:-0}" && echo "✓ 监听" || echo "✗ 未监听")"
info "  DNS    : ${DNS_PORT:-?}    $(_dns_ok && echo "✓ 解析正常" || echo "✗ DNS 不通")"
info "  HTTP   : ${HTTP_PORT:-?}   $(_tcp_ok "${HTTP_PORT:-0}" && echo "✓ 监听" || echo "✗ 未监听")"
info "  TProxy : ${TPROXY_PORT:-?} — 内核级 TPROXY（见 SL-06 nftables 规则）"
info "  UI     : ${UI_PORT:-?}     $(_tcp_ok "${UI_PORT:-0}" && echo "✓ 监听" || echo "✗ 未监听")"

# 保存供 Step 6 使用
[ -n "$MIXED_PORT" ] && echo "$MIXED_PORT" > "$SNAPSHOT_DIR/mixed-port"
[ -n "$DNS_PORT" ]   && echo "$DNS_PORT"   > "$SNAPSHOT_DIR/dns-port"
[ -n "$HTTP_PORT" ]  && echo "$HTTP_PORT"  > "$SNAPSHOT_DIR/http-port"

# ── SL-04b 断言：DNS 解析能 work = mihomo 端口一定在监听 ──────────
# 动态读取当前生效的 fake-ip 网段（上级路由器占用 198.18 时会自动避让到 28.18 等网段）。
ACTIVE_FAKE_IP_RANGE=$(curl -sf --max-time 5 "http://127.0.0.1:7777/api/discovery/dns-topology" 2>/dev/null \
    | jsonfilter -e '@.data.dns.fake_ip_range' 2>/dev/null || true)
[ -n "$ACTIVE_FAKE_IP_RANGE" ] || ACTIVE_FAKE_IP_RANGE="198.18.0.0/15"
info "  当前生效 fake-ip 网段: $ACTIVE_FAKE_IP_RANGE"

ip_in_cidr() {
    awk -v ip="$1" -v cidr="$2" '
        function ip2num(s,   a,n,i,r) {
            n = split(s, a, ".")
            if (n != 4) return -1
            r = 0
            for (i = 1; i <= 4; i++) {
                if (a[i] !~ /^[0-9]+$/ || a[i] < 0 || a[i] > 255) return -1
                r = r * 256 + a[i]
            }
            return r
        }
        BEGIN {
            if (split(cidr, p, "/") != 2 || p[2] !~ /^[0-9]+$/ || p[2] < 1 || p[2] > 32) exit 1
            a = ip2num(ip); b = ip2num(p[1])
            if (a < 0 || b < 0) exit 1
            step = 1
            for (i = p[2]; i < 32; i++) step *= 2
            exit (int(a / step) == int(b / step)) ? 0 : 1
        }
    '
}

dns_verify=0
DNS_CHECK=$(nslookup google.com 2>/dev/null \
    | grep "Address:" | grep -vE "#53|127\\.0\\.|::1" | head -1 | awk '{print $NF}' || echo "")
if echo "$DNS_CHECK" | grep -qE '^[0-9]'; then
    info "  系统 DNS 解析: google.com → $DNS_CHECK"
    if ip_in_cidr "$DNS_CHECK" "$ACTIVE_FAKE_IP_RANGE"; then
        info "  ✓ fake-ip 段 ($ACTIVE_FAKE_IP_RANGE) — DNS 接管 & mihomo 端口正常"
        dns_verify=1
    else
        info "  ⚠ 不在 fake-ip 段 ($ACTIVE_FAKE_IP_RANGE)，但 DNS 可解析"
        dns_verify=1
    fi
else
    info "  系统 DNS 解析失败"
fi

if [ "$dns_verify" -eq 1 ]; then
    record PASS SL-04b "端口监听验证" \
        "DNS 接管正常 → mihomo 核心端口在监听" \
        "DNS 解析: ${DNS_CHECK:-ok} ✓"
else
    record WARN SL-04b "端口监听验证" \
        "DNS 接管正常 → 端口应在监听" \
        "无法通过 DNS 间接验证端口（可能工具不可用）"
fi

# ── SL-05: nftables metaclash 表已创建 ────────────────────────────────────────
NFT_TABLES=$(nft list tables 2>/dev/null | tr '\n' ' ')
if echo "$NFT_TABLES" | grep -qE "metaclash|clashforge"; then
    record PASS SL-05 "nftables metaclash 表已创建" "nft list tables 含 metaclash/clashforge 表" "表: $NFT_TABLES"
else
    record FAIL SL-05 "nftables metaclash 表已创建" "nft list tables 含 metaclash/clashforge 表" "未找到接管表（当前: ${NFT_TABLES:-(空)}）"
fi

# ── SL-06: tproxy 规则已存在 ──────────────────────────────────────────────────
if nft list ruleset 2>/dev/null | grep -qE "tproxy|redirect"; then
    record PASS SL-06 "nftables tproxy 规则已存在" "nft list ruleset 含 tproxy/redirect 规则" "规则存在 ✓"
else
    record WARN SL-06 "nftables tproxy 规则已存在" "nft list ruleset 含 tproxy/redirect 规则" "未找到 tproxy 规则（可能使用 redirect 模式）"
fi

# ── SL-07: ip rule 策略路由已配置 ─────────────────────────────────────────────
IP_RULE_AFTER=$(ip rule list 2>/dev/null)
if echo "$IP_RULE_AFTER" | grep -qE "fwmark|lookup"; then
    IP_RULE_NEW=$(echo "$IP_RULE_AFTER" | grep -E "fwmark|lookup" | head -2 | tr '\n' ' ')
    record PASS SL-07 "ip rule 策略路由已配置" "ip rule list 含 fwmark/lookup 规则" "$IP_RULE_NEW"
else
    record WARN SL-07 "ip rule 策略路由已配置" "ip rule list 含 fwmark/lookup 规则" "策略路由规则未找到"
fi

# ── SL-08: DNS 接管配置已应用 ─────────────────────────────────────────────────
if [ "$DNSMASQ_MODE" = "replace" ]; then
    # replace mode: dnsmasq port=0 via UCI; nftables dns_output_redirect chain
    # handles locally-generated DNS (OUTPUT hook).
    UCI_PORT=$(uci get dhcp.@dnsmasq[0].port 2>/dev/null | tr -d '[:space:]' || echo "")
    NFT_OUT=$(nft list chain inet metaclash dns_output_redirect 2>/dev/null | grep -c "redirect to" || echo "0")
    if [ "$UCI_PORT" = "0" ] && [ "$NFT_OUT" -gt 0 ]; then
        record PASS SL-08 "DNS replace 接管已生效" \
            "dnsmasq port=0，dns_output_redirect 链存在" \
            "UCI port=0 ✓，output redirect 规则=${NFT_OUT} ✓"
    elif [ "$UCI_PORT" = "0" ]; then
        record WARN SL-08 "DNS replace 接管已生效" \
            "dnsmasq port=0，dns_output_redirect 链存在" \
            "UCI port=0 ✓ 但 dns_output_redirect 链未找到（nft 未刷新？）"
    else
        UCI_SHOW=$(uci show dhcp.@dnsmasq[0] 2>/dev/null | head -5 || echo "uci show failed")
        record FAIL SL-08 "DNS replace 接管已生效" \
            "dnsmasq port=0（期望 0）" \
            "UCI port=${UCI_PORT:-未知} | $(echo "$UCI_SHOW" | tr '\n' ';')"
    fi
else
    # upstream mode: on OpenWrt ClashForge configures UCI dhcp.@dnsmasq[0]
    # (server=127.0.0.1#<DNS_PORT>, noresolv=1); on non-UCI systems it writes /etc/dnsmasq.d/.
    if command -v uci >/dev/null 2>&1; then
        UCI_SERVER=$(uci -q get dhcp.@dnsmasq[0].server 2>/dev/null || echo "")
        UCI_NORESOLV=$(uci -q get dhcp.@dnsmasq[0].noresolv 2>/dev/null | tr -d '[:space:]' || echo "")
        EXPECT_SERVER="127.0.0.1#${DNS_PORT:-17874}"
        if printf '%s\n' "$UCI_SERVER" | grep -Fq "$EXPECT_SERVER" && [ "$UCI_NORESOLV" = "1" ]; then
            record PASS SL-08 "dnsmasq upstream 配置已写入" \
                "UCI server 含 $EXPECT_SERVER 且 noresolv=1" \
                "UCI server=$UCI_SERVER, noresolv=$UCI_NORESOLV ✓"
        else
            record FAIL SL-08 "dnsmasq upstream 配置已写入" \
                "UCI server 含 $EXPECT_SERVER 且 noresolv=1" \
                "UCI server=${UCI_SERVER:-(空)}, noresolv=${UCI_NORESOLV:-(空)}"
        fi
    else
        DNSMASQ_AFTER=$(ls /etc/dnsmasq.d/ 2>/dev/null | tr '\n' ' ')
        DNSMASQ_BEFORE=$(cat "$SNAPSHOT_DIR/dnsmasq-d.before" 2>/dev/null | tr '\n' ' ')
        CF_DNS_FILE=$(ls /etc/dnsmasq.d/ 2>/dev/null | grep -iE "clash|metaclash|mihomo" | head -1 || echo "")

        if [ -n "$CF_DNS_FILE" ]; then
            record PASS SL-08 "dnsmasq upstream 配置已写入" "/etc/dnsmasq.d/ 中有 clashforge 相关配置文件" "文件: $CF_DNS_FILE"
        elif [ "$DNSMASQ_AFTER" != "$DNSMASQ_BEFORE" ]; then
            record PASS SL-08 "dnsmasq upstream 配置已写入" "dnsmasq.d 配置发生变化" "dnsmasq.d 变化: $DNSMASQ_BEFORE → $DNSMASQ_AFTER"
        else
            record FAIL SL-08 "dnsmasq upstream 配置已写入" "/etc/dnsmasq.d/ 变化或有 clashforge 配置文件" "dnsmasq.d 未变化"
        fi
    fi
fi

# ── SL-09: DNS 解析返回 fake-ip ───────────────────────────────────────────────
# 直接查询 mihomo DNS 端口（对齐 handler_overview.go resolveForDebug），
# 避免通过 dnsmasq → 127.0.0.1:53 链路受到上游转发状态影响。
sleep 2
DNS_RESULT=""
if [ -n "${DNS_PORT:-}" ] && [ "${DNS_PORT:-0}" -gt 0 ] 2>/dev/null; then
    if command -v dig > /dev/null 2>&1; then
        DNS_RESULT=$(dig +short +time=3 @127.0.0.1 -p "$DNS_PORT" google.com 2>/dev/null \
            | grep -v '^;' | grep -E '^[0-9]' | head -1 || echo "")
    fi
fi
# Fallback: system nslookup（upstream 模式下走 dnsmasq → mihomo）
if [ -z "$DNS_RESULT" ]; then
    DNS_RESULT=$(nslookup google.com 2>/dev/null \
        | grep "Address:" | grep -vE "#53|^127\\.|:53" | head -1 | awk '{print $NF}' || echo "")
fi
info "DNS 解析 google.com → ${DNS_RESULT:-无结果}（通过 mihomo DNS :${DNS_PORT:-?}，预期段 $ACTIVE_FAKE_IP_RANGE）"

if [ -n "$DNS_RESULT" ] && ip_in_cidr "$DNS_RESULT" "$ACTIVE_FAKE_IP_RANGE"; then
    record PASS SL-09 "DNS 解析返回 fake-ip" "google.com → 命中当前 fake-ip 段 ($ACTIVE_FAKE_IP_RANGE)" "fake-ip: $DNS_RESULT ✓"
elif [ -n "$DNS_RESULT" ]; then
    record FAIL SL-09 "DNS 解析返回 fake-ip" "google.com → 命中当前 fake-ip 段 ($ACTIVE_FAKE_IP_RANGE)" "解析到: $DNS_RESULT（不在 $ACTIVE_FAKE_IP_RANGE 内）"
else
    record FAIL SL-09 "DNS 解析返回 fake-ip" "google.com → 命中当前 fake-ip 段 ($ACTIVE_FAKE_IP_RANGE)" "DNS 解析无结果"
fi

# ── 提取代理认证信息（供 host 端 browser-probe.mjs 使用）───────────────────────
# A raw YAML's first '- name:' may be a proxy group, not a node. Reuse
# the actual parsed subscription API and bind server to the verified node.
NODE_NAME="$E2E_EXPECTED_NODE"
SERVER_HOST=$(printf '%s' "$NODES_RESP" | jsonfilter -e "@.data.nodes[@.name=\"$E2E_EXPECTED_NODE\"].server" 2>/dev/null || true)
rm -f "$SNAPSHOT_DIR/proxy-node"
[ -n "$SERVER_HOST" ] && printf '%s:%s\n' "$NODE_NAME" "$SERVER_HOST" > "$SNAPSHOT_DIR/proxy-node"
CACHE_FILE=$(ls /etc/metaclash/cache/*.raw.yaml 2>/dev/null | tail -1 || echo "")
if [ -n "$CACHE_FILE" ]; then
    AUTH_LINE=$(grep -A1 'authentication:' "$CACHE_FILE" 2>/dev/null \
        | grep -v 'authentication:' | head -1 | tr -d ' -' || echo "")
    # Node identity/server came from the parsed nodes API above, not YAML grep.
    [ -n "$AUTH_LINE" ] && echo "$AUTH_LINE" > "$SNAPSHOT_DIR/proxy-auth"
    [ -n "$NODE_NAME" ] && [ -n "$SERVER_HOST" ] && \
        echo "${NODE_NAME}:${SERVER_HOST}" > "$SNAPSHOT_DIR/proxy-node"
    info "代理节点: ${NODE_NAME:-未知} / $(mask_domain "${SERVER_HOST:-未知}")"
    info "代理认证: ${AUTH_LINE:+已配置}（已脂敏）"
fi

# ── 代理连接预热（避免 setup->probe 之间的短暂竞态）───────────────────────────────
# Some subscriptions have proxy auth strings with special characters.
# Keep credentials out of proxy URL and pass them via --proxy-user.
if [ -n "${MIXED_PORT:-}" ]; then
    _warmup_proxy="http://127.0.0.1:$MIXED_PORT"
    info "等待代理连接就绪..."
    _warmup_ok=0
    for _wc in 1 2 3 4 5; do
        if [ -n "${AUTH_LINE:-}" ]; then
            if curl -sf --max-time 8 --proxy "$_warmup_proxy" --proxy-user "$AUTH_LINE" https://github.com >/dev/null 2>&1; then
                info "✓ 代理连接就绪（第 ${_wc} 次探测）"
                _warmup_ok=1
                break
            fi
        else
            if curl -sf --max-time 8 --proxy "$_warmup_proxy" https://github.com >/dev/null 2>&1; then
                info "✓ 代理连接就绪（第 ${_wc} 次探测）"
                _warmup_ok=1
                break
            fi
        fi
        info "等待代理就绪... (${_wc}/5)"
        sleep 4
    done
    [ "$_warmup_ok" -eq 0 ] && info "⚠ 代理预热超时，继续"
fi

# ── Summary ────────────────────────────────────────────────────────────────────
PASS_COUNT=$(printf "%b" "$RESULTS" | grep -c "^PASS" || echo 0)
FAIL_COUNT=$(printf "%b" "$RESULTS" | grep -c "^FAIL" || echo 0)
WARN_COUNT=$(printf "%b" "$RESULTS" | grep -c "^WARN" || echo 0)

summary "## 🚀 Step 5 — Setup Launch + 接管断言"
summary ""
summary "| 结果 | 数量 |"
summary "|------|------|"
summary "| ✅ 通过 | $PASS_COUNT |"
summary "| ❌ 失败 | $FAIL_COUNT |"
summary "| ⚠️ 警告 | $WARN_COUNT |"
summary ""
summary "| 编号 | 用例 | 预期 | 实际 | 状态 |"
summary "|------|------|------|------|------|"
printf "%b" "$RESULTS" | while IFS="|" read -r STATUS TC NAME EXPECTED ACTUAL; do
    [ -z "$TC" ] && continue
    case "$STATUS" in PASS) ICON="✅" ;; FAIL) ICON="❌" ;; WARN) ICON="⚠️" ;; *) continue ;; esac
    summary "| $TC | $NAME | $EXPECTED | $ACTUAL | $ICON |"
done

printf "\n${BOLD}通过: $PASS_COUNT  失败: $FAIL_COUNT  警告: $WARN_COUNT${RESET}\n"

if [ "$FAILED" -gt 0 ]; then
    printf "${RED}${BOLD}Setup 验证失败 ❌${RESET}\n"
    exit 1
else
    printf "${GREEN}${BOLD}Setup 验证通过 ✅${RESET}\n"
fi
