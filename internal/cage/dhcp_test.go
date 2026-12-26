package cage

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/wujun4code/clashforge/internal/config"
)

type fakeExecutor struct {
	hasUCI     bool
	uciShowOut string
	failCmds   map[string]error
	calls      []string
}

func (f *fakeExecutor) LookPath(file string) (string, error) {
	if file == "uci" && f.hasUCI {
		return "/sbin/uci", nil
	}
	return "", errors.New("not found")
}

func (f *fakeExecutor) Run(_ context.Context, name string, args ...string) ([]byte, error) {
	line := name + " " + strings.Join(args, " ")
	f.calls = append(f.calls, line)
	if err, ok := f.failCmds[line]; ok {
		return []byte("mock error"), err
	}
	if name == "uci" && len(args) == 2 && args[0] == "show" && args[1] == "dhcp" {
		return []byte(f.uciShowOut), nil
	}
	return []byte("ok"), nil
}

func TestDHCPManager_NonOpenWrtReturnsSentinelGracefully(t *testing.T) {
	mgr := NewDHCPManager(&fakeExecutor{hasUCI: false})
	_, err := mgr.SyncStaticLeases(context.Background(), []config.CageDevice{
		{ID: "cage_1", Name: "vm1", MAC: "52:54:00:aa:bb:01", IP: "192.168.1.50", LockedProxy: "US-1", Enabled: true},
	})
	if !errors.Is(err, ErrUCINotAvailable) {
		t.Fatalf("expected ErrUCINotAvailable on non-OpenWrt, got %v", err)
	}
	// CleanupAllStaticLeases swallows ErrUCINotAvailable gracefully
	if err := mgr.CleanupAllStaticLeases(context.Background()); err != nil {
		t.Fatalf("expected nil on non-OpenWrt cleanup, got %v", err)
	}
}

func TestDHCPManager_SyncCreatesUpdatesDeletesAndReloads(t *testing.T) {
	exec := &fakeExecutor{
		hasUCI: true,
		uciShowOut: strings.Join([]string{
			"dhcp.@host[0]=host",
			"dhcp.@host[0].name='user-nas'",
			"dhcp.cf_cage_oldvm=host",
			"dhcp.cf_cage_oldvm.mac='52:54:00:ff:ff:ff'",
			"dhcp.cf_cage_oldvm.ip='192.168.1.99'",
		}, "\n"),
	}
	mgr := NewDHCPManager(exec)

	devices := []config.CageDevice{
		{ID: "cage_vm1", Name: "claude-vm", Hostname: "claude-vm", MAC: "52:54:00:aa:bb:01", IP: "192.168.1.50", LockedProxy: "US-1", Enabled: true},
		{ID: "cage_nomac", Name: "no-mac", MAC: "", IP: "192.168.1.51", LockedProxy: "US-1", Enabled: true},
		{ID: "cage_off", Name: "disabled", MAC: "52:54:00:aa:bb:02", IP: "192.168.1.52", LockedProxy: "US-1", Enabled: false},
	}

	res, err := mgr.SyncStaticLeases(context.Background(), devices)
	if err != nil {
		t.Fatalf("sync static leases: %v", err)
	}
	if !res["cage_vm1"] {
		t.Errorf("expected cage_vm1 to be static DHCP locked")
	}
	if res["cage_nomac"] || res["cage_off"] {
		t.Errorf("expected nomac and disabled devices to report locked=false, got %+v", res)
	}

	joined := strings.Join(exec.calls, "\n")
	for _, want := range []string{
		"uci set dhcp.cf_cage_vm1=host",
		"uci set dhcp.cf_cage_vm1.name=claude-vm",
		"uci set dhcp.cf_cage_vm1.mac=52:54:00:aa:bb:01",
		"uci set dhcp.cf_cage_vm1.ip=192.168.1.50",
		"uci delete dhcp.cf_cage_oldvm",
		"uci commit dhcp",
		"/etc/init.d/dnsmasq reload",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("expected UCI command %q in:\n%s", want, joined)
		}
	}
	if strings.Contains(joined, "dhcp.@host[0]") {
		t.Errorf("must never delete user-managed non-Cage dhcp.@host[0]")
	}
}

func TestDHCPManager_FallbackToUbusReload(t *testing.T) {
	exec := &fakeExecutor{
		hasUCI: true,
		failCmds: map[string]error{
			"/etc/init.d/dnsmasq reload": errors.New("init script missing"),
		},
	}
	mgr := NewDHCPManager(exec)
	_, err := mgr.SyncStaticLeases(context.Background(), []config.CageDevice{
		{ID: "cage_vm1", Name: "vm1", MAC: "52:54:00:aa:bb:01", IP: "192.168.1.50", LockedProxy: "US-1", Enabled: true},
	})
	if err != nil {
		t.Fatalf("expected ubus reload fallback to succeed, got %v", err)
	}
	joined := strings.Join(exec.calls, "\n")
	if !strings.Contains(joined, "ubus call service reload") {
		t.Errorf("expected ubus fallback call, got:\n%s", joined)
	}
}
