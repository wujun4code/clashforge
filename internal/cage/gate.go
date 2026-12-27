package cage

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog/log"
	"github.com/wujun4code/clashforge/internal/config"
)

const (
	defaultGateCheckInterval = 30 * time.Second
	defaultGateLeaseTTL      = 90 * time.Second
	defaultGateProbeDomain   = "cloudflare.com"
	defaultGateTraceURL      = "https://1.1.1.1/cdn-cgi/trace"
)

// GateCheckItem records the result of one individual EgressGate verification step.
type GateCheckItem struct {
	Name   string `json:"name"`
	Label  string `json:"label"`
	OK     bool   `json:"ok"`
	Detail string `json:"detail,omitempty"`
	Error  string `json:"error,omitempty"`
}

// GateDeviceStatus is the live EgressGate state snapshot for a single Cage device.
type GateDeviceStatus struct {
	DeviceID       string               `json:"device_id"`
	Name           string               `json:"name"`
	IP             string               `json:"ip"`
	MAC            string               `json:"mac,omitempty"`
	LockedProxy    string               `json:"locked_proxy"`
	Enabled        bool                 `json:"enabled"`
	State          config.CageGateState `json:"state"`
	Checks         []GateCheckItem      `json:"checks,omitempty"`
	ExitIP         string               `json:"exit_ip,omitempty"`
	ExitCountry    string               `json:"exit_country,omitempty"`
	CheckedAt      *time.Time           `json:"checked_at,omitempty"`
	LeaseExpiresAt *time.Time           `json:"lease_expires_at,omitempty"`
	LastError      string               `json:"last_error,omitempty"`
}

// EgressGateConfig configures the router-side Cage EgressGate state machine.
type EgressGateConfig struct {
	CheckInterval time.Duration
	LeaseTTL      time.Duration
	ProbeDomain   string
	TraceURL      string

	CoreReady     func() bool
	FirewallReady func() bool
	ExchangeDNS   func(ctx context.Context, d config.CageDevice, wireQuery []byte) ([]byte, error)
	CheckProxy    func(ctx context.Context, d config.CageDevice) error
	ProbeEgress   func(ctx context.Context, d config.CageDevice) (exitIP, exitCountry string, err error)
	OnStateChange func(openIPs []string)
}

type gateEntry struct {
	device         config.CageDevice
	state          config.CageGateState
	checks         []GateCheckItem
	exitIP         string
	exitCountry    string
	checkedAt      *time.Time
	leaseExpiresAt *time.Time
	lastError      string
}

// EgressGate implements a fail-closed, lease-based state machine (`closed` -> `checking` -> `open`)
// for every Cage device and synchronizes `@cage_vms_open` with nftables on every transition.
type EgressGate struct {
	cfg EgressGateConfig

	mu      sync.RWMutex
	entries map[string]*gateEntry // keyed by device.ID
	running bool
	cancel  context.CancelFunc
	wg      sync.WaitGroup
}

// NewEgressGate creates a new fail-closed EgressGate state machine.
func NewEgressGate(cfg EgressGateConfig) *EgressGate {
	if cfg.CheckInterval <= 0 {
		cfg.CheckInterval = defaultGateCheckInterval
	}
	if cfg.LeaseTTL <= 0 {
		cfg.LeaseTTL = defaultGateLeaseTTL
	}
	if strings.TrimSpace(cfg.ProbeDomain) == "" {
		cfg.ProbeDomain = defaultGateProbeDomain
	}
	if strings.TrimSpace(cfg.TraceURL) == "" {
		cfg.TraceURL = defaultGateTraceURL
	}
	return &EgressGate{
		cfg:     cfg,
		entries: map[string]*gateEntry{},
	}
}

// SyncDevices reconciles managed Cage devices.
// Any new device defaults to `closed`; any device whose IP, LockedProxy,
// ListenerPort, or Enabled flag changed is IMMEDIATELY dropped back to `closed`.
func (g *EgressGate) SyncDevices(devices []config.CageDevice) {
	g.mu.Lock()
	next := make(map[string]*gateEntry, len(devices))
	changed := false

	for _, d := range devices {
		prev, exists := g.entries[d.ID]
		if !exists {
			next[d.ID] = &gateEntry{
				device: d,
				state:  config.CageGateClosed,
			}
			changed = true
			continue
		}

		// Security invariant: any change to IP, proxy binding, port, or enabled status
		// immediately revokes an open gate.
		identityChanged := prev.device.IP != d.IP ||
			prev.device.LockedProxy != d.LockedProxy ||
			prev.device.ListenerPort != d.ListenerPort ||
			prev.device.Enabled != d.Enabled

		if identityChanged || !d.Enabled {
			if prev.state == config.CageGateOpen {
				changed = true
			}
			next[d.ID] = &gateEntry{
				device:    d,
				state:     config.CageGateClosed,
				lastError: "配置变更，已重置为 closed 等待重新自检",
			}
		} else {
			prev.device = d
			next[d.ID] = prev
		}
	}

	if len(g.entries) != len(next) {
		changed = true
	}
	g.entries = next
	openIPs := g.collectOpenIPsLocked()
	g.mu.Unlock()

	if changed && g.cfg.OnStateChange != nil {
		g.cfg.OnStateChange(openIPs)
	}
}

