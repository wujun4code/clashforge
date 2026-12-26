package cage

import (
	"context"
	"errors"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/wujun4code/clashforge/internal/config"
)

func TestEgressGate_StateTransitionsAndFailClosedGuards(t *testing.T) {
	var mu sync.Mutex
	var lastOpenIPs []string

	coreReady := true
	fwReady := true
	proxyErr := error(nil)
	dohIP := net.IPv4(104, 16, 132, 229)
	dohErr := error(nil)
	exitIP := "45.77.12.34"
	exitCountry := "US"
	egressErr := error(nil)

	gate := NewEgressGate(EgressGateConfig{
		LeaseTTL:      150 * time.Millisecond,
		CheckInterval: time.Hour,
		CoreReady:     func() bool { return coreReady },
		FirewallReady: func() bool { return fwReady },
		CheckProxy:    func(context.Context, config.CageDevice) error { return proxyErr },
		ExchangeDNS: func(_ context.Context, _ config.CageDevice, q []byte) ([]byte, error) {
			if dohErr != nil {
				return nil, dohErr
			}
			return buildMockAResponse(q, dohIP), nil
		},
		ProbeEgress: func(context.Context, config.CageDevice) (string, string, error) {
			return exitIP, exitCountry, egressErr
		},
		OnStateChange: func(openIPs []string) {
			mu.Lock()
			lastOpenIPs = append([]string(nil), openIPs...)
			mu.Unlock()
		},
	})

	dev := config.CageDevice{
		ID:           "cage_vm1",
		Name:         "claude-vm",
		IP:           "192.168.1.50",
		MAC:          "52:54:00:00:00:50",
		LockedProxy:  "US-Node-1",
		ListenerPort: 18100,
		Enabled:      true,
	}

	// Default state must be closed
	gate.SyncDevices([]config.CageDevice{dev})
	if gate.IsOpen(dev.ID) {
		t.Fatal("new device must start CLOSED")
	}

	// 1. All 4 checks pass -> transitions to OPEN and updates @cage_vms_open
	st, err := gate.CheckDevice(context.Background(), dev.ID)
	if err != nil {
		t.Fatalf("check device: %v", err)
	}
	if st.State != config.CageGateOpen || !gate.IsOpen(dev.ID) {
		t.Fatalf("expected OPEN state, got %+v", st)
	}
	if st.ExitIP != "45.77.12.34" || st.ExitCountry != "US" {
		t.Errorf("unexpected exit metadata: %+v", st)
	}
	mu.Lock()
	if len(lastOpenIPs) != 1 || lastOpenIPs[0] != "192.168.1.50" {
		t.Errorf("expected OnStateChange([192.168.1.50]), got %v", lastOpenIPs)
	}
	mu.Unlock()

	// 2. Fake-IP returned by DoH -> immediately drops to CLOSED
	dohIP = net.IPv4(198, 18, 0, 12)
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateClosed || gate.IsOpen(dev.ID) {
		t.Fatalf("fake-ip DoH answer must force CLOSED, got %+v", st)
	}
	dohIP = net.IPv4(104, 16, 132, 229)

	// 3. Exit country CN -> immediately rejected (direct leak guard)
	exitCountry = "CN"
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateClosed {
		t.Fatalf("CN exit country must force CLOSED, got %+v", st)
	}
	exitCountry = "US"

	// 4. Firewall not ready -> stays CLOSED
	fwReady = false
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateClosed {
		t.Fatalf("unready firewall must force CLOSED, got %+v", st)
	}
	fwReady = true

	// 5. Re-open, then verify region drift (US -> JP) triggers CLOSED
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateOpen {
		t.Fatalf("expected re-open to succeed, got %+v", st)
	}
	exitCountry = "JP"
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateClosed {
		t.Fatalf("region drift US->JP must force CLOSED, got %+v", st)
	}

	// 6. Switching LockedProxy immediately resets OPEN -> CLOSED
	exitCountry = "US"
	dev.LockedProxy = "US-Node-2"
	gate.SyncDevices([]config.CageDevice{dev})
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateOpen {
		t.Fatalf("expected open after switching node and re-checking, got %+v", st)
	}
	dev.LockedProxy = "US-Node-3"
	gate.SyncDevices([]config.CageDevice{dev})
	if gate.IsOpen(dev.ID) {
		t.Fatal("changing LockedProxy must immediately revoke OPEN state")
	}

	// 7. CloseAll on mihomo stop/crash drops open device and clears @cage_vms_open
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateOpen {
		t.Fatalf("expected open before CloseAll, got %+v", st)
	}
	gate.CloseAll("mihomo stopped")
	if gate.IsOpen(dev.ID) {
		t.Fatal("CloseAll must immediately close device")
	}
	mu.Lock()
	if len(lastOpenIPs) != 0 {
		t.Errorf("expected empty @cage_vms_open after CloseAll, got %v", lastOpenIPs)
	}
	mu.Unlock()

	// 8. Lease expiration revokes OPEN automatically
	proxyErr = nil
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateOpen {
		t.Fatalf("expected open before lease expiry, got %+v", st)
	}
	time.Sleep(200 * time.Millisecond)
	gate.expireStaleLeases()
	if gate.IsOpen(dev.ID) {
		t.Fatal("expired lease must transition to CLOSED")
	}

	// 9. Proxy error prevents opening
	proxyErr = errors.New("connection refused")
	st, _ = gate.CheckDevice(context.Background(), dev.ID)
	if st.State != config.CageGateClosed {
		t.Fatalf("proxy failure must keep device CLOSED, got %+v", st)
	}
}
