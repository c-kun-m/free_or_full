//go:build unix && !darwin

package research

import "os"

func hidden(os.FileInfo) bool { return false }
func systemAlias(string) bool { return false }
