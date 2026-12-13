package cli

// The wait after apply (plans/first-fifteen-minutes.md, slice 8, decisions 13 and 19): apply
// commits, then reads each workload it wrote until the revision's outcome is decided or a
// diagnosis is open about it, and ends with the route's lines or with what went wrong. It
// writes nothing: every read is the view, an object, or the status figures.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The exit codes of the wait, beside cli.go's 0 to 4.
const (
	// ExitNotConverged: an outcome failed or was superseded, or a diagnosis is open about a
	// revision the apply wrote.
	ExitNotConverged = 5
	// ExitStillProgressing: the wait ended before every outcome was decided, as when a first
	// pull is still running.
	ExitStillProgressing = 6
)

// ApplyExits is the line the usage gives for apply's exit codes.
const ApplyExits = "exits 0 when every outcome converged, 2 when refused, 5 when an outcome failed or a diagnosis is open (a process that exits on start, R0102, is started again and waited for until its ready_within has passed; every other diagnosis ends the wait at once), 6 when the wait ended first; with --no-wait, 0 at the commit"

// waitEnv is the variable that chooses the wait where there is no terminal: 1 waits, 0 does not.
const waitEnv = "NEXTGEN_APPLY_WAIT"

// The wait's bounds. pullWait is decision 13's three minutes for a first pull: the time from
// the commit to the process's start. After the start, a workload has its ready_within and the
// settle time, and startSlack for reports to arrive.
var (
	pullWait   = 3 * time.Minute
	startSlack = 10 * time.Second
	pollEvery  = 250 * time.Millisecond
)

// waitChosen says whether apply waits: a flag given wins, then NEXTGEN_APPLY_WAIT, then
// whether standard output is a terminal (a person typing the command).
func waitChosen(wait, noWait bool) (bool, error) {
	switch {
	case wait && noWait:
		return false, errors.New("--wait and --no-wait together")
	case wait:
		return true, nil
	case noWait:
		return false, nil
	}
	switch v := os.Getenv(waitEnv); v {
	case "1":
		return true, nil
	case "0":
		return false, nil
	case "":
	default:
		return false, fmt.Errorf("%s=%q: it is 1 (wait) or 0 (return at the commit)", waitEnv, v)
	}
	return Out == os.Stdout && isTerminal(os.Stdout), nil
}

// routeLine is one route of the changeset with what its plan said about reaching it.
type routeLine struct {
	name  string
	lines []string
}

// planned is what the wait takes from the plan printed before the commit: the routes' lines
// for its end, and the workloads whose change starts a new generation, whose wait follows that
// generation and not the one running at the commit.
type planned struct {
	routes []routeLine
	newGen map[string]bool
}

// planFirst plans the changeset before it is applied and prints the plan, when it has no
// rejection. A plan with rejections is not printed: the apply that follows refuses with its
// own words, as without the wait. stopped is true when Ctrl-C or SIGTERM came during the plan:
// nothing was sent, and the caller exits with 130.
func planFirst(c *api.Client, tenant string, cs admission.Changeset) (p planned, stopped bool) {
	cx, cancel := ctx()
	defer cancel()
	pl, err := c.Plan(cx, admission.PlanRequest{Tenant: TenantPath(tenant), Changeset: cs})
	if cx.Err() != nil {
		fmt.Fprintln(Err, "stopped while planning; nothing was sent")
		return p, true
	}
	if err != nil || len(pl.Rejections) > 0 {
		return p, false
	}
	PrintPlan(Out, TenantPath(tenant), pl)
	p.newGen = map[string]bool{}
	for _, o := range pl.Objects {
		if o.Kind == "route" && o.Op != "retire" {
			p.routes = append(p.routes, routeLine{name: o.Name, lines: o.Derives})
		}
		if o.Kind == "workload" && o.Op == "update" {
			for _, f := range o.Fields {
				if f.Old != nil && (strings.HasPrefix(f.Effect, "replace") || strings.HasPrefix(f.Effect, "restart")) {
					p.newGen[o.Name] = true
				}
			}
		}
	}
	return p, false
}

