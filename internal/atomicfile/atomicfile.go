// Package atomicfile persists state that must survive sudden power loss.
//
// Routers are routinely switched off at the wall. os.WriteFile truncates its
// target before writing, and a rename without fsync can reach flash before the
// new file's contents do (notably on the f2fs/ubifs overlays OpenWrt uses).
// Either way the next boot can find an empty file where the selected config
// source, settings or credentials used to be.
package atomicfile

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
)

// WriteFile replaces path with data so that a reader, including the next boot
// after a power cut, sees either the complete old or the complete new contents.
// When it returns nil the new contents have been flushed to storage.
// Unlike os.WriteFile, perm also applies when path already exists.
func WriteFile(path string, data []byte, perm os.FileMode) (err error) {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".tmp-"+filepath.Base(path)+"-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer func() {
		if err != nil {
			_ = os.Remove(tmp)
		}
	}()
	_, err = f.Write(data)
	if err == nil {
		err = f.Chmod(perm)
	}
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(tmp, path); err != nil {
		return err
	}
	return syncDir(dir)
}

// syncDir persists the rename itself. Some filesystems cannot fsync a
// directory; the contents are already flushed there, so that is not a failure.
func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	if err := d.Sync(); err != nil && !errors.Is(err, syscall.EINVAL) && !errors.Is(err, syscall.ENOTSUP) {
		return err
	}
	return nil
}
