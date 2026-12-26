package config

import (
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	// DefaultCageDNSPort is the dedicated DNS Gate port for Cage devices,
	// completely isolated from Mihomo's shared DNS (:1053 / :17874).
	DefaultCageDNSPort = 1054

	// DefaultCageListenerBasePort is the base local loopback port allocated to
	// per-Cage-device Mihomo listeners (`listeners:` in mihomo-config.yaml).
	DefaultCageListenerBasePort = 18100
	maxCageListenerPort         = 18999

	cageGroupPrefix    = "🔒 Cage-"
	cageListenerPrefix = "cage-egress-"
)

// CageGateState represents the fail-closed EgressGate state of a Cage device.
type CageGateState string

const (
	CageGateClosed   CageGateState = "closed"
	CageGateChecking CageGateState = "checking"
	CageGateOpen     CageGateState = "open"
)

// CageDevice describes one LAN device isolated under ClashForge Cage Mode.
type CageDevice struct {
	ID               string        `json:"id"`
	Name             string        `json:"name"`
	Hostname         string        `json:"hostname,omitempty"`
	MAC              string        `json:"mac"`
	IP               string        `json:"ip"`
	LockedProxy      string        `json:"locked_proxy"`
	Enabled          bool          `json:"enabled"`
	StaticDHCPLocked bool          `json:"static_dhcp_locked"`
	GateState        CageGateState `json:"gate_state"`
	ListenerPort     int           `json:"listener_port,omitempty"`
	ExitIP           string        `json:"exit_ip,omitempty"`
	ExitCountry      string        `json:"exit_country,omitempty"`
	LastCheckAt      *time.Time    `json:"last_check_at,omitempty"`
	LastCheckError   string        `json:"last_check_error,omitempty"`
	CreatedAt        time.Time     `json:"created_at"`
	UpdatedAt        time.Time     `json:"updated_at"`
}

// CageApplyOptions controls how Cage rules and listeners are injected into Mihomo YAML.
type CageApplyOptions struct {
	// IncludeListeners emits per-device 127.0.0.1 mixed listeners bound to each
	// Cage proxy-group so router-side Cage DNS Gate & EgressGate dial strictly
	// through the device's LockedProxy.
	IncludeListeners bool
	// StrictProxyCheck, when true, drops any LockedProxy not found in base["proxies"]
	// so the Cage group degrades to ["REJECT-DROP"] (fail-closed) rather than
	// producing an invalid Mihomo config that fails to boot.
	StrictProxyCheck bool
}

type cageDevicesFile struct {
	Devices []CageDevice `json:"devices"`
}

// CageDevicesPath returns the JSON persistence path for Cage devices.
func CageDevicesPath(dataDir string) string {
	return filepath.Join(dataDir, "cage-devices.json")
}

// forbiddenCageProxies lists policy names that must NEVER be assigned to a Cage device.
var forbiddenCageProxies = map[string]bool{
	"direct":      true,
	"reject":      true,
	"reject-drop": true,
	"pass":        true,
	"auto":        true,
	"♻️ 自动选择":     true,
	"🚀 节点选择":      true,
	"🎯 全球直连":      true,
	"🐟 漏网之鱼":      true,
	"proxy":       true,
	"final":       true,
}

// IsForbiddenCageProxy reports whether proxyName is disallowed as a Cage LockedProxy.
func IsForbiddenCageProxy(proxyName string) bool {
	trimmed := strings.TrimSpace(proxyName)
	if trimmed == "" {
		return true
	}
	return forbiddenCageProxies[strings.ToLower(trimmed)]
}

// ValidateCageDevice validates a single Cage device record.
func ValidateCageDevice(d CageDevice) error {
	ipStr := strings.TrimSpace(d.IP)
	ip := net.ParseIP(ipStr)
	if ip == nil || ip.To4() == nil {
		return fmt.Errorf("cage device %q: IP %q 必须是有效的 IPv4 地址", d.Name, d.IP)
	}
	if mac := strings.TrimSpace(d.MAC); mac != "" {
		if _, err := net.ParseMAC(mac); err != nil {
			return fmt.Errorf("cage device %q: MAC %q 格式无效: %w", d.Name, d.MAC, err)
		}
	}
	if d.Enabled {
		if IsForbiddenCageProxy(d.LockedProxy) {
			return fmt.Errorf("cage device %q: 出口节点 %q 不合法（严禁选择 DIRECT、自动选择或通用策略组）", d.Name, d.LockedProxy)
		}
	}
	return nil
}

