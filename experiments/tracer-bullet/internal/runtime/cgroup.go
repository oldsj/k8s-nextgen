package runtime

// Round 3: memory limits. The agent creates the sandbox's cgroup itself,
// /sys/fs/cgroup/tb/<container id>, sets memory.max and memory.swap.max=0, and
// passes it as linux.cgroupsPath. runsc then joins it and does not delete it
// when the sandbox ends, so memory.events (oom_kill) and memory.peak are still
// readable after an out-of-memory death. (A cgroup runsc creates itself is
// gone the moment `runsc run` returns.)

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

var CgroupRoot = "/sys/fs/cgroup"

const cgParent = "tb"

func cgDir(id string) string { return filepath.Join(CgroupRoot, cgParent, id) }

// CgroupPath is the value for the OCI spec's linux.cgroupsPath.
func CgroupPath(id string) string { return "/" + cgParent + "/" + id }

// CgroupParent creates /sys/fs/cgroup/tb with the memory, cpu and pids controllers enabled for children.
func CgroupParent() error {
	p := filepath.Join(CgroupRoot, cgParent)
	if err := os.MkdirAll(p, 0o755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(p, "cgroup.subtree_control"), []byte("+memory +pids +cpu"), 0o644)
}

// CgroupCreate makes the container's cgroup with its memory limit (0: none) and no swap.
func CgroupCreate(id string, limit int64) error {
	d := cgDir(id)
	os.Remove(d) // a leftover from an earlier container with this ID
	if err := os.MkdirAll(d, 0o755); err != nil {
		return err
	}
	max := "max"
	if limit > 0 {
		max = strconv.FormatInt(limit, 10)
	}
	if err := os.WriteFile(filepath.Join(d, "memory.max"), []byte(max), 0o644); err != nil {
		return fmt.Errorf("memory.max: %w", err)
	}
	// Without this the machine's swap absorbs the overflow: a 64 MiB limit
	// with swap.max=max ran 60 s and swapped 1.5 GiB without one OOM kill.
	if err := os.WriteFile(filepath.Join(d, "memory.swap.max"), []byte("0"), 0o644); err != nil {
		return fmt.Errorf("memory.swap.max: %w", err)
	}
	return nil
}

// CgroupRemove deletes the cgroup (only possible once its processes are gone).
func CgroupRemove(id string) { os.Remove(cgDir(id)) }

// Mem is a sample of the container's cgroup.
type Mem struct {
	OK      bool
	Limit   int64 // 0: no limit
	Peak    int64
	Current int64
	OOMKill int64 // memory.events oom_kill
	MaxHits int64 // memory.events max: times the limit was hit
}

func readInt(p string) int64 {
	b, err := os.ReadFile(p)
	if err != nil {
		return 0
	}
	n, _ := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64)
	return n
}

// CgroupMem reads the container's memory files.
func CgroupMem(id string) Mem {
	d := cgDir(id)
	b, err := os.ReadFile(filepath.Join(d, "memory.events"))
	if err != nil {
		return Mem{}
	}
	m := Mem{OK: true, Limit: readInt(filepath.Join(d, "memory.max")),
		Peak: readInt(filepath.Join(d, "memory.peak")), Current: readInt(filepath.Join(d, "memory.current"))}
	for _, l := range strings.Split(string(b), "\n") {
		f := strings.Fields(l)
		if len(f) != 2 {
			continue
		}
		n, _ := strconv.ParseInt(f[1], 10, 64)
		switch f[0] {
		case "oom_kill":
			m.OOMKill = n
		case "max":
			m.MaxHits = n
		}
	}
	return m
}
