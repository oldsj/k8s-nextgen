//go:build linux

package restic

import "syscall"

// sysProcAttr makes the kernel kill restic when the thread that started it ends: a killed agent
// leaves no restic working in a snapshot or a half-made volume (plans/lose-the-machine.md, "Build
// log: L3", and L5). The agent's cleanup at start is the second guard.
func sysProcAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
}
