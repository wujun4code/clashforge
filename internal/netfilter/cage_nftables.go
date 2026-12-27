package netfilter

import (
	"bytes"
	"fmt"
	"net"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"sync"
	"text/template"

	"github.com/rs/zerolog/log"
)

const CageNFTTableName = "clashforge_cage"

// CageNFTExecutor abstracts `nft` and `modprobe` execution for unit testing.
type CageNFTExecutor interface {
	RunNFT(stdin string, args ...string) ([]byte, error)
	Modprobe(module string) error
	HasNFT() bool
}

type osCageNFTExecutor struct{}

func (osCageNFTExecutor) RunNFT(stdin string, args ...string) ([]byte, error) {
	cmd := exec.Command("nft", args...)
	if stdin != "" {
		cmd.Stdin = strings.NewReader(stdin)
	}
	return cmd.CombinedOutput()
}

func (osCageNFTExecutor) Modprobe(module string) error {
	_, err := exec.Command("modprobe", module).CombinedOutput()
	return err
}

func (osCageNFTExecutor) HasNFT() bool {
	_, err := exec.LookPath("nft")
	return err == nil
}

// CageNftablesConfig specifies the live parameters for `table inet clashforge_cage`.
type CageNftablesConfig struct {
	CageDNSPort   int
	SharedDNSPort int
	UIPort        int
	MihomoAPIPort int
	WANInterface  string
	Mode          string // tproxy | tun | redir | none
	TunDevice     string
	AllVMIPs      []string
	OpenVMIPs     []string
	AllVMMACs     []string
	// Quarantined addresses just left Cage mode and get no egress at all until the
	// VM behind them has had time to notice; see cage.Manager.
	QuarantineIPs  []string
	QuarantineMACs []string
}

// CageNftables manages the dedicated fail-closed `table inet clashforge_cage`
// firewall table. Because it is separate from `table inet metaclash`, Cage VMs
// remain strictly fail-closed even if mihomo stops, crashes, or restarts.
type CageNftables struct {
	mu      sync.RWMutex
	exec    CageNFTExecutor
	applied bool
	lastCfg CageNftablesConfig
}

// NewCageNftables creates a CageNftables controller using OS `nft` when exec is nil.
func NewCageNftables(executor CageNFTExecutor) *CageNftables {
	if executor == nil {
		executor = osCageNFTExecutor{}
	}
	return &CageNftables{exec: executor}
}

