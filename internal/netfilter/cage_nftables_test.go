package netfilter

import (
	"strings"
	"testing"
)

type fakeCageNFTExecutor struct {
	hasNFT    bool
	calls     []string
	lastStdin string
}

func (f *fakeCageNFTExecutor) HasNFT() bool { return f.hasNFT }

func (f *fakeCageNFTExecutor) Modprobe(module string) error {
	f.calls = append(f.calls, "modprobe "+module)
	return nil
}

func (f *fakeCageNFTExecutor) RunNFT(stdin string, args ...string) ([]byte, error) {
	f.calls = append(f.calls, "nft "+strings.Join(args, " "))
	if stdin != "" {
		f.lastStdin = stdin
	}
	return []byte(""), nil
}

func TestRenderCageNFT_AllIsolationInvariants(t *testing.T) {
	rendered, err := RenderCageNFT(CageNftablesConfig{
		CageDNSPort:   1054,
		SharedDNSPort: 17874,
		UIPort:        7777,
		MihomoAPIPort: 19090,
		WANInterface:  "pppoe-wan",
		Mode:          "tproxy",
		AllVMIPs:      []string{"192.168.1.50", "192.168.1.51"},
		OpenVMIPs:     []string{"192.168.1.50", "192.168.1.99"}, // .99 must be filtered out (not in AllVMIPs)
		AllVMMACs:     []string{"52:54:00:AA:BB:50"},
	})
	if err != nil {
		t.Fatalf("render cage nft: %v", err)
	}

	mustContain := []string{
		"table inet clashforge_cage",
		"set cage_vms_all",
		"elements = { 192.168.1.50, 192.168.1.51 }",
		"set cage_vms_open",
		"elements = { 192.168.1.50 }",
		"set cage_macs_all",
		"elements = { 52:54:00:aa:bb:50 }",
		// DNS isolation to :1054
		"type nat hook prerouting priority dstnat - 10",
		"ip saddr @cage_vms_all udp dport 53 redirect to :1054",
		"ip saddr @cage_vms_all tcp dport 53 redirect to :1054",
		// Tag Cage DNS with 0x1a5 before metaclash TProxy
		"meta mark set 0x1a5 accept",
		// Management plane isolation on INPUT
		"chain cage_input",
		"ip saddr @cage_vms_all udp sport 68 udp dport 67 accept",
		"ip saddr @cage_vms_all meta l4proto { tcp, udp } th dport 1054 accept",
		"22, 53, 80, 443, 7777, 9090, 17874, 19090",
		// Unidirectional LAN isolation + established,related for host->VM SSH/VNC
		"chain cage_forward",
		"ct state established,related accept",
		"ip saddr @cage_vms_all ip daddr @cage_private_ipv4 drop",
		"192.168.0.0/16",
		"10.0.0.0/8",
		"172.16.0.0/12",
		"100.64.0.0/10",
		"169.254.0.0/16",
		// Protocol convergence (IPv6 / UDP / ICMP)
		"meta nfproto ipv6 ether saddr @cage_macs_all drop",
		"ip saddr @cage_vms_all meta l4proto { udp, icmp } drop",
		// True Fail-Closed WAN drop & non-open drop
		"ip saddr @cage_vms_all ip saddr != @cage_vms_open drop",
		`ip saddr @cage_vms_all oifname "pppoe-wan" drop`,
	}
	for _, want := range mustContain {
		if !strings.Contains(rendered, want) {
			t.Errorf("expected rendered Cage nftables to contain %q\n---\n%s", want, rendered)
		}
	}
	if strings.Contains(rendered, "192.168.1.99") {
		t.Errorf("open VM IP not in AllVMIPs must be excluded")
	}
}

