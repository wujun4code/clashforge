package publish

import (
	"strings"
	"testing"

	"github.com/wujun4code/clashforge/internal/config"
	"gopkg.in/yaml.v3"
)

func TestInjectCageDevices_TopPriorityRulesAndNoDirectFallback(t *testing.T) {
	tmpl, err := TemplateByID("loyalsoldier_standard")
	if err != nil {
		t.Fatalf("load template: %v", err)
	}
	merged, err := MergeTemplateWithNodes(tmpl, []MergeNode{
		{
			ID:            "n1",
			Name:          "US-Node-A",
			Host:          "1.2.3.4",
			Domain:        "us-a.example.com",
			ProxyUser:     "u",
			ProxyPassword: "p",
			NodeType:      "ssh",
		},
	})
	if err != nil {
		t.Fatalf("merge nodes: %v", err)
	}
	merged, err = InjectRuleProviders(merged, []RuleSet{
		{Name: "custom_extra", AccessURL: "https://example.com/rs.yaml"},
	})
	if err != nil {
		t.Fatalf("inject rule providers: %v", err)
	}

	finalYAML, err := InjectCageDevices(merged, []config.CageDevice{
		{
			ID:          "cage_agent1",
			Name:        "agent-ubuntu",
			IP:          "192.168.1.88",
			MAC:         "52:54:00:12:34:56",
			LockedProxy: "US-Node-A",
			Enabled:     true,
		},
	}, true)
	if err != nil {
		t.Fatalf("inject cage devices: %v", err)
	}

	var root map[string]interface{}
	if err := yaml.Unmarshal([]byte(finalYAML), &root); err != nil {
		t.Fatalf("unmarshal final yaml: %v", err)
	}

	if root["ipv6"] != false {
		t.Fatalf("expected ipv6=false, got %v", root["ipv6"])
	}
	sniffer, _ := root["sniffer"].(map[string]interface{})
	if sniffer["enable"] != true {
		t.Fatalf("expected sniffer.enable=true, got %v", sniffer)
	}

	rulesRaw, _ := root["rules"].([]interface{})
	if len(rulesRaw) == 0 {
		t.Fatal("expected non-empty rules")
	}
	firstRule, _ := rulesRaw[0].(string)
	if !strings.Contains(firstRule, "SRC-IP-CIDR,192.168.1.88/32") {
		t.Fatalf("expected first rule at index 0 to be a Cage rule, got %q", firstRule)
	}

	// Ensure every Cage rule comes strictly before RULE-SET,custom_extra and RULE-SET,private
	customIdx := -1
	privateIdx := -1
	lockIdx := -1
	for i, item := range rulesRaw {
		r, _ := item.(string)
		if strings.HasPrefix(r, "RULE-SET,custom_extra,") {
			customIdx = i
		}
		if strings.HasPrefix(r, "RULE-SET,private,") {
			privateIdx = i
		}
		if r == "SRC-IP-CIDR,192.168.1.88/32,🔒 Cage-agent-ubuntu,no-resolve" {
			lockIdx = i
		}
	}
	if lockIdx < 0 || customIdx < 0 || privateIdx < 0 {
		t.Fatalf("missing expected rules (lock=%d custom=%d private=%d)", lockIdx, customIdx, privateIdx)
	}
	if lockIdx >= customIdx || lockIdx >= privateIdx {
		t.Fatalf("Cage catch-all rule (%d) must precede hosted rules (%d) and private rules (%d)", lockIdx, customIdx, privateIdx)
	}

	// Reject forbidden proxy in publish flow
	if _, err := InjectCageDevices(merged, []config.CageDevice{
		{Name: "bad", IP: "192.168.1.89", LockedProxy: "DIRECT", Enabled: true},
	}, false); err == nil {
		t.Fatal("expected DIRECT locked_proxy to be rejected")
	}
}
