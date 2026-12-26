package cage

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os/exec"
	"regexp"
	"sort"
	"strings"

	"github.com/rs/zerolog/log"
	"github.com/wujun4code/clashforge/internal/config"
)

const managedDHCPSectionPrefix = "cf_cage_"

// ErrUCINotAvailable is returned on non-OpenWrt environments where `uci` is absent.
var ErrUCINotAvailable = errors.New("uci binary not found (non-OpenWrt environment)")

// CommandExecutor abstracts OS command execution for OpenWrt UCI/dnsmasq operations
// so all DHCP locking logic is 100% unit-testable on any platform.
type CommandExecutor interface {
	Run(ctx context.Context, name string, args ...string) ([]byte, error)
	LookPath(file string) (string, error)
}

// OSExecutor executes real host commands via os/exec.
type OSExecutor struct{}

func (OSExecutor) Run(ctx context.Context, name string, args ...string) ([]byte, error) {
	return exec.CommandContext(ctx, name, args...).CombinedOutput()
}

func (OSExecutor) LookPath(file string) (string, error) {
	return exec.LookPath(file)
}

// DHCPManager manages OpenWrt UCI static DHCP leases (`dhcp.<cf_cage_*>=host`)
// for Cage-mode devices so their IPv4 addresses never drift across reboots or
// lease renewals.
type DHCPManager struct {
	Exec CommandExecutor
}

// NewDHCPManager constructs a DHCPManager backed by OSExecutor when exec is nil.
func NewDHCPManager(exec CommandExecutor) *DHCPManager {
	if exec == nil {
		exec = OSExecutor{}
	}
	return &DHCPManager{Exec: exec}
}

var uciSectionLineRe = regexp.MustCompile(`^dhcp\.(` + managedDHCPSectionPrefix + `[a-zA-Z0-9_]+)=host\s*$`)

// ManagedSectionName produces a deterministic, UCI-safe section name for a Cage device.
func ManagedSectionName(d config.CageDevice) string {
	raw := strings.TrimSpace(d.ID)
	if raw == "" {
		raw = strings.TrimSpace(d.MAC)
	}
	if raw == "" {
		raw = strings.TrimSpace(d.IP)
	}
	var b strings.Builder
	for _, r := range strings.ToLower(raw) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	token := strings.Trim(b.String(), "_")
	for strings.Contains(token, "__") {
		token = strings.ReplaceAll(token, "__", "_")
	}
	if token == "" {
		token = "vm"
	}
	if strings.HasPrefix(token, "cage_") {
		token = strings.TrimPrefix(token, "cage_")
	}
	sec := managedDHCPSectionPrefix + token
	if len(sec) > 32 {
		sec = sec[:32]
	}
	return strings.TrimRight(sec, "_")
}

func sanitizeUCIHostName(d config.CageDevice) string {
	raw := strings.TrimSpace(d.Hostname)
	if raw == "" {
		raw = strings.TrimSpace(d.Name)
	}
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' {
			b.WriteRune(r)
		} else if r == ' ' || r == '_' || r == '.' {
			b.WriteByte('-')
		}
	}
	name := strings.Trim(b.String(), "-")
	if name == "" {
		name = "cage-vm"
	}
	if len(name) > 48 {
		name = name[:48]
	}
	return name
}

