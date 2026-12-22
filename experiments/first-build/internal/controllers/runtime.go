package controllers

import (
	"context"
	"errors"
	"fmt"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/decider"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The runtime (ADR 0030; plans/controllers.md, slice 2). A controller is a function of one
// object's state at one log index and the current observations. The runtime invokes it for
// that object on a trigger and on nothing else: a committed change to a read it declared, a
// report that changed an observation it read, a due time it registered, the start of the
// control plane, a reset of the change feed, and the audit scan. Nothing runs on a clock.
//
// The four workload controllers run here. Invocations for one object run one at a time, in the
// order derived from the declarations (a controller that writes a kind runs before one that
// reads it). Invocations for different objects run in parallel.

// Codes the runtime logs.
const (
	CodeUndeclaredRead = "C0101" // an invocation read a field outside its declaration: it fails, and proposes nothing
	CodeAuditDecision  = "C0102" // the audit scan made a decision: a trigger was missed
)

// workers is how many invocations run at once. The store has four server readers, and a
// decision's admission needs one, so a worker closes its view before its decision waits.
const workers = 6

// controller is one controller on the runtime.
type controller struct {
	name string
	p    authz.Principal
	decl admission.StoredDeclaration
	fn   func(*invocation) error
}

type pair struct {
	ctl string
	obj ident.ID
}

type objState struct {
	pending  map[string]entry.Trigger // by controller: what will invoke it next
	lastRead map[string]rev.Index     // by controller: the index its last invocation read at
	// last is each controller's last invocation for the object in this run, for explain: its
	// place among the object's invocations, what invoked it and the index it read at.
	last    map[string]lastInvocation
	seq     uint64 // invocations for the object in this run
	current string // the controller whose invocation is running now
	name    string
	running bool
	queued  bool
	retired bool // the last invocation found the object retired
}

type lastInvocation struct {
	seq  uint64
	trig entry.Trigger
	at   rev.Index
}

// failure is how a controller's last invocation for one object failed. It is kept in memory
// until an invocation of that controller for that object succeeds, and explain prints it,
// marked as from this run's memory.
type failure struct {
	at    time.Time
	text  string
	tries int  // failures in a row
	again bool // the runtime tries it again by itself; if not, the next trigger does
}

// feedStop is a change the feed's read of the store has failed at. The feed stands still on
// it and tries again for ever (dispatch), so nothing after it reaches a controller.
type feedStop struct {
	index rev.Index
	row   ident.ID
	name  string
	since time.Time
	until time.Time // when a read succeeded at last; zero while the feed stands still
	tries int
	err   string
}

// feedStoppedAfter is how long the feed tries a failed read again before explain and status
// call it stopped. It is wall time and is not scaled.
const feedStoppedAfter = 10 * time.Second

// wait is a due time one controller registered for one object. It is kept in memory and
// rebuilt at a start: each controller's start invocation registers it again from the store.
type wait struct {
	at time.Duration // on the cluster's running clock
	// wall is the due time on the wall clock, for a due time whose clock is wall
	// (controller:backups): it passes at that wall time whatever the running clock does, and
	// at is only the running time it was computed to be, for explain's order. Zero for a due
	// time on the running clock.
	wall   time.Time
	kind   string // the kind and field that hold the due time
	field  string
	form   string
	reason string
	name   string
	timer  *time.Timer
}

// left is how long until the wait's due time passes.
func (w *wait) left(c *Controllers) time.Duration {
	if !w.wall.IsZero() {
		return time.Until(w.wall)
	}
	return w.at - time.Duration(c.running())
}

// due is the trigger the wait invokes the controller with.
func (w *wait) due() entry.Trigger {
	t := entry.Trigger{Kind: entry.TriggerDue, DueKind: w.kind, DueField: w.field, DueForm: w.form, Clock: "running", DueAt: w.at.Milliseconds()}
	if !w.wall.IsZero() {
		t.Clock, t.DueAt = "wall", w.wall.UnixMilli()
	}
	return t
}

// fault is one test fault: NEXTGEN_TEST_CONTROLLER_FAULT, read only with NEXTGEN_TEST_HOOKS=1.
// The value is a comma-separated list of CONTROLLER:FAULT:OBJECT-NAME[:ENTRIES]:
//
//	undeclared-read   the invocation reads a field its declaration does not list
//	undeclared-write  the invocation proposes a row of a kind its declaration does not list
//	drop-changes      the controller's change triggers for the object are dropped
//	stall-feed        (controller "runtime") the feed stops, once, at the first change to a
//	                  row of that name, until the store has applied ENTRIES more entries
//	fail-read         (controller "runtime") the feed's read of the store fails ENTRIES
//	                  times at the changes to a row of that name
//	drop-start        (controller "runtime") the start invokes no controller for the object
//	                  of that name, so this run holds no memory of it until a trigger comes
//	loop              (controller "instances") an invocation for the workload of that name
//	                  that decided nothing proposes a decision that invokes it again: the
//	                  controller loops through the store (hold.go)
//	slow-what-if      (controller "runtime") a what-if whose node and form are the name, as
//	                  b/rebooted, holds its reader ENTRIES ms longer before it evaluates
//	                  (whatif.go)
type fault struct {
	ctl, what, object string
	entries           int
	done              bool
}

type runtime struct {
	mu   sync.Mutex
	cond *sync.Cond

	byName map[string]*controller
	order  []*controller // the derived order
	places []string      // every controller's name, in the derived order

	objs   map[ident.ID]*objState
	ready  []ident.ID
	active int // objects queued or running

	waits   map[pair]*wait
	obs     map[string]map[pair]bool // observation key -> who read it
	pairObs map[pair][]string
	fails   map[pair]int

	kinds map[ident.ID]kinds.KindRev // by kind revision

	fed     rev.Index // the last change the feed has handled
	feeding bool      // the feed holds changes it has not yet handed over
	again   int       // audit invocations to be run again once the feed has caught up

	byTrigger, byController           map[string]uint64
	invocations, storeReads           uint64
	budgetReads                       uint64 // reads of the store made only to check a decision budget (hold.go)
	resumes, scans, auditDecisions    uint64
	violations, refusedWrites, failed uint64
	feedRetries                       uint64

	// What reaches a person through explain and status, from this run's memory (slice 3).
	lastFail    map[pair]*failure
	feedStop    *feedStop // the change the feed stands still on now
	feedLast    *feedStop // the last change it stood still on and then read
	scansNotRun uint64    // audit scans that ended without a verdict
	scanNotRun  string    // the last one: when, and why

	// The hold (hold.go): the decisions held now, by the pair invoked; what is remembered of
	// a pair's last hold; how many holds began in this run; and each controller's actor.
	holds        map[pair]*hold
	lastHolds    map[pair]lastHold
	holdsBegun   uint64
	actors       map[string]ident.ID
	proposeLocks [64]proposeLock
	// The count-only test hook: the file its lines go to, and each pair's highest count.
	countFile string
	peaks     map[pair]int

	audit   *auditRun
	auditMu sync.Mutex
	faults  []*fault
}

// AuditLine is one controller's line of an audit scan.
type AuditLine struct {
	Controller string   `json:"controller"`
	Objects    int      `json:"objects"`
	Decisions  int      `json:"decisions"`
	Missed     []string `json:"missed,omitempty"`
}

type auditRun struct {
	lines map[string]*AuditLine
}

// WaitInfo is one registered due time, for `nextgen waits`.
type WaitInfo struct {
	Controller string `json:"controller"`
	Object     string `json:"object"`
	ID         string `json:"id"`
	Kind       string `json:"kind"`
	Field      string `json:"field"`
	Form       string `json:"form"`
	Clock      string `json:"clock"`
	AtMs       int64  `json:"at_ms"`
	InMs       int64  `json:"in_ms"`
	Reason     string `json:"reason"`
}

func newRuntime() *runtime {
	r := &runtime{byName: map[string]*controller{}, objs: map[ident.ID]*objState{}, waits: map[pair]*wait{},
		obs: map[string]map[pair]bool{}, pairObs: map[pair][]string{}, fails: map[pair]int{}, lastFail: map[pair]*failure{},
		kinds: map[ident.ID]kinds.KindRev{}, byTrigger: map[string]uint64{}, byController: map[string]uint64{},
		holds: map[pair]*hold{}, lastHolds: map[pair]lastHold{}, actors: map[string]ident.ID{}, peaks: map[pair]int{}}
	r.cond = sync.NewCond(&r.mu)
	if os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
		r.countFile = os.Getenv("NEXTGEN_TEST_BUDGET_COUNT")
		for _, s := range strings.Split(os.Getenv("NEXTGEN_TEST_CONTROLLER_FAULT"), ",") {
			p := strings.Split(s, ":")
			if len(p) < 3 {
				continue
			}
			f := &fault{ctl: p[0], what: p[1], object: p[2]}
			if len(p) > 3 {
				f.entries, _ = strconv.Atoi(p[3])
			}
			r.faults = append(r.faults, f)
		}
	}
	return r
}

