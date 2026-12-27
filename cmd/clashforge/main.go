package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/rs/zerolog"
	"github.com/rs/zerolog/log"

	"github.com/wujun4code/clashforge/internal/api"
	"github.com/wujun4code/clashforge/internal/cage"
	"github.com/wujun4code/clashforge/internal/config"
	"github.com/wujun4code/clashforge/internal/core"
	"github.com/wujun4code/clashforge/internal/daemon"
	"github.com/wujun4code/clashforge/internal/dns"
	"github.com/wujun4code/clashforge/internal/geodata"
	"github.com/wujun4code/clashforge/internal/netfilter"
	"github.com/wujun4code/clashforge/internal/nodes"
	"github.com/wujun4code/clashforge/internal/publish"
	"github.com/wujun4code/clashforge/internal/quickstart"
	"github.com/wujun4code/clashforge/internal/runtimecfg"
	"github.com/wujun4code/clashforge/internal/scheduler"
	"github.com/wujun4code/clashforge/internal/selfupdate"
	"github.com/wujun4code/clashforge/internal/subscription"
	"github.com/wujun4code/clashforge/internal/workernode"
)

const version = "0.1.0-dev"

var buildVersion = version // overridden by ldflags: -X main.buildVersion=v1.0.0

func main() {
	cfgPath := flag.String("config", "/etc/metaclash/config.toml", "path to config file")
	showVersion := flag.Bool("v", false, "print version and exit")
	checkCore := flag.String("core-version-check", "", "run a bounded selected-core version check without starting services")
	flag.Parse()

	if *checkCore != "" {
		os.Exit(coreVersionCheck(*checkCore, 5*time.Second, os.Stdout))
	}

	if *showVersion {
		fmt.Println(buildVersion)
		os.Exit(0)
	}

	logBuf := api.NewLogBuffer(500)
	reqLogBuf := api.NewRequestLogBuffer(500)
	zerolog.TimeFieldFormat = zerolog.TimeFormatUnix
	consoleWriter := zerolog.ConsoleWriter{Out: os.Stdout, TimeFormat: time.RFC3339}
	log.Logger = zerolog.New(zerolog.MultiLevelWriter(consoleWriter, logBuf)).With().Timestamp().Logger()

	cfg, err := config.Load(*cfgPath)
	if err != nil {
		log.Fatal().Err(err).Msg("load config")
	}

	// Wire persistent file logging now that we have the config.
	// The file stays open for the process lifetime; O_APPEND guarantees
	// correct behaviour even if the file is externally truncated.
	logFilePath := cfg.Log.File
	if logFilePath != "" {
		if f, ferr := os.OpenFile(logFilePath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644); ferr != nil {
			log.Warn().Err(ferr).Str("file", logFilePath).Msg("cannot open log file; logging to stdout only")
			logFilePath = ""
		} else {
			log.Logger = zerolog.New(zerolog.MultiLevelWriter(consoleWriter, logBuf, f)).With().Timestamp().Logger()
		}
	}

	// Auto-correct WAN interface: if the stored value doesn't exist on this
	// system (e.g. config copied from another router), detect the real one and
	// save it back so future runs use the correct interface immediately.
	if detected, changed := config.DetectWANInterface(cfg.Network.WANInterface); changed {
		log.Warn().
			Str("configured", cfg.Network.WANInterface).
			Str("detected", detected).
			Msg("WAN interface not found on this system — auto-corrected")
		cfg.Network.WANInterface = detected
		cfg.Network.WANInterfaceAutoDetected = true
		if err := config.Save(*cfgPath, cfg); err != nil {
			log.Error().Err(err).Msg("save auto-corrected WAN interface")
		}
	}

	if level, err := zerolog.ParseLevel(cfg.Log.Level); err == nil {
		zerolog.SetGlobalLevel(level)
	}

	for _, adjustment := range config.SelectCompatiblePorts(cfg, config.PortSelectionOptions{PreferCommunityDefaults: true}) {
		log.Info().Str("port", adjustment.Name).Int("from", adjustment.From).Int("to", adjustment.To).Msg("adjusting port profile for compatibility")
	}

	for _, dir := range []string{cfg.Core.RuntimeDir, cfg.Core.DataDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			log.Fatal().Err(err).Str("dir", dir).Msg("create directory")
		}
	}

	pidfile, err := daemon.AcquirePIDFile(cfg.Core.RuntimeDir + "/metaclash.pid")
	if err != nil {
		log.Fatal().Err(err).Msg("acquire pidfile")
	}
	defer pidfile.Close()

	// Core (mihomo process manager)
	coreManager := core.NewManager(core.CoreManagerConfig{
		Binary:      cfg.Core.Binary,
		ConfigFile:  cfg.Core.RuntimeDir + "/mihomo-config.yaml",
		HomeDir:     cfg.Core.DataDir, // persistent dir so GeoIP.dat survives reboots
		APIPort:     cfg.Ports.MihomoAPI,
		MaxRestarts: cfg.Core.MaxRestarts,
	})

	// Subscriptions
	subManager := subscription.NewManager(cfg.Core.DataDir)
	if err := subManager.Load(); err != nil {
		log.Warn().Err(err).Msg("load subscriptions")
	}
	runtimeConfigReady := true
	if err := writeRuntimeMihomoConfig(cfg, subManager); err != nil {
		log.Error().Err(err).Msg("generate mihomo config")
		// Any generation failure can leave an obsolete runtime, not just strict DNS.
		// Keep the management UI available, but never auto-start that old file.
		runtimeConfigReady = false
	}

	// Netfilter
	dnsMode := dns.DnsmasqMode(cfg.DNS.DnsmasqMode)
	nfManager := netfilter.NewManager(startupNetfilterConfig(cfg, coreManager))

	// Cage Mode manager (isolated DNS Gate :1054, OpenWrt static DHCP, nftables, EgressGate)
	cageManager := cage.NewManager(cage.ManagerOptions{
		Config: cfg,
		CoreReady: func() bool {
			return coreManager.Status().Ready
		},
	})

	if err := cageManager.ProtectBeforeTakeover(); err != nil {
		log.Warn().Err(err).Msg("install cage isolation before takeover failed")
	}

	recoveryMu := installStartupWatchdog(cfg, subManager, coreManager, nfManager, cageManager)

	recoveryMu.Lock()
	coreStarted := false
	if cfg.Core.AutoStartCore && runtimeConfigReady {
		if err := coreManager.Start(context.Background()); err != nil {
			log.Error().Err(err).Msg("auto-start mihomo failed")
		} else {
			coreStarted = true
		}
	} else if !runtimeConfigReady {
		log.Error().Msg("mihomo auto-start blocked: runtime generation failed; repair via UI/API")
	} else {
		log.Info().Msg("mihomo auto-start disabled (auto_start_core = false); start via Setup Wizard or API")
	}
	dnsManaged := false
	if coreStarted {
		var takeoverErr error
		dnsManaged, takeoverErr = applyStartupTakeover(cfg, nfManager)
		if takeoverErr != nil {
			log.Error().Err(takeoverErr).Msg("startup network takeover failed; takeover is not ready")
		}
	}

	logStartupHealth(*cfgPath, cfg, coreManager, nfManager, dnsManaged, coreStarted, dnsMode, subManager)
	recoveryMu.Unlock()

	if err := cageManager.Start(context.Background()); err != nil {
		log.Warn().Err(err).Msg("start cage manager failed")
	} else if coreStarted && len(config.EnabledCageDevices(cageManager.ListDevices())) > 0 {
		go func() {
			checkCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()
			_, _ = cageManager.TriggerCheck(checkCtx, "")
		}()
	}

	// SSE broker
	sseBroker := api.NewSSEBroker()

	// Node server store
	nodeStore, err := nodes.NewStore(cfg.Core.DataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("init node store")
	}
	publishStore, err := publish.NewStore(cfg.Core.DataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("init publish store")
	}
	workerNodeStore, err := workernode.NewStore(cfg.Core.DataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("init worker-node store")
	}
	quickStartStore, err := quickstart.NewStore(cfg.Core.DataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("init quickstart store")
	}

	// Router SSH key pair — LoadOrGenerateKeyPair prefers /root/.ssh/ (opkg-safe)
	// and auto-migrates from dataDir on first run after an upgrade.
	nodeKeyPair, err := nodes.LoadOrGenerateKeyPair(cfg.Core.DataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("init router SSH key pair")
	}

	// GeoData manager
	geoManager := geodata.New(cfg)

	// Self-updater
	selfUpdater := selfupdate.New(cfg, buildVersion)

	// Scheduler
	sched := scheduler.New(cfg, subManager, geoManager, selfUpdater)
	sched.Start()

	deps := api.Dependencies{
		Version:          buildVersion,
		StartedAt:        time.Now(),
		ConfigPath:       *cfgPath,
		Config:           cfg,
		Core:             coreManager,
		SubManager:       subManager,
		Netfilter:        nfManager,
		SSEBroker:        sseBroker,
		LogBuffer:        logBuf,
		RequestLogBuffer: reqLogBuf,
		LogFilePath:      logFilePath,
		NodeStore:        nodeStore,
		NodeKeyPair:      nodeKeyPair,
		PublishStore:     publishStore,
		WorkerNodeStore:  workerNodeStore,
		GeoDataManager:   geoManager,
		QuickStartStore:  quickStartStore,
		SelfUpdater:      selfUpdater,
		CageManager:      cageManager,
	}
	// HTTP server
	router := api.NewRouter(deps)

	addr := cfg.UIListenAddr()
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           router,
		ReadHeaderTimeout: 5 * time.Second,
	}

	go func() {
		log.Info().Str("addr", addr).Str("version", version).Str("firewall", nfManager.BackendName()).Msg("clashforge started")
		if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatal().Err(err).Msg("http server failed")
		}
	}()

	// Wait for signal
	sig := daemon.Wait()
	log.Info().Str("signal", sig.String()).Msg("shutdown requested")

	sched.Stop()
	cageManager.OnCoreStoppingOrCrashed("ClashForge 正在退出")
	if err := cageManager.Stop(); err != nil {
		log.Warn().Err(err).Msg("stop cage manager")
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	recoveryMu.Lock()
	shutdownFailed := false
	if err := releaseStartupTakeover(nfManager); err != nil {
		shutdownFailed = true
		log.Error().Err(err).Msg("shutdown takeover cleanup failed")
	}
	if err := coreManager.Stop(); err != nil && !errors.Is(err, core.ErrNotRunning) {
		shutdownFailed = true
		log.Error().Err(err).Msg("stop core")
	}
	recoveryMu.Unlock()
	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		log.Error().Err(err).Msg("http shutdown")
	}
	if shutdownFailed {
		log.Error().Msg("clashforge exited with cleanup errors")
	} else {
		log.Info().Msg("clashforge exited cleanly")
	}
}

