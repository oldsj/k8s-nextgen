//go:build !linux

package main

import (
	"errors"
	"syscall"
)

type cgroup struct{}

func cgroupsSupported() bool { return false }
func setupCgroup(supConfig, string, int) (*cgroup, error) {
	return nil, errors.New("cgroups need Linux")
}
func (c *cgroup) attr() *syscall.SysProcAttr { return nil }
func (c *cgroup) oomKills() int64            { return 0 }
func (c *cgroup) anon() int64                { return 0 }
func reserveSupervisorCPU(supConfig) error   { return nil }

// rssKB: macOS reports only the peak (in bytes), which is conservative.
func rssKB() int64 {
	var ru syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &ru)
	return ru.Maxrss >> 10
}