// NormalizeCageDevices validates, normalizes, deduplicates IPs, and assigns
// deterministic loopback ListenerPorts for all Cage devices.
func NormalizeCageDevices(devices []CageDevice) ([]CageDevice, error) {
	now := time.Now().UTC()
	out := make([]CageDevice, 0, len(devices))
	seenIP := map[string]bool{}
	seenID := map[string]bool{}
	usedPorts := map[int]bool{}

	// First pass: validate and reserve existing valid listener ports.
	for _, raw := range devices {
		d := raw
		d.ID = strings.TrimSpace(d.ID)
		d.Name = strings.TrimSpace(d.Name)
		d.Hostname = strings.TrimSpace(d.Hostname)
		d.IP = strings.TrimSpace(d.IP)
		d.MAC = normalizeCageMAC(d.MAC)
		d.LockedProxy = strings.TrimSpace(d.LockedProxy)

		if d.Name == "" {
			if d.Hostname != "" {
				d.Name = d.Hostname
			} else {
				d.Name = d.IP
			}
		}
		if d.ID == "" {
			d.ID = deriveCageDeviceID(d)
		}
		if seenID[d.ID] {
			d.ID = fmt.Sprintf("%s-%d", d.ID, len(out)+1)
		}
		seenID[d.ID] = true

		if err := ValidateCageDevice(d); err != nil {
			return nil, err
		}
		if seenIP[d.IP] {
			return nil, fmt.Errorf("cage device IP %s 重复", d.IP)
		}
		seenIP[d.IP] = true

		switch d.GateState {
		case CageGateClosed, CageGateChecking, CageGateOpen:
		default:
			d.GateState = CageGateClosed
		}
		if d.CreatedAt.IsZero() {
			d.CreatedAt = now
		}
		if d.UpdatedAt.IsZero() {
			d.UpdatedAt = now
		}

		if d.ListenerPort >= DefaultCageListenerBasePort && d.ListenerPort <= maxCageListenerPort && !usedPorts[d.ListenerPort] {
			usedPorts[d.ListenerPort] = true
		} else {
			d.ListenerPort = 0
		}

		out = append(out, d)
	}

	// Second pass: allocate deterministic loopback ports for any unassigned device.
	nextPort := DefaultCageListenerBasePort
	for i := range out {
		if out[i].ListenerPort != 0 {
			continue
		}
		for usedPorts[nextPort] && nextPort <= maxCageListenerPort {
			nextPort++
		}
		if nextPort > maxCageListenerPort {
			return nil, fmt.Errorf("cage listener port pool exhausted (%d-%d)", DefaultCageListenerBasePort, maxCageListenerPort)
		}
		out[i].ListenerPort = nextPort
		usedPorts[nextPort] = true
		nextPort++
	}

	sort.SliceStable(out, func(i, j int) bool {
		return compareIPv4(out[i].IP, out[j].IP)
	})
	return out, nil
}

// LoadCageDevices reads Cage devices from disk. Missing or empty file returns empty slice.
func LoadCageDevices(path string) ([]CageDevice, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return []CageDevice{}, nil
		}
		return nil, fmt.Errorf("read cage devices: %w", err)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return []CageDevice{}, nil
	}

	var wrapped cageDevicesFile
	if err := json.Unmarshal(data, &wrapped); err == nil && wrapped.Devices != nil {
		return NormalizeCageDevices(wrapped.Devices)
	}

	var plain []CageDevice
	if err := json.Unmarshal(data, &plain); err != nil {
		return nil, fmt.Errorf("parse cage devices: %w", err)
	}
	return NormalizeCageDevices(plain)
}