// CloseAll immediately transitions every Cage device to `closed` (fail-closed)
// and synchronizes nftables to empty `@cage_vms_open`.
func (g *EgressGate) CloseAll(reason string) {
	g.mu.Lock()
	for _, e := range g.entries {
		e.state = config.CageGateClosed
		e.leaseExpiresAt = nil
		if reason != "" {
			e.lastError = reason
		}
	}
	g.mu.Unlock()

	log.Warn().Str("reason", reason).Msg("cage/gate: 所有 Cage 设备已立即切回 CLOSED（Fail-Closed）")
	if g.cfg.OnStateChange != nil {
		g.cfg.OnStateChange(nil)
	}
}

// IsOpen reports whether the specified Cage device currently holds a valid open lease.
func (g *EgressGate) IsOpen(deviceID string) bool {
	g.mu.RLock()
	defer g.mu.RUnlock()
	e, ok := g.entries[deviceID]
	if !ok || !e.device.Enabled || e.state != config.CageGateOpen {
		return false
	}
	if e.leaseExpiresAt != nil && time.Now().After(*e.leaseExpiresAt) {
		return false
	}
	return true
}

// OpenIPs returns a sorted slice of IPv4 addresses currently in `open` state with valid leases.
func (g *EgressGate) OpenIPs() []string {
	g.mu.RLock()
	defer g.mu.RUnlock()
	return g.collectOpenIPsLocked()
}

func (g *EgressGate) collectOpenIPsLocked() []string {
	now := time.Now()
	ips := make([]string, 0, len(g.entries))
	for _, e := range g.entries {
		if !e.device.Enabled || e.state != config.CageGateOpen {
			continue
		}
		if e.leaseExpiresAt != nil && now.After(*e.leaseExpiresAt) {
			continue
		}
		if ip := strings.TrimSpace(e.device.IP); ip != "" {
			ips = append(ips, ip)
		}
	}
	sort.Strings(ips)
	return ips
}

// Statuses returns snapshots of all tracked Cage devices sorted by IP.
func (g *EgressGate) Statuses() []GateDeviceStatus {
	g.mu.RLock()
	defer g.mu.RUnlock()
	out := make([]GateDeviceStatus, 0, len(g.entries))
	for _, e := range g.entries {
		out = append(out, snapshotEntry(e))
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].IP < out[j].IP
	})
	return out
}

// Status returns the snapshot for one Cage device by ID.
func (g *EgressGate) Status(deviceID string) (GateDeviceStatus, bool) {
	g.mu.RLock()
	defer g.mu.RUnlock()
	e, ok := g.entries[deviceID]
	if !ok {
		return GateDeviceStatus{}, false
	}
	return snapshotEntry(e), true
}

func snapshotEntry(e *gateEntry) GateDeviceStatus {
	st := GateDeviceStatus{
		DeviceID:    e.device.ID,
		Name:        e.device.Name,
		IP:          e.device.IP,
		MAC:         e.device.MAC,
		LockedProxy: e.device.LockedProxy,
		Enabled:     e.device.Enabled,
		State:       e.state,
		Checks:      append([]GateCheckItem(nil), e.checks...),
		ExitIP:      e.exitIP,
		ExitCountry: e.exitCountry,
		LastError:   e.lastError,
	}
	if e.checkedAt != nil {
		t := *e.checkedAt
		st.CheckedAt = &t
	}
	if e.leaseExpiresAt != nil {
		t := *e.leaseExpiresAt
		st.LeaseExpiresAt = &t
	}
	return st
}

