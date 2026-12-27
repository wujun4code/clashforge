package api

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"os"
	"reflect"
	"strconv"
	"strings"
	"time"

	"github.com/wujun4code/clashforge/internal/cage"
	"github.com/wujun4code/clashforge/internal/config"
	"github.com/wujun4code/clashforge/internal/core"
	"gopkg.in/yaml.v3"
)

type cageDevicesRequest struct {
	Devices []config.CageDevice `json:"devices"`
}

type cageCheckRequest struct {
	DeviceID string `json:"device_id,omitempty"`
}

func handleGetCageDevices(deps Dependencies) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if deps.CageManager == nil {
			devices, err := config.LoadCageDevices(config.CageDevicesPath(deps.Config.Core.DataDir))
			if err != nil {
				Err(w, http.StatusInternalServerError, "CAGE_READ_FAILED", err.Error())
				return
			}
			JSON(w, http.StatusOK, map[string]interface{}{
				"devices":          devices,
				"statuses":         []cage.GateDeviceStatus{},
				"dns_gate":         cage.DNSGateStats{},
				"firewall_applied": false,
				"cage_dns_port":    deps.Config.Ports.EffectiveCageDNS(),
			})
			return
		}

		JSON(w, http.StatusOK, map[string]interface{}{
			"devices":          deps.CageManager.ListDevices(),
			"statuses":         deps.CageManager.Statuses(),
			"dns_gate":         deps.CageManager.DNSGateStats(),
			"firewall_applied": deps.CageManager.FirewallApplied(),
			"cage_dns_port":    deps.Config.Ports.EffectiveCageDNS(),
			"quarantine":       deps.CageManager.Quarantine(),
		})
	}
}

func handlePutCageDevices(deps Dependencies) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var req cageDevicesRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			Err(w, http.StatusBadRequest, "INVALID_BODY", err.Error())
			return
		}
		if req.Devices == nil {
			req.Devices = []config.CageDevice{}
		}

		var syncRes cage.SyncResult
		var err error
		if deps.CageManager != nil {
			syncRes, err = deps.CageManager.ReplaceDevicesDeferCheck(r.Context(), req.Devices)
			if err != nil {
				Err(w, http.StatusBadRequest, "CAGE_SAVE_FAILED", err.Error())
				return
			}
		} else {
			if err := config.SaveCageDevices(config.CageDevicesPath(deps.Config.Core.DataDir), req.Devices); err != nil {
				Err(w, http.StatusBadRequest, "CAGE_SAVE_FAILED", err.Error())
				return
			}
			loaded, _ := config.LoadCageDevices(config.CageDevicesPath(deps.Config.Core.DataDir))
			syncRes.Devices = loaded
		}

		// Regenerate the runtime mihomo config and apply it to a running core so
		// per-Cage proxy-groups, top rules, and isolated loopback listeners take
		// effect. mihomo's hot reload does not reliably bind new listeners, so a
		// change to them restarts the core instead.
		generated := false
		coreReloaded := false
		coreRestarted := false
		var genWarning string
		if deps.SubManager != nil {
			running := deps.Core != nil && deps.Core.Status().State == core.StateRunning
			configFile := ""
			var oldListeners map[string]map[string]any
			if running {
				configFile = deps.Core.Status().ConfigFile
				oldListeners = readConfigListeners(configFile)
			}
			var genErr error
			generated, genErr = generateMihomoConfig(deps)
			switch {
			case genErr != nil:
				genWarning = genErr.Error()
			case !generated || !running:
			case reflect.DeepEqual(oldListeners, readConfigListeners(configFile)) && cageListenersBound(syncRes.Devices):
				if reloadErr := deps.Core.Reload(configFile); reloadErr != nil {
					genWarning = "Cage 配置已生成，但热加载 mihomo 失败: " + reloadErr.Error()
				} else {
					coreReloaded = true
				}
			default:
				if restartErr := restartCoreForListeners(r.Context(), deps, configFile); restartErr != nil {
					genWarning = "Cage 配置已生成，但重启 mihomo 失败: " + restartErr.Error()
				} else {
					coreRestarted = true
				}
			}
		}
		// A successful restart has already started the check once takeover was back.
		if deps.CageManager != nil && !coreRestarted {
			deps.CageManager.StartCheck()
		}

		resp := map[string]interface{}{
			"updated":          true,
			"devices":          syncRes.Devices,
			"dhcp_applied":     syncRes.DHCPApplied,
			"dhcp_warning":     syncRes.DHCPWarning,
			"firewall_applied": syncRes.FirewallApplied,
			"firewall_warning": syncRes.FirewallWarning,
			"dns_gate_running": syncRes.DNSGateRunning,
			"dns_gate_listen":  syncRes.DNSGateListen,
			"dns_gate_warning": syncRes.DNSGateWarning,
			"config_generated": generated,
			"core_reloaded":    coreReloaded,
			"core_restarted":   coreRestarted,
			"quarantine":       syncRes.Quarantine,
			"preview_rules":    config.BuildCagePreviewRules(syncRes.Devices),
		}
		if genWarning != "" {
			resp["warning"] = genWarning
		}
		JSON(w, http.StatusOK, resp)
	}
}

