package netfilter

import (
	"encoding/binary"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTUNRelayRequiresUniqueCoreOwnedBoundListener(t *testing.T) {
	d := t.TempDir()
	for _, p := range []string{"net", "fd"} {
		if err := os.Mkdir(filepath.Join(d, p), 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("socket:[17]", filepath.Join(d, "fd/5")); err != nil {
		t.Fatal(err)
	}
	ip := netip.MustParseAddr("28.18.0.1")
	raw := ip.As4()
	local := fmt.Sprintf("%08X", binary.NativeEndian.Uint32(raw[:]))
	line := func(host, port, state, inode string) string {
		return " 0: " + host + ":" + port + " 00000000:0000 " + state + " 0 0 0 0 0 " + inode + "\n"
	}
	target := line(local, "9FA9", "0A", "17")
	foreign := line(local, "0035", "0A", "18") + line("00000000", "01BB", "0A", "17") + line(local, "0016", "01", "17")
	for _, tc := range []struct {
		rows string
		want uint16
	}{{foreign, 0}, {target + foreign, 0x9fa9}, {target + line(local, "BEEF", "0A", "17"), 0}} {
		if err := os.WriteFile(filepath.Join(d, "net/tcp"), []byte(tc.rows), 0600); err != nil {
			t.Fatal(err)
		}
		p, e := ownedRelayPort(d, ip)
		if p != tc.want || (e == nil) != (tc.want != 0) {
			t.Fatalf("port=%d err=%v", p, e)
		}
	}
}

func TestTUNRelayLeaseAndForeignInputPolicy(t *testing.T) {
	d := t.TempDir()
	t.Setenv("PATH", d)
	t.Setenv("STATE", d)
	rule := tunRelay{"Meta", netip.MustParseAddr("28.18.0.1"), 40873}
	// Independent command expectation, including placement after the user's input
	// policy. Never fall through to host nft.
	want := `iifname "Meta" ip saddr 28.18.0.2 ip daddr 28.18.0.1 tcp dport 40873 ct state new counter accept comment "clashforge: TUN TCP relay"`
	t.Setenv("EXPECT", want)
	script := `#!/bin/sh
case "$*" in
 '-a list chain inet fw4 input')
  printf '%s\n' 'tcp dport 22 drop # handle 30'
  if [ -f "$STATE/relay" ]; then /bin/cat "$STATE/relay"; fi
  printf '%s\n' 'jump handle_reject # handle 62';;
 "insert rule inet fw4 input position 62 $EXPECT")
  [ ! -f "$STATE/relay" ] || exit 3
  printf '%s # handle 95\n' "$EXPECT" >"$STATE/relay";;
 'delete rule inet fw4 input handle 95') [ ! -f "$STATE/fail" ] && /bin/rm "$STATE/relay";;
 *) exit 4;;
esac
`
	if err := os.WriteFile(filepath.Join(d, "nft"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	m := Manager{}
	write := func(name, s string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(d, name), []byte(s), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, bad := range []string{strings.Replace(want, "ct state new ", "", 1), want, strings.Replace(want, "40873", "22", 1)} {
		write("relay", bad+" # handle 95\n")
		if e := m.ensureRelay(rule); e == nil || m.tunRelay != nil {
			t.Fatalf("adopted foreign rule: %v", e)
		}
	}
	if err := os.Remove(filepath.Join(d, "relay")); err != nil {
		t.Fatal(err)
	}
	if err := m.ensureRelay(rule); err != nil {
		t.Fatal(err)
	}
	if err := m.ensureRelay(rule); err != nil {
		t.Fatal(err)
	}
	write("relay", strings.Replace(want, " counter ", " counter packets 2 bytes 120 ", 1)+" # handle 96\n")
	if err := m.tunRelay.remove(); err == nil {
		t.Fatal("removed a replacement handle")
	}
	write("relay", want+" # handle 95\n")
	write("fail", "")
	if err := m.rollbackTUN(); err == nil || !m.tunPendingRelay {
		t.Fatal("lost retry ownership")
	}
	if err := os.Remove(filepath.Join(d, "fail")); err != nil {
		t.Fatal(err)
	}
	if err := m.rollbackTUN(); err != nil || m.tunRelay != nil || m.tunPendingRelay {
		t.Fatalf("rollback retry: %v", err)
	}
}