func shouldRedirectDNSOnStartup(cfg *config.MetaclashConfig, dnsMode dns.DnsmasqMode) bool {
	if cfg == nil {
		return false
	}
	if !cfg.DNS.Enable || !cfg.DNS.ApplyOnStart {
		return false
	}
	// Only redirect port-53 via nftables/iptables in replace mode.
	// In upstream mode dnsmasq stays on port 53 and forwards to mihomo itself.
	return dnsMode == dns.ModeReplace
}

func shouldBypassFakeIPOnStartup(cfg *config.MetaclashConfig) bool {
	if cfg == nil {
		return true
	}
	if !cfg.DNS.Enable || !cfg.DNS.ApplyOnStart {
		return true
	}
	return strings.ToLower(strings.TrimSpace(cfg.DNS.Mode)) != "fake-ip"
}

func logStartupHealth(
	cfgPath string,
	cfg *config.MetaclashConfig,
	coreManager *core.CoreManager,
	nfManager *netfilter.Manager,
	dnsManaged, coreStarted bool,
	dnsMode dns.DnsmasqMode,
	subManager *subscription.Manager,
) {
	const side = "system"

	// Phase 1: configuration loaded
	log.Info().Str("side", side).Str("phase", "config").Str("status", "loaded").
		Str("config_file", cfgPath).Str("binary", cfg.Core.Binary).
		Str("data_dir", cfg.Core.DataDir).Str("runtime_dir", cfg.Core.RuntimeDir).
		Msg("startup_health")

	// Phase 2: proxy core (mihomo)
	if coreStarted {
		st := coreManager.Status()
		log.Info().Str("side", side).Str("phase", "proxy_core").Str("status", "started").
			Int("pid", st.PID).Str("binary", cfg.Core.Binary).
			Int("api_port", cfg.Ports.MihomoAPI).
			Msg("startup_health")
	} else {
		log.Info().Str("side", side).Str("phase", "proxy_core").Str("status", "skipped").
			Bool("auto_start_core", cfg.Core.AutoStartCore).
			Msg("startup_health")
	}

	// Phase 3: transparent proxy + firewall
	switch {
	case cfg.Network.Mode == "none":
		log.Info().Str("side", side).Str("phase", "transparent_proxy").Str("status", "disabled").
			Str("mode", "none").Msg("startup_health")
	case !coreStarted:
		log.Info().Str("side", side).Str("phase", "transparent_proxy").Str("status", "skipped").
			Str("reason", "core_not_started").Msg("startup_health")
	case !cfg.Network.ApplyOnStart:
		log.Info().Str("side", side).Str("phase", "transparent_proxy").Str("status", "skipped").
			Str("reason", "apply_on_start=false").Msg("startup_health")
	default:
		statusStr := "applied"
		if !nfManager.IsApplied() {
			statusStr = "failed"
		}
		log.Info().Str("side", side).Str("phase", "transparent_proxy").Str("status", statusStr).
			Str("mode", cfg.Network.Mode).Str("firewall_backend", nfManager.BackendName()).
			Int("tproxy_port", cfg.Ports.TProxy).Bool("bypass_lan", cfg.Network.BypassLAN).
			Msg("startup_health")
	}

	// Phase 4: DNS redirect (dnsmasq coordination)
	switch {
	case !cfg.DNS.Enable:
		log.Info().Str("side", side).Str("phase", "dns_redirect").Str("status", "disabled").
			Str("reason", "dns.enable=false").Msg("startup_health")
	case dnsMode == dns.ModeNone:
		log.Info().Str("side", side).Str("phase", "dns_redirect").Str("status", "disabled").
			Str("dnsmasq_mode", "none").Msg("startup_health")
	case !coreStarted:
		log.Info().Str("side", side).Str("phase", "dns_redirect").Str("status", "skipped").
			Str("reason", "core_not_started").Msg("startup_health")
	case !cfg.DNS.ApplyOnStart:
		log.Info().Str("side", side).Str("phase", "dns_redirect").Str("status", "skipped").
			Str("reason", "apply_on_start=false").Msg("startup_health")
	default:
		statusStr := "applied"
		if !dnsManaged {
			statusStr = "failed"
		}
		log.Info().Str("side", side).Str("phase", "dns_redirect").Str("status", statusStr).
			Str("dnsmasq_mode", cfg.DNS.DnsmasqMode).Int("dns_port", cfg.Ports.DNS).
			Msg("startup_health")
	}

	// Phase 5: DNS resolution engine (mihomo DNS)
	if !coreStarted {
		log.Info().Str("side", side).Str("phase", "dns_engine").Str("status", "skipped").
			Str("reason", "core_not_started").Msg("startup_health")
	} else if cfg.DNS.Enable {
		log.Info().Str("side", side).Str("phase", "dns_engine").Str("status", "configured").
			Str("mode", cfg.DNS.Mode).Int("port", cfg.Ports.DNS).
			Msg("startup_health")
	} else {
		log.Info().Str("side", side).Str("phase", "dns_engine").Str("status", "disabled").
			Msg("startup_health")
	}

	// Phase 6: ports summary
	log.Info().Str("side", side).Str("phase", "ports").Str("status", "ok").
		Int("mixed", cfg.Ports.Mixed).Int("tproxy", cfg.Ports.TProxy).
		Int("dns", cfg.Ports.DNS).Int("mihomo_api", cfg.Ports.MihomoAPI).
		Int("ui", cfg.Ports.UI).
		Msg("startup_health")

	// Phase 7: DNS engine config details (key for post-mortem debugging)
	dohCount := len(cfg.DNS.DoH)
	dnsDetailEv := log.Info().Str("side", side).Str("phase", "dns_config").
		Str("mode", cfg.DNS.Mode).
		Str("strategy", cfg.DNS.Strategy).
		Str("dnsmasq_mode", cfg.DNS.DnsmasqMode).
		Int("nameserver_count", len(cfg.DNS.Nameservers)).
		Strs("nameservers", cfg.DNS.Nameservers).
		Int("doh_count", dohCount).
		Bool("ipv6", cfg.DNS.IPv6)
	if dohCount > 0 {
		dnsDetailEv = dnsDetailEv.Strs("doh", cfg.DNS.DoH)
	}
	dnsDetailEv.Msg("startup_health")
	if dohCount == 0 {
		log.Warn().Str("side", side).Str("phase", "dns_config").
			Str("warning", "DoH 未配置 — DNS 查询不加密，gfwlist 域名解析可能不准确").
			Msg("startup_health")
	}

	// Phase 8: network/firewall config details
	log.Info().Str("side", side).Str("phase", "network_config").
		Str("mode", cfg.Network.Mode).
		Str("wan_interface", cfg.Network.WANInterface).
		Bool("wan_auto_detected", cfg.Network.WANInterfaceAutoDetected).
		Bool("drop_quic", cfg.Network.DropQUIC).
		Bool("bypass_china", cfg.Network.BypassChina).
		Bool("bypass_lan", cfg.Network.BypassLAN).
		Bool("ipv6", cfg.Network.IPv6).
		Str("firewall_backend", cfg.Network.FirewallBackend).
		Msg("startup_health")

	// Phase 9: subscriptions
	if subManager != nil {
		subs := subManager.GetAll()
		enabled := 0
		for _, s := range subs {
			if s.Enabled {
				enabled++
			}
		}
		subEv := log.Info().Str("side", side).Str("phase", "subscriptions").
			Int("total", len(subs)).Int("enabled", enabled)
		if len(subs) == 0 {
			subEv = subEv.Str("warning", "无订阅 — 将使用空节点列表生成 Mihomo 配置")
		}
		subEv.Msg("startup_health")
	}

	// Summary
	log.Info().Str("side", side).
		Bool("core_running", coreStarted).
		Bool("auto_start_core", cfg.Core.AutoStartCore).
		Bool("transparent_proxy", coreStarted && cfg.Network.ApplyOnStart &&
			cfg.Network.Mode != "none" && nfManager.IsApplied()).
		Bool("dns_redirect", dnsManaged).
		Bool("dns_engine", coreStarted && cfg.DNS.Enable).
		Str("log_file", cfg.Log.File).
		Msg("startup_summary")
}