// SaveCageDevices atomically persists Cage devices to JSON.
func SaveCageDevices(path string, devices []CageDevice) error {
	normalized, err := NormalizeCageDevices(devices)
	if err != nil {
		return err
	}
	data, err := json.MarshalIndent(cageDevicesFile{Devices: normalized}, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal cage devices: %w", err)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return fmt.Errorf("create cage devices dir: %w", err)
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".cage-devices-*.json")
	if err != nil {
		return fmt.Errorf("create temp cage devices: %w", err)
	}
	tmp := f.Name()
	if _, err := f.Write(data); err != nil {
		f.Close()
		_ = os.Remove(tmp)
		return fmt.Errorf("write temp cage devices: %w", err)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("close temp cage devices: %w", err)
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("replace cage devices: %w", err)
	}
	return nil
}

// EnabledCageDevices filters and returns only enabled Cage devices.
func EnabledCageDevices(devices []CageDevice) []CageDevice {
	out := make([]CageDevice, 0, len(devices))
	for _, d := range devices {
		if d.Enabled {
			out = append(out, d)
		}
	}
	return out
}

// CageGroupName builds the dedicated locked proxy-group name for one Cage device.
func CageGroupName(d CageDevice) string {
	label := strings.TrimSpace(d.Name)
	if label == "" {
		label = strings.TrimSpace(d.Hostname)
	}
	if label == "" {
		label = strings.TrimSpace(d.IP)
	}
	// Strip commas so rule lines (comma-delimited) remain syntactically valid.
	label = strings.ReplaceAll(label, ",", "-")
	label = strings.ReplaceAll(label, "\n", "")
	label = strings.ReplaceAll(label, "\r", "")
	return cageGroupPrefix + label
}

// CageListenerName builds the dedicated Mihomo listener name for one Cage device.
func CageListenerName(d CageDevice) string {
	token := sanitizeProviderToken(d.ID)
	if token == "" {
		token = sanitizeProviderToken(d.IP)
	}
	if token == "" {
		token = "vm"
	}
	return cageListenerPrefix + token
}

// BuildCageRulesForDevice returns the ordered top-priority Mihomo rules for one Cage device.
func BuildCageRulesForDevice(d CageDevice, groupName string) []string {
	src := fmt.Sprintf("SRC-IP-CIDR,%s/32", strings.TrimSpace(d.IP))
	return []string{
		// 1. Block private / LAN / link-local / CGNAT / loopback / local domains
		fmt.Sprintf("AND,((%s),(IP-CIDR,192.168.0.0/16,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,10.0.0.0/8,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,172.16.0.0/12,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,100.64.0.0/10,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,169.254.0.0/16,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,127.0.0.0/8,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DOMAIN-SUFFIX,local)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DOMAIN-SUFFIX,lan)),REJECT-DROP", src),
		// 2. Block all UDP (QUIC / HTTP3 / WebRTC / STUN / raw DNS bypass)
		fmt.Sprintf("AND,((%s),(NETWORK,UDP)),REJECT-DROP", src),
		// 3. Block all IPv6
		fmt.Sprintf("AND,((%s),(IP-CIDR6,::/0,no-resolve)),REJECT-DROP", src),
		// 4. Block DoT (853) and domestic DoH/DNS endpoints
		fmt.Sprintf("AND,((%s),(DST-PORT,853)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DOMAIN-SUFFIX,doh.pub)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DOMAIN-SUFFIX,alidns.com)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DOMAIN-SUFFIX,dnspod.cn)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DOMAIN-SUFFIX,360.cn)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,223.5.5.5/32,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,223.6.6.6/32,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,119.29.29.29/32,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,180.76.76.76/32,no-resolve)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(IP-CIDR,114.114.114.114/32,no-resolve)),REJECT-DROP", src),
		// 5. Block high-risk ports (SMTP / RPC / NetBIOS / SMB)
		fmt.Sprintf("AND,((%s),(DST-PORT,25)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DST-PORT,135)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DST-PORT,139)),REJECT-DROP", src),
		fmt.Sprintf("AND,((%s),(DST-PORT,445)),REJECT-DROP", src),
		// 6. Lock all remaining traffic from this Cage VM exclusively to its Cage group
		fmt.Sprintf("%s,%s,no-resolve", src, groupName),
	}
}

// BuildCagePreviewRules returns the complete ordered list of rules that will be
// prepended to rules: for the given Cage devices.
func BuildCagePreviewRules(devices []CageDevice) []string {
	enabled := EnabledCageDevices(devices)
	if len(enabled) == 0 {
		return nil
	}
	groupNames := uniqueCageGroupNames(enabled)
	var all []string
	for i, d := range enabled {
		all = append(all, BuildCageRulesForDevice(d, groupNames[i])...)
	}
	return all
}

