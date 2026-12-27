package cage

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/wujun4code/clashforge/internal/config"
)

func testGate(checkProxy func(context.Context) error) *EgressGate {
	g := NewEgressGate(EgressGateConfig{
		CheckInterval: time.Hour,
		CheckProxy:    func(ctx context.Context, _ config.CageDevice) error { return checkProxy(ctx) },
		ExchangeDNS: func(_ context.Context, _ config.CageDevice, q []byte) ([]byte, error) {
			return buildMockAResponse(q, net.IPv4(104, 16, 132, 229)), nil
		},
		ProbeEgress: func(context.Context, config.CageDevice) (string, string, error) {
			return "45.77.12.34", "JP", nil
		},
	})
	g.SyncDevices([]config.CageDevice{{ID: "vm", IP: "192.168.1.50", LockedProxy: "n", ListenerPort: 18100, Enabled: true}})
	return g
}

func TestCheckUntilOpen_RetriesWhileListenersComeUp(t *testing.T) {
	var calls atomic.Int32
	g := testGate(func(context.Context) error {
		if calls.Add(1) < 3 {
			return errors.New("connection reset by peer")
		}
		return nil
	})
	g.CheckUntilOpen(context.Background(), 6, time.Millisecond)
	if !g.IsOpen("vm") || calls.Load() != 3 {
		t.Fatalf("open=%v after %d checks, want open after 3", g.IsOpen("vm"), calls.Load())
	}
}

func TestCheckUntilOpen_StaysClosedWhenChecksKeepFailing(t *testing.T) {
	var calls atomic.Int32
	g := testGate(func(context.Context) error { calls.Add(1); return errors.New("down") })
	g.CheckUntilOpen(context.Background(), 3, time.Millisecond)
	if g.IsOpen("vm") || calls.Load() != 3 {
		t.Fatalf("open=%v after %d checks, want closed after 3", g.IsOpen("vm"), calls.Load())
	}
}

// A check begun against the old core must not close a gate the newer check opened.
func TestStartCheck_SupersedesStaleCheck(t *testing.T) {
	var calls atomic.Int32
	started := make(chan struct{})
	g := testGate(func(ctx context.Context) error {
		if calls.Add(1) == 1 {
			close(started)
			<-ctx.Done()
			time.Sleep(20 * time.Millisecond) // reports its failure late
			return ctx.Err()
		}
		return nil
	})
	m := &Manager{gate: g}
	m.StartCheck()
	<-started
	stale := m.checkDone
	m.StartCheck()
	<-m.checkDone
	<-stale
	if !g.IsOpen("vm") {
		t.Fatal("stale check overwrote the newer result")
	}
}
