//go:build !linux

package restic

import "syscall"

// sysProcAttr is nothing off Linux: there is no parent-death signal.
func sysProcAttr() *syscall.SysProcAttr { return nil }
