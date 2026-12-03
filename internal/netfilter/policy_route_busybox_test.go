package netfilter

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TUN policy routing relies on protocol-100 rule tags which BusyBox ip lacks.
// It must still fail closed with an actionable ip-full error before mutation.
func TestPolicyBusyBoxTUNStillRequiresFullIPBeforeMutation(t *testing.T) {
	dir := t.TempDir()
	log := filepath.Join(dir, "commands")
	script := "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$POLICY_IP_LOG\"\nprintf '%s\\n' 'BusyBox v1.37.0 multi-call binary.' 'Usage: ip [OPTIONS] address|route|link|neigh|rule [ARGS]' >&2\nexit 1\n"
	if err := os.WriteFile(filepath.Join(dir, "ip"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	t.Setenv("POLICY_IP_LOG", log)
	if _, err := readTunRules(); err == nil || !strings.Contains(err.Error(), "ip-full") || !strings.Contains(err.Error(), "protocol") {
		t.Fatalf("missing actionable safe dependency diagnostic for TUN: %v", err)
	}
	data, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), " add ") || strings.Contains(string(data), " del ") {
		t.Fatalf("unsupported tool used for mutation: %s", data)
	}
}

// When BusyBox ip is completely broken (even ip -4 rule show fails), TProxy
// must fail closed without attempting any mutation.
func TestPolicyBrokenIPFailsClosedBeforeMutation(t *testing.T) {
	dir := t.TempDir()
	log := filepath.Join(dir, "commands")
	script := "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$POLICY_IP_LOG\"\nprintf '%s\\n' 'BusyBox v1.37.0 multi-call binary.' 'ip: RTNETLINK answers: Operation not permitted' >&2\nexit 1\n"
	if err := os.WriteFile(filepath.Join(dir, "ip"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	t.Setenv("POLICY_IP_LOG", log)
	for _, call := range []func() error{func() error { return applyTProxyPolicyRouting(true) }, cleanupTProxyPolicyRouting} {
		if err := call(); err == nil {
			t.Fatal("broken ip must fail closed")
		}
	}
	data, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), " add ") || strings.Contains(string(data), " del ") {
		t.Fatalf("broken ip attempted mutation: %s", data)
	}
}

