package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/fakenode"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/timing"
)

const fakeUsage = "fake run --server URL [--authority PIN] --node NAME [--token T] --dir DIR [--script S] [--time-scale N] [--reboot] [--endpoint ADDR:PORT|:PORT] [--no-path] | fake report --server URL [--authority PIN] --node NAME [--token T] --instance ID [--generation G] [--ready] | fake sim --script S --for D [--dir DIR] [--time-scale N] [--json] | fake exit --dir DIR --workload NAME [--code N]   (run and report are test tools: they keep --token, and take NEXTGEN_TOKEN when it is not given)"

// runFake is the fake node: run and report talk to a control plane; sim runs alone.
func runFake(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+fakeUsage)
		return exitError
	}
	switch args[0] {
	case "sim":
		return fakeSim(args[1:])
	case "exit":
		return fakeExit(args[1:])
	case "run":
		return fakeRun(testToken(args[1:]))
	case "report":
		return fakeReport(testToken(args[1:]))
	}
	fmt.Fprintf(os.Stderr, "nextgen fake: no command %q\n", args[0])
	return exitError
}

// fakeSim runs the simulation alone, with no control plane. Each workload the script names gets
// one instance, assigned by the simulation itself, unless the directory already holds one,
// which it adopts. It prints a report each time an execution changes, checking at most every
// 50 ms, as the agent sends them.
func fakeSim(args []string) int {
	fs := flag.NewFlagSet("fake sim", flag.ContinueOnError)
	script := fs.String("script", "", "workload=behaviour,...")
	dur := fs.Duration("for", 3*time.Second, "how long to run")
	dir := fs.String("dir", "", "the state directory; a temporary one if empty")
	scale := fs.Int("time-scale", 1, "divide the built-in times by N")
	asJSON := fs.Bool("json", false, "print each report as its frame's JSON")
	if fs.Parse(args) != nil || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+fakeUsage)
		return exitError
	}
	sc, err := fakenode.ParseScript(*script)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake sim:", err)
		return exitError
	}
	d := *dir
	if d == "" {
		if d, err = os.MkdirTemp("", "fake-sim."); err != nil {
			fmt.Fprintln(os.Stderr, "nextgen fake sim:", err)
			return exitError
		}
		defer os.RemoveAll(d)
	}
	t := timing.Real().Scaled(*scale)
	n, err := fakenode.Open(d, sc, fakenode.TimesOf(t))
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake sim:", err)
		return exitError
	}
	defer n.Close()
	fmt.Printf("fake node in %s, incarnation %s; pull %v, min up %v, exit on start %v\n",
		d, n.Incarnation, t.FakePull, t.MinUp, t.FakeExitOnStart)

	start := time.Now()
	set := n.Held()
	held := map[string]bool{}
	for _, a := range n.Adopted() {
		fmt.Printf("adopted %s %s generation %d (%s), assigned %.1f s ago\n",
			a.Name, a.Instance, a.Generation, a.Behaviour, a.Age.Seconds())
	}
	for _, a := range set {
		held[a.WorkloadName] = true
	}
	for _, w := range sc.Names() {
		if held[w] {
			continue
		}
		a := simAssignment(w)
		set = append(set, a)
		fmt.Printf("assigned %s %s generation 1 (%s)\n", a.Name, a.Instance, sc.Of(w).Text)
	}
	if err := n.Assign(set, start); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake sim:", err)
		return exitError
	}

	names := map[ident.ID]string{}
	for _, a := range n.Held() {
		names[a.Instance] = a.Name
	}
	var seq uint64
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	for now := start; ; now = <-tick.C {
		inv, changed := n.Changed(now)
		if changed {
			seq++
			r := nodeproto.Report{Seq: seq, Executions: inv}
			if *asJSON {
				b, _ := json.Marshal(nodeproto.Msg{Report: &r})
				fmt.Printf("+%.3f s %s\n", now.Sub(start).Seconds(), b)
			} else {
				fmt.Printf("+%.3f s report %d: %s\n", now.Sub(start).Seconds(), seq, summary(inv, names))
			}
			n.Sent(inv, now)
		}
		if n.DieDue(now) {
			fmt.Printf("+%.3f s the fake node exits with no goodbye (die)\n", now.Sub(start).Seconds())
			os.Exit(exitError)
		}
		if now.Sub(start) >= *dur {
			fmt.Printf("+%.3f s end: %s\n", now.Sub(start).Seconds(), summary(inv, names))
			break
		}
	}
	if *dir != "" {
		fmt.Printf("kept %d instances in %s\n", len(n.Held()), d)
	}
	return exitOK
}

func simAssignment(workload string) nodeproto.Assignment {
	port := 8080
	return nodeproto.Assignment{
		Instance: ident.New(), Name: workload + "/0", Workload: ident.New(), WorkloadName: workload,
		Generation: 1, Placement: ident.New(), Image: "registry/" + workload + ":1",
		Command: []string{"/" + workload}, Ports: []nodeproto.Port{{Port: port, Protocol: "tcp"}}, Memory: 64 << 20, Env: map[string]string{},
		Lifecycle: "service", ReadyWithinMs: 1000, StopGraceMs: 10000,
	}
}

func summary(inv []nodeproto.Execution, names map[ident.ID]string) string {
	var parts []string
	for _, e := range inv {
		s := fmt.Sprintf("%s g%d %s", names[e.Instance], e.Generation, e.State)
		switch {
		case e.PullError != "":
			s += ": " + e.PullError
		case e.Exit != nil:
			s += fmt.Sprintf(" code %d after %d ms", e.Exit.Code, e.Exit.RanMs)
			if e.Exit.OOMKilled {
				s += " (out of memory)"
			}
			if e.EverReady {
				s += fmt.Sprintf(", ever ready (longest %d ms)", e.MaxReadyForMs)
			} else {
				s += ", never ready"
			}
		case e.State == "running" && e.Ready:
			s += fmt.Sprintf(" ready for %d ms (up %d ms)", e.ReadyForMs, e.UpMs)
		case e.State == "running":
			s += fmt.Sprintf(" not ready (up %d ms)", e.UpMs)
		}
		parts = append(parts, s)
	}
	if len(parts) == 0 {
		return "no executions"
	}
	return strings.Join(parts, "; ")
}

// fakeExit appends an exit to a fake node's control log, as happening now.
func fakeExit(args []string) int {
	fs := flag.NewFlagSet("fake exit", flag.ContinueOnError)
	dir := fs.String("dir", "", "the fake node's state directory")
	workload := fs.String("workload", "", "the workload whose process exits")
	code := fs.Int("code", 1, "the exit code")
	if fs.Parse(args) != nil || fs.NArg() > 0 || *dir == "" || *workload == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+fakeUsage)
		return exitError
	}
	if err := fakenode.AppendExit(*dir, *workload, *code, time.Now()); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake exit:", err)
		return exitError
	}
	return exitOK
}
