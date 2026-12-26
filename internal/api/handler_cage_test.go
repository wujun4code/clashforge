package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/wujun4code/clashforge/internal/cage"
	"github.com/wujun4code/clashforge/internal/config"
)

func TestDetectVMVendor(t *testing.T) {
	cases := []struct {
		mac      string
		hostname string
		want     string
	}{
		{"52:54:00:12:34:56", "ubuntu", "QEMU/KVM"},
		{"00:0c:29:aa:bb:cc", "win11", "VMware"},
		{"08:00:27:11:22:33", "vbox", "VirtualBox"},
		{"00:15:5d:01:02:03", "hyperv-agent", "Hyper-V"},
		{"00:1c:42:ab:cd:ef", "parallels", "Parallels"},
		{"00:16:3e:11:22:33", "xen-guest", "Xen"},
		{"3e:aa:bb:cc:dd:ee", "claude-agent-vm", "Apple Virt"},
		{"3e:aa:bb:cc:dd:ee", "iPhone-15", ""},
		{"dc:a6:32:11:22:33", "raspberrypi", ""},
	}
	for _, tc := range cases {
		if got := detectVMVendor(tc.mac, tc.hostname); got != tc.want {
			t.Errorf("detectVMVendor(%q, %q) = %q, want %q", tc.mac, tc.hostname, got, tc.want)
		}
	}
}

func TestCageAPIRoutes_BothV1AndLegacyAliases(t *testing.T) {
	dir := t.TempDir()
	cfg := config.Default()
	cfg.Core.DataDir = dir
	cfg.Core.RuntimeDir = dir

	cageMgr := cage.NewManager(cage.ManagerOptions{
		Config:    cfg,
		CoreReady: func() bool { return false },
	})
	defer func() { _ = cageMgr.Stop() }()

	router := NewRouter(Dependencies{
		Config:      cfg,
		CageManager: cageMgr,
	})

	// 1. PUT /api/v1/cage/devices
	payload := `{"devices":[{"name":"agent-vm","ip":"192.168.1.50","mac":"52:54:00:11:22:33","locked_proxy":"US-Node-1","enabled":true}]}`
	req := httptest.NewRequest(http.MethodPut, "/api/v1/cage/devices", bytes.NewBufferString(payload))
	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("PUT /api/v1/cage/devices status=%d body=%s", rec.Code, rec.Body.String())
	}

	// 2. GET /api/cage/devices (direct alias)
	req = httptest.NewRequest(http.MethodGet, "/api/cage/devices", nil)
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/cage/devices status=%d body=%s", rec.Code, rec.Body.String())
	}
	var getResp struct {
		OK   bool `json:"ok"`
		Data struct {
			Devices []config.CageDevice `json:"devices"`
		} `json:"data"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &getResp); err != nil || !getResp.OK || len(getResp.Data.Devices) != 1 {
		t.Fatalf("unexpected GET /api/cage/devices response: %s", rec.Body.String())
	}

	// 3. POST /api/cage/check (fails closed because coreReady=false, returns HTTP 200 with closed status)
	req = httptest.NewRequest(http.MethodPost, "/api/cage/check", bytes.NewBufferString(`{}`))
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /api/cage/check status=%d body=%s", rec.Code, rec.Body.String())
	}
	var checkResp struct {
		OK   bool `json:"ok"`
		Data struct {
			Statuses []cage.GateDeviceStatus `json:"statuses"`
		} `json:"data"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &checkResp); err != nil || !checkResp.OK || len(checkResp.Data.Statuses) != 1 {
		t.Fatalf("unexpected POST /api/cage/check response: %s", rec.Body.String())
	}
	if checkResp.Data.Statuses[0].State != config.CageGateClosed {
		t.Fatalf("expected CLOSED when core not running, got %q", checkResp.Data.Statuses[0].State)
	}
}
