//go:build linux

package main

import (
	"fmt"
	"os"

	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
	"github.com/oldsj/k8s-nextgen/internal/release"
)

// runSupervise is the per-execution supervisor the agent starts, detached.
func runSupervise(args []string) int {
	wait := false
	if len(args) > 0 && args[0] == "--wait" {
		wait, args = true, args[1:]
	}
	if len(args) != 1 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+superviseUsage)
		return exitError
	}
	var err error
	if wait {
		err = sandbox.SuperviseWait(args[0], release.LogRotate)
	} else {
		err = sandbox.Supervise(args[0], release.LogRotate)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "supervise:", err)
		return exitError
	}
	return exitOK
}