// target is one object the apply wrote whose outcome the wait reads.
type target struct {
	op, kind, name, id, rev string
	readyWithin             time.Duration
	// newGen is set for a change that starts a new generation: a start counts only once the
	// instance was placed after the commit, at index after, so the wait follows the new
	// revision and not the generation that ran when it was written.
	newGen  bool
	after   rev.Index
	started time.Time // when a report first showed its process started
	last    string    // the last progress line printed
	done    bool
	result  string // "converged", "failed", "progressing"
	// A start failure another start can mend (mendable), waited out inside ready_within:
	// firstGen is the generation of the first start counted, rodeOut whether the wait went on
	// past such a failure, and said the failures in a row its last line named.
	firstGen int64
	rodeOut  bool
	said     int64
}

// mendable are the diagnoses another start can mend, which the wait does not end at while the
// workload is inside its ready_within, counted from the first start it watches. Two codes:
// R0119, which stands in R0102's place when a declared call was removed since the workload was
// last ready and may name a removal that is not the cause; and
// R0102, a process that exits before it was ever ready, as a server does whose database does
// not answer yet; nothing in a declaration orders two workloads' starts, and the node starts
// it again after its backoff. Every other diagnosis ends the wait at once, as before:
//   - R0101 (the image cannot be pulled), R0109 (the sandbox did not start), R0112 (a pinned
//     volume missing), R0114 and R0115 (declared files): the node fails the same way at the
//     next start, since the image, the runtime, the volume and the files do not change by
//     themselves;
//   - R0106 (out of memory) and R0108 (a child killed for memory): the limit is the same at
//     the next start;
//   - R0103: a job's exit, and a job is judged by that exit;
//   - R0104: the process was ready and then exited, which is not a start failure;
//   - R0105, R0107 and R0110: they open only once the process has run its ready_within, so
//     the time the wait would give is already spent;
//   - R0111, R0113, R0117 and R0118: a node, a hold or a path, which a start does not change.
var mendable = map[string]bool{"R0102": true, "R0119": true}

