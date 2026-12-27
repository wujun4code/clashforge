package cage

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog/log"
	"github.com/wujun4code/clashforge/internal/config"
	"github.com/wujun4code/clashforge/internal/netfilter"
)

// ManagerOptions configures the unified Cage Mode runtime manager.
type ManagerOptions struct {
	Config    *config.MetaclashConfig
	CoreReady func() bool
	DHCP      *DHCPManager
	Firewall  *netfilter.CageNftables
	// QuarantineFor overrides how long addresses stay cut off after leaving Cage mode.
	QuarantineFor time.Duration
}

// SyncResult summarizes the outcome of syncing Cage Mode across DHCP, DNS Gate,
// nftables, and EgressGate.
type SyncResult struct {
	Devices         []config.CageDevice `json:"devices"`
	DHCPApplied     bool                `json:"dhcp_applied"`
	DHCPWarning     string              `json:"dhcp_warning,omitempty"`
	FirewallApplied bool                `json:"firewall_applied"`
	FirewallWarning string              `json:"firewall_warning,omitempty"`
	DNSGateRunning  bool                `json:"dns_gate_running"`
	DNSGateListen   string              `json:"dns_gate_listen,omitempty"`
	DNSGateWarning  string              `json:"dns_gate_warning,omitempty"`
	// Quarantine lists addresses that just left Cage mode and have no egress yet.
	Quarantine []QuarantinedAddress `json:"quarantine,omitempty"`
}

// Manager coordinates Cage device persistence, OpenWrt static DHCP locks,
// independent Cage DNS Gate (:1054), nftables hard isolation, and the
// EgressGate fail-closed state machine.
type Manager struct {
	mu       sync.RWMutex
	cfg      *config.MetaclashConfig
	dhcp     *DHCPManager
	firewall *netfilter.CageNftables
	dnsGate  *DNSGate
	gate     *EgressGate
	devices  []config.CageDevice
	started  bool

	// Latest background check started by StartCheck.
	checkCancel context.CancelFunc
	checkDone   chan struct{}

	quarantine    []QuarantinedAddress
	quarantineFor time.Duration
	releaseTimer  *time.Timer
	firewallMu    sync.Mutex // serializes syncFirewall
}

const (
	gateCheckBudget     = 20 * time.Second
	gateCheckAttempts   = 6
	gateCheckRetryDelay = time.Second
)

// NewManager initializes a Cage Manager and loads persisted Cage devices.
func NewManager(opts ManagerOptions) *Manager {
	dhcpMgr := opts.DHCP
	if dhcpMgr == nil {
		dhcpMgr = NewDHCPManager(nil)
	}
	fw := opts.Firewall
	if fw == nil {
		fw = netfilter.NewCageNftables(nil)
	}

	m := &Manager{
		cfg:      opts.Config,
		dhcp:     dhcpMgr,
		firewall: fw,
		devices:  []config.CageDevice{},

		quarantineFor: opts.QuarantineFor,
	}
	if m.quarantineFor <= 0 {
		m.quarantineFor = defaultQuarantine
	}

	cageDNSPort := config.DefaultCageDNSPort
	if opts.Config != nil {
		cageDNSPort = opts.Config.Ports.EffectiveCageDNS()
	}

	m.dnsGate = NewDNSGate(DNSGateConfig{
		ListenAddr:      fmt.Sprintf("0.0.0.0:%d", cageDNSPort),
		EnforceGateOpen: true,
		IsGateOpen: func(deviceID string) bool {
			return m.gate != nil && m.gate.IsOpen(deviceID)
		},
	})

	m.gate = NewEgressGate(EgressGateConfig{
		CoreReady: opts.CoreReady,
		FirewallReady: func() bool {
			return m.firewall.IsApplied()
		},
		ExchangeDNS: func(ctx context.Context, d config.CageDevice, wireQuery []byte) ([]byte, error) {
			return m.dnsGate.ExchangeDNS(ctx, d, wireQuery)
		},
		OnStateChange: func(openIPs []string) {
			if err := m.firewall.UpdateOpenVMs(openIPs); err != nil {
				log.Warn().Err(err).Msg("cage: 更新 nftables @cage_vms_open 失败")
			}
			m.persistGateStatuses()
		},
	})

	if opts.Config != nil {
		if loaded, err := config.LoadCageDevices(config.CageDevicesPath(opts.Config.Core.DataDir)); err == nil {
			m.devices = loaded
			m.dnsGate.UpdateDevices(loaded)
			m.gate.SyncDevices(loaded)
		} else {
			log.Warn().Err(err).Msg("cage: 加载持久化 Cage 设备失败")
		}

		now := time.Now()
		held, err := loadQuarantine(quarantinePath(opts.Config.Core.DataDir), now, m.quarantineFor)
		if err != nil {
			log.Warn().Err(err).Msg("cage: 加载隔离名单失败")
		}
		m.quarantine = nextQuarantine(held, nil, m.devices, now, 0)
	}

	return m
}

