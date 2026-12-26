package api

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/wujun4code/clashforge/internal/cage"
	"github.com/wujun4code/clashforge/internal/config"
	"github.com/wujun4code/clashforge/internal/core"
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
			syncRes, err = deps.CageManager.ReplaceDevices(r.Context(), req.Devices)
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

		// Regenerate runtime mihomo config and hot-reload core when running so
		// per-Cage proxy-groups, top rules, and isolated loopback listeners take effect.
		generated := false
		coreReloaded := false
		var genWarning string
		if deps.SubManager != nil {
			var genErr error
			generated, genErr = generateMihomoConfig(deps)
			if genErr != nil {
				genWarning = genErr.Error()
			} else if generated && deps.Core != nil && deps.Core.Status().State == core.StateRunning {
				if reloadErr := deps.Core.Reload(deps.Core.Status().ConfigFile); reloadErr != nil {
					genWarning = "Cage 配置已生成，但热加载 mihomo 失败（listeners 变更通常需重启内核）: " + reloadErr.Error()
				} else {
					coreReloaded = true
				}
			}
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
			"preview_rules":    config.BuildCagePreviewRules(syncRes.Devices),
		}
		if genWarning != "" {
			resp["warning"] = genWarning
		}
		JSON(w, http.StatusOK, resp)
	}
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