var cageNFTTableTemplate = template.Must(template.New("cage_nft").Parse(`
table inet clashforge_cage {
    set cage_vms_all {
        type ipv4_addr
{{ if .AllVMIPs }}        elements = { {{ .AllVMIPs }} }
{{ end }}    }

    set cage_vms_open {
        type ipv4_addr
{{ if .OpenVMIPs }}        elements = { {{ .OpenVMIPs }} }
{{ end }}    }

    set cage_macs_all {
        type ether_addr
{{ if .AllVMMACs }}        elements = { {{ .AllVMMACs }} }
{{ end }}    }

    set cage_quarantine_ips {
        type ipv4_addr
{{ if .QuarantineIPs }}        elements = { {{ .QuarantineIPs }} }
{{ end }}    }

    set cage_quarantine_macs {
        type ether_addr
{{ if .QuarantineMACs }}        elements = { {{ .QuarantineMACs }} }
{{ end }}    }

    set cage_private_ipv4 {
        type ipv4_addr
        flags interval
        elements = {
            10.0.0.0/8,
            100.64.0.0/10,
            169.254.0.0/16,
            172.16.0.0/12,
            192.168.0.0/16
        }
    }

    # Runs before metaclash tproxy_prerouting (mangle = -150).
    chain cage_prerouting_guard {
        type filter hook prerouting priority mangle - 10; policy accept;
        # Quarantine: devices that just left Cage mode may renew DHCP and answer inbound SSH, nothing
        # else. This precedes the established rule so their open connections are cut too.
        ip saddr @cage_quarantine_ips udp sport 68 udp dport 67 accept
        ether saddr @cage_quarantine_macs udp sport 68 udp dport 67 accept
        ip saddr @cage_quarantine_ips ct direction reply accept
        ether saddr @cage_quarantine_macs ct direction reply accept
        ip saddr @cage_quarantine_ips drop
        ether saddr @cage_quarantine_macs drop
        # Allow return packets for host-initiated SSH/VNC into the VM.
        ct state established,related accept
        # Drop all IPv6 originating from Cage VMs (matched by MAC).
        meta nfproto ipv6 ether saddr @cage_macs_all drop
        # Allow DHCP client discovery/renewal.
        ip saddr @cage_vms_all udp sport 68 udp dport 67 accept
        # Tag Cage VM port-53 DNS so metaclash TProxy skips it and cage_dns_redirect sends it to :{{ .CageDNSPort }}.
        ip saddr @cage_vms_all meta l4proto { tcp, udp } th dport 53 meta mark set {{ .CageDNSMark }} accept
        # Protocol convergence: drop ICMP and all non-DHCP/non-DNS UDP (QUIC/WebRTC/STUN).
        ip saddr @cage_vms_all ip protocol icmp drop
        ip saddr @cage_vms_all udp dport != { 53, 67, 68 } drop
        # True Fail-Closed: VMs not in @cage_vms_open cannot initiate any outbound traffic.
        ip saddr @cage_vms_all ip saddr != @cage_vms_open drop
    }

    # Runs before metaclash dns_redirect (dstnat = -100) and fw4.
    # Redirects ALL :53 UDP/TCP from Cage VMs exclusively to Cage DNS Gate (:{{ .CageDNSPort }}).
    chain cage_dns_redirect {
        type nat hook prerouting priority dstnat - 10; policy accept;
        ip saddr @cage_vms_all udp dport 53 redirect to :{{ .CageDNSPort }}
        ip saddr @cage_vms_all tcp dport 53 redirect to :{{ .CageDNSPort }}
    }

    # Management-plane isolation: block Cage VMs from reaching ClashForge/SSH/LuCI/mihomo API.
    chain cage_input {
        type filter hook input priority filter - 10; policy accept;
        ct state established,related accept
        meta nfproto ipv6 ether saddr @cage_macs_all drop
        ip saddr @cage_vms_all udp sport 68 udp dport 67 accept
        ip saddr @cage_vms_all meta l4proto { tcp, udp } th dport {{ .CageDNSPort }} accept
        # Allow TProxy-marked packets (already vetted by cage_prerouting_guard + @cage_vms_open) to reach local mihomo socket.
        ip saddr @cage_vms_all meta mark {{ .FWMark }} accept
        ip saddr @cage_vms_all tcp dport { {{ .BlockedMgmtTCPPorts }} } drop
        ip saddr @cage_vms_all drop
    }

    # Unidirectional LAN isolation + protocol convergence + True Fail-Closed WAN drop.
    chain cage_forward {
        type filter hook forward priority filter - 10; policy accept;
        # Allow host -> VM SSH/VNC/RDP return packets. Connections the VM opened itself do not qualify:
        # they belong to mihomo, and once TProxy rules are gone they would be routed straight out WAN.
        ip saddr @cage_vms_all ct state established,related ct direction reply accept
{{ if .AllowTUNForward }}        ip saddr @cage_vms_all oifname "{{ .TunDevice }}" ct state established,related accept
{{ end }}        # Drop all IPv6 forwarding from Cage VMs.
        meta nfproto ipv6 ether saddr @cage_macs_all drop
        # Unidirectional LAN isolation: Cage VMs cannot initiate traffic to RFC1918/CGNAT/link-local hosts.
        ip saddr @cage_vms_all ip daddr @cage_private_ipv4 drop
        # Drop public UDP (QUIC/WebRTC) and ICMP.
        ip saddr @cage_vms_all meta l4proto { udp, icmp } drop
        # Fail-Closed: devices outside @cage_vms_open cannot forward anywhere.
        ip saddr @cage_vms_all ip saddr != @cage_vms_open drop
{{ if .WANInterface }}        # True Fail-Closed WAN drop: never let Cage VMs forward directly out WAN (even if mihomo stops).
        ip saddr @cage_vms_all oifname "{{ .WANInterface }}" drop
{{ end }}{{ if .AllowTUNForward }}        # TUN mode: allow vetted TCP from @cage_vms_open into the mihomo TUN device only.
        ip saddr @cage_vms_open oifname "{{ .TunDevice }}" accept
{{ end }}        # Catch-all fail-closed drop for any remaining forwarded packets from Cage VMs.
        ip saddr @cage_vms_all drop
    }
}
`))

