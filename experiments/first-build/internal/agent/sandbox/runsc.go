//go:build linux

// Package sandbox runs one execution under gVisor's runsc: its cgroup, its
// OCI spec, the runsc calls, and the supervisor that outlives the agent and
// writes the exit to disk (plans/stage4.md, "Processes" and "Running an
// execution"). Checked against runsc release-20261130.0.
package sandbox

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

// Root is runsc's state directory, given on every call: runsc's default
// follows XDG_RUNTIME_DIR, so an agent started from another environment
// would not see its own containers.
const Root = "/run/nextgen/runsc"

// Runsc is the runsc binary and its root.
type Runsc struct {
	Path string
	Root string
}

func (r Runsc) cmd(args ...string) *exec.Cmd {
	return exec.Command(r.Path, append([]string{"--root", r.Root}, args...)...)
}

func (r Runsc) out(args ...string) (string, error) {
	var b bytes.Buffer
	c := r.cmd(args...)
	c.Stdout, c.Stderr = &b, &b
	err := c.Run()
	s := strings.TrimSpace(b.String())
	if err != nil {
		return s, fmt.Errorf("runsc %s: %v: %s", args[0], err, s)
	}
	return s, nil
}

// Version is the first line of `runsc --version`, without "runsc version ".
func (r Runsc) Version() string {
	out, _ := exec.Command(r.Path, "--version").Output()
	l, _, _ := strings.Cut(string(out), "\n")
	return strings.TrimPrefix(l, "runsc version ")
}

// List returns the IDs of the containers under the root.
func (r Runsc) List() ([]string, error) {
	s, err := r.out("list", "-quiet")
	if err != nil {
		return nil, err
	}
	return strings.Fields(s), nil
}

// State is runsc's status of a container: "running", "stopped", "created",
// or "" when runsc does not know it.
func (r Runsc) State(id string) string {
	s, err := r.out("state", id)
	if err != nil {
		return ""
	}
	var st struct {
		Status string `json:"status"`
	}
	json.Unmarshal([]byte(s), &st)
	return st.Status
}

// Kill sends a signal (TERM, KILL) to the container's main process.
func (r Runsc) Kill(id, sig string) error { _, err := r.out("kill", id, sig); return err }

// Delete force-deletes the container.
func (r Runsc) Delete(id string) error { _, err := r.out("delete", "--force", id); return err }

// Wait waits for the container's main process and returns its status.
// It works only while the container exists: `runsc run` deletes the
// container when it ends.
func (r Runsc) Wait(id string) (int, error) {
	s, err := r.out("wait", id)
	if err != nil {
		return 0, err
	}
	var w struct {
		ExitStatus int `json:"exitStatus"`
	}
	if err := json.Unmarshal([]byte(s), &w); err != nil {
		return 0, fmt.Errorf("runsc wait: %q: %v", s, err)
	}
	return w.ExitStatus, nil
}

// Exec runs a command in the container and returns its output, with a time limit.
func (r Runsc) Exec(id string, limit time.Duration, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), limit)
	defer cancel()
	c := exec.CommandContext(ctx, r.Path, append([]string{"--root", r.Root, "exec", id}, args...)...)
	b, err := c.Output()
	return string(b), err
}