// On stock OpenWrt routers shipping BusyBox ip (without ip-full), TProxy must
// apply and clean up ClashForge's dedicated fwmark/table rules without failing
// and without touching unrelated rules or flushing whole tables.
func TestPolicyBusyBoxTProxyApplyAndCleanup(t *testing.T) {
	dir := t.TempDir()
	log := filepath.Join(dir, "commands")
	script := `#!/bin/sh
printf '%s\n' "$*" >> "$POLICY_IP_LOG"
for arg in "$@"; do
  case "$arg" in
    -N|-d|protocol)
      printf '%s\n' 'BusyBox v1.37.0 multi-call binary.' 'Usage: ip [OPTIONS] address|route|link|neigh|rule [ARGS]' >&2
      exit 1
      ;;
  esac
done
case "$*" in
  "-4 rule show"|"rule show")
    printf '0:\tfrom all lookup local\n32763:\tfrom 10.0.0.0/8 fwmark 0x1a3 lookup 100\n32764:\tfrom all fwmark 0x1a4 lookup 101\n32765:\tfrom all fwmark 0x1a3 lookup 100\n32766:\tfrom all lookup main\n'
    exit 0
    ;;
  "-6 rule show")
    printf '0:\tfrom all lookup local\n32765:\tfrom all fwmark 0x1a3 lookup 100\n32766:\tfrom all lookup main\n'
    exit 0
    ;;
  "route show table 100")
    printf 'local default dev lo scope host\n10.99.0.0/24 dev eth0\n'
    exit 0
    ;;
  "route show table 101")
    printf 'local default dev lo scope host\n'
    exit 0
    ;;
  "-6 route show table 100")
    printf 'local default dev lo metric 1024\n'
    exit 0
    ;;
esac
exit 0
`
	if err := os.WriteFile(filepath.Join(dir, "ip"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	t.Setenv("POLICY_IP_LOG", log)

	if err := applyTProxyPolicyRouting(true); err != nil {
		t.Fatalf("BusyBox TProxy apply failed: %v", err)
	}
	if err := cleanupTProxyPolicyRouting(); err != nil {
		t.Fatalf("BusyBox TProxy cleanup failed: %v", err)
	}
	data, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	trace := string(data)
	for _, want := range []string{
		"rule add fwmark 0x1a3 table 100\n",
		"route add local default dev lo table 100\n",
		"-6 rule add fwmark 0x1a3 table 100\n",
		"-6 route add local default dev lo table 100\n",
		"rule add fwmark 0x1a4 table 101\n",
		"route add local default dev lo table 101\n",
		"rule del fwmark 0x1a3 table 100 from all priority 32765\n",
		"-6 rule del fwmark 0x1a3 table 100 from all priority 32765\n",
		"rule del fwmark 0x1a4 table 101 from all priority 32764\n",
		"route del local default dev lo scope host table 100\n",
		"-6 route del local default dev lo metric 1024 table 100\n",
	} {
		if !strings.Contains(trace, want) {
			t.Errorf("missing expected BusyBox command %q in:\n%s", want, trace)
		}
	}
	for _, forbidden := range []string{
		"priority 32763",
		"route flush",
		"10.99.0.0/24",
	} {
		if strings.Contains(trace, forbidden) {
			t.Errorf("BusyBox cleanup touched foreign resource %q in:\n%s", forbidden, trace)
		}
	}
}

// Upgrading from beta.63/64/65 on ip-full routers leaves kernel proto 0 (unspec)
// rules in place. Cleanup must remove both proto boot and legacy proto unspec
// ClashForge rules while still preserving rules with foreign protocols.
func TestPolicyFullIPCleansLegacyUnspecAndPreservesForeignProto(t *testing.T) {
	dir := t.TempDir()
	log := filepath.Join(dir, "commands")
	script := `#!/bin/sh
printf '%s\n' "$*" >> "$POLICY_IP_LOG"
case "$*" in
  "-N -d -o rule show")
    printf '32762:\tfrom all fwmark 0x1a3 lookup 100 proto 42\n32763:\tfrom all fwmark 0x1a3 lookup 100 proto unspec\n32764:\tfrom all fwmark 0x1a4 lookup 101 proto boot\n32765:\tfrom all fwmark 0x1a3 lookup 100\n'
    exit 0
    ;;
  "-6 -N -d -o rule show")
    exit 0
    ;;
  "rule del fwmark 0x1a3 table 100 from all priority 32765 protocol boot")
    printf 'RTNETLINK answers: No such file or directory\n' >&2
    exit 2
    ;;
  *"route show table"*)
    exit 0
    ;;
esac
exit 0
`
	if err := os.WriteFile(filepath.Join(dir, "ip"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	t.Setenv("POLICY_IP_LOG", log)

	if err := cleanupTProxyPolicyRouting(); err != nil {
		t.Fatalf("full ip cleanup failed: %v", err)
	}
	data, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	trace := string(data)
	for _, want := range []string{
		"rule del fwmark 0x1a3 table 100 from all priority 32763\n",
		"rule del fwmark 0x1a4 table 101 from all priority 32764 protocol boot\n",
		"rule del fwmark 0x1a3 table 100 from all priority 32765 protocol boot\n",
		"rule del fwmark 0x1a3 table 100 from all priority 32765\n",
	} {
		if !strings.Contains(trace, want) {
			t.Errorf("missing expected cleanup command %q in:\n%s", want, trace)
		}
	}
	if strings.Contains(trace, "priority 32762") {
		t.Errorf("cleanup must never touch foreign proto 42 rule:\n%s", trace)
	}
}