// waitOutcomes reads each outcome of the changeset res committed until it is decided, and
// prints how it ended. It returns the exit code.
func waitOutcomes(c *api.Client, tenant string, res admission.Result, p planned) int {
	routes := p.routes
	tenant = TenantPath(tenant)
	if res.Unchanged {
		fmt.Fprintln(Out, "nothing was written, so there is nothing to wait for")
		return ExitOK
	}
	if res.Changeset.IsZero() {
		return ExitOK
	}
	cs := res.Changeset.String()
	var ts []*target
	atCommit := 0
	for _, o := range res.Objects {
		t := &target{op: o.Op, kind: o.Kind, name: o.Name, id: o.ID.String(), rev: o.Rev.String(),
			newGen: o.Kind == "workload" && p.newGen[o.Name], after: res.Index}
		switch {
		case o.Op == "retire":
			ts = append(ts, t) // a delete that did not retire its object in its own entry
		case o.Kind == "workload" && o.Op != "retired":
			ts = append(ts, t)
		default:
			atCommit++
		}
	}
	if len(ts) == 0 {
		fmt.Fprintf(Out, "converged: %s at the commit; nothing runs, so there is nothing to wait for\n", plural(atCommit, "outcome"))
		printRoutes(routes)
		return ExitOK
	}

	// Ctrl-C or SIGTERM ends the wait and keeps what was committed.
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(sig)
	cx, cancel := context.WithCancel(context.Background())
	defer cancel()

	settle := settleTime(cx, c)
	for _, t := range ts {
		if t.kind == "workload" && t.op != "retire" {
			t.readyWithin = readyWithin(cx, c, tenant, t.name)
		}
	}
	var within time.Duration
	for _, t := range ts {
		within = max(within, t.readyWithin)
	}
	begin := time.Now()
	fmt.Fprintf(Out, "waiting for %s: up to %s for the image and the start, then up to ready_within (%s) and the settle time (%s); Ctrl-C ends the wait and keeps the changeset, --no-wait returns at the commit\n",
		names(ts), pullWait, within, settle)

	tick := time.NewTicker(pollEvery)
	defer tick.Stop()
	for {
		open := 0
		for _, t := range ts {
			if t.done {
				continue
			}
			var err error
			if t.op == "retire" {
				err = checkRetire(cx, c, t, begin)
			} else {
				err = checkWorkload(cx, c, tenant, cs, t, begin, settle)
			}
			if err != nil {
				fmt.Fprintf(Err, "the wait could not read %s %s: %v\nchangeset %s is committed at index %s and stays\n", t.kind, t.name, err, cs, res.Index)
				return fail(err)
			}
			if !t.done {
				open++
			}
		}
		if open == 0 {
			break
		}
		select {
		case s := <-sig:
			name, code := "SIGINT", 130
			if s == syscall.SIGTERM {
				name, code = "SIGTERM", 143
			}
			fmt.Fprintf(Out, "stopped by %s while waiting: changeset %s stays committed at index %s; the wait wrote nothing\n", name, cs, res.Index)
			for _, t := range ts {
				if !t.done {
					fmt.Fprintf(Out, "  %s %s is still progressing: %s\n", t.kind, t.name, watchCommand(t, tenant))
				}
			}
			return code
		case <-tick.C:
		}
	}

	failed, progressing := 0, 0
	for _, t := range ts {
		switch t.result {
		case "failed":
			failed++
		case "progressing":
			progressing++
		}
	}
	switch {
	case failed > 0:
		fmt.Fprintf(Out, "not converged: %d of %s; changeset %s stays committed at index %s\n", failed, plural(len(ts)+atCommit, "outcome"), cs, res.Index)
		return ExitNotConverged
	case progressing > 0:
		fmt.Fprintf(Out, "not decided yet: %d of %s; changeset %s stays committed at index %s\n", progressing, plural(len(ts)+atCommit, "outcome"), cs, res.Index)
		return ExitStillProgressing
	}
	printRoutes(routes)
	fmt.Fprintf(Out, "converged: every outcome of changeset %s (%d)\n", cs, len(ts)+atCommit)
	return ExitOK
}