func (r *runtime) fault(ctl, what, object string) *fault {
	for _, f := range r.faults {
		if f.ctl == ctl && f.what == what && f.object == object && !f.done {
			return f
		}
	}
	return nil
}

// load reads the declarations, checks them as registration does, and derives the order.
func (c *Controllers) load(v store.View) error {
	rej, err := admission.CheckStored(v)
	if err != nil {
		return err
	}
	if len(rej) > 0 {
		return fmt.Errorf("the stored controller declarations do not check: %v", rej)
	}
	stored, err := admission.Declarations(v)
	if err != nil {
		return err
	}
	var ds []kinds.Declaration
	for _, s := range stored {
		ds = append(ds, s.Declaration)
	}
	r := c.rt
	r.places, _ = kinds.Order(ds)
	fns := map[string]func(*invocation) error{"instances": c.reconcileInstance, "outcomes": c.reconcileOutcome,
		"diagnoses": c.reconcileDiagnosis, "retirement": c.reconcileRetirement,
		"secrets": c.reconcileSecret, "sign-in": c.reconcileSignIn, "backups": c.reconcileBackup}
	for _, name := range r.places {
		for _, s := range stored {
			if s.Name != name || s.Runs != kinds.RunsRuntime {
				continue
			}
			fn, ok := fns[name]
			if !ok {
				return fmt.Errorf("controller %s is declared to run on the runtime, and this release has no function for it", name)
			}
			ctl := &controller{name: name, p: authz.Principal{Controller: "controller:" + name}, decl: s, fn: fn}
			r.byName[name] = ctl
			r.order = append(r.order, ctl)
		}
	}
	for name := range fns {
		if r.byName[name] == nil {
			return fmt.Errorf("the store holds no declaration for controller %s", name)
		}
	}
	return nil
}

// trigger records that t invokes controller ctl for obj. A change at an index the controller
// has already read the object at, or after, invokes nothing. One trigger is kept per
// controller and object: the first, except that any other trigger replaces the audit scan's.
func (c *Controllers) trigger(ctl string, obj ident.ID, t entry.Trigger, force bool) {
	r := c.rt
	if obj.IsZero() || r.byName[ctl] == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	st := r.objs[obj]
	if st == nil {
		st = &objState{pending: map[string]entry.Trigger{}, lastRead: map[string]rev.Index{}, last: map[string]lastInvocation{}}
		r.objs[obj] = st
	}
	if t.Kind == entry.TriggerChange && !force {
		if at, ok := st.lastRead[ctl]; ok && t.Index.Compare(at) <= 0 {
			return
		}
		if st.name != "" && r.fault(ctl, "drop-changes", st.name) != nil {
			return
		}
	}
	if old, ok := st.pending[ctl]; !ok || (old.Kind == entry.TriggerAudit && t.Kind != entry.TriggerAudit) {
		st.pending[ctl] = t
	}
	if !st.running && !st.queued {
		st.queued = true
		r.active++
		r.ready = append(r.ready, obj)
		r.cond.Broadcast()
	}
}

// work runs invocations: one object at a time per worker, its pending controllers in the
// derived order, each with a view of its own.
func (c *Controllers) work(ctx context.Context) {
	r := c.rt
	for {
		r.mu.Lock()
		for len(r.ready) == 0 {
			if ctx.Err() != nil {
				r.mu.Unlock()
				return
			}
			r.cond.Wait()
		}
		obj := r.ready[0]
		r.ready = r.ready[1:]
		st := r.objs[obj]
		if st == nil {
			r.active--
			r.cond.Broadcast()
			r.mu.Unlock()
			continue
		}
		st.queued, st.running = false, true
		r.mu.Unlock()
		for {
			r.mu.Lock()
			var next *controller
			for _, ctl := range r.order {
				if _, ok := st.pending[ctl.name]; ok {
					next = ctl
					break
				}
			}
			if next == nil || ctx.Err() != nil {
				st.running, st.current = false, ""
				r.active--
				// The record's end: a retired object with nothing pending is owed nothing more,
				// so what the runtime holds about it is dropped. A later trigger for it starts a
				// new record.
				if st.retired && len(st.pending) == 0 && r.objs[obj] == st {
					r.drop(obj)
				}
				r.cond.Broadcast()
				r.mu.Unlock()
				break
			}
			t := st.pending[next.name]
			delete(st.pending, next.name)
			st.current = next.name
			r.mu.Unlock()
			c.invoke(ctx, next, obj, st, t)
		}
	}
}

