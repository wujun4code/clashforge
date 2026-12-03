package mihomobridge

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"gopkg.in/yaml.v3"
)

type testLogCollector struct {
	mu    sync.Mutex
	count int
}

func (c *testLogCollector) OnLog(level string, payload string) {
	c.mu.Lock()
	c.count++
	c.mu.Unlock()
}

func (c *testLogCollector) Count() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.count
}

func pickFreePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("pick free port: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port
}

func probePublicIP(proxyAddr string) (string, error) {
	tr := &http.Transport{DisableKeepAlives: true}
	if proxyAddr != "" {
		u, err := url.Parse("http://" + proxyAddr)
		if err != nil {
			return "", err
		}
		tr.Proxy = http.ProxyURL(u)
	} else {
		tr.Proxy = nil
	}
	defer tr.CloseIdleConnections()
	client := &http.Client{Transport: tr, Timeout: 15 * time.Second}

	endpoints := []string{
		"https://api.ipify.org?format=json",
		"https://api4.ipify.org?format=json",
		"https://httpbin.org/ip",
	}
	var lastErr error
	for _, ep := range endpoints {
		resp, err := client.Get(ep)
		if err != nil {
			lastErr = err
			continue
		}
		body, readErr := io.ReadAll(io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		if readErr != nil || resp.StatusCode != http.StatusOK {
			lastErr = fmt.Errorf("status=%d err=%v", resp.StatusCode, readErr)
			continue
		}
		var parsed map[string]any
		if err := json.Unmarshal(body, &parsed); err != nil {
			lastErr = err
			continue
		}
		raw := ""
		if v, ok := parsed["ip"].(string); ok {
			raw = v
		} else if v, ok := parsed["origin"].(string); ok {
			raw = v
		}
		ip := strings.TrimSpace(strings.Split(raw, ",")[0])
		if net.ParseIP(ip) != nil {
			return ip, nil
		}
		lastErr = fmt.Errorf("non-IP echo payload")
	}
	return "", fmt.Errorf("all IP endpoints failed: %v", lastErr)
}

func fetchSubscriptionProxies(t *testing.T, subURL, expectedNode string) []map[string]any {
	t.Helper()
	client := &http.Client{Timeout: 25 * time.Second}
	req, err := http.NewRequest(http.MethodGet, subURL, nil)
	if err != nil {
		t.Fatalf("build subscription request: %v", err)
	}
	// Mirror mobile/ios/Runner/HttpChannelHandler.swift Safari headers.
	req.Header.Set("User-Agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
	req.Header.Set("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("fetch subscription failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("subscription HTTP status %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		t.Fatalf("read subscription body: %v", err)
	}
	var doc struct {
		Proxies []map[string]any `yaml:"proxies"`
	}
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse subscription YAML: %v", err)
	}
	if len(doc.Proxies) == 0 {
		t.Fatalf("subscription yielded 0 proxies")
	}
	foundExpected := false
	for _, p := range doc.Proxies {
		name, _ := p["name"].(string)
		ptype, _ := p["type"].(string)
		if name == expectedNode && strings.EqualFold(ptype, "anytls") {
			foundExpected = true
			break
		}
	}
	if !foundExpected {
		t.Fatalf("expected AnyTLS node %q missing from subscription (%d proxies)", expectedNode, len(doc.Proxies))
	}
	return doc.Proxies
}

func buildIOSCoreConfig(proxies []map[string]any, mixedPort, ctrlPort int) ([]byte, error) {
	names := make([]string, 0, len(proxies))
	for _, p := range proxies {
		if name, ok := p["name"].(string); ok && name != "" {
			names = append(names, name)
		}
	}
	cfg := map[string]any{
		"mixed-port":          mixedPort,
		"allow-lan":           false,
		"mode":                "rule",
		"log-level":           "info",
		"external-controller": fmt.Sprintf("127.0.0.1:%d", ctrlPort),
		"geodata-loader":      "memconservative",
		"dns": map[string]any{
			"enable":             true,
			"enhanced-mode":      "fake-ip",
			"fake-ip-range":      "28.18.0.1/16",
			"respect-rules":      true,
			"default-nameserver": []string{"223.5.5.5", "1.1.1.1"},
			"nameserver":         []string{"223.5.5.5", "119.29.29.29", "https://doh.pub/dns-query"},
			"proxy-server-nameserver": []string{
				"223.5.5.5",
				"https://doh.pub/dns-query",
			},
		},
		"proxies": proxies,
		"proxy-groups": []map[string]any{
			{
				"name":    "🚀 节点选择",
				"type":    "select",
				"proxies": names,
			},
		},
		"rules": []string{
			"DOMAIN-SUFFIX,cn,DIRECT",
			"GEOIP,CN,DIRECT",
			"MATCH,🚀 节点选择",
		},
	}
	return yaml.Marshal(cfg)
}

func copyFileIfPresent(src, dst string) error {
	data, err := os.ReadFile(src)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	return os.WriteFile(dst, data, 0o644)
}

func waitForControllerVersion(t *testing.T, ctrlAddr string) string {
	t.Helper()
	client := &http.Client{Timeout: 3 * time.Second}
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		resp, err := client.Get("http://" + ctrlAddr + "/version")
		if err == nil {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				var v struct {
					Version string `json:"version"`
				}
				if json.Unmarshal(body, &v) == nil && v.Version != "" {
					return v.Version
				}
			}
		}
		time.Sleep(300 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for MihomoBridge controller /version")
	return ""
}

func selectAndVerifyAnyTLS(t *testing.T, ctrlAddr, expectedNode string) {
	t.Helper()
	client := &http.Client{Timeout: 5 * time.Second}

	payload, _ := json.Marshal(map[string]string{"name": expectedNode})
	putURL := "http://" + ctrlAddr + "/proxies/" + url.PathEscape("🚀 节点选择")
	req, err := http.NewRequest(http.MethodPut, putURL, bytes.NewReader(payload))
	if err != nil {
		t.Fatalf("create selector PUT: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("selector PUT failed: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent && resp.StatusCode != http.StatusOK {
		t.Fatalf("selector PUT unexpected status %d", resp.StatusCode)
	}

	getResp, err := client.Get("http://" + ctrlAddr + "/proxies")
	if err != nil {
		t.Fatalf("GET /proxies failed: %v", err)
	}
	defer getResp.Body.Close()
	if getResp.StatusCode != http.StatusOK {
		t.Fatalf("GET /proxies status %d", getResp.StatusCode)
	}
	var parsed struct {
		Proxies map[string]struct {
			Type string `json:"type"`
			Now  string `json:"now"`
		} `json:"proxies"`
	}
	if err := json.NewDecoder(io.LimitReader(getResp.Body, 4<<20)).Decode(&parsed); err != nil {
		t.Fatalf("decode /proxies: %v", err)
	}
	node, ok := parsed.Proxies[expectedNode]
	if !ok || !strings.EqualFold(node.Type, "anytls") {
		t.Fatalf("expected AnyTLS node %q missing or wrong type (%q)", expectedNode, node.Type)
	}
	group, ok := parsed.Proxies["🚀 节点选择"]
	if !ok || group.Now != expectedNode {
		t.Fatalf("selector group now=%q, want %q", group.Now, expectedNode)
	}
}

func probeConnectivityViaProxy(proxyAddr string, targets map[string]string) map[string]int {
	u, _ := url.Parse("http://" + proxyAddr)
	results := make(map[string]int, len(targets))
	for name, targetURL := range targets {
		tr := &http.Transport{Proxy: http.ProxyURL(u), DisableKeepAlives: true}
		client := &http.Client{Transport: tr, Timeout: 15 * time.Second}
		resp, err := client.Get(targetURL)
		if err != nil {
			results[name] = 0
		} else {
			results[name] = resp.StatusCode
			_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
			_ = resp.Body.Close()
		}
		tr.CloseIdleConnections()
	}
	return results
}

func verifyConnectionsWitness(t *testing.T, proxyAddr, ctrlAddr, expectedNode string) {
	t.Helper()
	u, _ := url.Parse("http://" + proxyAddr)
	tr := &http.Transport{Proxy: http.ProxyURL(u), DisableKeepAlives: false}
	defer tr.CloseIdleConnections()
	client := &http.Client{Transport: tr, Timeout: 20 * time.Second}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "https://api.ipify.org/", nil)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("witness HTTPS request failed: %v", err)
	}
	// Hold the response open while inspecting /connections so the live socket
	// is guaranteed visible in Mihomo's active connection table.
	ctrlClient := &http.Client{Timeout: 5 * time.Second}
	cResp, err := ctrlClient.Get("http://" + ctrlAddr + "/connections")
	_, _ = io.Copy(io.Discard, resp.Body)
	_ = resp.Body.Close()
	if err != nil {
		t.Fatalf("GET /connections failed: %v", err)
	}
	defer cResp.Body.Close()
	if cResp.StatusCode != http.StatusOK {
		t.Fatalf("GET /connections status %d", cResp.StatusCode)
	}
	var connData struct {
		Connections []struct {
			Metadata struct {
				Host string `json:"host"`
			} `json:"metadata"`
			Chains []string `json:"chains"`
		} `json:"connections"`
	}
	if err := json.NewDecoder(io.LimitReader(cResp.Body, 4<<20)).Decode(&connData); err != nil {
		t.Fatalf("decode /connections: %v", err)
	}
	for _, c := range connData.Connections {
		if c.Metadata.Host == "api.ipify.org" && len(c.Chains) > 0 && c.Chains[0] == expectedNode {
			t.Logf("[PASS] /connections witness confirmed api.ipify.org via %s", expectedNode)
			return
		}
	}
	t.Fatalf("no active /connections entry matched host=api.ipify.org leaf=%s (saw %d connections)", expectedNode, len(connData.Connections))
}

func TestMihomoBridgeFullLifecycleE2E(t *testing.T) {
	subURL := strings.TrimSpace(os.Getenv("E2E_IOS_SUBSCRIPTION_URL"))
	if subURL == "" {
		t.Skip("E2E_IOS_SUBSCRIPTION_URL not set; skipping live MihomoBridge lifecycle E2E")
	}
	expectedNode := strings.TrimSpace(os.Getenv("E2E_EXPECTED_NODE"))
	if expectedNode == "" {
		expectedNode = "Tokyo-AnyTLS"
	}

	// Ensure clean starting state and always stop core on test exit.
	defer Stop()

	// ── Round 1: Baseline IP (direct, no core running) ─────────────────
	baselineIP, err := probePublicIP("")
	if err != nil {
		t.Fatalf("Round 1 baseline IP probe failed: %v", err)
	}
	t.Logf("[PASS] Round 1 baseline IP acquired")

	// ── Subscription fetch & iOS config generation ─────────────────────
	proxies := fetchSubscriptionProxies(t, subURL, expectedNode)
	homeDir := t.TempDir()
	if geoDir := strings.TrimSpace(os.Getenv("E2E_IOS_GEODATA_DIR")); geoDir != "" {
		for _, name := range []string{"country.mmdb", "geosite.dat"} {
			if err := copyFileIfPresent(filepath.Join(geoDir, name), filepath.Join(homeDir, name)); err != nil {
				t.Fatalf("copy geodata %s: %v", name, err)
			}
		}
	}

	mixedPort := pickFreePort(t)
	ctrlPort := pickFreePort(t)
	mixedAddr := fmt.Sprintf("127.0.0.1:%d", mixedPort)
	ctrlAddr := fmt.Sprintf("127.0.0.1:%d", ctrlPort)

	cfgBytes, err := buildIOSCoreConfig(proxies, mixedPort, ctrlPort)
	if err != nil {
		t.Fatalf("marshal iOS config: %v", err)
	}
	configPath := filepath.Join(homeDir, "config.yaml")
	if err := os.WriteFile(configPath, cfgBytes, 0o644); err != nil {
		t.Fatalf("write config.yaml: %v", err)
	}

	// Exercise real iOS pre-flight DNS probe on the generated config.
	dnsSummary := ProbeAndPatchDNS(configPath)
	if !strings.HasPrefix(dnsSummary, "dns-probe:") {
		t.Fatalf("unexpected ProbeAndPatchDNS summary: %s", dnsSummary)
	}
	t.Logf("[PASS] ProbeAndPatchDNS executed cleanly")

	// Exercise real iOS PatchConfigWithTun on a separate copy of the real config.
	tunCopy := filepath.Join(homeDir, "config.tun-check.yaml")
	if err := os.WriteFile(tunCopy, cfgBytes, 0o644); err != nil {
		t.Fatalf("write tun copy: %v", err)
	}
	if err := PatchConfigWithTun(tunCopy, 9); err != nil {
		t.Fatalf("PatchConfigWithTun failed on real subscription config: %v", err)
	}
	patchedRaw, err := os.ReadFile(tunCopy)
	if err != nil {
		t.Fatalf("read patched tun config: %v", err)
	}
	for _, want := range []string{
		"file-descriptor: 9",
		"stack: system",
		"mtu: 1500",
		"fake-ip-range: 28.18.0.1/16",
		"geodata-loader: memconservative",
		expectedNode,
	} {
		if !strings.Contains(string(patchedRaw), want) {
			t.Fatalf("PatchConfigWithTun output missing %q", want)
		}
	}
	t.Logf("[PASS] PatchConfigWithTun preserved real subscription and applied iOS TUN stanza")

	// ── Start real MihomoBridge core in-process ────────────────────────
	logs := &testLogCollector{}
	if err := Start(homeDir, configPath, logs); err != nil {
		t.Fatalf("MihomoBridge.Start failed: %v", err)
	}
	if !IsRunning() {
		t.Fatal("IsRunning() returned false after Start")
	}
	// Idempotent second Start must be a no-op.
	if err := Start(homeDir, configPath, logs); err != nil {
		t.Fatalf("idempotent second Start failed: %v", err)
	}

	version := waitForControllerVersion(t, ctrlAddr)
	t.Logf("[PASS] MihomoBridge started in-process (core=%s)", version)
	selectAndVerifyAnyTLS(t, ctrlAddr, expectedNode)
	t.Logf("[PASS] Live /proxies confirmed %s (anytls) selected", expectedNode)

	// ── Round 2: Real proxy IP + PR-02 connectivity + /connections witness
	var proxyIP string
	for attempt := 1; attempt <= 4; attempt++ {
		proxyIP, err = probePublicIP(mixedAddr)
		if err == nil && proxyIP != "" && proxyIP != baselineIP {
			break
		}
		time.Sleep(3 * time.Second)
	}
	if err != nil || proxyIP == "" {
		t.Fatalf("Round 2 proxy IP probe failed: %v", err)
	}
	if proxyIP == baselineIP {
		t.Fatalf("Round 2 exit IP did not change through AnyTLS proxy")
	}
	t.Logf("[PASS] Round 2 exit IP changed through AnyTLS proxy")

	targets := map[string]string{
		"taobao":   "https://www.taobao.com",
		"music163": "https://music.163.com",
		"github":   "https://github.com",
		"google":   "https://www.google.com",
	}
	conn := probeConnectivityViaProxy(mixedAddr, targets)
	for name, code := range conn {
		t.Logf("PR-02 %s -> HTTP %d", name, code)
	}
	if code := conn["google"]; code < 200 || code >= 400 {
		t.Fatalf("PR-02 FAIL: google.com unreachable via MihomoBridge proxy (HTTP %d)", code)
	}
	verifyConnectionsWitness(t, mixedAddr, ctrlAddr, expectedNode)

	if logs.Count() == 0 {
		t.Fatal("LogCallback received 0 log events while MihomoBridge processed live traffic")
	}
	t.Logf("[PASS] LogCallback received %d live core log events", logs.Count())
	ForceGC()

	// ── Stop + Round 3 baseline restore ────────────────────────────────
	Stop()
	if IsRunning() {
		t.Fatal("IsRunning() still true after Stop()")
	}
	// Verify both mixed proxy and controller listeners closed cleanly.
	for _, target := range []struct {
		name string
		addr string
	}{
		{"mixed proxy", mixedAddr},
		{"controller", ctrlAddr},
	} {
		closed := false
		for i := 0; i < 20; i++ {
			c, dialErr := net.DialTimeout("tcp", target.addr, 300*time.Millisecond)
			if dialErr != nil {
				closed = true
				break
			}
			_ = c.Close()
			time.Sleep(200 * time.Millisecond)
		}
		if !closed {
			t.Fatalf("%s port stayed open after Stop()", target.name)
		}
	}
	restoredIP, err := probePublicIP("")
	if err != nil {
		t.Fatalf("Round 3 direct IP probe failed: %v", err)
	}
	if restoredIP != baselineIP {
		t.Fatalf("Round 3 restored IP did not match baseline")
	}
	t.Logf("[PASS] Round 3 stopped cleanly and baseline IP restored")

	// ── Rapid reconnect regression (Start → /version → Stop) ───────────
	if err := Start(homeDir, configPath, logs); err != nil {
		t.Fatalf("rapid reconnect Start failed: %v", err)
	}
	if !IsRunning() {
		t.Fatal("IsRunning() false after rapid reconnect")
	}
	waitForControllerVersion(t, ctrlAddr)
	selectAndVerifyAnyTLS(t, ctrlAddr, expectedNode)
	Stop()
	if IsRunning() {
		t.Fatal("IsRunning() still true after rapid reconnect Stop()")
	}
	t.Logf("[PASS] Rapid reconnect lifecycle verified")
}