// checkWorkload reads one workload's view once and decides whether its outcome is settled.
func checkWorkload(cx context.Context, c *api.Client, tenant, cs string, t *target, begin time.Time, settle time.Duration) error {
	w, err := c.View(cx, tenant, "workload", t.name)
	if err != nil {
		return err
	}
	end := func(result string) { t.done, t.result = true, result }
	if w.Rev != t.rev {
		end("failed")
		fmt.Fprintf(Out, "superseded: workload %s is at rev %s now, written after this apply's rev %s; watch it with: nextgen view workload %s --tenant %s\n",
			t.name, w.Rev, t.rev, t.name, tenant)
		return nil
	}
	if o := w.Outcome; o != nil && o.Changeset == cs && o.TargetRev == t.rev && o.NotKnown == "" {
		switch o.State {
		case "converged":
			end("converged")
			fmt.Fprintf(Out, "converged: workload %s rev %s%s\n", t.name, t.rev, outcomeEvidence(o))
			if t.rodeOut {
				gen := t.firstGen
				if w.Instance != nil {
					gen = w.Instance.Generation
				}
				if g, err := strconv.ParseInt(o.Evidence["generation"], 10, 64); err == nil {
					gen = g
				}
				fmt.Fprintf(Out, "  workload %s: it took %d starts: the ones before generation %d exited on start, and generation %d became ready inside its ready_within (%s)\n",
					t.name, gen-t.firstGen+1, gen, gen, t.readyWithin)
			}
			return nil
		case "failed":
			end("failed")
			fmt.Fprintf(Out, "failed: workload %s rev %s: %s\n", t.name, t.rev, o.Reason)
			printTrouble(w, t, tenant)
			return nil
		case "superseded":
			end("failed")
			fmt.Fprintf(Out, "superseded: the outcome of workload %s rev %s was superseded by a later changeset; watch it with: nextgen view workload %s --tenant %s\n",
				t.name, t.rev, t.name, tenant)
			return nil
		}
	}
	if d := w.Diagnosis; d != nil && d.TargetRev == t.rev && d.NotKnown == "" && !t.rideOut(w, d) {
		end("failed")
		fmt.Fprintf(Out, "not converged: workload %s rev %s has a diagnosis open; its outcome is still progressing and fails at the progress deadline unless the cause ends\n", t.name, t.rev)
		if t.rodeOut && d.Code == "R0102" {
			fmt.Fprintf(Out, "  workload %s still exits on start after its ready_within (%s), counted from its first start\n",
				t.name, t.readyWithin)
		}
		printTrouble(w, t, tenant)
		return nil
	}
	if p := progress(w); p != t.last {
		fmt.Fprintf(Out, "  workload %s: %s\n", t.name, p)
		t.last = p
	}
	if t.started.IsZero() && w.Instance != nil && processStarted(w) && (!t.newGen || placedAfter(w, t.after)) {
		t.started, t.firstGen = time.Now(), w.Instance.Generation
		if t.newGen {
			fmt.Fprintf(Out, "  workload %s: generation %d, placed by this change, started; up to ready_within (%s) and the settle time (%s) from now\n",
				t.name, w.Instance.Generation, t.readyWithin, settle)
		}
	}
	limit := begin.Add(pullWait)
	if !t.started.IsZero() {
		limit = t.started.Add(t.readyWithin + settle + startSlack)
	}
	if time.Now().Before(limit) {
		return nil
	}
	end("progressing")
	switch {
	case w.Health != nil && w.Health.State == "pulling":
		fmt.Fprintf(Out, "still pulling: the image of workload %s is still being pulled after %s; the pull goes on and the outcome is decided without this command\n", t.name, pullWait)
	case t.started.IsZero():
		now := progress(w)
		if w.Now != "" {
			now += "; " + w.Now
		}
		fmt.Fprintf(Out, "not started: workload %s has not started after %s: %s\n", t.name, pullWait, now)
	default:
		fmt.Fprintf(Out, "not decided: workload %s started and is not converged after its ready_within, the settle time and %s more: %s\n", t.name, startSlack, progress(w))
	}
	fmt.Fprintf(Out, "  watch it with: nextgen view workload %s --tenant %s\n", t.name, tenant)
	fmt.Fprintf(Out, "  its output:    nextgen logs workload %s --tenant %s --follow\n", t.name, tenant)
	return nil
}

// rideOut says whether the wait goes on past diagnosis d: d is mendable, and the workload is
// still inside its ready_within, counted from the first start the wait counted. It prints one
// line for each failure it goes on past.
func (t *target) rideOut(w view.Workload, d *view.Diagnosis) bool {
	in := w.Instance
	if !mendable[d.Code] || in == nil || (t.newGen && !placedAfter(w, t.after)) {
		return false
	}
	if t.started.IsZero() {
		// The start and its end came between two reads. In backoff the instance is still at
		// the generation that ended; placed, the next one is already placed.
		t.started, t.firstGen = time.Now(), in.Generation
		if in.State == "placed" {
			t.firstGen--
		}
	}
	left := time.Until(t.started.Add(t.readyWithin))
	if left <= 0 {
		return false
	}
	t.rodeOut = true
	if f := failuresOf(w); f > t.said || t.said == 0 {
		t.said = max(f, 1)
		backoff := "after its backoff"
		if in.BackoffMs > 0 {
			backoff = fmt.Sprintf("after its backoff (%.1f s)", float64(in.BackoffMs)/1000)
		}
		ran, _ := strconv.ParseFloat(d.Facts["ran"], 64)
		fmt.Fprintf(Out, "  workload %s: exited on start, code %s after %.1f s, before it was ever ready (%s; failures in a row %d); another start can mend that, as when a workload it needs does not answer yet: the node starts it again %s, and the wait goes on until its ready_within (%s) from its first start has passed, %.1f s more\n",
			t.name, d.Facts["code"], ran/1000, d.Code, f, backoff, t.readyWithin, left.Seconds())
	}
	return true
}

