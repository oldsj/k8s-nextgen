package main

// killwin (stage 4 verification): kill the agent with SIGKILL in the moment after it has started
// an execution's supervisor and before it has recorded the phase `started`. It watches the
// agent's children through /proc/PID/task/*/children and kills the agent as soon as a
// `nextgen supervise DIR` (not --wait) appears. It runs on the Linux node, as root, beside a
// running agent; the shell around it makes the new generation and restarts the agent.
//
//	AGENT_PID=1234 attack killwin
//
// It prints the execution directory it caught, and the record's phase read right after the
// kill. The claim under attack (plans/stage4.md, "Running an execution"): an execution starts at
// most once, and adoption never loses or doubles one.

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func init() { stage2Attacks["killwin"] = attackKillWin }

func attackKillWin() bool {
	pid, err := strconv.Atoi(os.Getenv("AGENT_PID"))
	if err != nil {
		say("AGENT_PID is not set")
		return false
	}
	seen := map[string]bool{}
	for _, c := range children(pid) {
		seen[c] = true
	}
	deadline := time.Now().Add(60 * time.Second)
	for time.Now().Before(deadline) {
		for _, c := range children(pid) {
			if seen[c] {
				continue
			}
			b, _ := os.ReadFile("/proc/" + c + "/cmdline")
			args := strings.Split(strings.TrimRight(string(b), "\x00"), "\x00")
			if len(args) > 1 && args[1] == "agent" {
				continue // forked, not yet exec'd: look again
			}
			seen[c] = true
			if len(args) != 3 || args[1] != "supervise" {
				continue
			}
			syscall.Kill(pid, syscall.SIGKILL)
			rec, _ := os.ReadFile(filepath.Join(args[2], "record.json"))
			phase := "?"
			if i := strings.Index(string(rec), `"phase"`); i >= 0 {
				phase = strings.SplitN(string(rec)[i:], ",", 2)[0]
			}
			say("killed agent %d at supervisor %s for %s; record %s", pid, c, args[2], phase)
			return true
		}
	}
	say("no supervisor appeared within 60 s")
	return false
}

func children(pid int) []string {
	var out []string
	ts, _ := filepath.Glob("/proc/" + strconv.Itoa(pid) + "/task/*/children")
	for _, t := range ts {
		b, _ := os.ReadFile(t)
		out = append(out, strings.Fields(string(b))...)
	}
	return out
}
