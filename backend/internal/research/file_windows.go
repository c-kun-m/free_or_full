package research

import (
	"os"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/windows"
)

const openFlags = os.O_RDONLY

// Avoid UNC paths, mapped shares, and junctions in the configured path.
func localDir(abs string) bool {
	volume := filepath.VolumeName(abs)
	if len(volume) != 2 || volume[1] != ':' {
		return false
	}
	name, err := windows.UTF16PtrFromString(volume + `\`)
	if err != nil {
		return false
	}
	switch windows.GetDriveType(name) {
	case windows.DRIVE_FIXED, windows.DRIVE_REMOVABLE, windows.DRIVE_RAMDISK:
	default:
		return false
	}
	for p := abs; filepath.Dir(p) != p; p = filepath.Dir(p) {
		path, err := windows.UTF16PtrFromString(p)
		if err != nil {
			return false
		}
		flags, err := windows.GetFileAttributes(path)
		if err != nil || flags&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
			return false
		}
	}
	return true
}

func hidden(info os.FileInfo) bool {
	data, ok := info.Sys().(*syscall.Win32FileAttributeData)
	const forbidden = windows.FILE_ATTRIBUTE_HIDDEN | windows.FILE_ATTRIBUTE_SYSTEM |
		windows.FILE_ATTRIBUTE_REPARSE_POINT | windows.FILE_ATTRIBUTE_OFFLINE |
		windows.FILE_ATTRIBUTE_RECALL_ON_OPEN | windows.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS
	return !ok || data.FileAttributes&forbidden != 0
}

func singleLink(f *os.File, _ os.FileInfo) bool {
	var data windows.ByHandleFileInformation
	return windows.GetFileInformationByHandle(windows.Handle(f.Fd()), &data) == nil && data.NumberOfLinks == 1
}
