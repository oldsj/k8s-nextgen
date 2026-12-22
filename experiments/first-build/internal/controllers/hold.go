package controllers

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The hold, and the decision budget that is its first reason (ADR 0030; plans/controllers.md,
// slice 4).
//
// A hold is one thing: a decision the controller's function returned is not proposed now, and
// the runtime invokes the controller again at a stated time, from current state. Nothing is
// written to hold. invocation.hold is the one place that happens: it registers the due time,
// and the runtime records the hold for explain, counts it in status and logs it once. A second
// reason to hold, such as a tenant's share of decisions that is spent, calls the same function
// with its own words, code and time.
//
// The decision budget. A controller that loops through the store writes a decision that
// changes what it reads, which invokes it again. Each controller declares a budget per object:
// B decisions in hand and one more every R of running time. The rule, computed from stored
// decisions alone:
//
//	a decision about an object is proposed when fewer than B of the controller's decisions
//	about that object lie in the last B x R of running time, or none lies in the last R.
//	Otherwise it is held until the earlier of those two becomes true.
//
// So after a burst of B the controller makes one decision every R, and after B x R with no
// decision it has B in hand again. In any T of running time one controller writes at most
// B + T/R decisions about one object (budgetEnd says why). The rule reads the running times of
// two entries, the controller's newest decision about the object and its Bth newest, so a
// restart neither forgets a hold nor grants a burst.

// CodeBudgetHold is the code of the log line a hold by the decision budget begins with.
const CodeBudgetHold = "C0103"

// errHeld ends an invocation whose decision is held: nothing was proposed, and a due time is
// registered. It is not a failure.
var errHeld = errors.New("the decision is held")

// hold is one decision that is not proposed now.
type hold struct {
	why    string        // what holds it, as "its decision budget"
	code   string        // the code of the log line when the hold begins
	until  time.Duration // on the cluster's running clock: the controller is invoked again then
	kind   string        // the kind and field that hold the due time, and its form
	field  string
	form   string
	reason string   // the reason of the decision held
	target ident.ID // the object the decision is about
	detail string   // how the rule came to hold it

	// From this run's memory: when the hold began, and how many invocations it has held.
	since time.Duration
	times int
}

// lastHold is what the runtime remembers of a pair's last hold once it has ended.
type lastHold struct {
	ended time.Duration // on the running clock
	since time.Duration
	times int
}

// budgetEnd is the decision budget's rule. b is the decisions in hand and refill the time one
// more takes. have, newest and nth are what the store holds (store.View.DecisionTimes with n
// = b): the running times of the controller's newest decision about the object and of its bth
// newest. It says whether a decision is held at now, and until when.
//
// The bound. Take any window of length T and the last decision in it. It passed one of the
// two tests: none in the last refill (k = 1), or fewer than b in the last b x refill (k = b).
// Either way at most k decisions lie in the k x refill that end with it. What is left of the
// window before that is a shorter window, and the same holds for it. So the window holds at
// most b + T/refill decisions.
func budgetEnd(b int64, refill time.Duration, have int, newest, nth, now time.Duration) (until time.Duration, held bool) {
	if b < 1 || refill <= 0 || have < 2 {
		return 0, false // fewer than b decisions in the store
	}
	until = min(newest+refill, nth+time.Duration(b)*refill)
	return until, now < until
}

// refill is one controller's refill time, scaled like every other running-clock duration:
// the declaration's refill_ms divided by the server's --time-scale.
//
// A test setting that shortens a controller's check of an outside system shortens its refill
// by the same ratio: it is a time scale for that controller alone (plans/controllers.md,
// "Build log: slice 5, first half"). A script that reads an issuer every 3 s and not every
// 10 min writes in minutes what the declared period writes in a day, and a budget kept at
// the declared refill would hold its decisions for up to 30 s each.
func (c *Controllers) refill(ctl *controller) time.Duration {
	d := time.Duration(ctl.decl.RefillMs) * time.Millisecond
	if s := c.o.Timing.Scale; s > 1 {
		d /= time.Duration(s)
	}
	var test time.Duration
	switch ctl.name {
	case "secrets":
		test = c.o.SecretsPeriod
	case "sign-in":
		test = c.o.SignIn.Refresh
	}
	for _, ch := range ctl.decl.Checks {
		if declared := time.Duration(ch.PeriodMs) * time.Millisecond; test > 0 && test < declared {
			d = time.Duration(float64(d) * float64(test) / float64(declared))
		}
	}
	// controller:backups checks no outside system: its test setting is the period of every
	// volume's backups, against the default period (backups.go).
	if p := c.o.Backups.Period; ctl.name == "backups" && p > 0 && p < defaultBackupEvery {
		d = time.Duration(float64(d) * float64(p) / float64(defaultBackupEvery))
	}
	return max(d, time.Millisecond)
}

// controllerID is the controller's actor identity: what the store keeps a decision under.
func (c *Controllers) controllerID(v store.View, ctl *controller) (ident.ID, error) {
	r := c.rt
	r.mu.Lock()
	id, ok := r.actors[ctl.name]
	r.mu.Unlock()
	if ok {
		return id, nil
	}
	id, err := c.o.Admit.ControllerID(v, ctl.p.Controller)
	if err == nil {
		r.mu.Lock()
		r.actors[ctl.name] = id
		r.mu.Unlock()
	}
	return id, err
}

// decisionTimes is what the budget's rule reads from the store for one decision: the running
// times, in ms, of the controller's newest decision about the decision's target and of its
// Bth newest, and how many of the two the store holds.
type decisionTimes struct {
	newest, nth int64
	have        int
}

// budgetTimes reads them through v. It is one row of the read's budget. What it counts: every
// decision the store holds under the controller's actor with d's target, whatever its rows
// are. A decision admission refused is not stored and is not counted.
func (c *Controllers) budgetTimes(v store.View, ctl *controller, d admission.Decision) (t decisionTimes, err error) {
	if d.Target.IsZero() {
		return t, nil // about no object: the budget is per object
	}
	id, err := c.controllerID(v, ctl)
	if err != nil {
		return t, err
	}
	t.newest, t.nth, t.have, err = v.DecisionTimes(id, d.Target, int(ctl.decl.Budget))
	return t, err
}

// budgetVerdict says whether ctl's decision d is held by its decision budget now, given what
// the store holds.
func (c *Controllers) budgetVerdict(ctl *controller, d admission.Decision, t decisionTimes) *hold {
	b, refill := ctl.decl.Budget, c.refill(ctl)
	ms := func(n int64) time.Duration { return time.Duration(n) * time.Millisecond }
	until, held := budgetEnd(b, refill, t.have, ms(t.newest), ms(t.nth), time.Duration(c.running()))
	if !held {
		return nil
	}
	return &hold{why: "its decision budget", code: CodeBudgetHold, until: until, kind: "controller", field: "budget", form: "entry",
		reason: d.Reason, target: d.Target,
		detail: fmt.Sprintf("its %d newest decisions about the object were made from %d ms on the running clock, the last at %d ms, and its budget is %d decisions in hand and one more every %d ms",
			b, t.nth, t.newest, b, refill.Milliseconds())}
}

// budgetHold reads the store through v and says whether ctl's decision d is held by its
// decision budget now.
func (c *Controllers) budgetHold(v store.View, ctl *controller, d admission.Decision) (*hold, error) {
	t, err := c.budgetTimes(v, ctl, d)
	if err != nil {
		return nil, err
	}
	return c.budgetVerdict(ctl, d, t), nil
}

// hold is the one place a decision is held: it is not proposed, the controller is invoked for
// the object again at h.until, and the invocation ends. The runtime then records the hold
// (noteHold). When the function is only evaluated for explain, the hold is kept as its answer
// and nothing is registered.
func (in *invocation) hold(h *hold) error {
	if in.dry != nil {
		in.dry.holds = append(in.dry.holds, *h)
		return errHeld
	}
	in.held = h
	in.waitUntil(h.until, h.kind, h.field, h.form, fmt.Sprintf("held by %s: %s", h.why, h.reason))
	return errHeld
}

// noteHold records how an invocation ended, for explain, status and the log: it held a
// decision, or it did not. It returns the line to log when a hold begins. A hold that begins
// within one refill of the end of the pair's last one is the same loop going on, and is not
// logged again. The caller holds r.mu.
func (c *Controllers) noteHold(p pair, in *invocation) string {
	r := c.rt
	now := time.Duration(c.running())
	h, old := in.held, r.holds[p]
	if h == nil {
		if old != nil {
			r.lastHolds[p] = lastHold{ended: now, since: old.since, times: old.times}
			delete(r.holds, p)
		}
		return ""
	}
	r.holds[p] = h
	if old != nil {
		h.since, h.times = old.since, old.times+1
		return ""
	}
	h.since, h.times = now, 1
	if l, ok := r.lastHolds[p]; ok && now-l.ended < c.refill(in.ctl) {
		h.since, h.times = l.since, l.times+1
		return ""
	}
	r.holdsBegun++
	about := fmt.Sprintf("%s (%s)", in.o.Name, in.obj)
	if h.target != in.obj {
		about = fmt.Sprintf("the object %s, decided for %s (%s)", h.target, in.o.Name, in.obj)
	}
	return fmt.Sprintf("warning[%s] %s: a decision about %s is held by %s until %d ms on the running clock, in %d ms: %s. It is not proposed, and the controller is invoked again then, from current state. Held: %s",
		h.code, in.ctl.p.Controller, about, h.why, h.until.Milliseconds(), max((h.until-now).Milliseconds(), 0), h.detail, h.reason)
}

// heldLine is a hold as explain prints it under "evaluated now, not applied".
func heldLine(h hold, now time.Duration) string {
	left := (h.until - now).Milliseconds()
	when := fmt.Sprintf("in %d ms", left)
	if left <= 0 {
		when = fmt.Sprintf("%d ms ago, so its invocation is due", -left)
	}
	held := h.kind
	if h.field != "" {
		held += "." + h.field
	}
	return fmt.Sprintf("held by %s until %d ms on the running clock, %s (the due time of %s, %s form): %s. The decision held: %s. It is not proposed; the controller is invoked again at that time and decides from the state then",
		h.why, h.until.Milliseconds(), when, held, h.form, h.detail, h.reason)
}

// proposing gives the lock that serialises the check of the budget and the proposal for one
// controller and target, so that two invocations for different objects that decide about one
// target (the instances controller, about a volume) are each counted against the other. It
// is one of a fixed set chosen by a hash, so the runtime holds nothing per object for it.
func (r *runtime) proposing(ctl string, target ident.ID) *proposeLock {
	h := fnv.New32a()
	h.Write([]byte(ctl))
	h.Write(target[:])
	return &r.proposeLocks[h.Sum32()%uint32(len(r.proposeLocks))]
}

// proposeLock is one of those locks, and what the runtime knows of the decisions proposed
// under it: the index of the last one committed, and whether a proposal was made under it
// that is not known to have committed (it failed, perhaps in a way that still commits). Both
// are read and written with the lock held.
type proposeLock struct {
	sync.Mutex
	last   rev.Index
	unsure bool
}

// proposed records that the proposal made under the lock committed at an index.
func (l *proposeLock) proposed(at rev.Index) {
	if at.Compare(l.last) > 0 {
		l.last = at
	}
	l.unsure = false
}

// heldNow decides, just before a decision is proposed, whether it is held: the one place a
// reason to hold is looked for. The decision budget is the only reason today. The caller
// holds the lock for the controller and target, and keeps it until its decision has
// committed.
//
// The budget is computed from a read of the store that holds every decision the controller
// has committed about the target. The invocation's own read is such a read when no decision
// was committed under the lock after it: the times it gave (pre, read before the view was
// closed) are then used, and nothing more is read. That is every invocation's first decision
// unless another invocation decided under the same lock meanwhile. Otherwise the store is
// read again here. Reading again for every decision would be simpler, and it puts a read of
// the store between a counted report and the proposal of the decision that records it, which
// is where a kill loses the report (plans/controllers.md, "Build log: slice 4", found wrong).
//
// Never held: a decision that records an observation the node will not repeat. It does not
// come here: the controller's function proposes it with decideObserved, below. Every other
// decision is held like any other, an end or a tombstone included, for at most one refill
// after the controller's last decision about the object.
func (in *invocation) heldNow(l *proposeLock, d admission.Decision, pre *decisionTimes) (*hold, error) {
	c, r := in.c, in.c.rt
	if pre != nil && !l.unsure && l.last.Compare(in.at) <= 0 && r.countFile == "" {
		h := c.budgetVerdict(in.ctl, d, *pre)
		l.unsure = h == nil // not held: it is proposed next, and proposed() says when it committed
		return h, nil
	}
	v, err := c.o.Store.Read(in.ctx, c.o.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	r.mu.Lock()
	r.storeReads++
	r.budgetReads++
	r.mu.Unlock()
	h, err := c.budgetHold(v, in.ctl, d)
	if err != nil {
		return nil, err
	}
	if r.countFile != "" {
		c.countOnly(v, in, d, h != nil)
		h = nil
	}
	// A later check through a read older than this one reads the store again.
	if at := v.Index(); at.Compare(l.last) > 0 {
		l.last = at
	}
	l.unsure = h == nil
	return h, nil
}

// decideObserved proposes a decision that is never held: one that records an observation the
// node will not repeat. The observation is a counted report kept in this run's memory until
// the decision commits. Held, it would be lost with the run, and the node, which drops what
// it has reported, would not report it again (plans/controllers.md, "Build log: slice 4",
// after the independent check, finding 1). The decision is stored like any other, so it
// counts toward the budget of the decisions that come after it.
//
// The one decision proposed so today: controller:instances records that the execution of a
// retiring workload's instance stopped. Once the node has reported the stop, its next set
// drops the execution. There is at most one such decision for one instance: it sets the
// instance to stopped, and a stopped instance of a retiring workload is not placed again.
func (in *invocation) decideObserved(d admission.Decision) error {
	in.unheld = true
	defer func() { in.unheld = false }()
	return in.decide(d)
}

// heldUntil says, for another controller's line in explain, whether a decision of the
// controller named ctl about target would be held by its decision budget at v, and until
// when. It reads one row through v and nothing else, and answers no when the controller's
// identity is not yet known to this run.
func (c *Controllers) heldUntil(v store.View, name string, target ident.ID) (time.Duration, bool) {
	r := c.rt
	ctl := r.byName[name]
	r.mu.Lock()
	id, ok := r.actors[name]
	r.mu.Unlock()
	if ctl == nil || !ok || r.countFile != "" {
		return 0, false
	}
	newest, nth, have, err := v.DecisionTimes(id, target, int(ctl.decl.Budget))
	if err != nil {
		return 0, false
	}
	ms := func(n int64) time.Duration { return time.Duration(n) * time.Millisecond }
	return budgetEnd(ctl.decl.Budget, c.refill(ctl), have, ms(newest), ms(nth), time.Duration(c.running()))
}

// Held lists, for the object id, each decision a controller on the runtime would make about
// it now that is held, as one line a view prints: who holds it, until when, and the reason
// of the decision held. It is the evaluation explain makes: each controller's function is
// run against v and not applied, so the answer is from the store and is the same after a
// restart. It changes nothing.
func (c *Controllers) Held(ctx context.Context, v store.View, id ident.ID) ([]string, error) {
	r := c.rt
	if c.ctx == nil {
		return nil, nil // the controllers have not started
	}
	o, err := v.ObjectByID(id)
	if err != nil {
		return nil, err
	}
	kr, err := c.kindRev(v, o.KindRev)
	if err != nil {
		return nil, err
	}
	now := time.Duration(c.running())
	var out []string
	for _, name := range r.places {
		ctl := r.byName[name]
		if ctl == nil || !ctl.decl.ActsOnKind(kr.Name, kr.Class == kinds.Declared) {
			continue
		}
		ev := &evaluation{}
		in := &invocation{c: c, ctx: ctx, ctl: ctl, obj: id, trig: entry.Trigger{Kind: "explain"}, at: v.Index(),
			v: view.NewDeclared(keepOpen{v}, ctl.decl.Declaration), dry: ev}
		if in.o, err = in.v.ObjectByID(id); err != nil {
			continue
		}
		_ = c.call(in) // a hold ends it with errHeld; any other failure is explain's to tell
		for _, h := range ev.holds {
			out = append(out, fmt.Sprintf("held by %s'%s until %d ms on the running clock, in %d ms: %s",
				ctl.p.Controller, strings.TrimPrefix(h.why, "its"), h.until.Milliseconds(), max((h.until-now).Milliseconds(), 0), h.reason))
		}
	}
	return out, nil
}

// countOnly is the test hook NEXTGEN_TEST_BUDGET_COUNT=FILE (with NEXTGEN_TEST_HOOKS=1): the
// budget is counted and nothing is held. Each time a controller's decisions about one object
// inside one window of B x R reach a new high, a line is added to FILE:
//
//	peak CONTROLLER OBJECT TARGET-ID COUNT BUDGET WINDOW-MS REFILL-MS
//
// and a decision the budget would have held adds a line that begins "hold". COUNT includes
// the decision about to be proposed. It is how the scripts were measured before the budget
// was enforced.
func (c *Controllers) countOnly(v store.View, in *invocation, d admission.Decision, would bool) {
	r := c.rt
	id, err := c.controllerID(v, in.ctl)
	if err != nil {
		return
	}
	b, refill := in.ctl.decl.Budget, c.refill(in.ctl)
	window := time.Duration(b) * refill
	from := (time.Duration(c.running()) - window).Milliseconds()
	// The count in the window: the largest k whose kth newest decision lies in it.
	lo, hi := 0, 1<<16
	for lo < hi {
		k := (lo + hi + 1) / 2
		newest, nth, have, err := v.DecisionTimes(id, d.Target, k)
		if err != nil {
			return
		}
		at := nth
		if k == 1 {
			at = newest
		}
		if (have == 2 || (k == 1 && have == 1)) && at > from {
			lo = k
		} else {
			hi = k - 1
		}
	}
	n := lo + 1
	name := in.o.Name
	if d.Target != in.obj {
		if o, err := v.ObjectByID(d.Target); err == nil {
			name = o.Name
		}
	}
	p := pair{in.ctl.name, d.Target}
	r.mu.Lock()
	high := n > r.peaks[p]
	if high {
		r.peaks[p] = n
	}
	r.mu.Unlock()
	if !high && !would {
		return
	}
	f, err := os.OpenFile(r.countFile, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	if high {
		fmt.Fprintf(f, "peak %s %s %s %d %d %d %d\n", in.ctl.p.Controller, name, d.Target, n, b, window.Milliseconds(), refill.Milliseconds())
	}
	if would {
		fmt.Fprintf(f, "hold %s %s %s %d %d %d %d\n", in.ctl.p.Controller, name, d.Target, n, b, window.Milliseconds(), refill.Milliseconds())
	}
}

// call runs the controller's function for the invocation, and then the loop test fault: an
// invocation of that controller for the object of that name which decided nothing proposes a
// decision that changes a row the controller reads, so the entry invokes it again. It is the
// controller that loops through the store, which the decision budget bounds. Explain's
// evaluation runs the same, so it answers as an invocation would.
func (c *Controllers) call(in *invocation) error {
	r := c.rt
	var loop *fault
	if len(r.faults) > 0 {
		r.mu.Lock()
		loop = r.fault(in.ctl.name, "loop", in.o.Name)
		r.mu.Unlock()
	}
	var inst store.Object
	has := false
	if loop != nil && in.ctl.name == "instances" && in.o.State == store.Live {
		inst, has, _ = view.InstanceOf(in.v, c.k, in.obj)
	}
	err := in.ctl.fn(in)
	quiet := in.decided == 0 && in.held == nil && (in.dry == nil || len(in.dry.decides)+len(in.dry.holds) == 0)
	if err != nil || !has || !quiet || view.Str(c.k.Instance, inst, "state") != "placed" {
		return err
	}
	return in.decide(admission.Decision{Tenant: in.o.Tenant, RequestID: ident.New(), Target: in.obj,
		Reason: fmt.Sprintf("test fault: %s: a decision that invokes this controller again (the loop fault)", inst.Name),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "instance", ID: inst.ID, Prev: inst.Rev,
			Fields: map[string]json.RawMessage{"due_ms": raw(view.Int(c.k.Instance, inst, "due_ms") + 1)}}}})
}
