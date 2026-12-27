package api

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"github.com/wujun4code/clashforge/internal/cage"
)

type cagePutResult struct {
	Reloaded  bool   `json:"core_reloaded"`
	Restarted bool   `json:"core_restarted"`
	Warning   string `json:"warning"`
}

func putCageDevices(t *testing.T, deps Dependencies, devices string) cagePutResult {
	t.Helper()
	w := callLifecycle(t, handlePutCageDevices(deps), `{"devices":[`+devices+`]}`)
	var resp struct {
		Data cagePutResult `json:"data"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil || w.Code != http.StatusOK {
		t.Fatalf("status=%d err=%v body=%s", w.Code, err, w.Body.String())
	}
	return resp.Data
}

// One PUT must be enough: listener changes restart the core, other changes hot-reload it,
// and an invalid config leaves the running core alone.
func TestPutCageDevices_AppliesToRunningCoreInOneCall(t *testing.T) {
	mockLifecycleCommands(t)
	deps := lifecycleDeps(t)
	deps.CageManager = cage.NewManager(cage.ManagerOptions{Config: deps.Config, CoreReady: func() bool { return false }})
	t.Cleanup(func() { _ = deps.CageManager.Stop() })

	// The stand-in core sleeps when started and, for -t, fails on demand.
	reject := filepath.Join(t.TempDir(), "reject")
	script := "#!/bin/sh\nif [ \"$1\" = -t ]; then [ ! -e '" + reject + "' ] || { echo bad config; exit 1; }; exit 0; fi\nexec /bin/sleep 60\n"
	if err := os.WriteFile(deps.Config.Core.Binary, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPut {
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	t.Cleanup(api.Close)
	deps.Core = coreOnPort(t, deps, api.URL)

	if _, err := generateMihomoConfig(deps); err != nil {
		t.Fatal(err)
	}
	if err := deps.Core.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	pid := func() int { return deps.Core.Status().PID }

	const vm1 = `{"id":"vm1","name":"agent","ip":"192.168.1.50","mac":"52:54:00:11:22:33","locked_proxy":"DIRECT-TEST","enabled":true}`
	const vm2 = `{"id":"vm2","name":"agent2","ip":"192.168.1.51","mac":"52:54:00:11:22:34","locked_proxy":"DIRECT-TEST","enabled":true}`

	before := pid()
	if r := putCageDevices(t, deps, vm1); !r.Restarted || r.Reloaded || r.Warning != "" || pid() == before {
		t.Fatalf("new listener must restart the core without warnings: %+v", r)
	}

	// The stand-in core binds nothing, so play the part of its listener.
	ln, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(deps.CageManager.ListDevices()[0].ListenerPort)))
	if err != nil {
		t.Skipf("Cage listener port is taken on this machine: %v", err)
	}
	defer ln.Close()
	before = pid()
	moved := strings.Replace(vm1, "192.168.1.50", "192.168.1.60", 1)
	if r := putCageDevices(t, deps, moved); r.Restarted || !r.Reloaded || r.Warning != "" || pid() != before {
		t.Fatalf("unchanged listeners must hot-reload: %+v", r)
	}

	if err := os.WriteFile(reject, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if r := putCageDevices(t, deps, moved+","+vm2); r.Restarted || !strings.Contains(r.Warning, "bad config") || pid() != before {
		t.Fatalf("an invalid config must not take down the running core: %+v", r)
	}

	// The rejected save left the new listeners on disk only; saving again must bind them.
	if err := os.Remove(reject); err != nil {
		t.Fatal(err)
	}
	if r := putCageDevices(t, deps, moved+","+vm2); !r.Restarted || r.Warning != "" || pid() == before {
		t.Fatalf("listeners missing from the running core must trigger a restart: %+v", r)
	}
}

func TestReadConfigListeners_IgnoresOrder(t *testing.T) {
	read := func(yaml string) map[string]map[string]any {
		path := filepath.Join(t.TempDir(), "c.yaml")
		if err := os.WriteFile(path, []byte(yaml), 0o600); err != nil {
			t.Fatal(err)
		}
		return readConfigListeners(path)
	}
	base := read("listeners:\n- {name: a, port: 1}\n- {name: b, port: 2}\n")
	if !reflect.DeepEqual(base, read("listeners:\n- {name: b, port: 2}\n- {name: a, port: 1}\n")) {
		t.Fatal("reordering devices must not look like a listener change")
	}
	if reflect.DeepEqual(base, read("listeners:\n- {name: a, port: 1}\n- {name: b, port: 3}\n")) {
		t.Fatal("a port change must be detected")
	}
}
