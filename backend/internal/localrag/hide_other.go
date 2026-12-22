//go:build !windows

package localrag

import "os/exec"

func hideWorker(cmd *exec.Cmd) {}
