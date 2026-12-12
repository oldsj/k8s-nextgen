// Package state is the node agent's own state directory (plans/stage4.md,
// "Names and the state directory"): a format file, the machine ID, a lock,
// the node-local IPv4 allocations, and one small JSON record per execution.
// Every write is by rename, with fsync of the file and of its directory.
// Times that must survive an agent restart are on the boot clock.
package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Format is the newest directory format this binary understands. An agent
// refuses a directory whose format is above its own.
const Format = 1

// Phases of an execution's record.
const (
	Preparing = "preparing" // the kernel may hold parts of it; no container was started
	Started   = "started"   // the supervisor was started; never started again
	Ended     = "ended"     // the exit was read and the machine cleaned up
)

// ErrOtherMachine is returned when the directory was made on another machine.
var ErrOtherMachine = errors.New("state directory was made on another machine")

// Dir is an open, locked state directory.
type Dir struct {
	Path string
	lock *os.File
}

// ExecID is an execution's ID: the instance, then the generation padded to
// ten digits, so that no ID is a prefix of another (runsc matches by prefix).
func ExecID(instance string, generation uint64) string {
	return fmt.Sprintf("%s-%010d", instance, generation)
}

// Open makes or opens the directory, takes its lock without waiting, checks
// its format and the machine it was made on. machineID "" reads /etc/machine-id.
func Open(path, machineID string) (*Dir, error) {
	if err := os.MkdirAll(filepath.Join(path, "exec"), 0o700); err != nil {
		return nil, err
	}
	lf, err := os.OpenFile(filepath.Join(path, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lf.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lf.Close()
		return nil, fmt.Errorf("%s is locked by another process: %w", path, err)
	}
	d := &Dir{Path: path, lock: lf}
	if err := d.checkFormat(); err != nil {
		d.Close()
		return nil, err
	}
	if machineID == "" {
		if machineID, err = MachineID(); err != nil {
			d.Close()
			return nil, err
		}
	}
	mp := filepath.Join(path, "machine")
	b, err := os.ReadFile(mp)
	switch {
	case errors.Is(err, os.ErrNotExist):
		if err := WriteFile(mp, []byte(machineID+"\n"), 0o600); err != nil {
			d.Close()
			return nil, err
		}
	case err != nil:
		d.Close()
		return nil, err
	case strings.TrimSpace(string(b)) != machineID:
		d.Close()
		return nil, fmt.Errorf("%w: made on %s, this is %s", ErrOtherMachine, strings.TrimSpace(string(b)), machineID)
	}
	return d, nil
}

func (d *Dir) checkFormat() error {
	p := filepath.Join(d.Path, "format")
	b, err := os.ReadFile(p)
	if errors.Is(err, os.ErrNotExist) {
		return WriteFile(p, []byte(strconv.Itoa(Format)+"\n"), 0o600)
	}
	if err != nil {
		return err
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil {
		return fmt.Errorf("format file: %w", err)
	}
	if n > Format {
		return fmt.Errorf("state directory has format %d; this agent reads up to %d", n, Format)
	}
	return nil
}

// Close releases the lock.
func (d *Dir) Close() {
	if d.lock != nil {
		d.lock.Close()
		d.lock = nil
	}
}

// MachineID is /etc/machine-id.
func MachineID() (string, error) {
	b, err := os.ReadFile("/etc/machine-id")
	if err != nil {
		return "", fmt.Errorf("machine ID: %w", err)
	}
	return strings.TrimSpace(string(b)), nil
}

// Record is what the agent knows about one execution.
type Record struct {
	ID         string   `json:"id"`
	Instance   string   `json:"instance"`
	Generation uint64   `json:"generation"`
	Phase      string   `json:"phase"`
	Image      string   `json:"image"`
	Digest     string   `json:"image_digest,omitempty"`
	Args       []string `json:"args,omitempty"`
	Env        []string `json:"env,omitempty"`
	Memory     int64    `json:"memory_bytes"`
	Ports      []int    `json:"ports,omitempty"`

	Address string `json:"address,omitempty"` // the instance's IPv6 /128
	IPv4    string `json:"ipv4,omitempty"`
	NetNS   string `json:"netns,omitempty"`
	Veth    string `json:"veth,omitempty"`
	Cgroup  string `json:"cgroup,omitempty"` // linux.cgroupsPath
	Bundle  string `json:"bundle"`
	// Spec, when set, is the directory runsc is given as its bundle in place of Bundle: a
	// directory in the agent's ramfs whose config.json carries secret values in its
	// environment and names Bundle's rootfs by an absolute path.
	Spec string `json:"spec,omitempty"`

	Runsc     string   `json:"runsc"`
	RunscRoot string   `json:"runsc_root"`
	RunscArgs []string `json:"runsc_args,omitempty"` // global flags for `runsc run`

	SupervisorPID   int    `json:"supervisor_pid,omitempty"`
	SupervisorStart uint64 `json:"supervisor_start,omitempty"` // /proc/PID/stat field 22

	CreatedBoot int64 `json:"created_boot_ns"`
	StartedBoot int64 `json:"started_boot_ns,omitempty"`
	// Assignment is the agent's whole assignment for this execution, kept as the agent
	// received it, so that adoption can report and reconcile it.
	Assignment json.RawMessage `json:"assignment,omitempty"`
	// Files notes each declared file (plans/home-cluster.md, 1.2) without its content, which is
	// in the execution's files directory while it runs and is removed at its cleanup.
	Files []FileNote `json:"files,omitempty"`

	EverReady  bool  `json:"ever_ready,omitempty"`
	MaxReadyMs int64 `json:"max_ready_for_ms,omitempty"`
}

// FileNote is one declared file of an execution: its path, size and SHA-256 (hex).
type FileNote struct {
	Path   string `json:"path"`
	Bytes  int    `json:"bytes"`
	SHA256 string `json:"sha256"`
}

// Exit is what a supervisor writes when its execution ends.
type Exit struct {
	Code       int       `json:"code"`
	Signal     int       `json:"signal,omitempty"` // inferred from code 128+n: runsc folds the signal into the code
	OOMKill    int64     `json:"oom_kill"`
	Peak       int64     `json:"memory_peak"`
	EndBoot    int64     `json:"end_boot_ns"`
	EndWall    time.Time `json:"end"`
	LostStatus bool      `json:"lost_status,omitempty"`
	Error      string    `json:"error,omitempty"`
	// StartError is runsc's own error when the sandbox did not start: runsc then exits
	// 128 and writes "running container: ..." to the log.
	StartError string `json:"start_error,omitempty"`
}

// ExecDir is DIR/exec/ID.
func (d *Dir) ExecDir(id string) string { return filepath.Join(d.Path, "exec", id) }

// WriteRecord writes DIR/exec/ID/record.json.
func (d *Dir) WriteRecord(r *Record) error {
	if err := os.MkdirAll(d.ExecDir(r.ID), 0o700); err != nil {
		return err
	}
	return WriteJSON(filepath.Join(d.ExecDir(r.ID), "record.json"), r)
}

// ReadRecord reads one execution's record from its directory.
func ReadRecord(execDir string) (*Record, error) {
	var r Record
	if err := readJSON(filepath.Join(execDir, "record.json"), &r); err != nil {
		return nil, err
	}
	return &r, nil
}

// Records reads every record, sorted by ID.
func (d *Dir) Records() ([]*Record, error) {
	ents, err := os.ReadDir(filepath.Join(d.Path, "exec"))
	if err != nil {
		return nil, err
	}
	var out []*Record
	for _, e := range ents {
		if !e.IsDir() {
			continue
		}
		r, err := ReadRecord(d.ExecDir(e.Name()))
		if err != nil {
			continue // a directory with no record: a crash before the first write
		}
		out = append(out, r)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out, nil
}

// WriteExit writes DIR/exec/ID/exit.json.
func WriteExit(execDir string, e *Exit) error {
	return WriteJSON(filepath.Join(execDir, "exit.json"), e)
}

// ReadExit reads exit.json; nil when it does not exist.
func ReadExit(execDir string) (*Exit, error) {
	var e Exit
	err := readJSON(filepath.Join(execDir, "exit.json"), &e)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &e, nil
}

var allocMu sync.Mutex

// AllocIPv4 returns the instance's node-local IPv4 from pool, kept in
// DIR/ipv4.json across generations. The pool's first host address is the
// gateway and is never given out.
func (d *Dir) AllocIPv4(pool netip.Prefix, instance string) (netip.Addr, error) {
	allocMu.Lock()
	defer allocMu.Unlock()
	p := filepath.Join(d.Path, "ipv4.json")
	m := map[string]string{}
	if err := readJSON(p, &m); err != nil && !errors.Is(err, os.ErrNotExist) {
		return netip.Addr{}, err
	}
	if a, ok := m[instance]; ok {
		return netip.ParseAddr(a)
	}
	used := map[string]bool{}
	for _, a := range m {
		used[a] = true
	}
	gw := pool.Masked().Addr().Next()
	for a := gw.Next(); pool.Contains(a); a = a.Next() {
		if used[a.String()] || !pool.Contains(a.Next()) { // skip the broadcast address
			continue
		}
		m[instance] = a.String()
		return a, WriteJSON(p, m)
	}
	return netip.Addr{}, fmt.Errorf("IPv4 pool %s is full", pool)
}

// WriteJSON writes v by rename, with fsync of the file and its directory.
func WriteJSON(path string, v any) error {
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	return WriteFile(path, append(b, '\n'), 0o600)
}

// WriteFile writes data by rename, with fsync of the file and its directory.
func WriteFile(path string, data []byte, mode os.FileMode) error {
	// A temporary name of its own: the agent writes from several goroutines.
	f, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".tmp*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp) // after a successful rename it is gone already
	if err := f.Chmod(mode); err != nil {
		f.Close()
		return err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	dir, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func readJSON(path string, v any) error {
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}