// invocation is one run of a controller for one object.
type invocation struct {
	c    *Controllers
	ctx  context.Context
	ctl  *controller
	obj  ident.ID
	o    store.Object // the object, as the view gives it
	v    *view.Declared
	trig entry.Trigger
	at   rev.Index // the index the view reads at

	prev    *wait // the due time registered before this invocation
	next    *wait // the earliest one this invocation registers
	decided int
	// committed is the index of the decision this invocation last committed.
	committed rev.Index
	held      *hold // the decision this invocation did not propose (hold.go)
	unheld    bool  // the decision being proposed is never held (hold.go, decideObserved)

	// dry is set when the function is evaluated for explain and not applied (explain.go).
	dry *evaluation
	// reading is set for a what-if: one reading of the running clock, the last resume and the
	// wall clock, and each report read once, serves every evaluation it makes (whatif.go).
	// Nil reads the clock and the reports.
	reading *reading
	// hyp is the hypothesis a what-if lays over the observations: the five accessors below
	// ask it before they answer (whatif.go). Nil reads them as they are.
	hyp *hypothesis
}

// running is the cluster's running time as the controller's function reads it: the clock, or
// a what-if's one reading of it (plans/what-if.md, W1). The decision budget's own reads of
// the clock (hold.go) do not come here.
func (in *invocation) running() runclock.Running {
	if in.reading != nil {
		return in.reading.running
	}
	return in.c.running()
}

// lastResume is the running time of the last resume or start, as running reads the clock.
func (in *invocation) lastResume() runclock.Running {
	if in.reading != nil {
		return in.reading.resume
	}
	return in.c.lastResume()
}

var errUndeclared = errors.New("the invocation read outside its declaration")

// The two ways an audit invocation ends without a decision though it has one to make. A
// change after its read is waiting for the pair: that change invokes the controller again.
// Or the feed has not yet handed over every change the invocation read: it is run again.
var (
	errLater      = errors.New("a change after this read is waiting for the object")
	errFeedBehind = errors.New("the change feed has not handed over every change this invocation read")
)

// errPlaceBusy ends an invocation of controller:instances that would choose a node while
// another invocation is choosing one, or from a view older than the last placement chosen
// (instances.go, placing). It decided nothing and registered nothing, and is run again shortly.
var errPlaceBusy = errors.New("another invocation is choosing a node for a placement, or this view is older than the last one chosen")

func (c *Controllers) invoke(ctx context.Context, ctl *controller, obj ident.ID, st *objState, t entry.Trigger) {
	r := c.rt
	p := pair{ctl.name, obj}
	sv, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		c.retry(p, t, err)
		return
	}
	in := &invocation{c: c, ctx: ctx, ctl: ctl, obj: obj, trig: t, at: sv.Index(), v: view.NewDeclared(sv, ctl.decl.Declaration)}
	defer in.v.Close()
	r.mu.Lock()
	r.storeReads++
	// An audit invocation that reads ahead of the feed does not mark the object as read: a
	// change the feed has yet to hand over would be dropped as already read, and the audit
	// would take its decision for a missed trigger.
	if t.Kind != entry.TriggerAudit || r.fed.Compare(in.at) >= 0 {
		st.lastRead[ctl.name] = in.at
	}
	in.prev = r.waits[p]
	if in.prev != nil {
		in.prev.timer.Stop()
		delete(r.waits, p)
	}
	for _, k := range r.pairObs[p] {
		delete(r.obs[k], p)
	}
	delete(r.pairObs, p)
	r.mu.Unlock()

	in.o, err = in.v.ObjectByID(obj)
	if errors.Is(err, store.ErrNotFound) {
		c.forget(obj)
		return
	}
	if err != nil {
		c.retry(p, t, err)
		return
	}
	kr, err := c.kindRev(sv, in.o.KindRev)
	if err != nil {
		c.retry(p, t, err)
		return
	}
	if !ctl.decl.ActsOnKind(kr.Name, kr.Class == kinds.Declared) {
		return
	}
	r.mu.Lock()
	st.name = in.o.Name
	st.retired = in.o.State == store.Retired
	st.seq++
	st.last[ctl.name] = lastInvocation{seq: st.seq, trig: t, at: in.at}
	r.invocations++
	r.byTrigger[t.Kind]++
	r.byController[ctl.name]++
	if t.Kind == entry.TriggerAudit && r.audit != nil {
		r.audit.line(ctl.name).Objects++
	}
	readFault, writeFault := r.fault(ctl.name, "undeclared-read", in.o.Name), r.fault(ctl.name, "undeclared-write", in.o.Name)
	r.mu.Unlock()

	if readFault != nil {
		for _, f := range kr.Fields {
			if !ctl.decl.ReadsField(kr.Name, f.Name, kr.Class == kinds.Declared) {
				in.o.Fields[f.ID].Touch() // the read a reader of the view makes (view/read.go)
				break
			}
		}
	}
	if writeFault != nil {
		writeFault.done = true
		err = in.decide(admission.Decision{Tenant: in.o.Tenant, RequestID: ident.New(), Target: obj,
			Reason: "test fault: a row of a kind the controller did not declare",
			Rows:   []admission.DecisionRow{{Op: "insert", Kind: "dns_record", Name: "fault"}}})
		var rej *admission.Rejected
		if errors.As(err, &rej) {
			r.mu.Lock()
			r.refusedWrites++
			r.failedLocked(p, "its decision was refused: "+oneLine(err), false)
			r.mu.Unlock()
		}
		return
	}
	err = c.call(in)
	in.v.Close()
	if errors.Is(err, errHeld) {
		err = nil // a held decision is not a failure: its due time is registered below
	}
	if vs := in.v.Violations(); len(vs) > 0 {
		// The invocation fails. It proposed nothing after the read, registers no wait, and is
		// not tried again: the next trigger invokes it.
		line := fmt.Sprintf("error[%s] %s: the invocation for %s %s read %s, which its declaration does not list; it fails and proposes nothing",
			CodeUndeclaredRead, ctl.p.Controller, kr.Name, in.o.Name, strings.Join(vs, ", "))
		r.mu.Lock()
		r.violations++
		r.failedLocked(p, line, false)
		r.mu.Unlock()
		c.o.Logf("%s", line)
		// Under the test hooks, an undeclared read that no test fault asked for is also written
		// to the read check's file, which every demonstration script fails on.
		if f := os.Getenv("NEXTGEN_READ_CHECK"); f != "" && readFault == nil && os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
			if fh, err := os.OpenFile(f, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600); err == nil {
				fmt.Fprintln(fh, line)
				fh.Close()
			}
		}
		return
	}
	busy := errors.Is(err, errPlaceBusy)
	if behind := busy || errors.Is(err, errFeedBehind); behind || errors.Is(err, errLater) {
		// The invocation decided nothing and registered nothing: its due time stands.
		r.mu.Lock()
		if w := in.prev; w != nil && r.waits[p] == nil {
			w.timer.Reset(max(w.left(c), 0))
			r.waits[p] = w
		}
		if behind {
			r.again++
		}
		r.mu.Unlock()
		if behind {
			again := 100 * time.Millisecond
			if busy {
				again = 10 * time.Millisecond // the lock is held for one decision only
			}
			time.AfterFunc(again, func() {
				c.trigger(ctl.name, obj, t, true)
				r.mu.Lock()
				r.again--
				r.mu.Unlock()
			})
		}
		return
	}
	if err != nil {
		c.retry(p, t, err)
		return
	}
	r.mu.Lock()
	delete(r.fails, p)
	delete(r.lastFail, p)
	began := c.noteHold(p, in)
	if w := in.next; w != nil {
		w.name = in.o.Name
		due := w.due()
		w.timer = time.AfterFunc(max(w.left(c), 0), func() { c.trigger(ctl.name, obj, due, false) })
		r.waits[p] = w
	}
	r.mu.Unlock()
	if began != "" {
		c.o.Logf("%s", began)
	}
}

