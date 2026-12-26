package runtimecfg

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/wujun4code/clashforge/internal/config"
	"github.com/wujun4code/clashforge/internal/subscription"
	"gopkg.in/yaml.v3"
)

func TestGenerateAndWrite_InjectsCageConfigAtTopWithListeners(t *testing.T) {
	dataDir := t.TempDir()
	runtimeDir := filepath.Join(dataDir, "runtime")
	cfg := config.Default()
	cfg.Core.DataDir = dataDir
	cfg.Core.RuntimeDir = runtimeDir

	// Write a minimal active file source + overrides.yaml with two proxies
	baseYAML := `mode: rule
proxies:
  - name: US-Fixed-01
    type: http
    server: us.example.com
    port: 443
proxy-groups:
  - name: "🚀 节点选择"
    type: select
    proxies:
      - US-Fixed-01
      - DIRECT
rules:
  - RULE-SET,private,DIRECT
  - GEOSITE,CN,DIRECT
  - MATCH,🚀 节点选择
`
	if err := os.WriteFile(filepath.Join(dataDir, "active_source.json"), []byte(`{"type":"file","filename":"base.yaml"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dataDir, "overrides.yaml"), []byte(baseYAML), 0o644); err != nil {
		t.Fatal(err)
	}

	// Persist one Cage device
	if err := config.SaveCageDevices(config.CageDevicesPath(dataDir), []config.CageDevice{
		{
			ID:          "cage_vm1",
			Name:        "claude-agent",
			IP:          "192.168.10.66",
			MAC:         "52:54:00:aa:bb:66",
			LockedProxy: "US-Fixed-01",
			Enabled:     true,
		},
	}); err != nil {
		t.Fatalf("save cage devices: %v", err)
	}

	subMgr := subscription.NewManager(dataDir)
	generated, err := GenerateAndWrite(cfg, subMgr)
	if err != nil {
		t.Fatalf("GenerateAndWrite failed: %v", err)
	}
	if !generated {
		t.Fatal("expected generated=true")
	}

	raw, err := os.ReadFile(filepath.Join(runtimeDir, "mihomo-config.yaml"))
	if err != nil {
		t.Fatalf("read generated mihomo-config.yaml: %v", err)
	}
	var root map[string]interface{}
	if err := yaml.Unmarshal(raw, &root); err != nil {
		t.Fatalf("parse generated yaml: %v", err)
	}

	if root["ipv6"] != false {
		t.Errorf("expected ipv6=false, got %v", root["ipv6"])
	}
	sniffer, _ := root["sniffer"].(map[string]interface{})
	if sniffer["enable"] != true {
		t.Errorf("expected sniffer.enable=true, got %v", sniffer)
	}
	listeners, _ := root["listeners"].([]interface{})
	if len(listeners) != 1 {
		t.Fatalf("expected 1 isolated cage listener, got %d", len(listeners))
	}
	l0 := listeners[0].(map[string]interface{})
	if l0["listen"] != "127.0.0.1" || l0["proxy"] != "🔒 Cage-claude-agent" {
		t.Errorf("unexpected listener: %+v", l0)
	}
	rules, _ := root["rules"].([]interface{})
	if len(rules) == 0 || !strings.Contains(rules[0].(string), "SRC-IP-CIDR,192.168.10.66/32") {
		t.Fatalf("expected Cage rule at index 0, got %v", rules)
	}
}
