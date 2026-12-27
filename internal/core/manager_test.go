package core

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestHandleDeathIgnoresStaleRun(t *testing.T) {
	m := NewManager(CoreManagerConfig{MaxRestarts: 3})
	m.state = StateRunning
	m.pid = 2222
	m.runID = 2
	m.stopCh = make(chan struct{})

	m.handleDeath(errors.New("stale exit"), 1, 1111)

	if m.state != StateRunning {
		t.Fatalf("expected state to stay running, got %s", m.state)
	}
	if m.pid != 2222 {
		t.Fatalf("expected pid to stay 2222, got %d", m.pid)
	}
}

func TestHandleDeathCurrentRunMarksError(t *testing.T) {
	m := NewManager(CoreManagerConfig{MaxRestarts: 3})
	m.state = StateRunning
	m.pid = 3333
	m.runID = 4
	m.stopCh = make(chan struct{})
	close(m.stopCh)

	m.handleDeath(errors.New("current exit"), 4, 3333)

	if m.state != StateError {
		t.Fatalf("expected state error, got %s", m.state)
	}
	if m.pid != 0 {
		t.Fatalf("expected pid to reset to 0, got %d", m.pid)
	}
}

func TestStageConfigForReload_CopiesWhenOutsideHomeDir(t *testing.T) {
	homeDir := t.TempDir()
	runtimeDir := t.TempDir()
	configFile := filepath.Join(runtimeDir, "mihomo-config.yaml")
	want := []byte("dns:\n  enable: true\n")
	if err := os.WriteFile(configFile, want, 0o644); err != nil {
		t.Fatalf("write fixture config: %v", err)
	}

	got, err := stageConfigForReload(homeDir, configFile)
	if err != nil {
		t.Fatalf("stageConfigForReload: %v", err)
	}
	if filepath.Dir(got) != homeDir {
		t.Fatalf("expected staged path under %q, got %q", homeDir, got)
	}
	data, err := os.ReadFile(got)
	if err != nil {
		t.Fatalf("read staged config: %v", err)
	}
	if string(data) != string(want) {
		t.Fatalf("staged content = %q, want %q", data, want)
	}
}

func TestStageConfigForReload_NoopWhenAlreadyUnderHomeDir(t *testing.T) {
	homeDir := t.TempDir()
	configFile := filepath.Join(homeDir, "mihomo-config.yaml")
	if err := os.WriteFile(configFile, []byte("dns: {}\n"), 0o644); err != nil {
		t.Fatalf("write fixture config: %v", err)
	}

	got, err := stageConfigForReload(homeDir, configFile)
	if err != nil {
		t.Fatalf("stageConfigForReload: %v", err)
	}
	if got != configFile {
		t.Fatalf("expected no-op returning original path %q, got %q", configFile, got)
	}
}

func TestStageConfigForReload_NoopWhenHomeDirEmpty(t *testing.T) {
	configFile := filepath.Join(t.TempDir(), "mihomo-config.yaml")
	if err := os.WriteFile(configFile, []byte("dns: {}\n"), 0o644); err != nil {
		t.Fatalf("write fixture config: %v", err)
	}

	got, err := stageConfigForReload("", configFile)
	if err != nil {
		t.Fatalf("stageConfigForReload: %v", err)
	}
	if got != configFile {
		t.Fatalf("expected no-op returning original path %q, got %q", configFile, got)
	}
}

// fakeMihomo writes a stand-in binary that logs its arguments and only accepts -t
// when the -d directory holds the geodata, like the real one without internet access.
func fakeMihomo(t *testing.T, argsLog string) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "mihomo")
	script := "#!/bin/sh\necho \"$@\" >> '" + argsLog + "'\n[ -f \"$3/GeoSite.dat\" ] || { echo \"can't download GeoSite.dat: EOF\"; exit 1; }\n"
	if err := os.WriteFile(bin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return bin
}

func TestReload_ValidatesAgainstHomeDirGeodata(t *testing.T) {
	home, runtimeDir := t.TempDir(), t.TempDir()
	argsLog := filepath.Join(t.TempDir(), "args")
	configFile := filepath.Join(runtimeDir, "mihomo-config.yaml")
	for path, data := range map[string]string{filepath.Join(home, "GeoSite.dat"): "geo", configFile: "rules: []\n"} {
		if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) }))
	defer api.Close()
	port, err := strconv.Atoi(api.URL[strings.LastIndex(api.URL, ":")+1:])
	if err != nil {
		t.Fatal(err)
	}

	m := NewManager(CoreManagerConfig{Binary: fakeMihomo(t, argsLog), ConfigFile: configFile, HomeDir: home, APIPort: port})
	m.state = StateRunning
	if err := m.Reload(configFile); err != nil {
		t.Fatalf("reload failed: %v", err)
	}
	got, _ := os.ReadFile(argsLog)
	if want := "-t -d " + home + " -f " + configFile + "\n"; string(got) != want {
		t.Fatalf("mihomo called with %q, want %q", got, want)
	}
}

func TestValidateConfig_FallsBackToConfigDirWithoutHomeDir(t *testing.T) {
	argsLog := filepath.Join(t.TempDir(), "args")
	m := NewManager(CoreManagerConfig{Binary: fakeMihomo(t, argsLog)})
	if err := m.ValidateConfig("/var/run/x/c.yaml"); err == nil || !strings.Contains(err.Error(), "GeoSite.dat") {
		t.Fatalf("validation output must reach the caller, got %v", err)
	}
	if got, _ := os.ReadFile(argsLog); !strings.HasPrefix(string(got), "-t -d /var/run/x ") {
		t.Fatalf("unexpected arguments %q", got)
	}
}
