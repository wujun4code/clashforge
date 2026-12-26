package config

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestSaveAndLoadCageDevices_RoundTripAndPortAllocation(t *testing.T) {
	dir := t.TempDir()
	path := CageDevicesPath(dir)

	// Missing file loads cleanly as empty slice
	empty, err := LoadCageDevices(path)
	if err != nil {
		t.Fatalf("load missing file: %v", err)
	}
	if len(empty) != 0 {
		t.Fatalf("expected 0 devices, got %d", len(empty))
	}

	input := []CageDevice{
		{
			Name:        "claude-ubuntu",
			Hostname:    "claude-ubuntu",
			MAC:         "52:54:00:AA:BB:01",
			IP:          "192.168.1.50",
			LockedProxy: "US-LAX-01",
			Enabled:     true,
		},
		{
			Name:        "agent-win",
			Hostname:    "agent-win",
			MAC:         "00:15:5d:01:02:03",
			IP:          "192.168.1.51",
			LockedProxy: "JP-TYO-02",
			Enabled:     true,
		},
	}

	if err := SaveCageDevices(path, input); err != nil {
		t.Fatalf("save cage devices: %v", err)
	}

	loaded, err := LoadCageDevices(path)
	if err != nil {
		t.Fatalf("load cage devices: %v", err)
	}
	if len(loaded) != 2 {
		t.Fatalf("expected 2 devices, got %d", len(loaded))
	}
	if loaded[0].MAC != "52:54:00:aa:bb:01" {
		t.Errorf("expected normalized lowercase MAC, got %q", loaded[0].MAC)
	}
	if loaded[0].GateState != CageGateClosed || loaded[1].GateState != CageGateClosed {
		t.Errorf("expected default GateState=closed, got %q / %q", loaded[0].GateState, loaded[1].GateState)
	}
	if loaded[0].ListenerPort != DefaultCageListenerBasePort || loaded[1].ListenerPort != DefaultCageListenerBasePort+1 {
		t.Errorf("unexpected listener ports: %d, %d", loaded[0].ListenerPort, loaded[1].ListenerPort)
	}

	// Re-saving preserves previously allocated listener ports
	if err := SaveCageDevices(filepath.Join(dir, "cage-devices.json"), loaded); err != nil {
		t.Fatalf("resave: %v", err)
	}
	reloaded, err := LoadCageDevices(path)
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	if reloaded[0].ListenerPort != loaded[0].ListenerPort || reloaded[1].ListenerPort != loaded[1].ListenerPort {
		t.Errorf("listener ports drifted across reload")
	}
}

func TestNormalizeCageDevices_RejectsForbiddenProxyAndInvalidInputs(t *testing.T) {
	forbidden := []string{"", "DIRECT", "direct", "Auto", "♻️ 自动选择", "🚀 节点选择", "REJECT-DROP"}
	for _, proxy := range forbidden {
		_, err := NormalizeCageDevices([]CageDevice{{
			Name:        "vm1",
			IP:          "192.168.1.60",
			MAC:         "52:54:00:11:22:33",
			LockedProxy: proxy,
			Enabled:     true,
		}})
		if err == nil {
			t.Errorf("expected forbidden proxy %q to be rejected", proxy)
		}
	}

	// Reject IPv6
	if _, err := NormalizeCageDevices([]CageDevice{{
		Name:        "vm-v6",
		IP:          "fd00::1",
		LockedProxy: "US-01",
		Enabled:     true,
	}}); err == nil {
		t.Error("expected IPv6 cage device IP to be rejected")
	}

	// Reject duplicate IPs
	if _, err := NormalizeCageDevices([]CageDevice{
		{Name: "vm1", IP: "192.168.1.60", LockedProxy: "US-01", Enabled: true},
		{Name: "vm2", IP: "192.168.1.60", LockedProxy: "JP-01", Enabled: true},
	}); err == nil {
		t.Error("expected duplicate IP to be rejected")
	}
}

