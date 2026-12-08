//go:build linux

package main

// cgroup v2 by direct file writes: <root>/<tenant> carries cpu.max (the
// tenant's CPU share) and memory.max (all its workers); <root>/<tenant>/slotN
// carries memory.max for one worker, swap 0, and a pids limit. A worker is
// started directly inside its slot with clone3(CLONE_INTO_CGROUP).

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

type cgroup struct {
	dir string
	fd  int
}

func cgroupsSupported() bool {
	_, err := os.Stat("/sys/fs/cgroup/cgroup.controllers")
	return err == nil
}

func write(path, v string) error {
	return os.WriteFile(path, []byte(v), 0o644)
}

func setupCgroup(c supConfig, tenant string, i int) (*cgroup, error) {
	if err := os.MkdirAll(c.cgRoot, 0o755); err != nil {
		return nil, err
	}
	if err := write(filepath.Join(c.cgRoot, "cgroup.subtree_control"), "+memory +cpu +pids"); err != nil {
		return nil, fmt.Errorf("enable controllers at %s: %w", c.cgRoot, err)
	}
	td := filepath.Join(c.cgRoot, strings.ReplaceAll(tenant, "/", "_"))
	if err := os.MkdirAll(td, 0o755); err != nil {
		return nil, err
	}
	write(filepath.Join(td, "cpu.max"), fmt.Sprintf("%d 100000", 100000*c.tenantCPU))
	write(filepath.Join(td, "memory.max"), fmt.Sprint(int64(c.perTenant)*c.workerMem))
	write(filepath.Join(td, "memory.swap.max"), "0")
	if err := write(filepath.Join(td, "cgroup.subtree_control"), "+memory +cpu +pids"); err != nil {
		return nil, err
	}
	sd := filepath.Join(td, fmt.Sprintf("slot%d", i))
	if err := os.MkdirAll(sd, 0o755); err != nil {
		return nil, err
	}
	for f, v := range map[string]string{"memory.max": fmt.Sprint(c.workerMem), "memory.swap.max": "0", "pids.max": "64"} {
		if err := write(filepath.Join(sd, f), v); err != nil {
			return nil, fmt.Errorf("%s: %w", f, err)
		}
	}
	fd, err := syscall.Open(sd, syscall.O_DIRECTORY|syscall.O_RDONLY, 0)
	if err != nil {
		return nil, err
	}
	return &cgroup{dir: sd, fd: fd}, nil
}

func (c *cgroup) attr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{UseCgroupFD: true, CgroupFD: c.fd, Pdeathsig: syscall.SIGKILL}
}

func (c *cgroup) oomKills() int64 {
	b, err := os.ReadFile(filepath.Join(c.dir, "memory.events"))
	if err != nil {
		return 0
	}
	for _, l := range strings.Split(string(b), "\n") {
		var n int64
		if _, err := fmt.Sscanf(l, "oom_kill %d", &n); err == nil {
			return n
		}
	}
	return 0
}