// ProtectBeforeTakeover installs the isolation rules for persisted devices. Call it
// before the proxy core and transparent takeover start, so a restarting router never
// forwards Cage traffic without them.
func (m *Manager) ProtectBeforeTakeover() error {
	_, err := m.syncFirewall()
	return err
}

// Start starts the background EgressGate lease monitor and, if enabled Cage
// devices exist, starts Cage DNS Gate and applies fail-closed firewall rules.
func (m *Manager) Start(ctx context.Context) error {
	m.mu.Lock()
	if m.started {
		m.mu.Unlock()
		return nil
	}
	m.started = true
	m.scheduleReleaseLocked()
	m.mu.Unlock()

	m.gate.Start(ctx)
	_, err := m.SyncRuntime(ctx, false)
	return err
}

// Stop stops background loops and the Cage DNS Gate listener.
// Note: Stopping ClashForge cleanly optionally keeps or cleans firewall via explicit Cleanup.
func (m *Manager) Stop() error {
	m.mu.Lock()
	m.started = false
	if m.checkCancel != nil {
		m.checkCancel()
	}
	checkDone := m.checkDone
	if m.releaseTimer != nil {
		m.releaseTimer.Stop() // the file keeps the entries for the next start
		m.releaseTimer = nil
	}
	m.mu.Unlock()

	if checkDone != nil {
		<-checkDone // it persists gate state, which must not happen after Stop
	}
	m.gate.Stop()
	return m.dnsGate.Stop()
}

// OnCoreStoppingOrCrashed immediately closes all EgressGates (fail-closed)
// while keeping `table inet clashforge_cage` active so VMs cannot leak via WAN!
func (m *Manager) OnCoreStoppingOrCrashed(reason string) {
	m.gate.CloseAll(reason)
}

// ListDevices returns all Cage devices enriched with live EgressGate state.
func (m *Manager) ListDevices() []config.CageDevice {
	m.mu.RLock()
	devices := append([]config.CageDevice(nil), m.devices...)
	m.mu.RUnlock()

	return m.enrichWithGateState(devices)
}

// Statuses returns live EgressGate statuses for all Cage devices.
func (m *Manager) Statuses() []GateDeviceStatus {
	return m.gate.Statuses()
}

// DNSGateStats returns live metrics for Cage DNS Gate.
func (m *Manager) DNSGateStats() DNSGateStats {
	return m.dnsGate.Stats()
}

// FirewallApplied reports whether `table inet clashforge_cage` is active.
func (m *Manager) FirewallApplied() bool {
	return m.firewall.IsApplied()
}

// ReplaceDevices validates, persists, and synchronizes a full Cage device list
// across OpenWrt static DHCP, Cage DNS Gate, nftables, and EgressGate, then starts
// a background EgressGate check.
func (m *Manager) ReplaceDevices(ctx context.Context, devices []config.CageDevice) (SyncResult, error) {
	res, err := m.ReplaceDevicesDeferCheck(ctx, devices)
	if err == nil {
		m.StartCheck()
	}
	return res, err
}

