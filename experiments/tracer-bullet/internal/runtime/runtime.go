// Package runtime runs OCI images under gVisor (runsc) without a daemon:
// skopeo pulls, umoci unpacks, runsc runs. Throwaway spike code.
//
// Each container is started by a detached shell (its own session) that runs
// `runsc run` in the foreground and writes the exit status to a file. That
// keeps containers alive when the agent dies, and keeps the exit code readable
// after an agent restart (`runsc wait` only gives the exit status once).
package runtime

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Root is the state directory in the Linux machine.
var Root = "/var/lib/tb"

// RunscFlags are global flags given to every runsc call that creates a sandbox.
var RunscFlags = []string{"--network=none"}

// RunscRoot is runsc's state directory, fixed so that an agent started from a
// different environment (runsc's default follows XDG_RUNTIME_DIR, which is
// /run/user/0 in an `orb -u root` shell) still finds the containers.
var RunscRoot = "/run/tb-runsc"

func runsc(args ...string) *exec.Cmd {
	return exec.Command("runsc", append([]string{"--root", RunscRoot}, args...)...)
}

var pullMu sync.Mutex

func ociDir() string             { return filepath.Join(Root, "oci") }
func bundleDir(id string) string { return filepath.Join(Root, "bundles", id) }
func logPath(id string) string   { return filepath.Join(Root, "logs", id+".log") }
func exitPath(id string) string  { return filepath.Join(Root, "state", id+".exit") }
func metaPath(id string) string  { return filepath.Join(Root, "state", id+".json") }

// Init creates the state directories.
func Init() error {
	for _, d := range []string{"oci", "bundles", "logs", "state"} {
		if err := os.MkdirAll(filepath.Join(Root, d), 0o755); err != nil {
			return err
		}
	}
	return nil
}

func tagFor(image string) string {
	h := sha256.Sum256([]byte(image))
	return hex.EncodeToString(h[:])[:32]
}

// run runs a command and returns a tool error carrying the last 2 KB of stderr.
func run(name string, args ...string) error {
	var stderr bytes.Buffer
	cmd := exec.Command(name, args...)
	cmd.Stderr = &stderr
	cmd.Stdout = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if len(msg) > 2048 {
			msg = msg[len(msg)-2048:]
		}
		return fmt.Errorf("%s %s: %v: %s", name, args[0], err, msg)
	}
	return nil
}

func pulled(tag string) bool {
	b, err := os.ReadFile(filepath.Join(ociDir(), "index.json"))
	if err != nil {
		return false
	}
	var idx struct {
		Manifests []struct {
			Annotations map[string]string `json:"annotations"`
		} `json:"manifests"`
	}
	if json.Unmarshal(b, &idx) != nil {
		return false
	}
	for _, m := range idx.Manifests {
		if m.Annotations["org.opencontainers.image.ref.name"] == tag {
			return true
		}
	}
	return false
}

// Pull copies the image into the shared OCI layout, once per image string.
// It reports whether the image was already there.
func Pull(image string) (cached bool, err error) {
	pullMu.Lock()
	defer pullMu.Unlock()
	tag := tagFor(image)
	if pulled(tag) {
		return true, nil
	}
	return false, run("skopeo", "copy", "--retry-times", "2", "docker://"+image, "oci:"+ociDir()+":"+tag)
}

// Spec is what a container runs.
type Spec struct {
	Image    string
	Command  []string // empty: the image's entrypoint and cmd
	Hostname string
}

// Prepare unpacks the image into a fresh bundle and patches config.json.
func Prepare(id string, s Spec) error {
	dir := bundleDir(id)
	os.RemoveAll(dir)
	pullMu.Lock() // umoci reads the layout skopeo writes
	err := run("umoci", "unpack", "--image", ociDir()+":"+tagFor(s.Image), dir)
	pullMu.Unlock()
	if err != nil {
		return err
	}
	p := filepath.Join(dir, "config.json")
	b, err := os.ReadFile(p)
	if err != nil {
		return err
	}
	var cfg map[string]any
	if err := json.Unmarshal(b, &cfg); err != nil {
		return err
	}
	proc, _ := cfg["process"].(map[string]any)
	if proc == nil {
		return errors.New("config.json has no process")
	}
	proc["terminal"] = false // with a terminal, runsc prints nothing to our log
	if len(s.Command) > 0 {
		proc["args"] = s.Command
	}
	if s.Hostname != "" {
		cfg["hostname"] = s.Hostname
	}
	out, _ := json.MarshalIndent(cfg, "", "  ")
	return os.WriteFile(p, out, 0o644)
}