// ApplyCageConfig injects Cage mode isolation into a Mihomo configuration map:
//   - forces ipv6: false and sniffer.enable: true
//   - creates per-device locked proxy-groups ("🔒 Cage-<name>", [LockedProxy, REJECT-DROP])
//   - optionally creates per-device isolated loopback listeners for Cage DNS Gate / EgressGate
//   - prepends all Cage strict isolation rules to the VERY TOP of rules: (before everything)
//
// This function is idempotent: previously injected Cage groups, listeners, and rules
// are replaced cleanly without duplicating entries.
func ApplyCageConfig(base map[string]interface{}, devices []CageDevice, opts CageApplyOptions) map[string]interface{} {
	if base == nil {
		return nil
	}
	enabled := EnabledCageDevices(devices)
	if len(enabled) == 0 {
		return base
	}

	normalized, err := NormalizeCageDevices(enabled)
	if err != nil {
		// Fall back to enabled list as-is if caller passed pre-built entries with partial metadata.
		normalized = enabled
	}

	// 1. Force ipv6: false and sniffer.enable: true
	base["ipv6"] = false
	ensureCageSniffer(base)

	// 2. Collect known proxy names for optional fail-closed validation
	knownProxies := map[string]bool{}
	for _, name := range readProxyNames(base["proxies"]) {
		knownProxies[name] = true
	}

	// 3. Upsert per-device locked proxy-groups (removing stale 🔒 Cage-* first)
	existingGroups, _ := readProxyGroups(base["proxy-groups"])
	filteredGroups := make([]interface{}, 0, len(existingGroups))
	for _, item := range existingGroups {
		m, ok := item.(map[string]interface{})
		if !ok {
			filteredGroups = append(filteredGroups, item)
			continue
		}
		name, _ := m["name"].(string)
		if strings.HasPrefix(strings.TrimSpace(name), cageGroupPrefix) {
			continue
		}
		filteredGroups = append(filteredGroups, item)
	}

	groupNames := uniqueCageGroupNames(normalized)
	cageGroups := make([]interface{}, 0, len(normalized))
	for i, d := range normalized {
		var groupProxies []interface{}
		locked := strings.TrimSpace(d.LockedProxy)
		if locked != "" && !IsForbiddenCageProxy(locked) && (!opts.StrictProxyCheck || knownProxies[locked]) {
			groupProxies = []interface{}{locked, "REJECT-DROP"}
		} else {
			// Fail-closed: never fall back to DIRECT or url-test.
			groupProxies = []interface{}{"REJECT-DROP"}
		}
		cageGroups = append(cageGroups, map[string]interface{}{
			"name":    groupNames[i],
			"type":    "select",
			"proxies": groupProxies,
		})
	}
	// Put Cage groups first for immediate visibility in Mihomo API / dashboards.
	base["proxy-groups"] = append(cageGroups, filteredGroups...)

	// 4. Optional per-device loopback Mihomo listeners bound to each Cage group
	if opts.IncludeListeners {
		existingListeners := readListeners(base["listeners"])
		filteredListeners := make([]interface{}, 0, len(existingListeners))
		for _, item := range existingListeners {
			m, ok := item.(map[string]interface{})
			if !ok {
				filteredListeners = append(filteredListeners, item)
				continue
			}
			name, _ := m["name"].(string)
			if strings.HasPrefix(strings.TrimSpace(name), cageListenerPrefix) {
				continue
			}
			filteredListeners = append(filteredListeners, item)
		}
		for i, d := range normalized {
			if d.ListenerPort <= 0 {
				continue
			}
			filteredListeners = append(filteredListeners, map[string]interface{}{
				"name":   CageListenerName(d),
				"type":   "mixed",
				"port":   d.ListenerPort,
				"listen": "127.0.0.1",
				"proxy":  groupNames[i],
			})
		}
		base["listeners"] = filteredListeners
	}

	// 5. Strip any previously injected Cage rules and prepend fresh Cage rules at index 0
	existingRules := readRules(base["rules"])
	cageIPSet := map[string]bool{}
	for _, d := range normalized {
		cageIPSet[strings.TrimSpace(d.IP)+"/32"] = true
	}
	cleanRules := make([]string, 0, len(existingRules))
	for _, r := range existingRules {
		if isManagedCageRule(r, cageIPSet) {
			continue
		}
		cleanRules = append(cleanRules, r)
	}

	var cageRules []string
	for i, d := range normalized {
		cageRules = append(cageRules, BuildCageRulesForDevice(d, groupNames[i])...)
	}

	finalRules := make([]string, 0, len(cageRules)+len(cleanRules))
	finalRules = append(finalRules, cageRules...)
	finalRules = append(finalRules, cleanRules...)
	base["rules"] = toInterfaceSlice(finalRules)

	return base
}

