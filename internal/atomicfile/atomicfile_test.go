package atomicfile

import (
	"os"
	"path/filepath"
	"testing"
)

func TestWriteFileReplacesWithoutTouchingOldContents(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "state.json")
	if err := os.WriteFile(path, []byte("old"), 0o644); err != nil {
		t.Fatal(err)
	}
	// The link keeps the original inode reachable: an in-place truncate+write,
	// which power loss can leave empty, would change it.
	before := filepath.Join(dir, "before")
	if err := os.Link(path, before); err != nil {
		t.Skipf("hard links unavailable: %v", err)
	}
	if err := WriteFile(path, []byte("new"), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{path: "new", before: "old"} {
		if got, err := os.ReadFile(name); err != nil || string(got) != want {
			t.Errorf("%s = %q, %v; want %q", filepath.Base(name), got, err, want)
		}
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Errorf("mode = %v, want 0600", info.Mode().Perm())
	}
	assertEntries(t, dir, 2)
}

func TestWriteFileFailureLeavesTargetAndNoTempFile(t *testing.T) {
	dir := t.TempDir()
	// Renaming a file over a non-empty directory fails after the temp file has
	// been written, exercising the cleanup path even when running as root.
	target := filepath.Join(dir, "target")
	if err := os.MkdirAll(filepath.Join(target, "child"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := WriteFile(target, []byte("new"), 0o600); err == nil {
		t.Fatal("expected an error")
	}
	if _, err := os.Stat(filepath.Join(target, "child")); err != nil {
		t.Errorf("target changed: %v", err)
	}
	assertEntries(t, dir, 1)
}

func TestWriteFileMissingDirectory(t *testing.T) {
	if err := WriteFile(filepath.Join(t.TempDir(), "missing", "f"), nil, 0o600); !os.IsNotExist(err) {
		t.Fatalf("err = %v, want not-exist", err)
	}
}

func assertEntries(t *testing.T, dir string, want int) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != want {
		t.Errorf("directory has %d entries, want %d (leftover temp file?): %v", len(entries), want, entries)
	}
}