// RenderCageNFT renders the complete `table inet clashforge_cage` nftables ruleset.
func RenderCageNFT(cfg CageNftablesConfig) (string, error) {
	cageDNSPort := cfg.CageDNSPort
	if cageDNSPort <= 0 {
		cageDNSPort = 1054
	}
	allIPs := sanitizeIPv4List(cfg.AllVMIPs)
	openIPs := intersectIPv4(sanitizeIPv4List(cfg.OpenVMIPs), allIPs)
	allMACs := sanitizeMACList(cfg.AllVMMACs)

	wanIface := strings.TrimSpace(cfg.WANInterface)
	if !isSafeIfaceName(wanIface) {
		wanIface = ""
	}
	tunDev := strings.TrimSpace(cfg.TunDevice)
	if tunDev == "" {
		tunDev = "Meta"
	}
	allowTUN := strings.EqualFold(strings.TrimSpace(cfg.Mode), "tun") && isSafeIfaceName(tunDev)

	vars := struct {
		CageDNSPort         int
		CageDNSMark         string
		FWMark              string
		AllVMIPs            string
		OpenVMIPs           string
		AllVMMACs           string
		QuarantineIPs       string
		QuarantineMACs      string
		BlockedMgmtTCPPorts string
		WANInterface        string
		AllowTUNForward     bool
		TunDevice           string
	}{
		CageDNSPort:         cageDNSPort,
		CageDNSMark:         CageDNSMark,
		FWMark:              fwMark,
		AllVMIPs:            strings.Join(allIPs, ", "),
		OpenVMIPs:           strings.Join(openIPs, ", "),
		AllVMMACs:           strings.Join(allMACs, ", "),
		QuarantineIPs:       strings.Join(sanitizeIPv4List(cfg.QuarantineIPs), ", "),
		QuarantineMACs:      strings.Join(sanitizeMACList(cfg.QuarantineMACs), ", "),
		BlockedMgmtTCPPorts: buildBlockedMgmtPorts(cfg.UIPort, cfg.MihomoAPIPort, cfg.SharedDNSPort),
		WANInterface:        wanIface,
		AllowTUNForward:     allowTUN,
		TunDevice:           tunDev,
	}

	var buf bytes.Buffer
	if err := cageNFTTableTemplate.Execute(&buf, vars); err != nil {
		return "", fmt.Errorf("render cage nft template: %w", err)
	}
	return buf.String(), nil
}

// Apply installs or atomically replaces `table inet clashforge_cage`.
// If cfg.AllVMIPs is empty, it cleans up the Cage table so non-Cage installations carry zero overhead.
func (c *CageNftables) Apply(cfg CageNftablesConfig) error {
	allIPs := sanitizeIPv4List(cfg.AllVMIPs)
	if len(allIPs)+len(sanitizeIPv4List(cfg.QuarantineIPs))+len(sanitizeMACList(cfg.QuarantineMACs)) == 0 {
		return c.Cleanup()
	}

	rendered, err := RenderCageNFT(cfg)
	if err != nil {
		return err
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if !c.exec.HasNFT() {
		c.applied = false
		return fmt.Errorf("nft binary not found")
	}

	for _, mod := range []string{"nf_nat", "nft_redir"} {
		_ = c.exec.Modprobe(mod)
	}

	// Replace the table in one transaction: there is never a moment without the
	// isolation rules, and a rejected ruleset leaves the previous one in force.
	// The leading declaration keeps the delete valid when no table exists yet.
	replace := fmt.Sprintf("table inet %[1]s\ndelete table inet %[1]s\n%[2]s", CageNFTTableName, rendered)
	if out, err := c.exec.RunNFT(replace, "-f", "-"); err != nil {
		if c.applied {
			_, _ = c.exec.RunNFT("flush set inet "+CageNFTTableName+" cage_vms_open\n", "-f", "-")
		}
		c.applied = false
		return fmt.Errorf("cage nft apply: %w: %s", err, strings.TrimSpace(string(out)))
	}

	c.applied = true
	c.lastCfg = cfg
	log.Info().
		Int("all_vms", len(allIPs)).
		Int("open_vms", len(sanitizeIPv4List(cfg.OpenVMIPs))).
		Int("quarantined", len(sanitizeIPv4List(cfg.QuarantineIPs))).
		Int("cage_dns_port", cfg.CageDNSPort).
		Msg("netfilter/cage: table inet clashforge_cage 隔离规则已应用 ✓")
	return nil
}

// UpdateOpenVMs atomically refreshes `@cage_vms_open` without recreating the table.
func (c *CageNftables) UpdateOpenVMs(openIPs []string) error {
	c.mu.Lock()
	defer c.mu.Unlock()

	if !c.applied {
		return nil
	}
	if !c.exec.HasNFT() {
		return fmt.Errorf("nft binary not found")
	}

	allowed := intersectIPv4(sanitizeIPv4List(openIPs), sanitizeIPv4List(c.lastCfg.AllVMIPs))
	var script strings.Builder
	script.WriteString("flush set inet clashforge_cage cage_vms_open\n")
	if len(allowed) > 0 {
		script.WriteString("add element inet clashforge_cage cage_vms_open { ")
		script.WriteString(strings.Join(allowed, ", "))
		script.WriteString(" }\n")
	}

	if out, err := c.exec.RunNFT(script.String(), "-f", "-"); err != nil {
		return fmt.Errorf("cage nft update @cage_vms_open: %w: %s", err, strings.TrimSpace(string(out)))
	}
	c.lastCfg.OpenVMIPs = allowed
	return nil
}

// Cleanup removes `table inet clashforge_cage`.
func (c *CageNftables) Cleanup() error {
	c.mu.Lock()
	defer c.mu.Unlock()

	c.applied = false
	if !c.exec.HasNFT() {
		return nil
	}
	out, err := c.exec.RunNFT("", "delete", "table", "inet", CageNFTTableName)
	if err != nil {
		s := string(out)
		if !isNFTNotFound(s) {
			return fmt.Errorf("cage nft cleanup: %w: %s", err, strings.TrimSpace(s))
		}
	}
	return nil
}

// IsApplied reports whether `table inet clashforge_cage` is currently active.
func (c *CageNftables) IsApplied() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.applied
}