func isManagedCageRule(rule string, cageIPSet map[string]bool) bool {
	trimmed := strings.TrimSpace(rule)
	if strings.Contains(trimmed, cageGroupPrefix) {
		return true
	}
	if strings.HasSuffix(trimmed, ",REJECT-DROP") && strings.HasPrefix(trimmed, "AND,((SRC-IP-CIDR,") {
		for cidr := range cageIPSet {
			if strings.Contains(trimmed, "SRC-IP-CIDR,"+cidr+")") {
				return true
			}
		}
	}
	return false
}

func ensureCageSniffer(base map[string]interface{}) {
	sniffer, ok := base["sniffer"].(map[string]interface{})
	if !ok || sniffer == nil {
		base["sniffer"] = map[string]interface{}{
			"enable":        true,
			"parse-pure-ip": true,
			"sniff": map[string]interface{}{
				"TLS": map[string]interface{}{
					"ports": []interface{}{443, 8443},
				},
				"HTTP": map[string]interface{}{
					"ports":                []interface{}{80, "8080-8880"},
					"override-destination": true,
				},
				"QUIC": map[string]interface{}{
					"ports": []interface{}{443},
				},
			},
		}
		return
	}
	sniffer["enable"] = true
	if _, exists := sniffer["parse-pure-ip"]; !exists {
		sniffer["parse-pure-ip"] = true
	}
	if _, exists := sniffer["sniff"]; !exists {
		sniffer["sniff"] = map[string]interface{}{
			"TLS": map[string]interface{}{
				"ports": []interface{}{443, 8443},
			},
			"HTTP": map[string]interface{}{
				"ports":                []interface{}{80, "8080-8880"},
				"override-destination": true,
			},
			"QUIC": map[string]interface{}{
				"ports": []interface{}{443},
			},
		}
	}
	base["sniffer"] = sniffer
}

func readListeners(raw interface{}) []interface{} {
	switch list := raw.(type) {
	case []interface{}:
		out := make([]interface{}, 0, len(list))
		out = append(out, list...)
		return out
	case []map[string]interface{}:
		out := make([]interface{}, 0, len(list))
		for _, item := range list {
			out = append(out, item)
		}
		return out
	default:
		return nil
	}
}

func uniqueCageGroupNames(devices []CageDevice) []string {
	used := map[string]int{}
	out := make([]string, len(devices))
	for i, d := range devices {
		base := CageGroupName(d)
		used[base]++
		if used[base] == 1 {
			out[i] = base
		} else {
			out[i] = fmt.Sprintf("%s-%d", base, used[base])
		}
	}
	return out
}

func normalizeCageMAC(raw string) string {
	mac := strings.TrimSpace(strings.ToLower(raw))
	if mac == "" {
		return ""
	}
	parsed, err := net.ParseMAC(mac)
	if err != nil {
		return mac
	}
	return strings.ToLower(parsed.String())
}

func deriveCageDeviceID(d CageDevice) string {
	if d.MAC != "" {
		clean := strings.ReplaceAll(d.MAC, ":", "")
		return "cage_" + clean
	}
	cleanIP := strings.ReplaceAll(d.IP, ".", "_")
	return "cage_" + cleanIP
}

func compareIPv4(a, b string) bool {
	ip1 := net.ParseIP(a).To4()
	ip2 := net.ParseIP(b).To4()
	if ip1 == nil || ip2 == nil {
		return a < b
	}
	for i := 0; i < 4; i++ {
		if ip1[i] != ip2[i] {
			return ip1[i] < ip2[i]
		}
	}
	return a < b
}
