//go:build linux

package authoring

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

// cgroupParent holds one cgroup for each evaluation. It is not under /sys/fs/cgroup/nextgen/,
// where an agent removes what it does not know as an orphan.
const cgroupParent = "/sys/fs/cgroup/nextgen-eval"

// cgroup is the cgroup of one evaluation, with decision 8's limits for the child as a whole:
// memory.max, memory.swap.max 0, memory.oom.group and pids.max. The child starts inside it, and
// the tool ends it at the deadline with cgroup.kill.
type cgroup struct {
	path string
	fd   int
}

var cgroupSeq atomic.Int64

// newCgroup makes the evaluation's cgroup, or returns nil when this machine has no cgroup v2
// the tool may write, with the memory and pids controllers: the limits are then approximate.
func newCgroup(lim Limits) *cgroup {
	if _, err := os.Stat("/sys/fs/cgroup/cgroup.controllers"); err != nil {
		return nil
	}
	if err := os.Mkdir(cgroupParent, 0o755); err != nil && !errors.Is(err, fs.ErrExist) {
		return nil
	}
	ctrl, err := os.ReadFile(cgroupParent + "/cgroup.controllers")
	if err != nil || !hasWords(string(ctrl), "memory", "pids") {
		return nil
	}
	if sub, err := os.ReadFile(cgroupParent + "/cgroup.subtree_control"); err != nil || !hasWords(string(sub), "memory", "pids") {
		if os.WriteFile(cgroupParent+"/cgroup.subtree_control", []byte("+memory +pids"), 0) != nil {
			return nil
		}
	}
	sweep()
	p := filepath.Join(cgroupParent, fmt.Sprintf("eval-%d-%d", os.Getpid(), cgroupSeq.Add(1)))
	if os.Mkdir(p, 0o755) != nil {
		return nil
	}
	c := &cgroup{path: p, fd: -1}
	for _, w := range []struct {
		file, value string
		optional    bool
	}{
		{"memory.max", strconv.FormatInt(lim.Memory, 10), false},
		{"memory.swap.max", "0", true}, // absent when the kernel keeps no swap account
		{"memory.oom.group", "1", false},
		{"pids.max", strconv.Itoa(Tasks), false},
	} {
		err := os.WriteFile(filepath.Join(p, w.file), []byte(w.value), 0)
		if err != nil && !(w.optional && errors.Is(err, fs.ErrNotExist)) {
			c.remove()
			return nil
		}
	}
	fd, err := syscall.Open(p, syscall.O_DIRECTORY|syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
	if err != nil {
		c.remove()
		return nil
	}
	c.fd = fd
	return c
}

func hasWords(s string, words ...string) bool {
	have := map[string]bool{}
	for _, w := range strings.Fields(s) {
		have[w] = true
	}
	for _, w := range words {
		if !have[w] {
			return false
		}
	}
	return true
}

// attach starts the child inside the cgroup, from the clone: it never runs outside it.
func (c *cgroup) attach(a *syscall.SysProcAttr) {
	if c == nil {
		return
	}
	a.UseCgroupFD = true
	a.CgroupFD = c.fd
}

// kill ends every process in the cgroup.
func (c *cgroup) kill() error {
	if c == nil {
		return errNoCgroup
	}
	return os.WriteFile(filepath.Join(c.path, "cgroup.kill"), []byte("1"), 0)
}

// oomKills is memory.events' oom_kill: processes the kernel killed at memory.max.
func (c *cgroup) oomKills() int64 {
	if c == nil {
		return 0
	}
	return eventCount(filepath.Join(c.path, "memory.events"), "oom_kill")
}

// peak is memory.peak, or 0 where the kernel does not keep it.
func (c *cgroup) peak() int64 {
	if c == nil {
		return 0
	}
	b, err := os.ReadFile(filepath.Join(c.path, "memory.peak"))
	if err != nil {
		return 0
	}
	n, _ := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64)
	return n
}

func eventCount(path, key string) int64 {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	for _, l := range strings.Split(string(b), "\n") {
		if f := strings.Fields(l); len(f) == 2 && f[0] == key {
			n, _ := strconv.ParseInt(f[1], 10, 64)
			return n
		}
	}
	return 0
}

// remove removes the cgroup once its processes are gone.
func (c *cgroup) remove() {
	if c == nil {
		return
	}
	if c.fd >= 0 {
		syscall.Close(c.fd)
		c.fd = -1
	}
	rmdirWhenEmpty(c.path)
}

func (c *cgroup) name() string {
	if c == nil {
		return ""
	}
	return c.path
}

// rmdirWhenEmpty removes a cgroup, waiting up to a second for its last process to be gone.
func rmdirWhenEmpty(p string) {
	for i := 0; i < 100; i++ {
		err := syscall.Rmdir(p)
		if err == nil || errors.Is(err, syscall.ENOENT) || !errors.Is(err, syscall.EBUSY) {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
}

var evalName = regexp.MustCompile(`^eval-([0-9]+)-[0-9]+$`)

// sweep removes the cgroups of tools that are gone: a tool killed with SIGKILL cannot remove
// its own. Any process left in one is ended first. A cgroup of a tool still running is left.
func sweep() {
	es, err := os.ReadDir(cgroupParent)
	if err != nil {
		return
	}
	for _, e := range es {
		m := evalName.FindStringSubmatch(e.Name())
		if !e.IsDir() || m == nil {
			continue
		}
		pid, _ := strconv.Atoi(m[1])
		if pid == os.Getpid() || syscall.Kill(pid, 0) != syscall.ESRCH {
			continue
		}
		p := filepath.Join(cgroupParent, e.Name())
		os.WriteFile(filepath.Join(p, "cgroup.kill"), []byte("1"), 0)
		rmdirWhenEmpty(p)
	}
}
