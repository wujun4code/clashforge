package integration_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"gopkg.in/yaml.v3"
)

// These tests run the real daemon against a stand-in mihomo, configure it over
// its HTTP API, cut the power and boot it again. v0.1.0-beta.63 passed every
// unit test yet always came back with the first enabled subscription, because
// its boot path did not share the generator used by the API.

const fakeCoreEnv = "CLASHFORGE_TEST_FAKE_CORE"

// TestFakeCoreProcess is not a test: the router fixture re-executes this binary
// as its mihomo. It records the config it was started with and serves the API.
func TestFakeCoreProcess(t *testing.T) {
	record := os.Getenv(fakeCoreEnv)
	if record == "" {
		t.Skip("helper process for the power-cycle tests")
	}
	var configFile string
	for i, arg := range os.Args[:len(os.Args)-1] {
		if arg == "-f" {
			configFile = os.Args[i+1]
		}
	}
	data, err := os.ReadFile(configFile)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Controller string `yaml:"external-controller"`
	}
	if err := yaml.Unmarshal(data, &cfg); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(record+".tmp", data, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(record+".tmp", record); err != nil {
		t.Fatal(err)
	}
	t.Fatal(http.ListenAndServe(cfg.Controller, http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, `{"version":"fake"}`)
	})))
}

// daemonDir holds the daemon built once for all tests; TestMain removes it.
var daemonDir string

var buildDaemon = sync.OnceValues(func() (string, error) {
	dir, err := os.MkdirTemp("", "clashforge-power-cycle-")
	if err != nil {
		return "", err
	}
	daemonDir = dir
	bin := filepath.Join(dir, "clashforge")
	if out, err := exec.Command("go", "build", "-o", bin, "../../cmd/clashforge").CombinedOutput(); err != nil {
		return "", fmt.Errorf("build daemon: %w\n%s", err, out)
	}
	return bin, nil
})

func TestMain(m *testing.M) {
	code := m.Run()
	if daemonDir != "" {
		_ = os.RemoveAll(daemonDir)
	}
	os.Exit(code)
}

type router struct {
	t        *testing.T
	bin      string
	dataDir  string // flash: survives a power cut
	runDir   string // tmpfs: does not
	recorded string
	log      string
	base     string
	proc     *exec.Cmd
	exited   chan struct{}
}