// CheckDevice runs all 4 mandatory Cage EgressGate verifications for a single device.
func (g *EgressGate) CheckDevice(ctx context.Context, deviceID string) (GateDeviceStatus, error) {
	g.mu.Lock()
	e, ok := g.entries[deviceID]
	if !ok {
		g.mu.Unlock()
		return GateDeviceStatus{}, fmt.Errorf("cage device %q not found", deviceID)
	}
	if !e.device.Enabled {
		e.state = config.CageGateClosed
		e.leaseExpiresAt = nil
		e.lastError = "设备未启用 Cage 模式"
		snap := snapshotEntry(e)
		openIPs := g.collectOpenIPsLocked()
		g.mu.Unlock()
		if g.cfg.OnStateChange != nil {
			g.cfg.OnStateChange(openIPs)
		}
		return snap, nil
	}
	device := e.device
	prevExitCountry := e.exitCountry
	// Transition closed -> checking immediately (healthy open lease renewals stay open during the probe
	// unless the lease already expired, preventing TCP flap on 30s renewals).
	if e.state != config.CageGateOpen || (e.leaseExpiresAt != nil && time.Now().After(*e.leaseExpiresAt)) {
		e.state = config.CageGateChecking
	}
	g.mu.Unlock()

	checks := make([]GateCheckItem, 0, 4)
	allPassed := true
	var firstErr string

	record := func(item GateCheckItem) {
		checks = append(checks, item)
		if !item.OK {
			allPassed = false
			if firstErr == "" {
				firstErr = item.Error
				if firstErr == "" {
					firstErr = item.Label + " 失败"
				}
			}
		}
	}

	// 1. Proxy connectivity check
	if g.cfg.CoreReady != nil && !g.cfg.CoreReady() {
		record(GateCheckItem{
			Name:  "proxy_connectivity",
			Label: "锁定节点连通性",
			OK:    false,
			Error: "mihomo 内核未运行",
		})
	} else if err := g.runProxyCheck(ctx, device); err != nil {
		record(GateCheckItem{
			Name:  "proxy_connectivity",
			Label: "锁定节点连通性",
			OK:    false,
			Error: err.Error(),
		})
	} else {
		record(GateCheckItem{
			Name:   "proxy_connectivity",
			Label:  "锁定节点连通性",
			OK:     true,
			Detail: fmt.Sprintf("锁定节点 %s (listener 127.0.0.1:%d) 可达", device.LockedProxy, device.ListenerPort),
		})
	}

	// 2. Tunneled DoH resolution check (must return real public non-fake-ip IPv4)
	if dohDetail, err := g.runDoHCheck(ctx, device); err != nil {
		record(GateCheckItem{
			Name:  "doh_resolution",
			Label: "隧道 DoH 解析校验",
			OK:    false,
			Error: err.Error(),
		})
	} else {
		record(GateCheckItem{
			Name:   "doh_resolution",
			Label:  "隧道 DoH 解析校验",
			OK:     true,
			Detail: dohDetail,
		})
	}

	// 3. Exit IP / Region consistency check (must be non-CN public IP)
	exitIP, exitCountry, egressErr := g.runEgressProbe(ctx, device)
	if egressErr != nil {
		record(GateCheckItem{
			Name:  "exit_ip_consistency",
			Label: "出口 IP 与地区一致性",
			OK:    false,
			Error: egressErr.Error(),
		})
	} else if strings.EqualFold(exitCountry, "CN") {
		record(GateCheckItem{
			Name:  "exit_ip_consistency",
			Label: "出口 IP 与地区一致性",
			OK:    false,
			Error: fmt.Sprintf("检测到中国大陆出口 (%s / CN)，疑似发生直连泄漏", exitIP),
		})
	} else if prevExitCountry != "" && exitCountry != "" && !strings.EqualFold(prevExitCountry, exitCountry) {
		record(GateCheckItem{
			Name:  "exit_ip_consistency",
			Label: "出口 IP 与地区一致性",
			OK:    false,
			Error: fmt.Sprintf("出口地区发生漂移 (%s → %s, IP %s)，触发 Fail-Closed", prevExitCountry, exitCountry, exitIP),
		})
	} else {
		record(GateCheckItem{
			Name:   "exit_ip_consistency",
			Label:  "出口 IP 与地区一致性",
			OK:     true,
			Detail: fmt.Sprintf("出口 IP %s (%s)", exitIP, exitCountry),
		})
	}

	// 4. Firewall Fail-Closed readiness check
	if g.cfg.FirewallReady != nil && !g.cfg.FirewallReady() {
		record(GateCheckItem{
			Name:  "firewall_ready",
			Label: "防火墙 Fail-Closed 就绪",
			OK:    false,
			Error: "nftables Cage 隔离规则未就绪",
		})
	} else {
		record(GateCheckItem{
			Name:   "firewall_ready",
			Label:  "防火墙 Fail-Closed 就绪",
			OK:     true,
			Detail: "nftables table inet clashforge_cage 已就绪",
		})
	}

	now := time.Now().UTC()
	var notify bool
	var openIPs []string
	var snap GateDeviceStatus

	g.mu.Lock()
	curr, exists := g.entries[deviceID]
	if exists {
		prevState := curr.state
		curr.checks = checks
		curr.checkedAt = &now
		if allPassed {
			exp := now.Add(g.cfg.LeaseTTL)
			curr.state = config.CageGateOpen
			curr.leaseExpiresAt = &exp
			curr.exitIP = exitIP
			curr.exitCountry = exitCountry
			curr.lastError = ""
		} else {
			curr.state = config.CageGateClosed
			curr.leaseExpiresAt = nil
			curr.lastError = firstErr
		}
		if prevState != curr.state {
			notify = true
		}
		openIPs = g.collectOpenIPsLocked()
		snap = snapshotEntry(curr)
	}
	g.mu.Unlock()

	if notify {
		log.Info().
			Str("device", device.Name).
			Str("ip", device.IP).
			Str("state", string(snap.State)).
			Str("exit_ip", snap.ExitIP).
			Str("exit_country", snap.ExitCountry).
			Str("error", snap.LastError).
			Msg("cage/gate: 设备 Gate 状态变更")
		if g.cfg.OnStateChange != nil {
			g.cfg.OnStateChange(openIPs)
		}
	}

	return snap, nil
}