// failuresOf is the instance's failures in a row, 0 with no instance.
func failuresOf(w view.Workload) int64 {
	if w.Instance == nil {
		return 0
	}
	return w.Instance.Failures
}

// checkRetire reads an object a delete is retiring: its outcome converges when it is retired.
func checkRetire(cx context.Context, c *api.Client, t *target, begin time.Time) error {
	o, err := c.ObjectByID(cx, t.id, "")
	var se *api.StatusError
	switch {
	case errors.As(err, &se) && se.Code == 404:
	case err != nil:
		return err
	case o.State != "retired":
		if time.Now().Before(begin.Add(pullWait)) {
			return nil
		}
		t.done, t.result = true, "progressing"
		fmt.Fprintf(Out, "still retiring: %s %s is %s after %s; what holds it: nextgen explain --id %s\n", t.kind, t.name, o.State, pullWait, t.id)
		return nil
	}
	t.done, t.result = true, "converged"
	fmt.Fprintf(Out, "converged: %s %s is retired\n", t.kind, t.name)
	return nil
}

// printTrouble prints what a person reads when a workload did not come up: the open
// diagnosis with its facts and its fix, the last lines the instance printed, and the commands
// that show more.
func printTrouble(w view.Workload, t *target, tenant string) {
	if d := w.Diagnosis; d != nil && d.TargetRev == t.rev {
		fmt.Fprintf(Out, "  %s\n", d.Line)
		if l := declaredLine(d.Declared, "workload", w.Name); l != "" {
			fmt.Fprintf(Out, "    %s\n", l)
		}
		for _, l := range d.More {
			fmt.Fprintf(Out, "    %s\n", l)
		}
		for _, l := range d.Live {
			fmt.Fprintf(Out, "    %s\n", l)
		}
		if d.Help != "" {
			fmt.Fprintf(Out, "    help: %s\n", d.Help)
		}
	}
	if len(w.Output) > 0 {
		fmt.Fprintln(Out, "  the last lines the instance printed:")
		for _, l := range w.Output {
			fmt.Fprintf(Out, "    %s\n", l)
		}
	}
	fmt.Fprintf(Out, "  its output: nextgen logs workload %s --tenant %s\n", w.Name, tenant)
	fmt.Fprintf(Out, "  its state:  nextgen view workload %s --tenant %s\n", w.Name, tenant)
}

// progress is one line of where a workload is, with no times in it, so that it is printed
// again only when something changed.
func progress(w view.Workload) string {
	in := w.Instance
	if in == nil {
		return "no instance placed yet"
	}
	s := fmt.Sprintf("instance %s on %s, generation %d, %s", in.Name, in.Node, in.Generation, in.State)
	if h := w.Health; h != nil {
		s += ": " + h.State
		if h.State == "running" {
			s += ", " + w.Ready
		}
	}
	return s
}

// processStarted says whether a report showed the process of the current generation started:
// the pull is over.
func processStarted(w view.Workload) bool {
	if w.Instance != nil && w.Instance.State == "done" {
		return true
	}
	h := w.Health
	return h != nil && (h.State == "running" || h.State == "exited")
}

// placedAfter says whether the workload's instance was placed after the commit at index i: a
// generation the change started, not the one that ran when it was written.
func placedAfter(w view.Workload, i rev.Index) bool {
	if w.Instance == nil {
		return false
	}
	at, err := rev.ParseIndex(w.Instance.PlacedAt)
	return err == nil && at.Compare(i) > 0
}