// readConfigListeners returns the `listeners:` section of a generated mihomo config
// keyed by name, since their order follows device IPs and carries no meaning.
func readConfigListeners(path string) map[string]map[string]any {
	listeners := map[string]map[string]any{}
	raw, err := os.ReadFile(path)
	if err != nil {
		return listeners
	}
	var doc struct {
		Listeners []map[string]any `yaml:"listeners"`
	}
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		return listeners
	}
	for _, l := range doc.Listeners {
		name, _ := l["name"].(string)
		listeners[name] = l
	}
	return listeners
}

// cageListenersBound reports whether the running core accepts connections on every
// enabled device's listener. The config on disk can be ahead of the core, for example
// after an earlier save was rejected by validation, so comparing files is not enough.
func cageListenersBound(devices []config.CageDevice) bool {
	for _, d := range config.EnabledCageDevices(devices) {
		conn, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(d.ListenerPort)), time.Second)
		if err != nil {
			return false
		}
		_ = conn.Close()
	}
	return true
}

// restartCoreForListeners validates the new config while the old core still serves
// traffic, then follows the same restart path as POST /core/restart.
func restartCoreForListeners(parent context.Context, deps Dependencies, configFile string) error {
	if err := deps.Core.ValidateConfig(configFile); err != nil {
		return err
	}
	// Once begun, a restart must not be abandoned halfway because the client left.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(parent), 15*time.Second)
	defer cancel()
	if _, err := startConfiguredCore(ctx, deps); err != nil {
		return err
	}
	if _, warnings := applyConfiguredStartupTakeover(deps); len(warnings) > 0 {
		return errors.New(strings.Join(warnings, "; "))
	}
	return nil
}

func handleCageCheck(deps Dependencies) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if deps.CageManager == nil {
			Err(w, http.StatusServiceUnavailable, "CAGE_UNAVAILABLE", "cage manager is not initialized")
			return
		}
		var req cageCheckRequest
		if r.Body != nil {
			_ = json.NewDecoder(r.Body).Decode(&req)
		}
		if req.DeviceID == "" {
			req.DeviceID = strings.TrimSpace(r.URL.Query().Get("device_id"))
		}

		ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
		defer cancel()

		statuses, err := deps.CageManager.TriggerCheck(ctx, req.DeviceID)
		if err != nil {
			Err(w, http.StatusBadRequest, "CAGE_CHECK_FAILED", err.Error())
			return
		}
		JSON(w, http.StatusOK, map[string]interface{}{
			"statuses":         statuses,
			"devices":          deps.CageManager.ListDevices(),
			"dns_gate":         deps.CageManager.DNSGateStats(),
			"firewall_applied": deps.CageManager.FirewallApplied(),
		})
	}
}

func handleCagePreviewRules(_ Dependencies) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var req cageDevicesRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			Err(w, http.StatusBadRequest, "INVALID_BODY", err.Error())
			return
		}
		normalized, err := config.NormalizeCageDevices(req.Devices)
		if err != nil {
			Err(w, http.StatusBadRequest, "CAGE_INVALID", err.Error())
			return
		}
		JSON(w, http.StatusOK, map[string]interface{}{
			"devices": normalized,
			"rules":   config.BuildCagePreviewRules(normalized),
		})
	}
}