// retry invokes the pair again after a failure that was not the controller's: a store read
// that failed, or a decision admission refused (a stale read, most often).
func (c *Controllers) retry(p pair, t entry.Trigger, err error) {
	r := c.rt
	if c.ctx.Err() != nil {
		return
	}
	r.mu.Lock()
	r.failed++
	n := r.fails[p]
	r.fails[p] = n + 1
	what := "it could not read the store: "
	var rej *admission.Rejected
	if errors.As(err, &rej) {
		what = "its decision was refused: "
	}
	r.failedLocked(p, what+oneLine(err), true)
	r.mu.Unlock()
	delay := min(50*time.Millisecond<<min(n, 7), 5*time.Second)
	time.AfterFunc(delay, func() { c.trigger(p.ctl, p.obj, t, true) })
}

// forget drops what the runtime holds about an object that is gone.
func (c *Controllers) forget(obj ident.ID) {
	r := c.rt
	c.mu.Lock()
	delete(c.workloads, obj)
	delete(c.retiring, obj)
	c.mu.Unlock()
	r.mu.Lock()
	defer r.mu.Unlock()
	st := r.objs[obj]
	r.drop(obj)
	if st != nil && (st.running || st.queued) {
		r.objs[obj] = st
	}
}

// drop removes what the runtime holds about one object: its record, its due times, the
// observations read for it and its failures. The caller holds r.mu.
func (r *runtime) drop(obj ident.ID) {
	for _, ctl := range r.order {
		p := pair{ctl.name, obj}
		if w := r.waits[p]; w != nil {
			w.timer.Stop()
			delete(r.waits, p)
		}
		for _, k := range r.pairObs[p] {
			delete(r.obs[k], p)
		}
		delete(r.pairObs, p)
		delete(r.fails, p)
		delete(r.lastFail, p)
		delete(r.holds, p)
		delete(r.lastHolds, p)
	}
	delete(r.objs, obj)
}

// failedLocked remembers how a controller's invocation for one object failed, for explain.
// The caller holds r.mu.
func (r *runtime) failedLocked(p pair, text string, again bool) {
	f := r.lastFail[p]
	if f == nil {
		f = &failure{}
		r.lastFail[p] = f
	}
	f.at, f.text, f.again = time.Now(), text, again
	f.tries++
}

// oneLine is an error as one line of at most 400 bytes.
func oneLine(err error) string {
	s := strings.Join(strings.Fields(err.Error()), " ")
	if len(s) > 400 {
		s = s[:400] + "..."
	}
	return s
}

func (c *Controllers) kindRev(v store.View, id ident.ID) (kinds.KindRev, error) {
	r := c.rt
	r.mu.Lock()
	kr, ok := r.kinds[id]
	r.mu.Unlock()
	if ok {
		return kr, nil
	}
	kr, err := v.KindRev(id)
	if err == nil {
		r.mu.Lock()
		r.kinds[id] = kr
		r.mu.Unlock()
	}
	return kr, err
}

// decide proposes the invocation's decision, with its cause: the trigger, the index read at
// and the declaration's revision. The view is closed first, because the store has few read
// connections and admission needs one. An invocation that read outside its declaration
// proposes nothing.
func (in *invocation) decide(d admission.Decision) error {
	c, r := in.c, in.c.rt
	if in.dry != nil {
		// Evaluated for explain: the decision is kept as what the controller would decide,
		// or as held, and nothing is proposed. The budget is read through explain's own view.
		if r.countFile == "" && !in.unheld {
			if h, err := c.budgetHold(in.v, in.ctl, d); err != nil {
				return err
			} else if h != nil {
				in.dry.withheld = append(in.dry.withheld, d)
				return in.hold(h)
			}
		}
		in.dry.decides = append(in.dry.decides, d.Reason)
		in.dry.decisions = append(in.dry.decisions, d) // with its rows, for a what-if
		return nil
	}
	// What the decision budget is computed from, read while the invocation's view is open
	// (hold.go, heldNow). A read that fails here is made again there.
	var pre *decisionTimes
	if t, err := c.budgetTimes(in.v, in.ctl, d); err == nil {
		pre = &t
	}
	in.v.Close()
	if len(in.v.Violations()) > 0 {
		return errUndeclared
	}
	if in.trig.Kind == entry.TriggerAudit {
		// A trigger that is on its way is not a missed one: a change the feed has not yet
		// handed over, a report being counted, or a due time that has just passed. The
		// decision waits until the feed has handed over every change up to the index read at
		// (or holds nothing and a fifth of a second has passed, for an entry that writes no
		// row), and takes a trigger that arrives for the pair as its cause. A change above the
		// index read at is not its cause: the invocation ends, and that change invokes the
		// controller again. A feed still behind after 2 s cannot tell a late trigger from a
		// missed one: the invocation ends and is run again.
		began := time.Now()
		caught, later := false, false
		for {
			since := time.Since(began)
			r.mu.Lock()
			caught = r.fed.Compare(in.at) >= 0 || (!r.feeding && since > 200*time.Millisecond)
			if st := r.objs[in.obj]; st != nil {
				if t, ok := st.pending[in.ctl.name]; ok && t.Kind != entry.TriggerAudit {
					if t.Kind == entry.TriggerChange && t.Index.Compare(in.at) > 0 {
						later = true
					} else {
						in.trig = t
						delete(st.pending, in.ctl.name)
					}
				}
			}
			r.mu.Unlock()
			if later || in.trig.Kind != entry.TriggerAudit || (caught && since > 100*time.Millisecond) || since > 2*time.Second {
				break
			}
			time.Sleep(20 * time.Millisecond)
		}
		if later {
			return errLater
		}
		if w := in.prev; in.trig.Kind == entry.TriggerAudit && w != nil && w.left(c) <= 0 {
			in.trig = w.due()
		}
		if in.trig.Kind == entry.TriggerAudit && !caught {
			return errFeedBehind
		}
	}
	// The one place a decision is held and not proposed (hold.go). The lock is kept until the
	// decision has committed, so the next check for this controller and target reads it.
	lock := r.proposing(in.ctl.name, d.Target)
	lock.Lock()
	defer lock.Unlock()
	if in.unheld {
		lock.unsure = true // never held: it is proposed next, and proposed() says when it committed
	} else if h, err := in.heldNow(lock, d, pre); err != nil {
		return err
	} else if h != nil {
		return in.hold(h)
	}
	t := in.trig
	d.Trigger, d.ReadAt, d.DeclRev = &t, in.at, in.ctl.decl.Rev
	res, err := decider.Do(in.ctx, c.o.Admit, in.ctl.p, d)
	if err != nil {
		c.o.Logf("%s: decision refused, read again later: %v (%s)", in.ctl.p.Controller, err, d.Reason)
		return err
	}
	lock.proposed(res.Index)
	in.decided++
	in.committed = res.Index
	c.o.Logf("%s: %s at %s", in.ctl.p.Controller, d.Reason, res.Index)
	if t.Kind == entry.TriggerAudit {
		line := fmt.Sprintf("error[%s] %s decided for %s (%s) at %s under the audit scan, so a trigger was missed: %s",
			CodeAuditDecision, in.ctl.p.Controller, in.o.Name, in.obj, res.Index, d.Reason)
		c.o.Logf("%s", line)
		r.mu.Lock()
		r.auditDecisions++
		if r.audit != nil {
			l := r.audit.line(in.ctl.name)
			l.Decisions++
			l.Missed = append(l.Missed, line)
		}
		r.mu.Unlock()
	}
	return nil
}