func newRouter(t *testing.T) *router {
	t.Helper()
	if os.Geteuid() == 0 {
		t.Skip("starts the real daemon; refusing to do so with permission to change the host's network")
	}
	bin, err := buildDaemon()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	r := &router{
		t: t, bin: bin,
		dataDir: filepath.Join(dir, "etc"), runDir: filepath.Join(dir, "run"),
		recorded: filepath.Join(dir, "core-config.yaml"), log: filepath.Join(dir, "daemon.log"),
	}
	if err := os.MkdirAll(r.dataDir, 0o755); err != nil {
		t.Fatal(err)
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	core := filepath.Join(dir, "fake-core")
	script := fmt.Sprintf("#!/bin/sh\nexec '%s' -test.run='^TestFakeCoreProcess$' -- \"$@\"\n", self)
	if err := os.WriteFile(core, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	ports := freePorts(t, 9)
	r.base = fmt.Sprintf("http://127.0.0.1:%d", ports[8])
	r.write("config.toml", fmt.Sprintf(`[core]
binary = %q
runtime_dir = %q
data_dir = %q
auto_start_core = false
[ports]
http = %d
socks = %d
mixed = %d
redir = %d
tproxy = %d
dns = %d
cage_dns = %d
mihomo_api = %d
ui = %d
[network]
mode = "none"
firewall_backend = "none"
apply_on_start = false
[dns]
dnsmasq_mode = "none"
apply_on_start = false
[update]
auto_subscription = false
auto_geoip = false
auto_geosite = false
[security]
allow_lan = false
`, core, r.runDir, r.dataDir, ports[0], ports[1], ports[2], ports[3], ports[4], ports[5], ports[6], ports[7], ports[8]))
	for _, name := range []string{"country.mmdb", "GeoIP.dat", "GeoSite.dat"} {
		r.write(name, "fixture") // present, so apply never downloads them
	}
	t.Cleanup(func() {
		r.kill()
		if t.Failed() {
			if data, err := os.ReadFile(r.log); err == nil {
				t.Logf("daemon log:\n%s", data)
			}
		}
	})
	r.boot()
	return r
}

func freePorts(t *testing.T, n int) []int {
	t.Helper()
	ports := make([]int, n)
	for i := range ports {
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer l.Close() // hold all of them until every port is picked
		ports[i] = l.Addr().(*net.TCPAddr).Port
	}
	return ports
}

func (r *router) write(name, content string) {
	r.t.Helper()
	if err := os.WriteFile(filepath.Join(r.dataDir, name), []byte(content), 0o600); err != nil {
		r.t.Fatal(err)
	}
}

func (r *router) boot() {
	r.t.Helper()
	logFile, err := os.OpenFile(r.log, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		r.t.Fatal(err)
	}
	defer logFile.Close()
	cmd := exec.Command(r.bin, "-config", filepath.Join(r.dataDir, "config.toml"))
	cmd.Env = append(os.Environ(), fakeCoreEnv+"="+r.recorded, "CLASHFORGE_DNS_STATE_DIR="+filepath.Join(r.dataDir, "dns"))
	cmd.Stdout, cmd.Stderr = logFile, logFile
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} // so a cut also takes the core
	if err := cmd.Start(); err != nil {
		r.t.Fatal(err)
	}
	exited := make(chan struct{})
	go func() { _ = cmd.Wait(); close(exited) }()
	r.proc, r.exited = cmd, exited
	// The daemon serves HTTP only after its boot-time core start has finished.
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
		select {
		case <-exited:
			r.t.Fatal("daemon exited during boot")
		default:
		}
		if resp, err := http.Get(r.base + "/healthz"); err == nil {
			resp.Body.Close()
			return
		}
	}
	r.t.Fatal("daemon did not become ready")
}

func (r *router) kill() {
	if r.proc == nil {
		return
	}
	_ = syscall.Kill(-r.proc.Process.Pid, syscall.SIGKILL)
	<-r.exited
	r.proc = nil
}

// cutPower stops everything without any shutdown path and drops tmpfs.
func (r *router) cutPower() {
	r.t.Helper()
	r.kill()
	if err := os.RemoveAll(r.runDir); err != nil {
		r.t.Fatal(err)
	}
	if err := os.Remove(r.recorded); err != nil && !os.IsNotExist(err) {
		r.t.Fatal(err)
	}
}

func (r *router) call(method, path string, body any) []byte {
	r.t.Helper()
	data, err := json.Marshal(body)
	if err != nil {
		r.t.Fatal(err)
	}
	req, err := http.NewRequest(method, r.base+"/api/v1"+path, bytes.NewReader(data))
	if err != nil {
		r.t.Fatal(err)
	}
	resp, err := (&http.Client{Timeout: 60 * time.Second}).Do(req)
	if err != nil {
		r.t.Fatal(err)
	}
	defer resp.Body.Close()
	out, err := io.ReadAll(resp.Body)
	if err != nil || resp.StatusCode >= 300 {
		r.t.Fatalf("%s %s: status %d, err %v: %s", method, path, resp.StatusCode, err, out)
	}
	return out
}

func (r *router) subscribe(name, url string) string {
	r.t.Helper()
	var resp struct {
		Data struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	out := r.call("POST", "/subscriptions", map[string]any{"name": name, "type": "clash", "url": url, "enabled": true})
	if err := json.Unmarshal(out, &resp); err != nil || resp.Data.ID == "" {
		r.t.Fatalf("add subscription: %v: %s", err, out)
	}
	return resp.Data.ID
}

func (r *router) apply(source map[string]any) {
	r.t.Helper()
	out := r.call("POST", "/core/apply", map[string]any{
		"source":  source,
		"dns":     map[string]any{"dnsmasq_mode": "none", "apply_on_start": false},
		"network": map[string]any{"mode": "none", "firewall_backend": "none", "apply_on_start": false},
	})
	if !bytes.Contains(out, []byte(`"success":true`)) {
		r.t.Fatalf("apply failed: %s", out)
	}
}

func (r *router) coreConfig() string {
	r.t.Helper()
	data, err := os.ReadFile(r.recorded)
	if err != nil {
		r.t.Fatalf("core was not started: %v", err)
	}
	return string(data)
}

func profile(name string) string {
	return fmt.Sprintf(`proxies:
  - {name: node-%[1]s, type: ss, server: 192.0.2.1, port: 443, cipher: aes-128-gcm, password: synthetic}
proxy-groups:
  - {name: Select, type: select, proxies: [node-%[1]s, DIRECT]}
rules:
  - DOMAIN,%[1]s.example.invalid,Select
  - MATCH,Select
`, name)
}

func subscriptionServer(t *testing.T) string {
	t.Helper()
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		_, _ = io.WriteString(w, profile(strings.TrimPrefix(req.URL.Path, "/")))
	}))
	t.Cleanup(s.Close)
	return s.URL
}