// outcomeEvidence is the converged outcome's evidence in words, as view prints it.
func outcomeEvidence(o *view.Outcome) string {
	switch e := o.Evidence; {
	case e == nil:
		return ""
	case e["hold"] != "":
		return fmt.Sprintf(": held (%s); %s", e["hold"], e["instance"])
	case e["finished"] != "":
		return fmt.Sprintf(": the job finished at generation %s on %s (%s)", e["done_generation"], e["node"], e["finished"])
	case e["generation"] != "":
		ms, _ := strconv.ParseInt(e["ready_for_ms"], 10, 64)
		return fmt.Sprintf(": ready for %.1f s at generation %s on %s", float64(ms)/1000, e["generation"], e["node"])
	}
	return ""
}

func printRoutes(routes []routeLine) {
	for _, r := range routes {
		fmt.Fprintf(Out, "route %s:\n", r.name)
		for _, l := range r.lines {
			fmt.Fprintf(Out, "  %s\n", l)
		}
	}
}

func watchCommand(t *target, tenant string) string {
	if t.op == "retire" {
		return "nextgen explain --id " + t.id
	}
	return fmt.Sprintf("nextgen view workload %s --tenant %s", t.name, tenant)
}

func names(ts []*target) string {
	var s []string
	for _, t := range ts {
		w := t.kind + " " + t.name
		if t.op == "retire" {
			w += " to retire"
		}
		s = append(s, w)
	}
	return strings.Join(s, ", ")
}

func plural(n int, word string) string {
	if n == 1 {
		return "1 " + word
	}
	return fmt.Sprintf("%d %ss", n, word)
}

// settleTime is the server's settle time from its status figures, or the real value when
// they cannot be read.
func settleTime(cx context.Context, c *api.Client) time.Duration {
	figs, err := c.Status(cx)
	if err == nil {
		for _, f := range figs {
			if f.Name == "settle_ms" {
				if n, err := strconv.ParseFloat(fmt.Sprint(f.Value), 64); err == nil {
					return time.Duration(n) * time.Millisecond
				}
			}
		}
	}
	return 10 * time.Second
}

// readyWithin is a workload's ready_within as stored, or its default of 10 s.
func readyWithin(cx context.Context, c *api.Client, tenant, name string) time.Duration {
	o, err := c.Object(cx, tenant, "workload", name)
	if err != nil {
		return 10 * time.Second
	}
	for _, f := range o.Fields {
		if f.Name != "ready_within" {
			continue
		}
		var n float64
		if json.Unmarshal(f.Value, &n) == nil {
			return time.Duration(n) * time.Millisecond
		}
		var s string
		if json.Unmarshal(f.Value, &s) == nil {
			if d, err := time.ParseDuration(s); err == nil {
				return d
			}
		}
	}
	return 10 * time.Second
}

// applySourceAndWait is applySource with the wait: the file is evaluated once, and its
// changeset planned, applied and waited for.
func applySourceAndWait(wf writeFlags, req admission.ApplyRequest) int {
	c, err := wf.conn.client()
	if err != nil {
		return fail(err)
	}
	ev, code, ok := evaluateSource(c, *wf.file, *wf.tenant, false, *wf.evalTime, *wf.evalMemory)
	if !ok {
		return code
	}
	pl, stopped := planFirst(c, *wf.tenant, ev.changeset(false))
	if stopped {
		return 130
	}
	cs := ev.changeset(true)
	req.Changeset = &cs
	res, code, ok := commit(wf, func(ctx context.Context, c clientAPI) (admission.Result, error) {
		res, err := c.Apply(ctx, req)
		return res, ev.withPositions(err)
	})
	if !ok {
		return code
	}
	return waitOutcomes(c, *wf.tenant, res, pl)
}