func (a *auditRun) line(ctl string) *AuditLine {
	l := a.lines[ctl]
	if l == nil {
		l = &AuditLine{Controller: "controller:" + ctl}
		a.lines[ctl] = l
	}
	return l
}

// waitUntil registers a due time: the running time at, held by kind.field in the given form.
// An invocation keeps the earliest one it registers. When it passes, the controller is
// invoked for the object with that due time as its trigger.
func (in *invocation) waitUntil(at time.Duration, kind, field, form, reason string) {
	if in.dry != nil {
		in.dry.dues = append(in.dry.dues, wait{at: at, kind: kind, field: field, form: form, reason: reason})
	}
	if in.next == nil || at < in.next.at {
		in.next = &wait{at: at, kind: kind, field: field, form: form, reason: reason}
	}
}

// waitWall registers a due time on the wall clock (a declared due time whose clock is wall):
// it passes at the wall time at, whether or not the control plane ran in between, so a stop
// does not move it. It is kept beside the running clock's due times by the running time it
// is computed to be now, and the earliest is registered.
func (in *invocation) waitWall(at time.Time, kind, field, form, reason string) {
	run := time.Duration(in.running()) + at.Sub(in.wallNow())
	if in.dry != nil {
		in.dry.dues = append(in.dry.dues, wait{at: run, wall: at, kind: kind, field: field, form: form, reason: reason})
	}
	if in.next == nil || run < in.next.at {
		in.next = &wait{at: run, wall: at, kind: kind, field: field, form: form, reason: reason}
	}
}

// wallNow is the wall time as the controller's function reads it: the clock, or a what-if's
// one reading of it.
func (in *invocation) wallNow() time.Time {
	if in.reading != nil {
		return in.reading.wall
	}
	return time.Now()
}

// waitReport registers a due time computed from a report: the report must go on saying what
// it says for d more. The next report after that is the one read, so one ping is added.
func (in *invocation) waitReport(d time.Duration, kind, field, reason string) {
	in.waitUntil(time.Duration(in.running())+d+in.c.o.Timing.Ping+20*time.Millisecond, kind, field, "report", reason)
}

// observe records that the invocation read an observation, so that a report that changes it
// invokes the controller for this object again.
func (in *invocation) observe(name, key string) {
	if !slices.Contains(in.ctl.decl.Observes, name) {
		in.v.Misread("observation", name)
	}
	if in.dry != nil {
		return // evaluated for explain: nothing is registered
	}
	r := in.c.rt
	p := pair{in.ctl.name, in.obj}
	r.mu.Lock()
	if r.obs[key] == nil {
		r.obs[key] = map[pair]bool{}
	}
	if !r.obs[key][p] {
		r.obs[key][p] = true
		r.pairObs[p] = append(r.pairObs[p], key)
	}
	r.mu.Unlock()
}

// The accessors below, with enforcesSignIn (signin.go), are the only way a controller's
// function learns what a node says. Under a what-if each asks its hypothesis first
// (whatif.go); nothing else about the function changes.

func (in *invocation) health(inst ident.ID, gen int64) evidence.Health {
	in.observe("instance.readiness", "i:"+inst.String())
	var h evidence.Health
	if in.reading != nil {
		h = in.reading.health(inst, gen, in.c.o.Evidence.Health)
	} else {
		h = in.c.o.Evidence.Health(inst, gen)
	}
	if in.hyp != nil {
		h = in.hyp.health(inst, gen, h)
	}
	if in.dry != nil {
		in.dry.healths = append(in.dry.healths, h)
	}
	return h
}

func (in *invocation) ended(inst ident.ID, gen int64) (evidence.End, bool) {
	in.observe("instance.execution", "i:"+inst.String())
	var e evidence.End
	var ok bool
	if in.reading != nil {
		e, ok = in.reading.ended(inst, gen, in.c.o.Evidence.Ended)
	} else {
		e, ok = in.c.o.Evidence.Ended(inst, gen)
	}
	if in.hyp != nil {
		return in.hyp.ended(inst, gen, e, ok)
	}
	return e, ok
}

func (in *invocation) volume(node string, vol ident.ID) nodeproto.VolumeReport {
	in.observe("volume.state", "v:"+node+"/"+vol.String())
	var rep nodeproto.VolumeReport
	if in.reading != nil {
		rep = in.reading.volume(node, vol, in.c.o.Evidence.Volume)
	} else {
		rep = in.c.o.Evidence.Volume(node, vol)
	}
	if in.hyp != nil {
		return in.hyp.volume(node, vol, rep)
	}
	return rep
}

