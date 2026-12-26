package api

import (
	"embed"
	"io/fs"
	"net/http"
	"strings"
	"time"

	"github.com/go-chi/chi/v5"
	chimiddleware "github.com/go-chi/chi/v5/middleware"

	"github.com/wujun4code/clashforge/internal/cage"
	"github.com/wujun4code/clashforge/internal/config"
	"github.com/wujun4code/clashforge/internal/core"
	"github.com/wujun4code/clashforge/internal/geodata"
	"github.com/wujun4code/clashforge/internal/netfilter"
	"github.com/wujun4code/clashforge/internal/nodes"
	"github.com/wujun4code/clashforge/internal/publish"
	"github.com/wujun4code/clashforge/internal/quickstart"
	"github.com/wujun4code/clashforge/internal/selfupdate"
	"github.com/wujun4code/clashforge/internal/subscription"
	"github.com/wujun4code/clashforge/internal/workernode"
)

//go:embed ui_dist
var uiDist embed.FS

// Dependencies holds all injected services.
type Dependencies struct {
	Version          string
	StartedAt        time.Time
	ConfigPath       string
	Config           *config.MetaclashConfig
	Core             *core.CoreManager
	SubManager       *subscription.Manager
	Netfilter        *netfilter.Manager
	SSEBroker        *SSEBroker
	LogBuffer        *LogBuffer
	RequestLogBuffer *RequestLogBuffer
	LogFilePath      string // path to persistent log file; empty if not configured
	NodeStore        *nodes.Store
	NodeKeyPair      *nodes.KeyPair
	PublishStore     *publish.Store
	WorkerNodeStore  *workernode.Store
	GeoDataManager   *geodata.Manager
	QuickStartStore  *quickstart.Store
	SelfUpdater      *selfupdate.Updater
	CageManager      *cage.Manager
}