func TestApplyCageConfig_TopRulesLockedGroupsListenersAndIdempotency(t *testing.T) {
	base := map[string]interface{}{
		"ipv6": true,
		"proxies": []interface{}{
			map[string]interface{}{"name": "US-Node-1", "type": "http", "server": "us.example.com", "port": 443},
			map[string]interface{}{"name": "JP-Node-2", "type": "http", "server": "jp.example.com", "port": 443},
		},
		"proxy-groups": []interface{}{
			map[string]interface{}{"name": "🚀 节点选择", "type": "select", "proxies": []interface{}{"♻️ 自动选择", "US-Node-1", "JP-Node-2", "DIRECT"}},
			map[string]interface{}{"name": "♻️ 自动选择", "type": "url-test", "proxies": []interface{}{"US-Node-1", "JP-Node-2"}},
		},
		"rules": []interface{}{
			"RULE-SET,private,DIRECT",
			"RULE-SET,apple,DIRECT",
			"GEOSITE,CN,DIRECT",
			"GEOIP,LAN,DIRECT",
			"MATCH,🚀 节点选择",
		},
	}

	devices, err := NormalizeCageDevices([]CageDevice{
		{
			ID:          "cage_vm1",
			Name:        "claude-vm",
			IP:          "192.168.10.50",
			MAC:         "52:54:00:00:00:50",
			LockedProxy: "US-Node-1",
			Enabled:     true,
		},
		{
			ID:          "cage_vm2",
			Name:        "missing-node-vm",
			IP:          "192.168.10.51",
			MAC:         "52:54:00:00:00:51",
			LockedProxy: "Deleted-Node",
			Enabled:     true,
		},
	})
	if err != nil {
		t.Fatalf("normalize: %v", err)
	}

	opts := CageApplyOptions{IncludeListeners: true, StrictProxyCheck: true}
	out := ApplyCageConfig(base, devices, opts)
	// Run a second time to assert idempotency
	out = ApplyCageConfig(out, devices, opts)

	if ipv6, ok := out["ipv6"].(bool); !ok || ipv6 {
		t.Fatalf("expected ipv6=false, got %v", out["ipv6"])
	}
	sniffer, ok := out["sniffer"].(map[string]interface{})
	if !ok || sniffer["enable"] != true {
		t.Fatalf("expected sniffer.enable=true, got %v", out["sniffer"])
	}

	// Verify proxy groups
	groups, _ := out["proxy-groups"].([]interface{})
	foundVM1 := false
	foundVM2 := false
	cageGroupCount := 0
	for _, item := range groups {
		m, _ := item.(map[string]interface{})
		name, _ := m["name"].(string)
		if !strings.HasPrefix(name, cageGroupPrefix) {
			continue
		}
		cageGroupCount++
		if m["type"] != "select" {
			t.Errorf("cage group %q must be type select, got %v", name, m["type"])
		}
		proxies := readStringSlice(m["proxies"])
		for _, p := range proxies {
			if strings.EqualFold(p, "DIRECT") || strings.Contains(p, "自动选择") {
				t.Errorf("cage group %q must never contain DIRECT or url-test, got %v", name, proxies)
			}
		}
		if name == "🔒 Cage-claude-vm" {
			foundVM1 = true
			if len(proxies) != 2 || proxies[0] != "US-Node-1" || proxies[1] != "REJECT-DROP" {
				t.Errorf("unexpected vm1 proxies: %v", proxies)
			}
		}
		if name == "🔒 Cage-missing-node-vm" {
			foundVM2 = true
			// Fail-closed: missing proxy degrades strictly to REJECT-DROP
			if len(proxies) != 1 || proxies[0] != "REJECT-DROP" {
				t.Errorf("expected fail-closed [REJECT-DROP] for missing proxy, got %v", proxies)
			}
		}
	}
	if !foundVM1 || !foundVM2 || cageGroupCount != 2 {
		t.Fatalf("expected exactly 2 cage groups (idempotent), found %d (vm1=%v vm2=%v)", cageGroupCount, foundVM1, foundVM2)
	}

	// Verify per-device loopback listeners
	listeners, _ := out["listeners"].([]interface{})
	if len(listeners) != 2 {
		t.Fatalf("expected 2 isolated listeners, got %d", len(listeners))
	}
	l0 := listeners[0].(map[string]interface{})
	if l0["listen"] != "127.0.0.1" || l0["type"] != "mixed" || l0["proxy"] != "🔒 Cage-claude-vm" {
		t.Errorf("unexpected listener[0]: %+v", l0)
	}

	// Verify Cage rules are strictly ABOVE RULE-SET,private and all CN/LAN/DIRECT rules
	rules := readRules(out["rules"])
	firstNormalIdx := -1
	lastCageIdx := -1
	for i, r := range rules {
		if r == "RULE-SET,private,DIRECT" && firstNormalIdx == -1 {
			firstNormalIdx = i
		}
		if strings.Contains(r, "SRC-IP-CIDR,192.168.10.50/32") || strings.Contains(r, "SRC-IP-CIDR,192.168.10.51/32") {
			lastCageIdx = i
		}
	}
	if firstNormalIdx == -1 || lastCageIdx == -1 {
		t.Fatalf("missing expected rules (firstNormalIdx=%d lastCageIdx=%d)", firstNormalIdx, lastCageIdx)
	}
	if lastCageIdx >= firstNormalIdx {
		t.Fatalf("all Cage rules must precede normal rules: lastCageIdx=%d >= firstNormalIdx=%d", lastCageIdx, firstNormalIdx)
	}

	// Spot-check mandatory isolation rules for vm1
	rulesJoined := strings.Join(rules, "\n")
	for _, want := range []string{
		"AND,((SRC-IP-CIDR,192.168.10.50/32),(IP-CIDR,192.168.0.0/16,no-resolve)),REJECT-DROP",
		"AND,((SRC-IP-CIDR,192.168.10.50/32),(NETWORK,UDP)),REJECT-DROP",
		"AND,((SRC-IP-CIDR,192.168.10.50/32),(IP-CIDR6,::/0,no-resolve)),REJECT-DROP",
		"AND,((SRC-IP-CIDR,192.168.10.50/32),(DST-PORT,853)),REJECT-DROP",
		"AND,((SRC-IP-CIDR,192.168.10.50/32),(DOMAIN-SUFFIX,doh.pub)),REJECT-DROP",
		"AND,((SRC-IP-CIDR,192.168.10.50/32),(DST-PORT,445)),REJECT-DROP",
		"SRC-IP-CIDR,192.168.10.50/32,🔒 Cage-claude-vm,no-resolve",
	} {
		if !strings.Contains(rulesJoined, want) {
			t.Errorf("missing mandatory Cage rule: %s", want)
		}
	}
}

func readStringSlice(raw interface{}) []string {
	list, _ := raw.([]interface{})
	out := make([]string, 0, len(list))
	for _, v := range list {
		if s, ok := v.(string); ok {
			out = append(out, s)
		}
	}
	return out
}