// ReplaceDevicesDeferCheck is ReplaceDevices without the check. Callers that still
// have to load the new mihomo config use it and call StartCheck afterwards, so no
// gate is judged against the outgoing core. Changed devices stay closed until then.
func (m *Manager) ReplaceDevicesDeferCheck(ctx context.Context, devices []config.CageDevice) (SyncResult, error) {
	normalized, err := config.NormalizeCageDevices(devices)
	if err != nil {
		return SyncResult{}, err
	}

	// Preserve CreatedAt from existing records when updating by ID or IP.
	m.mu.RLock()
	prevByID := map[string]config.CageDevice{}
	for _, old := range m.devices {
		prevByID[old.ID] = old
	}
	m.mu.RUnlock()

	now := time.Now().UTC()
	for i := range normalized {
		if old, ok := prevByID[normalized[i].ID]; ok {
			if !old.CreatedAt.IsZero() {
				normalized[i].CreatedAt = old.CreatedAt
			}
			normalized[i].UpdatedAt = now
		}
		// Any update resets gate_state to closed until verified.
		normalized[i].GateState = config.CageGateClosed
	}

	m.mu.Lock()
	dataDir := ""
	if m.cfg != nil {
		dataDir = m.cfg.Core.DataDir
	}
	held := nextQuarantine(m.quarantine, m.devices, normalized, time.Now(), m.quarantineFor)
	if dataDir != "" {
		// Recorded before anything is released, so a crash cannot skip the quarantine.
		if err := saveQuarantine(quarantinePath(dataDir), held); err != nil {
			m.mu.Unlock()
			return SyncResult{}, fmt.Errorf("save cage quarantine: %w", err)
		}
	}
	m.quarantine = held
	m.devices = normalized
	m.scheduleReleaseLocked()
	m.mu.Unlock()

	if dataDir != "" {
		if err := config.SaveCageDevices(config.CageDevicesPath(dataDir), normalized); err != nil {
			return SyncResult{}, err
		}
	}

	return m.SyncRuntime(ctx, false)
}

// StartCheck runs an EgressGate self-check in the background. It supersedes a check
// already in progress and waits for that one to end, so a stale failure can never
// overwrite the newer result.
func (m *Manager) StartCheck() {
	ctx, cancel := context.WithTimeout(context.Background(), gateCheckBudget)
	done := make(chan struct{})

	m.mu.Lock()
	previous := m.checkDone
	if m.checkCancel != nil {
		m.checkCancel()
	}
	m.checkCancel, m.checkDone = cancel, done
	m.mu.Unlock()

	go func() {
		defer close(done)
		defer cancel()
		if previous != nil {
			<-previous
		}
		m.gate.CheckUntilOpen(ctx, gateCheckAttempts, gateCheckRetryDelay)
	}()
}

// SyncRuntime reconciles OpenWrt static DHCP, Cage DNS Gate, nftables, and
// EgressGate with the currently persisted Cage device list.
func (m *Manager) SyncRuntime(ctx context.Context, triggerCheck bool) (SyncResult, error) {
	m.mu.RLock()
	devices := append([]config.CageDevice(nil), m.devices...)
	cfg := m.cfg
	m.mu.RUnlock()

	res := SyncResult{}
	enabled := config.EnabledCageDevices(devices)

	// 1. Sync OpenWrt static DHCP locks (graceful warning on non-OpenWrt hosts).
	dhcpMap, dhcpErr := m.dhcp.SyncStaticLeases(ctx, devices)
	if dhcpErr != nil {
		if errors.Is(dhcpErr, ErrUCINotAvailable) {
			res.DHCPWarning = "非 OpenWrt 环境（未找到 uci），已跳过静态 DHCP 锁定"
		} else {
			res.DHCPWarning = fmt.Sprintf("静态 DHCP 锁定同步失败: %v", dhcpErr)
			log.Warn().Err(dhcpErr).Msg("cage: 静态 DHCP 锁定同步失败")
		}
	} else {
		res.DHCPApplied = true
		m.mu.Lock()
		for i := range m.devices {
			m.devices[i].StaticDHCPLocked = dhcpMap[m.devices[i].ID]
		}
		devices = append([]config.CageDevice(nil), m.devices...)
		m.mu.Unlock()
		if cfg != nil {
			_ = config.SaveCageDevices(config.CageDevicesPath(cfg.Core.DataDir), devices)
		}
	}

	// 2. Sync Cage DNS Gate routing table & listener lifecycle.
	m.dnsGate.UpdateDevices(devices)
	if len(enabled) > 0 {
		if err := m.dnsGate.Start(context.Background()); err != nil {
			res.DNSGateWarning = fmt.Sprintf("Cage DNS Gate 启动失败: %v", err)
			log.Error().Err(err).Msg("cage: Cage DNS Gate 启动失败")
		}
	} else {
		_ = m.dnsGate.Stop()
	}
	stats := m.dnsGate.Stats()
	res.DNSGateRunning = stats.Running
	res.DNSGateListen = stats.ListenAddr

	// 3. Sync EgressGate tracked devices (resets changed devices to closed).
	m.gate.SyncDevices(devices)

	// 4. Sync nftables `table inet clashforge_cage`.
	applied, fwErr := m.syncFirewall()
	res.FirewallApplied = applied
	if fwErr != nil {
		res.FirewallWarning = fmt.Sprintf("Cage nftables 规则应用失败: %v", fwErr)
		log.Warn().Err(fwErr).Msg("cage: nftables 规则应用失败（非 OpenWrt 环境可忽略）")
	}

	// 5. Optionally trigger immediate EgressGate self-check in background.
	if triggerCheck && len(enabled) > 0 {
		m.StartCheck()
	}

	res.Devices = m.ListDevices()
	res.Quarantine = m.Quarantine()
	return res, nil
}

