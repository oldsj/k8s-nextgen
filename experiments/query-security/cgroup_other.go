//go:build !linux

package main

import (
	"errors"
	"syscall"
)

type cgroup struct{}

func cgroupsSupported() bool                                  { return false }
func setupCgroup(supConfig, string, int) (*cgroup, error)     { return nil, errors.New("cgroups need Linux") }
func (c *cgroup) attr() *syscall.SysProcAttr                  { return nil }
func (c *cgroup) oomKills() int64                             { return 0 }