// CheckAll verifies every enabled Cage device and returns their updated statuses.
func (g *EgressGate) CheckAll(ctx context.Context) []GateDeviceStatus {
	g.mu.RLock()
	ids := make([]string, 0, len(g.entries))
	for id, e := range g.entries {
		if e.device.Enabled {
			ids = append(ids, id)
		}
	}
	g.mu.RUnlock()

	var wg sync.WaitGroup
	for _, id := range ids {
		wg.Add(1)
		go func(devID string) {
			defer wg.Done()
			_, _ = g.CheckDevice(ctx, devID)
		}(id)
	}
	wg.Wait()
	return g.Statuses()
}

// CheckUntilOpen repeats CheckAll until every enabled device is open, the attempts
// run out, or ctx ends. A freshly (re)started mihomo accepts and then resets
// connections on its per-device listeners for a moment, so one early failure says
// nothing about the device. Gates stay closed between attempts.
func (g *EgressGate) CheckUntilOpen(ctx context.Context, attempts int, delay time.Duration) {
	for i := 0; i < attempts; i++ {
		if i > 0 {
			select {
			case <-ctx.Done():
				return
			case <-time.After(delay):
			}
		}
		allOpen := true
		for _, st := range g.CheckAll(ctx) {
			if st.Enabled && st.State != config.CageGateOpen {
				allOpen = false
			}
		}
		if allOpen {
			return
		}
	}
}

// Start launches the background lease expiration and periodic self-check loop.
func (g *EgressGate) Start(ctx context.Context) {
	g.mu.Lock()
	if g.running {
		g.mu.Unlock()
		return
	}
	runCtx, cancel := context.WithCancel(ctx)
	g.cancel = cancel
	g.running = true
	g.wg.Add(1)
	g.mu.Unlock()

	go g.loop(runCtx)
}

// Stop terminates the background self-check loop.
func (g *EgressGate) Stop() {
	g.mu.Lock()
	if !g.running {
		g.mu.Unlock()
		return
	}
	g.running = false
	cancel := g.cancel
	g.cancel = nil
	g.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	g.wg.Wait()
}

func (g *EgressGate) loop(ctx context.Context) {
	defer g.wg.Done()
	leaseTicker := time.NewTicker(5 * time.Second)
	checkTicker := time.NewTicker(g.cfg.CheckInterval)
	defer leaseTicker.Stop()
	defer checkTicker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-leaseTicker.C:
			g.expireStaleLeases()
		case <-checkTicker.C:
			if g.cfg.CoreReady != nil && !g.cfg.CoreReady() {
				g.CloseAll("mihomo 内核未运行")
				continue
			}
			checkCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
			g.CheckAll(checkCtx)
			cancel()
		}
	}
}

func (g *EgressGate) expireStaleLeases() {
	now := time.Now()
	g.mu.Lock()
	expired := false
	for _, e := range g.entries {
		if e.state == config.CageGateOpen && e.leaseExpiresAt != nil && now.After(*e.leaseExpiresAt) {
			e.state = config.CageGateClosed
			e.leaseExpiresAt = nil
			e.lastError = "EgressGate 租约已过期，自动切回 closed"
			expired = true
		}
	}
	openIPs := g.collectOpenIPsLocked()
	g.mu.Unlock()

	if expired && g.cfg.OnStateChange != nil {
		log.Warn().Msg("cage/gate: 检测到 EgressGate 租约过期，已同步收紧防火墙集合")
		g.cfg.OnStateChange(openIPs)
	}
}

