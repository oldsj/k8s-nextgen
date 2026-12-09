//go:build linux

package sandbox

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
)

// StartSupervisor starts `nextgen supervise [--wait] EXECDIR`, detached in
// its own session, and returns its PID and its start time from /proc. The
// caller reaps it if it is still the parent; once the caller dies, init is.
func StartSupervisor(execDir string, wait bool) (pid int, start uint64, err error) {
	exe, err := os.Executable()
	if err != nil {
		return 0, 0, err
	}
	args := []string{"supervise"}
	if wait {
		args = append(args, "--wait")
	}
	args = append(args, execDir)
	errf, err := os.OpenFile(filepath.Join(execDir, "supervise.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return 0, 0, err
	}
	defer errf.Close()
	cmd := exec.Command(exe, args...)
	cmd.Stdout, cmd.Stderr = errf, errf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return 0, 0, err
	}
	pid = cmd.Process.Pid
	go cmd.Wait()
	start, _ = ProcStart(pid)
	return pid, start, nil
}

// ProcStart reads a process's start time (field 22 of /proc/PID/stat, in
// clock ticks since boot). alive is false for a missing or zombie process.
func ProcStart(pid int) (start uint64, alive bool) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0, false
	}
	s := string(b)
	i := strings.LastIndexByte(s, ')')
	if i < 0 {
		return 0, false
	}
	f := strings.Fields(s[i+1:]) // f[0] is field 3, the state
	if len(f) < 20 {
		return 0, false
	}
	start, _ = strconv.ParseUint(f[19], 10, 64)
	return start, f[0] != "Z" && f[0] != "X"
}

// SupervisorAlive reports whether the record's supervisor still runs: the
// same PID with the same start time.
func SupervisorAlive(r *state.Record) bool {
	if r.SupervisorPID == 0 {
		return false
	}
	st, alive := ProcStart(r.SupervisorPID)
	return alive && st == r.SupervisorStart
}

// Supervise runs `runsc run` in the foreground as its child, with stdout and stderr on the
// execution's FIFO, and copies the FIFO into the log, rotating at logLimit bytes (out.go).
// When runsc exits, it reads the cgroup and writes exit.json. It does nothing else.
//
// It sets no parent-death signal on runsc: killing `runsc run` takes the
// sandbox down with it (measured in slice 1), while an orphaned `runsc run`
// keeps the sandbox and the exit status for `supervise --wait`.
func Supervise(execDir string, logLimit int64) error {
	r, err := state.ReadRecord(execDir)
	if err != nil {
		return err
	}
	out, in, err := openOut(execDir)
	if err != nil {
		return err
	}
	done := make(chan struct{})
	go copyOut(out, execDir, logLimit, done)
	args := append([]string{"--root", r.RunscRoot}, r.RunscArgs...)
	bundle := r.Bundle
	if r.Spec != "" {
		bundle = r.Spec
	}
	args = append(args, "run", "--bundle", bundle, r.ID)
	cmd := exec.Command(r.Runsc, args...)
	cmd.Stdout, cmd.Stderr = in, in // stdin is /dev/null
	err = cmd.Run()
	in.Close()
	drained(done)
	e := &state.Exit{EndBoot: state.BootNanos(), EndWall: time.Now()}
	var xe *exec.ExitError
	switch {
	case err == nil:
	case errors.As(err, &xe):
		ws, _ := xe.Sys().(syscall.WaitStatus)
		if ws.Signaled() {
			// runsc itself was killed: the sandbox went with it.
			e.Code, e.LostStatus = -1, true
			e.Error = "runsc run killed by " + ws.Signal().String()
		} else {
			e.Code = ws.ExitStatus()
		}
	default:
		e.Code, e.LostStatus, e.Error = -1, true, err.Error()
	}
	finish(r, e)
	return state.WriteExit(execDir, e)
}

// SuperviseWait stands in for a supervisor that died: it runs `runsc wait`.
// If runsc no longer has the status, the end is recorded with lost_status.
func SuperviseWait(execDir string, logLimit int64) error {
	r, err := state.ReadRecord(execDir)
	if err != nil {
		return err
	}
	done := outFor(execDir, logLimit)
	defer drained(done)
	code, err := Runsc{Path: r.Runsc, Root: r.RunscRoot}.Wait(r.ID)
	e := &state.Exit{Code: code, EndBoot: state.BootNanos(), EndWall: time.Now()}
	if err != nil {
		e.Code, e.LostStatus, e.Error = -1, true, err.Error()
	}
	finish(r, e)
	return state.WriteExit(execDir, e)
}

func finish(r *state.Record, e *state.Exit) {
	if e.Code > 128 && e.Code <= 128+64 {
		e.Signal = e.Code - 128
	}
	m := ReadMem(r.ID)
	e.OOMKill, e.Peak = m.OOMKill, m.Peak
	if e.Code == 128 {
		e.StartError = StartError(filepath.Join(filepath.Dir(r.Bundle), "log"))
	}
}

// StartError finds runsc's own error in an execution's log: when the sandbox does not start,
// runsc exits 128 and writes a line beginning "running container: ". An application that
// exits 128 writes no such line. (An application could print one; that is not guarded.)
func StartError(log string) string {
	b, err := os.ReadFile(log)
	if err != nil {
		return ""
	}
	if len(b) > 64<<10 {
		b = b[len(b)-64<<10:]
	}
	ls := strings.Split(strings.TrimRight(string(b), "\n"), "\n")
	for i := len(ls) - 1; i >= 0; i-- {
		if strings.HasPrefix(ls[i], "running container: ") {
			return ls[i]
		}
	}
	return ""
}

// FindSupervisor finds a live supervisor of an execution by its command line, for an agent
// that died before it recorded the supervisor's PID.
func FindSupervisor(execDir string) (pid int, start uint64, ok bool) {
	ents, _ := os.ReadDir("/proc")
	for _, e := range ents {
		n, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		b, err := os.ReadFile("/proc/" + e.Name() + "/cmdline")
		if err != nil {
			continue
		}
		args := strings.Split(strings.TrimRight(string(b), "\x00"), "\x00")
		if len(args) < 3 || args[len(args)-1] != execDir {
			continue
		}
		sup := false
		for _, a := range args[1 : len(args)-1] {
			if a == "supervise" {
				sup = true
			}
		}
		if !sup {
			continue
		}
		if st, alive := ProcStart(n); alive {
			return n, st, true
		}
	}
	return 0, 0, false
}