func TestCageNftables_ApplyDynamicUpdateAndCleanup(t *testing.T) {
	exec := &fakeCageNFTExecutor{hasNFT: true}
	ctrl := NewCageNftables(exec)

	cfg := CageNftablesConfig{
		CageDNSPort:  1054,
		WANInterface: "eth1",
		AllVMIPs:     []string{"192.168.1.50"},
		OpenVMIPs:    nil,
	}
	if err := ctrl.Apply(cfg); err != nil {
		t.Fatalf("apply: %v", err)
	}
	if !ctrl.IsApplied() {
		t.Fatal("expected IsApplied=true")
	}

	// Dynamically open 192.168.1.50
	if err := ctrl.UpdateOpenVMs([]string{"192.168.1.50"}); err != nil {
		t.Fatalf("update open vms: %v", err)
	}
	if !strings.Contains(exec.lastStdin, "flush set inet clashforge_cage cage_vms_open") ||
		!strings.Contains(exec.lastStdin, "add element inet clashforge_cage cage_vms_open { 192.168.1.50 }") {
		t.Fatalf("unexpected dynamic set update script:\n%s", exec.lastStdin)
	}

	// Dynamically close all
	if err := ctrl.UpdateOpenVMs(nil); err != nil {
		t.Fatalf("clear open vms: %v", err)
	}
	if strings.Contains(exec.lastStdin, "add element") {
		t.Fatalf("expected only flush set when closing all, got:\n%s", exec.lastStdin)
	}

	// Cleanup
	if err := ctrl.Cleanup(); err != nil {
		t.Fatalf("cleanup: %v", err)
	}
	if ctrl.IsApplied() {
		t.Fatal("expected IsApplied=false after cleanup")
	}
}

func TestMetaclashTemplate_SkipsCageDNSMark(t *testing.T) {
	rendered := renderNFTTemplate(t, false, false)
	if !strings.Contains(rendered, "meta mark 0x1a5 return") {
		t.Fatalf("expected metaclash tproxy_prerouting to skip CageDNSMark 0x1a5")
	}
}

func TestRenderCageNFT_QuarantineCutsEverythingButDHCPAndReplies(t *testing.T) {
	rendered, err := RenderCageNFT(CageNftablesConfig{QuarantineIPs: []string{"192.168.1.50"}, QuarantineMACs: []string{"52:54:00:AA:BB:50", ""}})
	if err != nil {
		t.Fatal(err)
	}
	guard := rendered[strings.Index(rendered, "chain cage_prerouting_guard"):strings.Index(rendered, "chain cage_dns_redirect")]
	last := -1
	for _, rule := range []string{
		"ether saddr @cage_quarantine_macs udp sport 68 udp dport 67 accept",
		"ether saddr @cage_quarantine_macs ct direction reply accept",
		"ip saddr @cage_quarantine_ips drop",
		"ether saddr @cage_quarantine_macs drop",
		"ct state established,related accept", // would let the VM's open connections continue
	} {
		at := strings.Index(guard, rule)
		if at <= last {
			t.Fatalf("rule %q missing or out of order:\n%s", rule, guard)
		}
		last = at
	}
	if !strings.Contains(rendered, "elements = { 192.168.1.50 }") || !strings.Contains(rendered, "elements = { 52:54:00:aa:bb:50 }") {
		t.Fatalf("quarantined addresses missing:\n%s", rendered)
	}
}

func TestRenderCageNFT_ForwardOnlyAcceptsRepliesFromVMs(t *testing.T) {
	for _, mode := range []string{"tproxy", "tun"} {
		rendered, err := RenderCageNFT(CageNftablesConfig{Mode: mode, AllVMIPs: []string{"192.168.1.50"}})
		if err != nil {
			t.Fatal(err)
		}
		forward := rendered[strings.Index(rendered, "chain cage_forward"):]
		if strings.Contains(forward, "        ct state established,related accept") {
			t.Fatalf("%s: connections opened by the VM could be routed out WAN:\n%s", mode, forward)
		}
		if tun := strings.Contains(forward, `oifname "Meta" ct state established,related accept`); tun != (mode == "tun") {
			t.Fatalf("%s: unexpected TUN rule presence %v", mode, tun)
		}
	}
}

func TestCageNftables_ApplyReplacesTableInOneTransaction(t *testing.T) {
	exec := &fakeCageNFTExecutor{hasNFT: true}
	ctrl := NewCageNftables(exec)
	for range 2 {
		if err := ctrl.Apply(CageNftablesConfig{QuarantineIPs: []string{"192.168.1.50"}}); err != nil {
			t.Fatal(err)
		}
	}
	for _, call := range exec.calls {
		if strings.HasPrefix(call, "nft delete") {
			t.Fatalf("a separate delete leaves a gap without isolation: %v", exec.calls)
		}
	}
	if !strings.HasPrefix(exec.lastStdin, "table inet clashforge_cage\ndelete table inet clashforge_cage\n") {
		t.Fatalf("missing atomic replace prefix:\n%s", exec.lastStdin)
	}
}
