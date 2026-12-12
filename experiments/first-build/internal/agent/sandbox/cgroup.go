//go:build linux

package sandbox

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
)

// CgroupRoot is the cgroup v2 mount.
var CgroupRoot = "/sys/fs/cgroup"

// CgroupParent holds one cgroup per execution, directly or under its tenant's group.
const CgroupParent = "nextgen"

// The tenants' groups (plans/two-tenants.md, N2, decision 13). From node protocol 14 an
// execution's cgroup sits under a group for its tenant's first level below the root: tenant
// a's, and those of a's tenants, under "tenant-a"; the root's own under "root". The cpu
// controller is on in nextgen for its children and each group has the same cpu.weight, so
// under contention each such tenant gets an equal share of the node's CPU however many
// instances it runs, and with none nothing is held back. runsc, given an execution's
// cgroupsPath, turns on every controller in each cgroup above the execution's (observed on
// release-20261130.0), so inside a group too the cpu controller is on and its executions share
// the group's part equally, one default weight each, as executions shared the whole node
// before. Below protocol 14 the layout is the one before: each execution's cgroup directly
// under nextgen; the agent turns no cpu controller on, and runsc does as above. No execution
// identity is a group's name: an identity is hexadecimal digits and hyphens.
const (
	RootGroup   = "root"
	GroupPrefix = "tenant-"
	groupWeight = "100"
)

// groupMu orders the making and removing of groups in this process, so that an execution's
// cgroup is never made in a group another execution's cleanup is removing.
var groupMu sync.Mutex

// Group is the group of an execution whose tenant path below the root is tenant: "" when
// tenants is false (a session below protocol 14: the layout before), RootGroup for the
// root's, else GroupPrefix and the path's first name.
func Group(tenant []string, tenants bool) string {
	switch {
	case !tenants:
		return ""
	case len(tenant) == 0:
		return RootGroup
	}
	return GroupPrefix + tenant[0]
}

func isGroup(name string) bool {
	return name == RootGroup || strings.HasPrefix(name, GroupPrefix)
}

// CgroupPath is the spec's linux.cgroupsPath for an execution in the layout before protocol 14.
func CgroupPath(id string) string { return CgroupPathIn("", id) }

// CgroupPathIn is the spec's linux.cgroupsPath for an execution in group ("" for none).
func CgroupPathIn(group, id string) string {
	if group == "" {
		return "/" + CgroupParent + "/" + id
	}
	return "/" + CgroupParent + "/" + group + "/" + id
}

// dirs is each execution's cgroup directory as this process last made or found it, so the
// reads every 200 ms do not search the groups.
var dirs sync.Map

// cgDir is the execution's cgroup directory: directly under nextgen, or under a group.
func cgDir(id string) string {
	if d, ok := dirs.Load(id); ok {
		return d.(string)
	}
	p := filepath.Join(CgroupRoot, CgroupParent)
	d := filepath.Join(p, id)
	if _, err := os.Stat(d); err == nil {
		dirs.Store(id, d)
		return d
	}
	for _, g := range Groups() {
		if _, err := os.Stat(filepath.Join(p, g, id)); err == nil {
			dirs.Store(id, filepath.Join(p, g, id))
			return filepath.Join(p, g, id)
		}
	}
	return d
}

// EnsureParent makes /sys/fs/cgroup/nextgen with the memory and pids
// controllers enabled for its children.
func EnsureParent() error {
	p := filepath.Join(CgroupRoot, CgroupParent)
	if err := os.MkdirAll(p, 0o755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(p, "cgroup.subtree_control"), []byte("+memory +pids"), 0o644)
}

// ensureGroup makes the group under nextgen with memory and pids on for its executions, turns
// the cpu controller on in nextgen for its children and gives the group the equal weight. A
// node whose root cgroup does not hand down the cpu controller gets the group without it: the
// execution still runs, and CPUShared says the share is not held. The caller holds groupMu.
func ensureGroup(group string) error {
	p := filepath.Join(CgroupRoot, CgroupParent)
	d := filepath.Join(p, group)
	if err := os.Mkdir(d, 0o755); err != nil && !os.IsExist(err) {
		return err
	}
	if err := os.WriteFile(filepath.Join(d, "cgroup.subtree_control"), []byte("+memory +pids"), 0o644); err != nil {
		return fmt.Errorf("group %s: cgroup.subtree_control: %w", group, err)
	}
	if os.WriteFile(filepath.Join(p, "cgroup.subtree_control"), []byte("+cpu"), 0o644) == nil {
		if err := os.WriteFile(filepath.Join(d, "cpu.weight"), []byte(groupWeight), 0o644); err != nil {
			return fmt.Errorf("group %s: cpu.weight: %w", group, err)
		}
	}
	return nil
}