// assertProfile checks the parts of the config that decide where traffic goes.
func assertProfile(t *testing.T, config, name string) {
	t.Helper()
	var got struct {
		Groups []struct {
			Name    string   `yaml:"name"`
			Proxies []string `yaml:"proxies"`
		} `yaml:"proxy-groups"`
		Rules []string `yaml:"rules"`
	}
	if err := yaml.Unmarshal([]byte(config), &got); err != nil {
		t.Fatal(err)
	}
	var members []string
	for _, g := range got.Groups {
		if g.Name == "Select" {
			members = g.Proxies
		}
	}
	if len(members) == 0 || members[0] != "node-"+name {
		t.Errorf("Select group = %v, want node-%s first", members, name)
	}
	if want := "DOMAIN," + name + ".example.invalid,Select"; !strings.Contains(strings.Join(got.Rules, "\n"), want) {
		t.Errorf("rules %v lack %q", got.Rules, want)
	}
}

func TestPowerCycleRestoresSelectedSource(t *testing.T) {
	tests := []struct {
		name string
		want string
		// activate applies one or more sources; the last one must survive.
		activate func(r *router, first, second string)
	}{
		{"first subscription", "first", func(r *router, first, _ string) {
			r.apply(map[string]any{"type": "sub_id", "sub_id": first})
		}},
		{"second subscription", "second", func(r *router, first, second string) {
			r.apply(map[string]any{"type": "sub_id", "sub_id": first})
			r.apply(map[string]any{"type": "sub_id", "sub_id": second})
		}},
		{"uploaded file", "file", func(r *router, first, _ string) {
			r.apply(map[string]any{"type": "sub_id", "sub_id": first})
			r.apply(map[string]any{"type": "yaml", "yaml": profile("file")})
		}},
		{"subscription after a file", "second", func(r *router, _, second string) {
			r.apply(map[string]any{"type": "yaml", "yaml": profile("file")})
			r.apply(map[string]any{"type": "sub_id", "sub_id": second})
		}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			url, r := subscriptionServer(t), newRouter(t)
			tt.activate(r, r.subscribe("one", url+"/first"), r.subscribe("two", url+"/second"))
			before := r.coreConfig()
			assertProfile(t, before, tt.want)
			for cycle := 1; cycle <= 2; cycle++ {
				r.cutPower()
				r.boot()
				after := r.coreConfig()
				assertProfile(t, after, tt.want)
				if after != before {
					t.Fatalf("boot %d loaded a different config\n--- before\n%s\n--- after\n%s", cycle, before, after)
				}
			}
		})
	}
}

func TestPowerCycleRestoresPerDeviceRoutingOfSelectedSource(t *testing.T) {
	t.Parallel()
	url, r := subscriptionServer(t), newRouter(t)
	r.subscribe("one", url+"/first")
	r.apply(map[string]any{"type": "sub_id", "sub_id": r.subscribe("two", url+"/second")})
	r.call("PUT", "/config/device-groups", map[string]any{"device_groups": []map[string]any{{
		"id": "tv", "name": "TV",
		"devices":   []map[string]any{{"ip": "192.0.2.10", "prefix": 32}},
		"overrides": []map[string]any{{"original_group": "Select", "proxies": []string{"DIRECT"}}},
	}}})
	r.cutPower()
	r.boot()
	assertProfile(t, r.coreConfig(), "second")
	if !strings.Contains(r.coreConfig(), "TV - Select") {
		t.Errorf("per-device group for the selected source was lost:\n%s", r.coreConfig())
	}
}

