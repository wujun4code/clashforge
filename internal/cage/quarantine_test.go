package cage

import (
	"context"
	"errors"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/wujun4code/clashforge/internal/config"
	"github.com/wujun4code/clashforge/internal/netfilter"
)

// fakeNFT keeps the ruleset the kernel would hold.
type fakeNFT struct {
	mu    sync.Mutex
	table string // "" when the Cage table does not exist
	seen  []string
	fail  bool
}

func (f *fakeNFT) HasNFT() bool          { return true }
func (f *fakeNFT) Modprobe(string) error { return nil }
func (f *fakeNFT) RunNFT(stdin string, args ...string) ([]byte, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	switch {
	case f.fail:
		return []byte("rejected"), errors.New("exit status 1")
	case args[0] == "delete":
		f.table = ""
	case strings.HasPrefix(stdin, "table inet"):
		f.table = stdin
	default:
		return nil, nil // set updates
	}
	f.seen = append(f.seen, f.table)
	return nil, nil
}

// protects reports whether a ruleset keeps ip or mac away from normal routing.
func protects(table, addr string) bool { return strings.Contains(table, addr) }

func (f *fakeNFT) current() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.table
}

const (
	vmIP  = "192.168.77.101"
	vmMAC = "00:15:5d:0a:d7:03"
)

func cagedVM() config.CageDevice {
	return config.CageDevice{ID: "vm", Name: "vm", IP: vmIP, MAC: strings.ToUpper(vmMAC), LockedProxy: "Tokyo", Enabled: true}
}

func quarantineManager(t *testing.T, dataDir string, nft *fakeNFT, hold time.Duration) *Manager {
	t.Helper()
	cfg := config.Default()
	cfg.Core.DataDir = dataDir
	cfg.Ports.CageDNS = 0
	m := NewManager(ManagerOptions{Config: cfg, CoreReady: func() bool { return false }, Firewall: netfilter.NewCageNftables(nft), QuarantineFor: hold})
	m.dnsGate = NewDNSGate(DNSGateConfig{ListenAddr: "127.0.0.1:0"})
	t.Cleanup(func() { _ = m.Stop() })
	return m
}

func TestUncaging_NeverLeavesTheVMOnNormalRoutingDuringQuarantine(t *testing.T) {
	disabled, moved := cagedVM(), cagedVM()
	disabled.Enabled = false
	moved.IP = "192.168.77.102"
	for name, next := range map[string][]config.CageDevice{
		"disabled": {disabled},
		"removed":  {},
		"new IP":   {moved},
	} {
		t.Run(name, func(t *testing.T) {
			nft := &fakeNFT{}
			m := quarantineManager(t, t.TempDir(), nft, 400*time.Millisecond)
			if _, err := m.ReplaceDevicesDeferCheck(context.Background(), []config.CageDevice{cagedVM()}); err != nil {
				t.Fatal(err)
			}
			nft.mu.Lock()
			nft.seen = nil
			nft.mu.Unlock()

			res, err := m.ReplaceDevicesDeferCheck(context.Background(), next)
			if err != nil {
				t.Fatal(err)
			}
			if len(res.Quarantine) != 1 || res.Quarantine[0].IP != vmIP {
				t.Fatalf("un-caged address not reported: %+v", res.Quarantine)
			}
			// Saving again must not shorten the quarantine.
			if _, err := m.ReplaceDevicesDeferCheck(context.Background(), next); err != nil {
				t.Fatal(err)
			}
			for i, table := range nft.seen {
				if !protects(table, vmIP) || !protects(table, vmMAC) {
					t.Fatalf("ruleset %d released the VM early:\n%s", i, table)
				}
			}

			deadline := time.Now().Add(5 * time.Second)
			for protects(nft.current(), vmIP) {
				if time.Now().After(deadline) {
					t.Fatal("quarantine never ended")
				}
				time.Sleep(10 * time.Millisecond)
			}
			if held := m.Quarantine(); len(held) != 0 {
				t.Fatalf("expired entries kept: %+v", held)
			}
			if _, err := os.Stat(quarantinePath(m.cfg.Core.DataDir)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("quarantine file should be gone, got %v", err)
			}
		})
	}
}

func TestQuarantine_SurvivesRestartBeforeTakeover(t *testing.T) {
	dir := t.TempDir()
	first := quarantineManager(t, dir, &fakeNFT{}, time.Hour)
	for _, devices := range [][]config.CageDevice{{cagedVM()}, {}} {
		if _, err := first.ReplaceDevicesDeferCheck(context.Background(), devices); err != nil {
			t.Fatal(err)
		}
	}
	_ = first.Stop()

	nft := &fakeNFT{} // as after a router reboot: no table
	second := quarantineManager(t, dir, nft, time.Hour)
	if err := second.ProtectBeforeTakeover(); err != nil {
		t.Fatal(err)
	}
	if !protects(nft.current(), vmIP) || !protects(nft.current(), vmMAC) {
		t.Fatalf("restart released a quarantined VM:\n%s", nft.current())
	}
	if left := time.Until(second.Quarantine()[0].ReleaseAt); left < 59*time.Minute {
		t.Fatalf("restart must begin a full hold, %v left", left)
	}
}

func TestQuarantine_EndsWhenCagedAgain(t *testing.T) {
	nft := &fakeNFT{}
	m := quarantineManager(t, t.TempDir(), nft, time.Hour)
	for _, devices := range [][]config.CageDevice{{cagedVM()}, {}, {cagedVM()}} {
		if _, err := m.ReplaceDevicesDeferCheck(context.Background(), devices); err != nil {
			t.Fatal(err)
		}
	}
	if held := m.Quarantine(); len(held) != 0 {
		t.Fatalf("a caged device must not stay quarantined: %+v", held)
	}
}

func TestUncaging_FailedRulesetKeepsTheOldOne(t *testing.T) {
	nft := &fakeNFT{}
	m := quarantineManager(t, t.TempDir(), nft, time.Hour)
	if _, err := m.ReplaceDevicesDeferCheck(context.Background(), []config.CageDevice{cagedVM()}); err != nil {
		t.Fatal(err)
	}
	nft.fail = true
	res, err := m.ReplaceDevicesDeferCheck(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if res.FirewallWarning == "" || !protects(nft.current(), vmIP) {
		t.Fatalf("isolation lost after a rejected ruleset (warning %q)", res.FirewallWarning)
	}
}