// CPUShared says whether the cpu controller is on for nextgen's children, so that the groups'
// weights hold, and if not, why.
func CPUShared() (bool, string) {
	b, err := os.ReadFile(filepath.Join(CgroupRoot, CgroupParent, "cgroup.subtree_control"))
	if err != nil {
		return false, err.Error()
	}
	if slices.Contains(strings.Fields(string(b)), "cpu") {
		return true, ""
	}
	root, _ := os.ReadFile(filepath.Join(CgroupRoot, "cgroup.subtree_control"))
	return false, fmt.Sprintf("the cpu controller is not on in %s/cgroup.subtree_control (%q); the root cgroup hands down %q",
		filepath.Join(CgroupRoot, CgroupParent), strings.TrimSpace(string(b)), strings.TrimSpace(string(root)))
}

// CreateCgroup makes the execution's cgroup in the layout before protocol 14.
func CreateCgroup(id string, memory int64) error { return CreateCgroupIn("", id, memory) }

// CreateCgroupIn makes the execution's cgroup, under group ("" for none, which makes no
// group): memory.max is the declared size, swap is off, and group kill is off so that a
// child's kill does not take the whole sandbox. The agent makes it so that runsc joins it
// and does not delete it: oom_kill and the peak stay readable after the end.
func CreateCgroupIn(group, id string, memory int64) error {
	groupMu.Lock()
	defer groupMu.Unlock()
	d := filepath.Join(CgroupRoot, CgroupParent, id)
	if group != "" {
		if err := ensureGroup(group); err != nil {
			return err
		}
		d = filepath.Join(CgroupRoot, CgroupParent, group, id)
	}
	os.Remove(d)
	dirs.Delete(id)
	if err := os.Mkdir(d, 0o755); err != nil {
		return err
	}
	dirs.Store(id, d)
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

// RemoveCgroup removes the execution's cgroup; it fails while processes remain. Its group
// goes with it when no other execution is left in it.
func RemoveCgroup(id string) error {
	groupMu.Lock()
	defer groupMu.Unlock()
	d := cgDir(id)
	if err := os.Remove(d); err != nil {
		if os.IsNotExist(err) {
			dirs.Delete(id)
		}
		return err
	}
	dirs.Delete(id)
	if g := filepath.Dir(d); isGroup(filepath.Base(g)) && filepath.Dir(g) == filepath.Join(CgroupRoot, CgroupParent) {
		os.Remove(g) // fails while another execution is in it
	}
	return nil
}

// Cgroups lists the execution cgroups on the machine, in groups and not, for orphan removal.
func Cgroups() []string {
	p := filepath.Join(CgroupRoot, CgroupParent)
	ents, _ := os.ReadDir(p)
	var out []string
	for _, e := range ents {
		if !e.IsDir() {
			continue
		}
		if !isGroup(e.Name()) {
			out = append(out, e.Name())
			continue
		}
		in, _ := os.ReadDir(filepath.Join(p, e.Name()))
		for _, x := range in {
			if x.IsDir() {
				out = append(out, x.Name())
			}
		}
	}
	return out
}

// Groups lists the tenants' groups on the machine.
func Groups() []string {
	ents, _ := os.ReadDir(filepath.Join(CgroupRoot, CgroupParent))
	var out []string
	for _, e := range ents {
		if e.IsDir() && isGroup(e.Name()) {
			out = append(out, e.Name())
		}
	}
	return out
}

// RemoveGroup removes a group; it fails while an execution's cgroup is in it.
func RemoveGroup(group string) error {
	groupMu.Lock()
	defer groupMu.Unlock()
	return os.Remove(filepath.Join(CgroupRoot, CgroupParent, group))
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