func shq(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

// Launch starts the container in a detached session. Output goes to the log
// file (opened for append: without O_APPEND, gVisor's stdout and stderr
// overwrite each other), the exit status to the exit file.
func Launch(id string) error {
	os.Remove(exitPath(id))
	args := append([]string{"runsc", "--root", RunscRoot}, RunscFlags...)
	args = append(args, "run", "--bundle", bundleDir(id), id)
	var q []string
	for _, a := range args {
		q = append(q, shq(a))
	}
	script := fmt.Sprintf("%s >> %s 2>&1 </dev/null; echo $? > %s.tmp && mv %s.tmp %s",
		strings.Join(q, " "), shq(logPath(id)), shq(exitPath(id)), shq(exitPath(id)), shq(exitPath(id)))
	cmd := exec.Command("sh", "-c", script)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	go cmd.Wait() // reap the shell if we are still its parent
	return nil
}

// ExitCode returns the exit status once the container has ended.
func ExitCode(id string) (int, bool) {
	b, err := os.ReadFile(exitPath(id))
	if err != nil {
		return 0, false
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil {
		return -1, true
	}
	return n, true
}

// ExitTime is when the exit file was written (the container's end, to within
// the shell's latency), so an agent that adopts an ended container after a
// restart reports the real finish time.
func ExitTime(id string) time.Time {
	st, err := os.Stat(exitPath(id))
	if err != nil {
		return time.Now()
	}
	return st.ModTime()
}

// Status is runsc's view of a container: "running", "stopped", "created" or "" if unknown.
func Status(id string) string {
	out, err := runsc("state", id).Output()
	if err != nil {
		return ""
	}
	var st struct {
		Status string `json:"status"`
	}
	json.Unmarshal(out, &st)
	return st.Status
}

// List returns the IDs of runsc containers whose ID starts with prefix.
func List(prefix string) []string {
	out, err := runsc("list", "-quiet").Output()
	if err != nil {
		return nil
	}
	var ids []string
	for _, l := range strings.Fields(string(out)) {
		if strings.HasPrefix(l, prefix) {
			ids = append(ids, l)
		}
	}
	return ids
}

// Stop sends SIGTERM, then SIGKILL after grace, and waits for the exit file.
func Stop(id string, grace time.Duration) {
	if _, done := ExitCode(id); done {
		return
	}
	runsc("kill", id, "SIGTERM").Run()
	if waitExit(id, grace) {
		return
	}
	runsc("kill", id, "SIGKILL").Run()
	waitExit(id, 3*time.Second)
}

func waitExit(id string, d time.Duration) bool {
	end := time.Now().Add(d)
	for time.Now().Before(end) {
		if _, ok := ExitCode(id); ok {
			return true
		}
		time.Sleep(100 * time.Millisecond)
	}
	return false
}

// Remove force-deletes the container and its bundle, exit and meta files. Logs stay.
func Remove(id string) {
	runsc("delete", "--force", id).Run()
	os.RemoveAll(bundleDir(id))
	os.Remove(exitPath(id))
	os.Remove(metaPath(id))
}

// Tail returns the last n lines of the container's output, each cut to max bytes.
func Tail(id string, n, max int) []string {
	f, err := os.Open(logPath(id))
	if err != nil {
		return nil
	}
	defer f.Close()
	st, _ := f.Stat()
	off := st.Size() - 64*1024
	if off < 0 {
		off = 0
	}
	buf := make([]byte, st.Size()-off)
	f.ReadAt(buf, off)
	lines := strings.Split(strings.TrimRight(string(buf), "\n"), "\n")
	if off > 0 && len(lines) > 1 {
		lines = lines[1:]
	}
	if len(lines) == 1 && lines[0] == "" {
		return []string{}
	}
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	for i, l := range lines {
		if len(l) > max {
			lines[i] = l[:max]
		}
	}
	return lines
}

// LogSize is the current size of the container's output log.
func LogSize(id string) int64 {
	st, err := os.Stat(logPath(id))
	if err != nil {
		return 0
	}
	return st.Size()
}

// TruncateLog empties the log (a new container with the same ID starts clean).
func TruncateLog(id string) { os.WriteFile(logPath(id), nil, 0o644) }

// SaveMeta and LoadMetas keep the agent's per-container record across restarts.
func SaveMeta(id string, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	tmp := metaPath(id) + ".tmp"
	if err := os.WriteFile(tmp, b, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, metaPath(id))
}

// LoadMetas returns the raw meta record of every container the agent knew.
func LoadMetas() map[string][]byte {
	m := map[string][]byte{}
	files, _ := filepath.Glob(filepath.Join(Root, "state", "*.json"))
	for _, f := range files {
		b, err := os.ReadFile(f)
		if err == nil {
			m[strings.TrimSuffix(filepath.Base(f), ".json")] = b
		}
	}
	return m
}

// RunscVersion is the first line of `runsc --version`.
func RunscVersion() string {
	out, _ := exec.Command("runsc", "--version").Output()
	l := strings.SplitN(string(out), "\n", 2)[0]
	return strings.TrimPrefix(l, "runsc version ")
}