// syncFirewall applies the isolation rules for the current devices and quarantine, or
// removes them when both are empty. It reports whether the rules are in force.
func (m *Manager) syncFirewall() (bool, error) {
	m.firewallMu.Lock()
	defer m.firewallMu.Unlock()

	m.mu.RLock()
	enabled := config.EnabledCageDevices(m.devices)
	held := append([]QuarantinedAddress(nil), m.quarantine...)
	cfg := m.cfg
	m.mu.RUnlock()

	if len(enabled)+len(held) == 0 {
		return false, m.firewall.Cleanup()
	}

	nftCfg := netfilter.CageNftablesConfig{
		CageDNSPort: config.DefaultCageDNSPort,
		OpenVMIPs:   m.gate.OpenIPs(),
	}
	for _, d := range enabled {
		nftCfg.AllVMIPs = append(nftCfg.AllVMIPs, d.IP)
		nftCfg.AllVMMACs = append(nftCfg.AllVMMACs, d.MAC)
	}
	for _, q := range held {
		nftCfg.QuarantineIPs = append(nftCfg.QuarantineIPs, q.IP)
		nftCfg.QuarantineMACs = append(nftCfg.QuarantineMACs, q.MAC)
	}
	if cfg != nil {
		nftCfg.CageDNSPort = cfg.Ports.EffectiveCageDNS()
		nftCfg.SharedDNSPort = cfg.Ports.DNS
		nftCfg.UIPort = cfg.Ports.UI
		nftCfg.MihomoAPIPort = cfg.Ports.MihomoAPI
		nftCfg.WANInterface = cfg.Network.WANInterface
		nftCfg.Mode = cfg.Network.Mode
		nftCfg.TunDevice = cfg.Network.TUN.Device
	}
	if err := m.firewall.Apply(nftCfg); err != nil {
		return false, err
	}
	// A gate may have closed while the rules were being applied.
	return true, m.firewall.UpdateOpenVMs(m.gate.OpenIPs())
}

// TriggerCheck executes an immediate EgressGate self-check for one device (if deviceID != "")
// or all enabled Cage devices (if deviceID == "").
func (m *Manager) TriggerCheck(ctx context.Context, deviceID string) ([]GateDeviceStatus, error) {
	id := strings.TrimSpace(deviceID)
	if id != "" {
		st, err := m.gate.CheckDevice(ctx, id)
		if err != nil {
			return nil, err
		}
		m.persistGateStatuses()
		return []GateDeviceStatus{st}, nil
	}
	statuses := m.gate.CheckAll(ctx)
	m.persistGateStatuses()
	return statuses, nil
}

// CleanupFirewall removes `table inet clashforge_cage` (only called on explicit full reset/disable).
func (m *Manager) CleanupFirewall() error {
	return m.firewall.Cleanup()
}

func (m *Manager) enrichWithGateState(devices []config.CageDevice) []config.CageDevice {
	statuses := m.gate.Statuses()
	byID := make(map[string]GateDeviceStatus, len(statuses))
	for _, st := range statuses {
		byID[st.DeviceID] = st
	}
	for i := range devices {
		if st, ok := byID[devices[i].ID]; ok {
			devices[i].GateState = st.State
			devices[i].ExitIP = st.ExitIP
			devices[i].ExitCountry = st.ExitCountry
			devices[i].LastCheckAt = st.CheckedAt
			devices[i].LastCheckError = st.LastError
		}
	}
	return devices
}

func (m *Manager) persistGateStatuses() {
	m.mu.Lock()
	if m.cfg == nil || len(m.devices) == 0 {
		m.mu.Unlock()
		return
	}
	updated := m.enrichWithGateState(append([]config.CageDevice(nil), m.devices...))
	m.devices = updated
	path := config.CageDevicesPath(m.cfg.Core.DataDir)
	m.mu.Unlock()

	_ = config.SaveCageDevices(path, updated)
}
