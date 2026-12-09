//go:build linux

package sandbox

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// CgroupRoot is the cgroup v2 mount.
var CgroupRoot = "/sys/fs/cgroup"

// CgroupParent holds one cgroup per execution.
const CgroupParent = "nextgen"

// CgroupPath is the spec's linux.cgroupsPath for an execution.
func CgroupPath(id string) string { return "/" + CgroupParent + "/" + id }

func cgDir(id string) string { return filepath.Join(CgroupRoot, CgroupParent, id) }

// EnsureParent makes /sys/fs/cgroup/nextgen with the memory and pids
// controllers enabled for its children.
func EnsureParent() error {
	p := filepath.Join(CgroupRoot, CgroupParent)
	if err := os.MkdirAll(p, 0o755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(p, "cgroup.subtree_control"), []byte("+memory +pids"), 0o644)
}

// CreateCgroup makes the execution's cgroup: memory.max is the declared
// size, swap is off, and group kill is off so that a child's kill does not
// take the whole sandbox. The agent makes it so that runsc joins it and does
// not delete it: oom_kill and the peak stay readable after the end.
func CreateCgroup(id string, memory int64) error {
	d := cgDir(id)
	os.Remove(d)
	if err := os.Mkdir(d, 0o755); err != nil {
		return err
	}
	for _, kv := range [][2]string{
		{"memory.max", strconv.FormatInt(memory, 10)},
		{"memory.swap.max", "0"},
		{"memory.oom.group", "0"},
	} {
		if err := os.WriteFile(filepath.Join(d, kv[0]), []byte(kv[1]), 0o644); err != nil {
			return fmt.Errorf("%s: %w", kv[0], err)
		}
	}
	return nil
}

// RemoveCgroup removes the cgroup; it fails while processes remain.
func RemoveCgroup(id string) error { return os.Remove(cgDir(id)) }

// Cgroups lists the execution cgroups on the machine, for orphan removal.
func Cgroups() []string {
	ents, _ := os.ReadDir(filepath.Join(CgroupRoot, CgroupParent))
	var out []string
	for _, e := range ents {
		if e.IsDir() {
			out = append(out, e.Name())
		}
	}
	return out
}

// Mem is one reading of an execution's cgroup.
type Mem struct {
	OK      bool
	Max     int64
	Swap    int64 // memory.swap.max; -1 is "max"
	Current int64
	Peak    int64
	OOMKill int64
	Stat    map[string]int64 // memory.stat
}

// ReadMem reads the cgroup's memory files.
func ReadMem(id string) Mem {
	d := cgDir(id)
	ev, err := os.ReadFile(filepath.Join(d, "memory.events"))
	if err != nil {
		return Mem{}
	}
	m := Mem{OK: true, Max: readInt(d, "memory.max"), Swap: readInt(d, "memory.swap.max"),
		Current: readInt(d, "memory.current"), Peak: readInt(d, "memory.peak"), Stat: map[string]int64{}}
	m.OOMKill = kv(string(ev))["oom_kill"]
	if b, err := os.ReadFile(filepath.Join(d, "memory.stat")); err == nil {
		m.Stat = kv(string(b))
	}
	return m
}

func kv(s string) map[string]int64 {
	out := map[string]int64{}
	for _, l := range strings.Split(s, "\n") {
		f := strings.Fields(l)
		if len(f) == 2 {
			n, _ := strconv.ParseInt(f[1], 10, 64)
			out[f[0]] = n
		}
	}
	return out
}

func readInt(dir, name string) int64 {
	b, err := os.ReadFile(filepath.Join(dir, name))
	if err != nil {
		return 0
	}
	s := strings.TrimSpace(string(b))
	if s == "max" {
		return -1
	}
	n, _ := strconv.ParseInt(s, 10, 64)
	return n
}