// beta.63 wrote the subscription cache without a commit marker. Upgrading must
// restore the user's selection from that state, not ask them to choose again.
func TestPowerCycleRestoresSelectionFromBeta63Cache(t *testing.T) {
	t.Parallel()
	url, r := subscriptionServer(t), newRouter(t)
	r.subscribe("one", url+"/first")
	id := r.subscribe("two", url+"/second")
	r.apply(map[string]any{"type": "sub_id", "sub_id": id})
	r.cutPower()
	if err := os.Remove(filepath.Join(r.dataDir, "cache", id+".commit.json")); err != nil {
		t.Fatal(err)
	}
	r.boot()
	assertProfile(t, r.coreConfig(), "second")
}

// If the selection really is unreadable, say so and keep the UI up for repair;
// silently routing traffic through some other subscription is worse.
func TestPowerCycleNeverSubstitutesAnotherSource(t *testing.T) {
	t.Parallel()
	url, r := subscriptionServer(t), newRouter(t)
	r.subscribe("one", url+"/first")
	second := r.subscribe("two", url+"/second")
	r.apply(map[string]any{"type": "sub_id", "sub_id": second})
	r.cutPower()
	r.write("active_source.json", "")
	r.boot()
	if data, err := os.ReadFile(r.recorded); err == nil {
		t.Fatalf("core started without a readable selection:\n%s", data)
	}
	r.apply(map[string]any{"type": "sub_id", "sub_id": second})
	assertProfile(t, r.coreConfig(), "second")
}

// A power cut can land in the middle of any save. Every file the next boot
// depends on must be replaced whole, never truncated and rewritten in place.
// The hard link pins the old inode, which an in-place write would modify.
func TestSavesNeverTruncateStateNeededAtBoot(t *testing.T) {
	t.Parallel()
	url, r := subscriptionServer(t), newRouter(t)
	first, second := r.subscribe("one", url+"/first"), r.subscribe("two", url+"/second")
	node := map[string]any{"name": "vps", "host": "192.0.2.20", "username": "root", "kind": "external"}
	r.apply(map[string]any{"type": "yaml", "yaml": profile("file")})
	r.call("POST", "/nodes", node)
	r.call("PUT", "/cf-config", map[string]any{"cf_token": "synthetic-1"})
	r.apply(map[string]any{"type": "sub_id", "sub_id": first})

	files := []string{"config.toml", "active_source.json", "overrides.yaml", "subscriptions.toml", "nodes.json", "cf-config.json"}
	old := map[string][]byte{}
	for _, name := range files {
		data, err := os.ReadFile(filepath.Join(r.dataDir, name))
		if err != nil {
			t.Fatal(err)
		}
		old[name] = data
		if err := os.Link(filepath.Join(r.dataDir, name), filepath.Join(r.dataDir, name+".before")); err != nil {
			t.Skipf("hard links unavailable: %v", err)
		}
	}

	r.apply(map[string]any{"type": "sub_id", "sub_id": second, "sync": true})
	r.apply(map[string]any{"type": "yaml", "yaml": profile("other")})
	r.call("POST", "/nodes", node)
	r.call("PUT", "/cf-config", map[string]any{"cf_token": "synthetic-2"})

	for _, name := range files {
		pinned, err := os.ReadFile(filepath.Join(r.dataDir, name+".before"))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(pinned, old[name]) {
			t.Errorf("%s was rewritten in place; a power cut during the save would corrupt it", name)
		}
		// Guard the guard: a file that was never saved again proves nothing.
		was, err := os.Stat(filepath.Join(r.dataDir, name+".before"))
		if err != nil {
			t.Fatal(err)
		}
		now, err := os.Stat(filepath.Join(r.dataDir, name))
		if err != nil {
			t.Fatal(err)
		}
		if os.SameFile(was, now) && bytes.Equal(pinned, old[name]) {
			t.Errorf("%s was not saved during the test", name)
		}
	}
}
