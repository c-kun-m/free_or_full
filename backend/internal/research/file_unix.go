//go:build unix

package research

import (
	"os"
	"path/filepath"
	"syscall"
)

// Avoid following a replaced symlink or blocking on a substituted FIFO.
const openFlags = os.O_RDONLY | syscall.O_NOFOLLOW | syscall.O_NONBLOCK

func localDir(abs string) bool {
	for p := abs; filepath.Dir(p) != p; p = filepath.Dir(p) {
		if systemAlias(p) {
			continue
		}
		info, err := os.Lstat(p)
		if err != nil || !info.IsDir() {
			return false
		}
	}
	return true
}

func singleLink(_ *os.File, info os.FileInfo) bool {
	data, ok := info.Sys().(*syscall.Stat_t)
	return ok && data.Nlink == 1
}