func isNFTNotFound(out string) bool {
	return strings.Contains(out, "No such file or directory") ||
		strings.Contains(out, "table not found") ||
		strings.Contains(out, "does not exist")
}

func buildBlockedMgmtPorts(uiPort, mihomoAPIPort, sharedDNSPort int) string {
	ports := map[int]bool{
		22:    true, // SSH
		53:    true, // dnsmasq / router DNS
		80:    true, // LuCI HTTP
		443:   true, // LuCI HTTPS
		7777:  true, // ClashForge UI
		9090:  true, // Mihomo API (community default)
		19090: true, // Mihomo API (coexist default)
	}
	for _, p := range []int{uiPort, mihomoAPIPort, sharedDNSPort} {
		if p > 0 && p <= 65535 {
			ports[p] = true
		}
	}
	list := make([]int, 0, len(ports))
	for p := range ports {
		list = append(list, p)
	}
	sort.Ints(list)
	strs := make([]string, len(list))
	for i, p := range list {
		strs[i] = strconv.Itoa(p)
	}
	return strings.Join(strs, ", ")
}

func sanitizeIPv4List(raw []string) []string {
	seen := map[string]bool{}
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		ip := net.ParseIP(strings.TrimSpace(item))
		if ip == nil || ip.To4() == nil {
			continue
		}
		s := ip.To4().String()
		if seen[s] {
			continue
		}
		seen[s] = true
		out = append(out, s)
	}
	sort.Strings(out)
	return out
}

func intersectIPv4(candidates, allowed []string) []string {
	allowSet := make(map[string]bool, len(allowed))
	for _, ip := range allowed {
		allowSet[ip] = true
	}
	out := make([]string, 0, len(candidates))
	for _, ip := range candidates {
		if allowSet[ip] {
			out = append(out, ip)
		}
	}
	return out
}

func sanitizeMACList(raw []string) []string {
	seen := map[string]bool{}
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		mac, err := net.ParseMAC(strings.TrimSpace(item))
		if err != nil || len(mac) != 6 {
			continue
		}
		s := strings.ToLower(mac.String())
		if seen[s] {
			continue
		}
		seen[s] = true
		out = append(out, s)
	}
	sort.Strings(out)
	return out
}

func isSafeIfaceName(name string) bool {
	if name == "" || len(name) > 15 {
		return false
	}
	for _, r := range name {
		isValid := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') ||
			(r >= '0' && r <= '9') || r == '_' || r == '-' || r == '.' || r == ':'
		if !isValid {
			return false
		}
	}
	return true
}