func (in *invocation) placeableFor(class string) []string {
	in.observe("node.session", "sessions")
	var nodes []string
	if in.reading != nil {
		nodes = in.reading.placeableFor(class, in.c.o.Sessions.PlaceableFor)
	} else {
		nodes = in.c.o.Sessions.PlaceableFor(class)
	}
	if in.hyp != nil {
		return in.hyp.placeable(class, nodes)
	}
	return nodes
}

// filesWithheld says whether the node's last assignment set withheld inst's files at gen for
// the frame (R0115). A what-if reads it once, and its hypothesis does not change it: what a
// set withholds follows from the store, not from whether the node is heard.
func (in *invocation) filesWithheld(inst ident.ID, gen int64) (session.Framed, bool) {
	in.observe("node.session", "f:"+inst.String())
	if in.reading != nil {
		return in.reading.framed(inst, gen, in.c.o.Sessions.FilesWithheld)
	}
	return in.c.o.Sessions.FilesWithheld(inst, gen)
}

// pathless says whether the node's last assignment set recorded inst at gen as needing a node
// it has no path to (R0118, plans/release-12.md, decision 12). A what-if reads it as it is
// now, with no copy of its own: what a set lacks follows from the store and each node's
// protocol, not from whether the node is heard.
func (in *invocation) pathless(inst ident.ID, gen int64) (session.Pathless, bool) {
	in.observe("node.session", "p:"+inst.String())
	return in.c.o.Sessions.PathlessOf(inst, gen)
}

// EvidenceChanged invokes the controllers that read an observation a report has changed.
func (c *Controllers) EvidenceChanged(ch evidence.Change) {
	key := "i:" + ch.Instance.String()
	switch {
	case ch.Observation == evidence.ObsVolumeBackup:
		key = backupRunKey(ch.Volume)
	case ch.Observation == evidence.ObsStoreBackup:
		key = storeBackupKey
	case ch.Observation == evidence.ObsVolumeAsked:
		key = askKey(ch.Volume)
	case ch.Instance.IsZero():
		key = "v:" + ch.Node + "/" + ch.Volume.String()
	}
	c.observed(key, entry.Trigger{Kind: entry.TriggerReport, Observation: ch.Observation, Node: ch.Node, Session: ch.Session.String(), Seq: ch.Seq})
}

// SessionsChanged invokes the controllers that read which nodes have a session, when a node's
// session opens or ends.
func (c *Controllers) SessionsChanged() {
	c.observed("sessions", entry.Trigger{Kind: entry.TriggerReport, Observation: "node.session"})
	c.trackSessions() // which node went or came back, for R0117 (silence.go)
}

// FramedChanged invokes the controllers that read whether an instance's files were withheld
// from its node's assignment set for the frame (R0115), or whether the set lacks a path the
// instance needs (R0118), when either changes.
func (c *Controllers) FramedChanged(insts []ident.ID) {
	for _, id := range insts {
		c.observed("f:"+id.String(), entry.Trigger{Kind: entry.TriggerReport, Observation: "node.session"})
		c.observed("p:"+id.String(), entry.Trigger{Kind: entry.TriggerReport, Observation: "node.session"})
	}
}

func (c *Controllers) observed(key string, t entry.Trigger) {
	r := c.rt
	if c.ctx == nil {
		return
	}
	r.mu.Lock()
	ps := make([]pair, 0, len(r.obs[key]))
	for p := range r.obs[key] {
		ps = append(ps, p)
	}
	r.mu.Unlock()
	for _, p := range ps {
		c.trigger(p.ctl, p.obj, t, false)
	}
}

// scanAll invokes every runtime controller for every object that may need one: the start of
// the control plane, a reset of the feed, and the audit scan. The objects are every workload,
// every retiring object, and the target of every outcome still progressing, which covers a
// delete whose tombstone was written just before the control plane stopped.
func (c *Controllers) scanAll(ctx context.Context, trig string) error {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	defer v.Close()
	ws, err := view.Workloads(v, c.k)
	if err != nil {
		return err
	}
	rs, err := v.Retiring()
	if err != nil {
		return err
	}
	prog, err := v.Where(c.k.Outcome.Kind, "state", kinds.StrValue("progressing"))
	if err != nil {
		return err
	}
	var ids []ident.ID
	seen := map[ident.ID]bool{}
	add := func(id ident.ID) {
		if !id.IsZero() && !seen[id] {
			seen[id] = true
			ids = append(ids, id)
		}
	}
	// The drop-start test fault: the start invokes no controller for an object of that name.
	dropped := func(o store.Object) bool {
		if trig != entry.TriggerStart || len(c.rt.faults) == 0 {
			return false
		}
		c.rt.mu.Lock()
		defer c.rt.mu.Unlock()
		if c.rt.fault("runtime", "drop-start", o.Name) != nil {
			seen[o.ID] = true
			return true
		}
		return false
	}
	c.mu.Lock()
	for _, w := range ws {
		c.workloads[w.ID] = true
		if !dropped(w) {
			add(w.ID)
		}
	}
	for _, o := range rs {
		if o.Kind != c.k.Workload.Kind {
			c.retiring[o.ID] = true
		}
		if !dropped(o) {
			add(o.ID)
		}
	}
	c.mu.Unlock()
	for _, o := range prog {
		add(view.ID(c.k.Outcome, o, "target"))
	}
	own, err := c.ownObjects(v, func(o store.Object) bool { return !dropped(o) })
	if err != nil {
		return err
	}
	v.Close()
	c.rt.mu.Lock()
	c.rt.storeReads++
	c.rt.mu.Unlock()
	for _, id := range ids {
		for _, ctl := range c.rt.order {
			if _, named := own[ctl.name]; !named {
				c.trigger(ctl.name, id, entry.Trigger{Kind: trig}, false)
			}
		}
	}
	for _, ctl := range c.rt.order {
		for _, id := range own[ctl.name] {
			c.trigger(ctl.name, id, entry.Trigger{Kind: trig}, false)
		}
	}
	return nil
}