// Strict crash protection is distinct from an explicit user stop: retain the
// managed DNS destination (and its network owner) rather than restore ISP DNS.
func retainDNSAfterCrash(cfg *config.MetaclashConfig) bool {
	return cfg != nil && cfg.DNS.Enable && cfg.DNS.ApplyOnStart && cfg.DNS.DnsmasqMode != "none" &&
		strings.EqualFold(strings.TrimSpace(cfg.DNS.Strategy), config.DNSStrategyAntiHijack)
}

func restoreDNSAfterCrash(cfg *config.MetaclashConfig, restore func(dns.DnsmasqMode) error) error {
	if retainDNSAfterCrash(cfg) {
		log.Warn().Msg("mihomo crashed: retaining strict DNS takeover until core recovery or explicit stop")
		return nil
	}
	log.Warn().Msg("mihomo crashed, restoring DNS before releasing network takeover")
	for _, mode := range []dns.DnsmasqMode{dns.ModeReplace, dns.ModeUpstream} {
		if err := restore(mode); err != nil {
			return fmt.Errorf("restore crash DNS: %w", err)
		}
	}
	return nil
}

func writeRuntimeMihomoConfig(cfg *config.MetaclashConfig, subManager *subscription.Manager) error {
	generated, err := runtimecfg.GenerateAndWrite(cfg, subManager)
	if err != nil {
		return err
	}
	if !generated {
		return fmt.Errorf("runtime config was not generated; refusing to start a stale runtime")
	}
	return nil
}
