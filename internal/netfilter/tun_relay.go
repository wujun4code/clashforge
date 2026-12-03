package netfilter

import (
	"encoding/binary"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// The sing-tun system TCP stack (also used by mixed) writes a second SYN
// into the device: TUN peer:NAT port -> interface address:ephemeral listener.
// It is local INPUT, not LAN FORWARD. Never admit the entire interface/zone.
const relayComment = "clashforge: TUN TCP relay"

type tunRelay struct {
	device string
	local  netip.Addr
	port   uint16
}

func discoverRelay(device string, owner func() int) (tunRelay, error) {
	pid := owner()
	if pid <= 0 {
		return tunRelay{}, fmt.Errorf("TUN relay: no managed core process")
	}
	iface, err := net.InterfaceByName(device)
	if err != nil {
		return tunRelay{}, err
	}
	addrs, err := iface.Addrs()
	if err != nil {
		return tunRelay{}, err
	}
	var local netip.Addr
	for _, a := range addrs {
		p, e := netip.ParsePrefix(a.String())
		if e != nil || !p.Addr().Is4() {
			continue
		}
		if local.IsValid() || p.Bits() != 30 || p.Masked().Addr().Next() != p.Addr() {
			return tunRelay{}, fmt.Errorf("unexpected TUN IPv4 addressing on %s", device)
		}
		local = p.Addr()
	}
	if !local.IsValid() {
		return tunRelay{}, fmt.Errorf("TUN %s has no IPv4 address", device)
	}
	port, err := ownedRelayPort(filepath.Join("/proc", strconv.Itoa(pid)), local)
	if err == nil {
		var bounds []byte
		bounds, err = os.ReadFile("/proc/sys/net/ipv4/ip_local_port_range")
		if err == nil {
			var first, last int
			if _, scanErr := fmt.Sscan(string(bounds), &first, &last); scanErr != nil || int(port) < first || int(port) > last {
				err = fmt.Errorf("managed TUN listener is outside the kernel ephemeral range")
			}
		}
	}
	if err == nil && owner() != pid {
		err = fmt.Errorf("TUN relay core changed during inspection")
	}
	return tunRelay{device, local, port}, err
}

// /proc/PID/net/tcp describes the whole network namespace, so also match a
// listening socket inode from the supervised child's file descriptors.
func ownedRelayPort(proc string, local netip.Addr) (uint16, error) {
	fds, err := os.ReadDir(filepath.Join(proc, "fd"))
	if err != nil {
		return 0, err
	}
	owned := map[string]bool{}
	for _, fd := range fds {
		s, e := os.Readlink(filepath.Join(proc, "fd", fd.Name()))
		if e == nil && strings.HasPrefix(s, "socket:[") && strings.HasSuffix(s, "]") {
			owned[s[8:len(s)-1]] = true
		}
	}
	data, err := os.ReadFile(filepath.Join(proc, "net/tcp"))
	if err != nil {
		return 0, err
	}
	a := local.As4()
	addr := fmt.Sprintf("%08X", binary.NativeEndian.Uint32(a[:]))
	var port uint16
	for _, line := range strings.Split(string(data), "\n") {
		f := strings.Fields(line)
		if len(f) < 10 || f[3] != "0A" || !owned[f[9]] {
			continue
		}
		ip, p, ok := strings.Cut(f[1], ":")
		if !ok || ip != addr {
			continue
		}
		n, e := strconv.ParseUint(p, 16, 16)
		if e != nil || n == 0 || port != 0 {
			return 0, fmt.Errorf("ambiguous managed TUN TCP listener")
		}
		port = uint16(n)
	}
	if port == 0 {
		return 0, fmt.Errorf("no managed TCP listener bound to the TUN IPv4 address")
	}
	return port, nil
}

func (r tunRelay) match() string {
	return fmt.Sprintf(`iifname "%s" ip saddr %s ip daddr %s tcp dport %d ct state new`, r.device, r.local.Next(), r.local, r.port)
}

var ruleCounter = regexp.MustCompile(` counter packets [0-9]+ bytes [0-9]+ `)
var ruleHandle = regexp.MustCompile(` # handle ([0-9]+)$`)

// Inspect before changing anything. Insert just before fw4's final reject,
// after zone dispatch, custom input policy and its ordinary SYN flood guard.
func (r tunRelay) inspect() (handle, anchor string, err error) {
	out, e := exec.Command("nft", "-a", "list", "chain", "inet", "fw4", "input").CombinedOutput()
	if e != nil {
		return "", "", fmt.Errorf("inspect fw4 input: %w: %s", e, out)
	}
	for _, line := range strings.Split(string(out), "\n") {
		line = strings.TrimSpace(line)
		h := ruleHandle.FindStringSubmatch(line)
		if len(h) > 0 && strings.TrimSuffix(line, h[0]) == "jump handle_reject" {
			if anchor != "" {
				return "", "", fmt.Errorf("ambiguous fw4 input anchor")
			}
			anchor = h[1]
		}
		if !strings.Contains(line, `comment "`+relayComment+`"`) {
			continue
		}
		if len(h) == 0 || handle != "" || ruleCounter.ReplaceAllString(strings.TrimSuffix(line, h[0]), " counter ") != r.match()+` counter accept comment "`+relayComment+`"` {
			return "", "", fmt.Errorf("foreign or incompatible fw4 TUN relay rule; refusing mutation")
		}
		handle = h[1]
	}
	return handle, anchor, nil
}

type relayLease struct {
	rule   tunRelay
	handle string
}

func (l *relayLease) remove() error {
	if l == nil {
		return nil
	}
	h, _, e := l.rule.inspect()
	if e != nil || h == "" {
		return e
	}
	if l.handle != "" && l.handle != h {
		return fmt.Errorf("fw4 TUN relay handle changed; refusing deletion")
	}
	out, e := exec.Command("nft", "delete", "rule", "inet", "fw4", "input", "handle", h).CombinedOutput()
	if e != nil {
		return fmt.Errorf("delete owned TUN relay: %w: %s", e, out)
	}
	h, _, e = l.rule.inspect()
	if e == nil && h != "" {
		return fmt.Errorf("owned TUN relay remains after deletion")
	}
	return e
}

func (m *Manager) ensureRelay(r tunRelay) error {
	if m.tunRelay != nil && m.tunRelay.rule != r {
		if err := m.tunRelay.remove(); err != nil {
			return err
		}
		m.tunRelay = nil
	}
	h, a, e := r.inspect()
	if e != nil {
		return e
	}
	if h != "" {
		if m.tunRelay == nil || m.tunRelay.handle != h {
			return fmt.Errorf("unowned TUN relay already present")
		}
		return nil
	}
	if a == "" {
		return fmt.Errorf("fw4 input has no terminal reject anchor")
	}
	args := []string{"insert", "rule", "inet", "fw4", "input", "position", a}
	args = append(args, strings.Fields(r.match())...)
	args = append(args, "counter", "accept", "comment", `"`+relayComment+`"`)
	out, e := exec.Command("nft", args...).CombinedOutput()
	if e != nil {
		return fmt.Errorf("insert TUN TCP relay rule: %w: %s", e, out)
	}
	// Keep rollback responsibility even if readback fails.
	m.tunRelay = &relayLease{rule: r}
	m.tunPendingRelay = true
	h, _, e = r.inspect()
	if e != nil {
		return e
	}
	if h == "" {
		return fmt.Errorf("TUN relay insertion not visible")
	}
	m.tunRelay.handle = h
	return nil
}