// ownObjects lists, for each controller that acts on named kinds of its own and on nothing
// else, every object it acts on that is not retired: every secret for controller:secrets,
// every identity provider and route for controller:sign-in (plans/controllers.md, slice 5),
// and every volume and the backup target for controller:backups (plans/lose-the-machine.md,
// L1). A scan invokes such a controller for these and for no other object. keep says whether
// a scan takes an object.
func (c *Controllers) ownObjects(v store.View, keep func(store.Object) bool) (map[string][]ident.ID, error) {
	out := map[string][]ident.ID{}
	secrets, signIn, backups := c.rt.byName["secrets"] != nil, c.rt.byName["sign-in"] != nil, c.rt.byName["backups"] != nil
	if !secrets && !signIn && !backups {
		return out, nil
	}
	list := func(name string, tenant, kind ident.ID) error {
		os, err := store.ListAll(v, tenant, kind)
		for _, o := range os {
			if o.State != store.Retired && keep(o) {
				out[name] = append(out[name], o.ID)
			}
		}
		return err
	}
	ts, err := view.Tenants(v, c.k)
	if err != nil {
		return nil, err
	}
	if secrets {
		out["secrets"] = []ident.ID{}
	}
	if signIn {
		out["sign-in"] = []ident.ID{}
		if err := list("sign-in", c.k.Root, c.k.IdentityProvider.Kind); err != nil {
			return nil, err
		}
	}
	// controller:backups: every volume, and the backup target (backups.go).
	if backups {
		out["backups"] = []ident.ID{}
		if !c.bk.target.IsZero() {
			if err := list("backups", c.k.Root, c.bk.target); err != nil {
				return nil, err
			}
		}
		for _, t := range ts {
			if err := list("backups", t.ID, c.k.Volume.Kind); err != nil {
				return nil, err
			}
		}
	}
	for _, t := range ts {
		if secrets {
			if err := list("secrets", t.ID, c.k.Secret.Kind); err != nil {
				return nil, err
			}
		}
		if signIn {
			if err := list("sign-in", t.ID, c.k.Route.Kind); err != nil {
				return nil, err
			}
		}
	}
	return out, nil
}

// lifted invokes the controllers that wait while a restored control plane is held, for every
// object they act on, as a reset of the feed does: a person has said this control plane is
// the live one (restore.Lift).
func (c *Controllers) lifted() {
	if c.ctx == nil || c.ctx.Err() != nil {
		return
	}
	v, err := c.o.Store.Read(c.ctx, c.o.Budget)
	if err != nil {
		c.o.Logf("controllers: the read after the hold was lifted failed: %v", err)
		return
	}
	own, err := c.ownObjects(v, func(store.Object) bool { return true })
	v.Close()
	if err != nil {
		c.o.Logf("controllers: the read after the hold was lifted failed: %v", err)
		return
	}
	for _, ctl := range []string{"sign-in", "backups"} {
		for _, id := range own[ctl] {
			c.trigger(ctl, id, entry.Trigger{Kind: entry.TriggerReset}, false)
		}
	}
}

// rest waits until no invocation is queued, running or to be run again, and the feed has
// handled every entry the store has applied. An entry that writes no row (a failed one, or
// one of the log's own) is never handed over, so the feed also counts as caught up once it
// holds no change and neither it nor the store's applied index has moved for a fifth of a
// second. A feed that holds a change it has not handed over is never at rest.
func (c *Controllers) rest(ctx context.Context, limit time.Duration) error {
	r := c.rt
	deadline := time.Now().Add(limit)
	var lastApplied, lastFed rev.Index
	still := time.Now()
	for {
		applied := c.o.Store.Status().Applied
		r.mu.Lock()
		fed, active, feeding := r.fed, r.active+r.again, r.feeding
		r.mu.Unlock()
		if applied != lastApplied || fed != lastFed || active != 0 || feeding {
			lastApplied, lastFed, still = applied, fed, time.Now()
		}
		if active == 0 && !feeding && (fed.Compare(applied) >= 0 || time.Since(still) >= 200*time.Millisecond) {
			return nil
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the controllers did not come to rest within %s", limit)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// Audit is the audit scan: it invokes every runtime controller for every object it acts on,
// once the controllers are at rest. With every trigger delivered it decides nothing. A
// decision it makes means a trigger was missed: it is logged with C0102, counted in status,
// and returned. The scan runs every hour, and on `nextgen audit`.
func (c *Controllers) Audit(ctx context.Context) ([]AuditLine, error) {
	r := c.rt
	r.auditMu.Lock()
	defer r.auditMu.Unlock()
	// A feed that is stopped cannot come to rest: the scan says so at once, with the change
	// it is stopped on, and does not wait.
	r.mu.Lock()
	stopped := r.feedStop != nil && time.Since(r.feedStop.since) >= feedStoppedAfter
	r.mu.Unlock()
	if stopped {
		return nil, c.scanNotRun(ctx, errors.New("the controllers cannot come to rest, so the audit scan did not run"))
	}
	if err := c.rest(ctx, 30*time.Second); err != nil {
		return nil, c.scanNotRun(ctx, err)
	}
	run := &auditRun{lines: map[string]*AuditLine{}}
	r.mu.Lock()
	for _, ctl := range r.order {
		run.line(ctl.name)
	}
	r.audit = run
	r.mu.Unlock()
	err := c.scanAll(ctx, entry.TriggerAudit)
	if err == nil {
		err = c.rest(ctx, 60*time.Second)
	}
	if err != nil {
		err = c.scanNotRun(ctx, err)
	}
	r.mu.Lock()
	r.audit = nil
	if err == nil {
		// A scan that ran to a verdict: what the last one without a verdict said is over. The
		// count stays.
		r.scanNotRun = ""
	}
	var out []AuditLine
	for _, ctl := range r.order {
		out = append(out, *run.lines[ctl.name])
	}
	r.mu.Unlock()
	return out, err
}

// scanNotRun counts an audit scan that ended without a verdict and keeps why, for status and
// explain. A scan that could not come to rest because the feed stands still says so.
func (c *Controllers) scanNotRun(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		return err
	}
	r := c.rt
	r.mu.Lock()
	defer r.mu.Unlock()
	if f := r.feedStop; f != nil {
		err = fmt.Errorf("%w: %s", err, f.line(time.Now()))
	}
	r.scansNotRun++
	r.scanNotRun = fmt.Sprintf("at %s: %s", time.Now().UTC().Format("15:04:05"), oneLine(err))
	return err
}

// Waits lists the registered due times, soonest first.
func (c *Controllers) Waits() []WaitInfo {
	r := c.rt
	now := time.Duration(c.running())
	r.mu.Lock()
	defer r.mu.Unlock()
	out := []WaitInfo{}
	for p, w := range r.waits {
		wi := WaitInfo{Controller: "controller:" + p.ctl, Object: w.name, ID: p.obj.String(), Kind: w.kind, Field: w.field,
			Form: w.form, Clock: "running", AtMs: w.at.Milliseconds(), InMs: (w.at - now).Milliseconds(), Reason: w.reason}
		if !w.wall.IsZero() {
			// A wall due time: at_ms is Unix time in ms, and the order below is by when it passes.
			wi.Clock, wi.AtMs, wi.InMs = "wall", w.wall.UnixMilli(), time.Until(w.wall).Milliseconds()
		}
		out = append(out, wi)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].InMs != out[j].InMs {
			return out[i].InMs < out[j].InMs
		}
		return out[i].Controller+out[i].ID < out[j].Controller+out[j].ID
	})
	return out
}

