package cage

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/rs/zerolog/log"
	"github.com/wujun4code/clashforge/internal/config"
)

// defaultQuarantine is how long an address stays cut off after leaving Cage mode.
//
// A Cage OS VM re-verifies its router every 45s under a 90s lease. Until it does, it
// still sends traffic straight to the router and trusts it to be caged. Normal split
// routing in that window would expose the home IP, so the address gets no egress until
// the lease has certainly run out and the VM has moved to its own fallback or closed.
const defaultQuarantine = 120 * time.Second

// QuarantinedAddress is one address that recently left Cage mode. The MAC also covers a
// VM that picks up a different IP once its static DHCP lease is gone.
type QuarantinedAddress struct {
	IP        string    `json:"ip,omitempty"`
	MAC       string    `json:"mac,omitempty"`
	ReleaseAt time.Time `json:"release_at"`
}

func quarantinePath(dataDir string) string {
	return filepath.Join(dataDir, "cage-quarantine.json")
}

func normalizeMAC(raw string) string {
	mac, err := net.ParseMAC(strings.TrimSpace(raw))
	if err != nil {
		return ""
	}
	return mac.String()
}

// nextQuarantine returns the quarantine list after the device list changes from old to
// next: unexpired entries plus every address that was caged and no longer is. Addresses
// that are caged again leave the list.
func nextQuarantine(current []QuarantinedAddress, old, next []config.CageDevice, now time.Time, hold time.Duration) []QuarantinedAddress {
	cagedIP, cagedMAC := map[string]bool{}, map[string]bool{}
	for _, d := range config.EnabledCageDevices(next) {
		cagedIP[strings.TrimSpace(d.IP)] = true
		cagedMAC[normalizeMAC(d.MAC)] = true
	}

	candidates := append([]QuarantinedAddress(nil), current...)
	for _, d := range config.EnabledCageDevices(old) {
		candidates = append(candidates, QuarantinedAddress{IP: strings.TrimSpace(d.IP), MAC: normalizeMAC(d.MAC), ReleaseAt: now.Add(hold)})
	}

	out := make([]QuarantinedAddress, 0, len(candidates))
	for _, q := range candidates {
		if cagedIP[q.IP] {
			q.IP = ""
		}
		if cagedMAC[q.MAC] {
			q.MAC = ""
		}
		if (q.IP != "" || q.MAC != "") && q.ReleaseAt.After(now) {
			out = append(out, q)
		}
	}
	return out
}

// loadQuarantine restores entries left by a previous process. Routers without a clock
// battery cannot trust stored times, so each entry gets a full new hold.
func loadQuarantine(path string, now time.Time, hold time.Duration) ([]QuarantinedAddress, error) {
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var list []QuarantinedAddress
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil, fmt.Errorf("parse %s: %w", path, err)
	}
	for i := range list {
		list[i].ReleaseAt = now.Add(hold)
	}
	return list, nil
}

func saveQuarantine(path string, list []QuarantinedAddress) error {
	if len(list) == 0 {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	data, err := json.Marshal(list)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Quarantine lists the addresses currently cut off after leaving Cage mode.
func (m *Manager) Quarantine() []QuarantinedAddress {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return append([]QuarantinedAddress{}, m.quarantine...)
}

// scheduleReleaseLocked arms the timer for the earliest release. m.mu must be held.
func (m *Manager) scheduleReleaseLocked() {
	if m.releaseTimer != nil {
		m.releaseTimer.Stop()
		m.releaseTimer = nil
	}
	if len(m.quarantine) == 0 {
		return
	}
	earliest := m.quarantine[0].ReleaseAt
	for _, q := range m.quarantine[1:] {
		if q.ReleaseAt.Before(earliest) {
			earliest = q.ReleaseAt
		}
	}
	m.releaseTimer = time.AfterFunc(time.Until(earliest), m.releaseExpired)
}

func (m *Manager) releaseExpired() {
	m.mu.Lock()
	m.quarantine = nextQuarantine(m.quarantine, nil, m.devices, time.Now(), 0)
	if m.cfg != nil {
		if err := saveQuarantine(quarantinePath(m.cfg.Core.DataDir), m.quarantine); err != nil {
			log.Warn().Err(err).Msg("cage: 更新隔离名单文件失败")
		}
	}
	m.scheduleReleaseLocked()
	m.mu.Unlock()

	if _, err := m.syncFirewall(); err != nil {
		log.Warn().Err(err).Msg("cage: 解除隔离期后更新 nftables 失败")
		return
	}
	log.Info().Msg("cage: 设备隔离期结束，已恢复普通路由")
}