// NewRouter builds the HTTP router with all routes registered.
func NewRouter(deps Dependencies) http.Handler {
	r := chi.NewRouter()
	r.Use(chimiddleware.RealIP)
	r.Use(recoverMiddleware)
	r.Use(loggerMiddleware(deps.RequestLogBuffer))
	r.Use(corsMiddleware)

	r.Route("/api/v1", func(api chi.Router) {
		api.Use(authMiddleware(deps.Config.Security.APISecret))
		api.Get("/status", handleStatus(deps))
		api.Get("/overview", handleOverview(deps))
		api.Get("/overview/core", handleOverviewCore(deps))
		api.Get("/overview/probes", handleOverviewProbes(deps))
		api.Get("/overview/resources", handleOverviewResources(deps))
		api.Post("/overview/takeover", handleTakeoverOverviewModule(deps))
		api.Post("/overview/release", handleReleaseOverviewTakeover(deps))
		api.Get("/health/check", handleHealthCheck(deps))
		api.Post("/health/probe-domain", handleProbeDomain(deps))
		api.Get("/health/proxy-diag", handleProxyDiag(deps))
		api.Get("/health/net-debug", handleNetDebug(deps))
		api.Get("/health/dns-leak", handleDNSLeakTest(deps))
		api.Get("/health/dns-leak/browser-results", handleDNSLeakBrowserResults(deps))
		api.Get("/cf-config", handleGetCFConfig(deps))
		api.Put("/cf-config", handlePutCFConfig(deps))
		api.Delete("/cf-config", handleDeleteCFConfig(deps))
		api.Get("/config", handleGetConfig(deps))
		api.Put("/config", handleUpdateConfig(deps))
		api.Get("/config/mihomo", handleGetMihomoConfig(deps))
		api.Get("/config/overrides", handleGetOverrides(deps))
		api.Put("/config/overrides", handleUpdateOverrides(deps))
		api.Get("/config/device-groups", handleGetDeviceGroups(deps))
		api.Put("/config/device-groups", handlePutDeviceGroups(deps))
		api.Post("/config/device-groups/preview", handlePreviewDeviceGroupsConfig(deps))
		api.Post("/config/generate", handleGenerateConfig(deps))
		api.Get("/network/clients", handleGetNetworkClients(deps))
		api.Get("/config/sources", handleGetSources(deps))
		api.Post("/config/sources", handleSaveSource(deps))
		api.Get("/config/sources/{filename}", handleGetSourceFile(deps))
		api.Delete("/config/sources/{filename}", handleDeleteSourceFile(deps))
		api.Get("/config/active-source", handleGetActiveSource(deps))
		api.Put("/config/active-source", handleSetActiveSource(deps))
		api.Post("/core/start", handleCoreStart(deps))
		api.Post("/core/stop", handleCoreStop(deps))
		api.Post("/core/restart", handleCoreRestart(deps))
		api.Post("/core/reload", handleCoreReload(deps))
		api.Get("/core/version", handleCoreVersion(deps))
		api.Get("/clashforge/version", handleClashforgeVersion(deps))
		api.Post("/service/enable", handleServiceEnable(deps))
		api.Get("/system/conflicts", handleDetectConflicts(deps))
		api.Post("/system/stop-service", handleStopService(deps))
		api.Post("/core/apply", handleCoreApply(deps))
		api.Post("/setup/launch", handleSetupLaunch(deps))
		api.Post("/setup/final-config-preview", handleSetupFinalConfigPreview(deps))
		api.Get("/setup/port-check", handleSetupPortCheck(deps))
		api.Post("/setup/stop", handleSetupStop(deps))
		api.Post("/setup/dns-probe", handleSetupDNSProbe(deps))
		api.Post("/system/reset", handleResetClashForge(deps))
		api.Get("/subscriptions", handleGetSubscriptions(deps))
		api.Post("/subscriptions", handleAddSubscription(deps))
		api.Post("/subscriptions/update-all", handleTriggerUpdateAll(deps))
		api.Post("/subscriptions/import", handleImportSubscription(deps))
		api.Put("/subscriptions/{id}", handleUpdateSubscription(deps))
		api.Delete("/subscriptions/{id}", handleDeleteSubscription(deps))
		api.Post("/subscriptions/{id}/update", handleTriggerSubscriptionUpdate(deps))
		api.Post("/subscriptions/{id}/sync-update", handleSyncSubscriptionUpdate(deps))
		api.Get("/subscriptions/{id}/cache", handleGetSubscriptionCache(deps))
		api.Put("/subscriptions/{id}/content", handleUpdateStaticContent(deps))
		api.Get("/subscriptions/{id}/nodes", handleGetSubscriptionNodes(deps))
		api.Get("/node-imports", handleGetNodeImports(deps))
		api.Get("/logs", handleGetLogs(deps))
		api.Delete("/logs", handleClearLogs(deps))
		api.Post("/logs/pause", handlePauseLogs(deps))
		api.Post("/logs/resume", handleResumeLogs(deps))
		api.Get("/logs/status", handleLogsStatus(deps))
		api.Get("/service-log", handleGetServiceLog(deps))
		api.Delete("/service-log", handleClearServiceLog(deps))
		// Proxy pass-through to mihomo API
		api.Get("/proxies", proxyToMihomo(deps, "/proxies"))
		api.Put("/proxies/{group}/select", proxyMihomoWithParam(deps, "/proxies/", "", "group"))
		api.Get("/proxies/{name}/delay", proxyMihomoWithParam(deps, "/proxies/", "/delay", "name"))
		api.Get("/connections", proxyToMihomo(deps, "/connections"))
		api.Delete("/connections", proxyToMihomo(deps, "/connections"))
		// Rule providers
		api.Get("/rules/providers", handleGetRuleProviders(deps))
		api.Post("/rules/providers/sync-all", handleSyncAllRuleProviders(deps))
		api.Post("/rules/providers/{name}/sync", handleSyncRuleProvider(deps))
		api.Get("/rules/search", handleSearchRules(deps))
		// Node server management
		api.Get("/nodes/ssh-pubkey", handleGetSSHPubKey(deps.NodeKeyPair))
		api.Post("/nodes/cloudflare/zones", handleCloudflareZones())
		api.Get("/nodes", handleListNodes(deps.NodeStore))
		api.Post("/nodes", handleCreateNode(deps.NodeStore))
		api.Get("/nodes/{id}", handleGetNode(deps.NodeStore))
		api.Put("/nodes/{id}", handleUpdateNode(deps.NodeStore))
		api.Delete("/nodes/{id}", handleDeleteNode(deps.NodeStore))
		api.Post("/nodes/{id}/test", handleTestNode(deps.NodeStore, deps.NodeKeyPair))
		api.Post("/nodes/{id}/probe", handleProbeNode(deps.NodeStore))
		api.Post("/nodes/{id}/deploy", handleDeployNode(deps.NodeStore, deps.NodeKeyPair))
		api.Post("/nodes/{id}/destroy", handleDestroyNode(deps.NodeStore, deps.NodeKeyPair))
		api.Post("/nodes/{id}/diag", handleDiagNode(deps.NodeStore, deps.NodeKeyPair))
		api.Post("/nodes/{id}/fix", handleFixNode(deps.NodeStore, deps.NodeKeyPair))
		api.Get("/nodes/{id}/proxy-config", handleExportProxyConfig(deps.NodeStore))
		// Worker-based proxy nodes
		api.Get("/worker-nodes", handleListWorkerNodes(deps.WorkerNodeStore))
		api.Post("/worker-nodes", handleCreateWorkerNode(deps.WorkerNodeStore))
		api.Post("/worker-nodes/{id}/redeploy", handleRedeployWorkerNode(deps.WorkerNodeStore))
		api.Delete("/worker-nodes/{id}", handleDeleteWorkerNode(deps.WorkerNodeStore))
		api.Get("/worker-nodes/{id}/clash-config", handleGetWorkerNodeClashConfig(deps.WorkerNodeStore))
		api.Get("/worker-nodes/{id}/free-tier-info", handleGetWorkerNodeFreeTierInfo(deps.WorkerNodeStore))
		api.Post("/worker-nodes/{id}/renew-expiry", handleRenewWorkerNodeExpiry(deps.WorkerNodeStore))
		// Subscription publish workflow
		api.Get("/publish/nodes", handleGetPublishNodes(deps))
		api.Get("/publish/templates", handleGetPublishTemplates())
		api.Post("/publish/preview", handlePublishPreview(deps))
		api.Get("/publish/worker-configs", handleGetPublishWorkerConfigs(deps))
		api.Post("/publish/worker-configs", handleUpsertPublishWorkerConfig(deps))
		api.Put("/publish/worker-configs/{id}", handleUpsertPublishWorkerConfig(deps))
		api.Delete("/publish/worker-configs/{id}", handleDeletePublishWorkerConfig(deps))
		api.Post("/publish/worker-configs/{id}/destroy", handleDestroyPublishWorkerConfig(deps))
		api.Post("/publish/worker/check-permissions", handlePublishWorkerCheckPermissions())
		api.Post("/publish/worker/create-namespace", handlePublishWorkerCreateNamespace())
		api.Post("/publish/worker/deploy-script", handlePublishWorkerDeployScript())
		api.Post("/publish/worker/bind-domain", handlePublishWorkerBindDomain())
		api.Post("/publish/worker/verify-save", handlePublishWorkerVerifySave(deps))
		api.Post("/publish/upload", handlePublishUpload(deps))
		api.Get("/publish/records", handleGetPublishRecords(deps))
		api.Delete("/publish/records/{id}", handleDeletePublishRecord(deps))
		// Cloudflare Worker/KV cleanup utility
		api.Post("/publish/cf-resources/list", handleListCloudflareResources(deps))
		api.Post("/publish/cf-resources/delete", handleDeleteCloudflareResources(deps))
		// Rule provider hosting
		api.Get("/publish/rulesets", handleListRuleSets(deps))
		api.Post("/publish/rulesets", handleCreateRuleSet(deps))
		api.Put("/publish/rulesets/{id}", handleUpdateRuleSet(deps))
		api.Delete("/publish/rulesets/{id}", handleDeleteRuleSet(deps))
		// GeoData management
		if deps.GeoDataManager != nil {
			api.Get("/geodata/status", handleGetGeoDataStatus(deps))
			api.Get("/geodata/config", handleGetGeoDataConfig(deps))
			api.Put("/geodata/config", handleUpdateGeoDataConfig(deps))
			api.Post("/geodata/update", handleTriggerGeoDataUpdate(deps))
			api.Get("/geodata/logs", handleGetGeoDataLogs(deps))
		}
		// Self-update
		api.Get("/update/self", handleGetSelfUpdateConfig(deps))
		api.Put("/update/self", handleUpdateSelfUpdateConfig(deps))
		api.Post("/update/self/trigger", handleTriggerSelfUpdate(deps))
		if deps.SSEBroker != nil {
			api.Get("/events", deps.SSEBroker.Handler())
		}
		// Cage Mode (AI Agent VM strict isolation)
		api.Get("/cage/devices", handleGetCageDevices(deps))
		api.Put("/cage/devices", handlePutCageDevices(deps))
		api.Post("/cage/check", handleCageCheck(deps))
		api.Post("/cage/preview-rules", handleCagePreviewRules(deps))
		// QuickStart v2
		api.Post("/quickstart/validate-cf", handleQuickStartValidateCF())
		api.Post("/quickstart/validate-vps", handleQuickStartValidateVPS(deps.NodeStore))
		api.Post("/quickstart/check-node", handleQuickStartCheckNode())
		api.Post("/quickstart/deploy", handleQuickStartDeploy(deps))
		api.Get("/quickstart/deploys", handleQuickStartListDeploys(deps))
		api.Get("/quickstart/deploys/{id}", handleQuickStartGetDeploy(deps))
	})

	r.Get("/healthz", func(w http.ResponseWriter, r *http.Request) {
		JSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})

	// Direct /api/cage/* aliases protected by the same auth middleware.
	r.Route("/api/cage", func(cageAPI chi.Router) {
		cageAPI.Use(authMiddleware(deps.Config.Security.APISecret))
		cageAPI.Get("/devices", handleGetCageDevices(deps))
		cageAPI.Put("/devices", handlePutCageDevices(deps))
		cageAPI.Post("/check", handleCageCheck(deps))
		cageAPI.Post("/preview-rules", handleCagePreviewRules(deps))
	})

	// Deliberately unauthenticated (unlike everything under /api/v1): a
	// downstream ClashForge instance querying its upstream router has no
	// shared credential. Exposes only DNS enhanced-mode/fake-ip-range — see
	// handleDNSTopology's doc comment for what must never be added here.
	r.Get("/api/discovery/dns-topology", handleDNSTopology(deps))

	// Serve embedded React SPA
	registerUI(r)

	return r
}

func registerUI(r *chi.Mux) {
	uiFS, err := fs.Sub(uiDist, "ui_dist")
	if err != nil {
		return
	}
	fileServer := http.FileServer(http.FS(uiFS))

	r.Get("/*", func(w http.ResponseWriter, req *http.Request) {
		path := strings.TrimPrefix(req.URL.Path, "/")

		f, err := uiFS.Open(path)
		if err == nil {
			f.Close()
			// Hashed assets (e.g. index-ABC123.js) can be cached forever.
			// Everything else (index.html, manifest, icons) must revalidate.
			if strings.HasPrefix(path, "assets/") {
				w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
			} else {
				w.Header().Set("Cache-Control", "no-cache, no-store, must-revalidate")
			}
			fileServer.ServeHTTP(w, req)
			return
		}
		// SPA fallback: serve index.html, always revalidate
		w.Header().Set("Cache-Control", "no-cache, no-store, must-revalidate")
		req.URL.Path = "/"
		fileServer.ServeHTTP(w, req)
	})
}
