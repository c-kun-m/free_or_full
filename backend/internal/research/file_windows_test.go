package research

import (
	"path/filepath"
	"testing"

	"golang.org/x/sys/windows"
)

func TestWindowsHiddenAttribute(t *testing.T) {
	dir := t.TempDir()
	put(t, dir, "notes.md", "seedling")
	name, err := windows.UTF16PtrFromString(filepath.Join(dir, "notes.md"))
	if err != nil {
		t.Fatal(err)
	}
	if err := windows.SetFileAttributes(name, windows.FILE_ATTRIBUTE_HIDDEN); err != nil {
		t.Fatal(err)
	}
	if hits := lookup(t, library(t, dir), "seedling"); len(hits) > 0 {
		t.Fatal(hits)
	}
	if localDir(`\\server\share\public`) {
		t.Fatal("network path accepted")
	}
}
