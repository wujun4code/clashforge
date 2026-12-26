package netfilter

import (
	"errors"
	"testing"
	"time"
)

func TestIsTransientTunInitErr(t *testing.T) {
	transient := []error{
		errors.New(`inspect TUN device Meta: exit status 1: Device "Meta" does not exist.`),
		errors.New("TUN device Meta is not UP"),
		errors.New("TUN IPv4 table 2022 has no default route via Meta; mihomo auto-route must be ready"),
		errors.New("inspect mixed/system TCP relay: route ip+net: no such network interface"),
		errors.New("inspect mixed/system TCP relay: TUN Meta has no IPv4 address"),
		errors.New("inspect mixed/system TCP relay: no managed TCP listener bound to the TUN IPv4 address"),
	}
	for _, err := range transient {
		if !isTransientTunInitErr(err) {
			t.Errorf("expected transient error for %q", err)
		}
	}

	nonTransient := []error{
		errors.New("inspect TUN device Meta: exit status 1: injected failure"),
		errors.New("TUN IPv4 table 2022 has conflicting default: default via 192.0.2.1 dev eth0"),
		errors.New("unsupported or down TUN IPv4 default: default dev Meta linkdown"),
		errors.New("TUN relay: no managed core process"),
	}
	for _, err := range nonTransient {
		if isTransientTunInitErr(err) {
			t.Errorf("expected non-transient error for %q", err)
		}
	}
}

func TestWaitForTunReady_FailsFastWhenTimeoutZeroOrNonTransient(t *testing.T) {
	// With TunReadyTimeout == 0, even if Meta does not exist, Apply fails fast without waiting.
	m := NewManager(Config{
		Mode:            "tun",
		FirewallBackend: "nftables",
		TunDevice:       "cf_nonexistent0",
		TunReadyTimeout: 0,
	})
	start := time.Now()
	if err := m.Apply(); err == nil {
		t.Fatal("expected error for nonexistent TUN device")
	}
	if time.Since(start) > 2*time.Second {
		t.Fatalf("expected immediate failure when TunReadyTimeout=0, took %v", time.Since(start))
	}
}

func TestWaitForTunReadyLoop_RetriesTransientAndFailsFastOnPermanentOrCoreExit(t *testing.T) {
	t.Run("recovers_after_transient_missing_device", func(t *testing.T) {
		attempts := 0
		relay, err := waitForTunReadyLoop(500*time.Millisecond, 10*time.Millisecond, func() int { return 1234 }, func() (tunRelay, error) {
			attempts++
			if attempts < 3 {
				return tunRelay{}, errors.New(`inspect TUN device Meta: exit status 1: Device "Meta" does not exist.`)
			}
			return tunRelay{device: "Meta", port: 43210}, nil
		})
		if err != nil {
			t.Fatalf("expected recovery on attempt 3, got err=%v", err)
		}
		if attempts != 3 || relay.port != 43210 {
			t.Fatalf("unexpected attempts=%d relay=%+v", attempts, relay)
		}
	})

	t.Run("fails_fast_on_non_transient_error", func(t *testing.T) {
		attempts := 0
		_, err := waitForTunReadyLoop(500*time.Millisecond, 10*time.Millisecond, nil, func() (tunRelay, error) {
			attempts++
			return tunRelay{}, errors.New("inspect TUN device Meta: exit status 1: injected failure")
		})
		if err == nil || attempts != 1 {
			t.Fatalf("expected immediate failure on attempt 1, got attempts=%d err=%v", attempts, err)
		}
	})

	t.Run("fails_fast_when_core_exits_during_wait", func(t *testing.T) {
		attempts := 0
		_, err := waitForTunReadyLoop(500*time.Millisecond, 10*time.Millisecond, func() int { return 0 }, func() (tunRelay, error) {
			attempts++
			return tunRelay{}, errors.New(`inspect TUN device Meta: exit status 1: Device "Meta" does not exist.`)
		})
		if err == nil || attempts != 1 {
			t.Fatalf("expected immediate exit when core PID is 0, got attempts=%d err=%v", attempts, err)
		}
	})

	t.Run("returns_error_when_timeout_expires", func(t *testing.T) {
		attempts := 0
		_, err := waitForTunReadyLoop(45*time.Millisecond, 10*time.Millisecond, func() int { return 1234 }, func() (tunRelay, error) {
			attempts++
			return tunRelay{}, errors.New(`inspect TUN device Meta: exit status 1: Device "Meta" does not exist.`)
		})
		if err == nil || attempts < 2 {
			t.Fatalf("expected timeout error after retries, got attempts=%d err=%v", attempts, err)
		}
	})
}