// SyncStaticLeases reconciles OpenWrt UCI `dhcp.<cf_cage_*>=host` entries with the
// provided Cage device list. Returns a map of device.ID -> staticDHCPLocked.
// On non-OpenWrt hosts (where `uci` does not exist), returns (nil, ErrUCINotAvailable).
func (m *DHCPManager) SyncStaticLeases(ctx context.Context, devices []config.CageDevice) (map[string]bool, error) {
	if _, err := m.Exec.LookPath("uci"); err != nil {
		return nil, ErrUCINotAvailable
	}

	existingSections, err := m.listManagedSections(ctx)
	if err != nil {
		return nil, err
	}

	results := make(map[string]bool, len(devices))
	desired := make(map[string]config.CageDevice)
	for _, d := range devices {
		if !d.Enabled {
			results[d.ID] = false
			continue
		}
		ip := net.ParseIP(strings.TrimSpace(d.IP))
		if ip == nil || ip.To4() == nil {
			results[d.ID] = false
			continue
		}
		mac := strings.TrimSpace(strings.ToLower(d.MAC))
		if mac == "" {
			// Cannot bind a static DHCP lease without a MAC address.
			results[d.ID] = false
			continue
		}
		if _, parseErr := net.ParseMAC(mac); parseErr != nil {
			results[d.ID] = false
			continue
		}
		d.MAC = mac
		desired[ManagedSectionName(d)] = d
	}

	changed := false

	// Upsert desired managed host entries in deterministic order.
	desiredKeys := make([]string, 0, len(desired))
	for sec := range desired {
		desiredKeys = append(desiredKeys, sec)
	}
	sort.Strings(desiredKeys)

	for _, sec := range desiredKeys {
		d := desired[sec]
		hostName := sanitizeUCIHostName(d)
		cmds := [][]string{
			{"set", fmt.Sprintf("dhcp.%s=host", sec)},
			{"set", fmt.Sprintf("dhcp.%s.name=%s", sec, hostName)},
			{"set", fmt.Sprintf("dhcp.%s.mac=%s", sec, d.MAC)},
			{"set", fmt.Sprintf("dhcp.%s.ip=%s", sec, d.IP)},
			{"set", fmt.Sprintf("dhcp.%s.leasetime=12h", sec)},
		}
		for _, args := range cmds {
			if out, err := m.Exec.Run(ctx, "uci", args...); err != nil {
				return results, fmt.Errorf("uci %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
			}
		}
		results[d.ID] = true
		changed = true
	}

	// Remove stale ClashForge-managed Cage host sections.
	sort.Strings(existingSections)
	for _, sec := range existingSections {
		if _, keep := desired[sec]; keep {
			continue
		}
		if out, err := m.Exec.Run(ctx, "uci", "delete", "dhcp."+sec); err != nil {
			return results, fmt.Errorf("uci delete dhcp.%s: %w: %s", sec, err, strings.TrimSpace(string(out)))
		}
		changed = true
	}

	if changed {
		if out, err := m.Exec.Run(ctx, "uci", "commit", "dhcp"); err != nil {
			return results, fmt.Errorf("uci commit dhcp: %w: %s", err, strings.TrimSpace(string(out)))
		}
		if err := m.reloadDnsmasq(ctx); err != nil {
			return results, err
		}
		log.Info().
			Int("locked_count", len(desired)).
			Msg("cage/dhcp: OpenWrt 静态 DHCP 锁定已同步并重载 dnsmasq")
	}

	return results, nil
}

// CleanupAllStaticLeases removes all ClashForge-managed Cage static DHCP entries.
func (m *DHCPManager) CleanupAllStaticLeases(ctx context.Context) error {
	_, err := m.SyncStaticLeases(ctx, nil)
	if errors.Is(err, ErrUCINotAvailable) {
		return nil
	}
	return err
}

func (m *DHCPManager) listManagedSections(ctx context.Context) ([]string, error) {
	out, err := m.Exec.Run(ctx, "uci", "show", "dhcp")
	if err != nil {
		// Treat missing dhcp package gracefully as no existing managed entries.
		if strings.Contains(string(out), "Entry not found") {
			return nil, nil
		}
		return nil, fmt.Errorf("uci show dhcp: %w: %s", err, strings.TrimSpace(string(out)))
	}
	var sections []string
	for _, line := range strings.Split(string(out), "\n") {
		if match := uciSectionLineRe.FindStringSubmatch(strings.TrimSpace(line)); match != nil {
			sections = append(sections, match[1])
		}
	}
	return sections, nil
}

func (m *DHCPManager) reloadDnsmasq(ctx context.Context) error {
	if out, err := m.Exec.Run(ctx, "/etc/init.d/dnsmasq", "reload"); err == nil {
		return nil
	} else {
		// Fallback to ubus service reload on minimal OpenWrt images.
		if out2, err2 := m.Exec.Run(ctx, "ubus", "call", "service", "reload", `{"name":"dnsmasq"}`); err2 == nil {
			return nil
		} else {
			return fmt.Errorf("reload dnsmasq failed: init.d=%v (%s); ubus=%v (%s)",
				err, strings.TrimSpace(string(out)),
				err2, strings.TrimSpace(string(out2)))
		}
	}
}