// ReportWaits lists, soonest first, when each counted fresh report goes stale: the moments
// the controllers that read a report are invoked at with no change in the store and no due
// time of their own, unless the node reports before. A node that reports moves them on at
// every ping, so they are not among the registered due times.
func (c *Controllers) ReportWaits() []WaitInfo {
	out := []WaitInfo{}
	if c.o.Evidence == nil {
		return out
	}
	now := time.Duration(c.running())
	for _, s := range c.o.Evidence.Staleness() {
		in := time.Until(s.At)
		out = append(out, WaitInfo{Controller: "report", Object: s.Node, ID: s.Instance.String(), Kind: "instance", Field: "readiness",
			Form: "report", Clock: "running", AtMs: (now + in).Milliseconds(), InMs: in.Milliseconds(),
			Reason: fmt.Sprintf("the report about this instance (session %s, report %d) goes stale unless node %s reports before; the controllers that read it are invoked then",
				s.Session, s.Seq, s.Node)})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].AtMs != out[j].AtMs {
			return out[i].AtMs < out[j].AtMs
		}
		return out[i].ID < out[j].ID
	})
	return out
}

// Figures are the runtime's figures for status.
func (c *Controllers) Figures() []store.Figure {
	// The held workloads (release 7), read first: c.mu is never taken while r.mu is held.
	c.mu.Lock()
	onHold := make([]string, 0, len(c.onHold))
	for _, n := range c.onHold {
		onHold = append(onHold, n)
	}
	c.mu.Unlock()
	sort.Strings(onHold)
	// The damping buckets' writes, read before r.mu is taken.
	var damping uint64
	if c.o.Buckets != nil {
		damping = c.o.Buckets.Writes()
	}
	r := c.rt
	r.mu.Lock()
	defer r.mu.Unlock()
	out := []store.Figure{{Name: "controller_invocations", Value: r.invocations}}
	for _, k := range []string{entry.TriggerChange, entry.TriggerReport, entry.TriggerDue, entry.TriggerStart, entry.TriggerReset, entry.TriggerAudit} {
		out = append(out, store.Figure{Name: "invocations_" + k, Value: r.byTrigger[k]})
	}
	for _, ctl := range r.order {
		out = append(out, store.Figure{Name: "invoked_" + ctl.name, Value: r.byController[ctl.name]})
	}
	out = append(out, store.Figure{Name: "controller_store_reads", Value: r.storeReads},
		store.Figure{Name: "controller_waits", Value: uint64(len(r.waits))},
		store.Figure{Name: "controller_retries", Value: r.failed},
		store.Figure{Name: "undeclared_reads", Value: r.violations},
		store.Figure{Name: "undeclared_writes_refused", Value: r.refusedWrites},
		store.Figure{Name: "feed_resumes", Value: r.resumes},
		store.Figure{Name: "feed_scans", Value: r.scans},
		store.Figure{Name: "feed_read_retries", Value: r.feedRetries},
		store.Figure{Name: "audit_decisions", Value: r.auditDecisions},
		store.Figure{Name: "audit_scans_not_run", Value: r.scansNotRun},
		store.Figure{Name: "controller_failures_held", Value: uint64(len(r.lastFail))},
		// The holds that began in this run: one C0103 line each.
		store.Figure{Name: "decision_holds_begun", Value: r.holdsBegun},
		// Decisions whose budget needed a read of the store of its own (hold.go, heldNow).
		store.Figure{Name: "decision_budget_reads", Value: r.budgetReads},
		// The objects the runtime holds a record for: every object triggered in this run that
		// is not retired with nothing pending.
		store.Figure{Name: "controller_records", Value: uint64(len(r.objs))},
		// The calls that may have changed this run's damping buckets (diag.Buckets.Writes):
		// explain and what-if write a copy, so asking leaves it as it was.
		store.Figure{Name: "damping_writes", Value: damping},
		// How often an outside system was asked: the secret provider about one secret's
		// versions, and an issuer for its description and keys. At rest both stand still
		// between the checks' periods.
		store.Figure{Name: "secret_checks", Value: c.secretChecks.Load()},
		store.Figure{Name: "issuer_reads", Value: c.issuerReads.Load()})
	// The objects each controller has a decision held for now (hold.go).
	heldBy := map[string]uint64{}
	for p := range r.holds {
		heldBy[p.ctl]++
	}
	for _, ctl := range r.order {
		out = append(out, store.Figure{Name: "held_" + ctl.name, Value: heldBy[ctl.name]})
	}
	// What concerns no one object, in words, from this run's memory. Each line is there only
	// while it has something to say.
	now := time.Now()
	if f := r.feedStop; f != nil && now.Sub(f.since) >= feedStoppedAfter {
		out = append(out, store.Figure{Name: "feed_stopped", Value: f.line(now)})
	}
	if f := r.feedLast; f != nil {
		out = append(out, store.Figure{Name: "feed_read_failed_last", Value: f.line(now)})
	}
	if r.scanNotRun != "" {
		out = append(out, store.Figure{Name: "audit_scan_not_run_last", Value: r.scanNotRun})
	}
	// A workload's own hold: not the decision holds above (held_NAME), nor the control
	// plane's restore hold (held). Each is stopped, with none placed, until its hold is lifted.
	out = append(out, store.Figure{Name: "workloads_on_hold", Value: uint64(len(onHold))})
	if len(onHold) > 0 {
		out = append(out, store.Figure{Name: "on_hold", Value: strings.Join(onHold, ", ")})
	}
	return out
}

// line says which change the feed's read failed at, since when, how often and why.
func (f *feedStop) line(now time.Time) string {
	since := f.since.UTC().Format("15:04:05")
	if !f.until.IsZero() {
		return fmt.Sprintf("the change feed's read of the store failed %s at the change at %s to %s (%s), from %s to %s; it then succeeded, and no trigger was lost. The error: %s",
			times(f.tries), f.index, f.name, f.row, since, f.until.UTC().Format("15:04:05"), f.err)
	}
	for_ := now.Sub(f.since).Round(time.Second)
	if now.Sub(f.since) < feedStoppedAfter {
		return fmt.Sprintf("the change feed's read of the store has failed %s at the change at %s to %s (%s), since %s (%s ago). It tries again, and every later change waits behind it. The error: %s",
			times(f.tries), f.index, f.name, f.row, since, for_, f.err)
	}
	return fmt.Sprintf("the change feed is stopped on the change at %s to %s (%s), since %s (%s ago, past the %s after which it is called stopped): its read of the store has failed %s. No later change reaches a controller until that read succeeds; it is tried again every 2 s. The error: %s",
		f.index, f.name, f.row, since, for_, feedStoppedAfter, times(f.tries), f.err)
}

func times(n int) string {
	if n == 1 {
		return "once"
	}
	return fmt.Sprintf("%d times", n)
}
