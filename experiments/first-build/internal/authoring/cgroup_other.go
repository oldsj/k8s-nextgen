//go:build !linux

package authoring

import "syscall"

// cgroup is a cgroup for one evaluation. Only Linux has one; elsewhere the tool's deadline and
// the child's own watchdog hold the child's limits, approximately, and the refusal says so.
type cgroup struct{}

func newCgroup(Limits) *cgroup              { return nil }
func (*cgroup) attach(*syscall.SysProcAttr) {}
func (*cgroup) kill() error                 { return errNoCgroup }
func (*cgroup) oomKills() int64             { return 0 }
func (*cgroup) peak() int64                 { return 0 }
func (*cgroup) remove()                     {}
func (*cgroup) name() string                { return "" }