func (g *EgressGate) runProxyCheck(ctx context.Context, d config.CageDevice) error {
	if g.cfg.CheckProxy != nil {
		return g.cfg.CheckProxy(ctx, d)
	}
	if d.ListenerPort <= 0 {
		return errors.New("未分配独立 mihomo listener 端口")
	}
	dialer := &net.Dialer{Timeout: 3 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", fmt.Sprintf("127.0.0.1:%d", d.ListenerPort))
	if err != nil {
		return fmt.Errorf("无法连接本地锁定代理端口 127.0.0.1:%d: %w", d.ListenerPort, err)
	}
	_ = conn.Close()
	return nil
}

func (g *EgressGate) runDoHCheck(ctx context.Context, d config.CageDevice) (string, error) {
	if g.cfg.ExchangeDNS == nil {
		return "", errors.New("Cage DNS Gate 未初始化")
	}
	query := BuildDNSQuery(0x4347, g.cfg.ProbeDomain, dnsTypeA)
	resp, err := g.cfg.ExchangeDNS(ctx, d, query)
	if err != nil {
		return "", fmt.Errorf("经锁定隧道 DoH 查询 %s 失败: %w", g.cfg.ProbeDomain, err)
	}
	rcode, ips, err := ParseARecords(resp)
	if err != nil {
		return "", fmt.Errorf("解析 DoH 响应失败: %w", err)
	}
	if rcode != dnsRcodeNoError {
		return "", fmt.Errorf("DoH 返回非 NOERROR 状态码 (%d)", rcode)
	}
	if len(ips) == 0 {
		return "", fmt.Errorf("DoH 未返回任何 IPv4 A 记录")
	}
	for _, ip := range ips {
		if isFakeOrPrivateIPv4(ip) {
			return "", fmt.Errorf("DoH 返回非法/Fake-IP 地址 %s（疑似落入共享 DNS）", ip.String())
		}
	}
	return fmt.Sprintf("%s → %s", g.cfg.ProbeDomain, ips[0].String()), nil
}

func (g *EgressGate) runEgressProbe(ctx context.Context, d config.CageDevice) (string, string, error) {
	if g.cfg.ProbeEgress != nil {
		return g.cfg.ProbeEgress(ctx, d)
	}
	if d.ListenerPort <= 0 {
		return "", "", errors.New("未分配独立 mihomo listener 端口")
	}
	proxyURL, err := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", d.ListenerPort))
	if err != nil {
		return "", "", err
	}
	client := &http.Client{
		Transport: &http.Transport{
			Proxy:               http.ProxyURL(proxyURL),
			TLSHandshakeTimeout: 6 * time.Second,
		},
		Timeout: 8 * time.Second,
	}
	defer client.CloseIdleConnections()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, g.cfg.TraceURL, nil)
	if err != nil {
		return "", "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", "", fmt.Errorf("出口探测请求失败: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return "", "", fmt.Errorf("出口探测返回 HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if err != nil {
		return "", "", err
	}
	ip, loc := parseCloudflareTrace(string(body))
	if ip == "" {
		return "", "", errors.New("出口探测响应缺少 ip 字段")
	}
	return ip, loc, nil
}

func parseCloudflareTrace(body string) (ip, loc string) {
	for _, line := range strings.Split(body, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "ip=") {
			ip = strings.TrimSpace(strings.TrimPrefix(line, "ip="))
		} else if strings.HasPrefix(line, "loc=") {
			loc = strings.TrimSpace(strings.TrimPrefix(line, "loc="))
		}
	}
	return ip, loc
}

func isFakeOrPrivateIPv4(ip net.IP) bool {
	v4 := ip.To4()
	if v4 == nil {
		return true
	}
	// Reject loopback (127/8), RFC1918, link-local (169.254/16), CGNAT (100.64/10),
	// and Mihomo fake-ip ranges (198.18.0.0/15, 28.0.0.0/8, 29.0.0.0/8).
	switch {
	case v4[0] == 0 || v4[0] == 10 || v4[0] == 127:
		return true
	case v4[0] == 169 && v4[1] == 254:
		return true
	case v4[0] == 172 && v4[1] >= 16 && v4[1] <= 31:
		return true
	case v4[0] == 192 && v4[1] == 168:
		return true
	case v4[0] == 100 && v4[1] >= 64 && v4[1] <= 127:
		return true
	case v4[0] == 198 && (v4[1] == 18 || v4[1] == 19):
		return true
	case v4[0] == 28 || v4[0] == 29:
		return true
	}
	return false
}
