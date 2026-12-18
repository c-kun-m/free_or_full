package research

import (
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

func hidden(info os.FileInfo) bool {
	data, ok := info.Sys().(*syscall.Stat_t)
	return !ok || data.Flags&unix.UF_HIDDEN != 0
}

// macOS temporary directories often live under the /var or /tmp system alias.
func systemAlias(path string) bool {
	if path != "/tmp" && path != "/var" {
		return false
	}
	target, err := os.Readlink(path)
	return err == nil && (target == "private"+path || target == "/private"+path)
}
