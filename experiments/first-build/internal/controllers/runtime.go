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
	name     string
	running  bool
	queued   bool
}

// wait is a due time one controller registered for one object. It is kept in memory and
// rebuilt at a start: each controller's start invocation registers it again from the store.
type wait struct {
	at     time.Duration // on the cluster's running clock
	kind   string        // the kind and field that hold the due time
	field  string
	form   string
	reason string
	name   string
	timer  *time.Timer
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
	resumes, scans, auditDecisions    uint64
	violations, refusedWrites, failed uint64
	feedRetries                       uint64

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
		obs: map[string]map[pair]bool{}, pairObs: map[pair][]string{}, fails: map[pair]int{},
		kinds: map[ident.ID]kinds.KindRev{}, byTrigger: map[string]uint64{}, byController: map[string]uint64{}}
	r.cond = sync.NewCond(&r.mu)
	if os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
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
		"diagnoses": c.reconcileDiagnosis, "retirement": c.reconcileRetirement}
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
		st = &objState{pending: map[string]entry.Trigger{}, lastRead: map[string]rev.Index{}}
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
				st.running = false
				r.active--
				r.cond.Broadcast()
				r.mu.Unlock()
				break
			}
			t := st.pending[next.name]
			delete(st.pending, next.name)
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
}

var errUndeclared = errors.New("the invocation read outside its declaration")

// The two ways an audit invocation ends without a decision though it has one to make. A
// change after its read is waiting for the pair: that change invokes the controller again.
// Or the feed has not yet handed over every change the invocation read: it is run again.
var (
	errLater      = errors.New("a change after this read is waiting for the object")
	errFeedBehind = errors.New("the change feed has not handed over every change this invocation read")
)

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
			r.mu.Unlock()
		}
		return
	}
	err = ctl.fn(in)
	in.v.Close()
	if vs := in.v.Violations(); len(vs) > 0 {
		// The invocation fails. It proposed nothing after the read, registers no wait, and is
		// not tried again: the next trigger invokes it.
		r.mu.Lock()
		r.violations++
		r.mu.Unlock()
		line := fmt.Sprintf("error[%s] %s: the invocation for %s %s read %s, which its declaration does not list; it fails and proposes nothing",
			CodeUndeclaredRead, ctl.p.Controller, kr.Name, in.o.Name, strings.Join(vs, ", "))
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
	if behind := errors.Is(err, errFeedBehind); behind || errors.Is(err, errLater) {
		// The invocation decided nothing and registered nothing: its due time stands.
		r.mu.Lock()
		if w := in.prev; w != nil && r.waits[p] == nil {
			w.timer.Reset(max(w.at-time.Duration(c.running()), 0))
			r.waits[p] = w
		}
		if behind {
			r.again++
		}
		r.mu.Unlock()
		if behind {
			time.AfterFunc(100*time.Millisecond, func() {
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
	if w := in.next; w != nil {
		w.name = in.o.Name
		d := w.at - time.Duration(c.running())
		due := entry.Trigger{Kind: entry.TriggerDue, DueKind: w.kind, DueField: w.field, DueForm: w.form, Clock: "running", DueAt: w.at.Milliseconds()}
		w.timer = time.AfterFunc(max(d, 0), func() { c.trigger(ctl.name, obj, due, false) })
		r.waits[p] = w
	}
	r.mu.Unlock()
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
	}
	if st := r.objs[obj]; st != nil && !st.running && !st.queued {
		delete(r.objs, obj)
	}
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
		if w := in.prev; in.trig.Kind == entry.TriggerAudit && w != nil && w.at <= time.Duration(c.running()) {
			in.trig = entry.Trigger{Kind: entry.TriggerDue, DueKind: w.kind, DueField: w.field, DueForm: w.form, Clock: "running", DueAt: w.at.Milliseconds()}
		}
		if in.trig.Kind == entry.TriggerAudit && !caught {
			return errFeedBehind
		}
	}
	t := in.trig
	d.Trigger, d.ReadAt, d.DeclRev = &t, in.at, in.ctl.decl.Rev
	res, err := decider.Do(in.ctx, c.o.Admit, in.ctl.p, d)
	if err != nil {
		c.o.Logf("%s: decision refused, read again later: %v (%s)", in.ctl.p.Controller, err, d.Reason)
		return err
	}
	in.decided++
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
	if in.next == nil || at < in.next.at {
		in.next = &wait{at: at, kind: kind, field: field, form: form, reason: reason}
	}
}

// waitReport registers a due time computed from a report: the report must go on saying what
// it says for d more. The next report after that is the one read, so one ping is added.
func (in *invocation) waitReport(d time.Duration, kind, field, reason string) {
	in.waitUntil(time.Duration(in.c.running())+d+in.c.o.Timing.Ping+20*time.Millisecond, kind, field, "report", reason)
}

// observe records that the invocation read an observation, so that a report that changes it
// invokes the controller for this object again.
func (in *invocation) observe(name, key string) {
	if !slices.Contains(in.ctl.decl.Observes, name) {
		in.v.Misread("observation", name)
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

func (in *invocation) health(inst ident.ID, gen int64) evidence.Health {
	in.observe("instance.readiness", "i:"+inst.String())
	return in.c.o.Evidence.Health(inst, gen)
}

func (in *invocation) ended(inst ident.ID, gen int64) (evidence.End, bool) {
	in.observe("instance.execution", "i:"+inst.String())
	return in.c.o.Evidence.Ended(inst, gen)
}

func (in *invocation) volume(node string, vol ident.ID) nodeproto.VolumeReport {
	in.observe("volume.state", "v:"+node+"/"+vol.String())
	return in.c.o.Evidence.Volume(node, vol)
}

func (in *invocation) placeableFor(class string) []string {
	in.observe("node.session", "sessions")
	return in.c.o.Sessions.PlaceableFor(class)
}

// EvidenceChanged invokes the controllers that read an observation a report has changed.
func (c *Controllers) EvidenceChanged(ch evidence.Change) {
	key := "i:" + ch.Instance.String()
	if ch.Instance.IsZero() {
		key = "v:" + ch.Node + "/" + ch.Volume.String()
	}
	c.observed(key, entry.Trigger{Kind: entry.TriggerReport, Observation: ch.Observation, Node: ch.Node, Session: ch.Session.String(), Seq: ch.Seq})
}

// SessionsChanged invokes the controllers that read which nodes have a session, when a node's
// session opens or ends.
func (c *Controllers) SessionsChanged() {
	c.observed("sessions", entry.Trigger{Kind: entry.TriggerReport, Observation: "node.session"})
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
	c.mu.Lock()
	for _, w := range ws {
		c.workloads[w.ID] = true
		add(w.ID)
	}
	for _, o := range rs {
		if o.Kind != c.k.Workload.Kind {
			c.retiring[o.ID] = true
		}
		add(o.ID)
	}
	c.mu.Unlock()
	for _, o := range prog {
		add(view.ID(c.k.Outcome, o, "target"))
	}
	v.Close()
	c.rt.mu.Lock()
	c.rt.storeReads++
	c.rt.mu.Unlock()
	for _, id := range ids {
		for _, ctl := range c.rt.order {
			c.trigger(ctl.name, id, entry.Trigger{Kind: trig}, false)
		}
	}
	return nil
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
	if err := c.rest(ctx, 30*time.Second); err != nil {
		return nil, err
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
	r.mu.Lock()
	r.audit = nil
	var out []AuditLine
	for _, ctl := range r.order {
		out = append(out, *run.lines[ctl.name])
	}
	r.mu.Unlock()
	return out, err
}

// Waits lists the registered due times, soonest first.
func (c *Controllers) Waits() []WaitInfo {
	r := c.rt
	now := time.Duration(c.running())
	r.mu.Lock()
	defer r.mu.Unlock()
	out := []WaitInfo{}
	for p, w := range r.waits {
		out = append(out, WaitInfo{Controller: "controller:" + p.ctl, Object: w.name, ID: p.obj.String(), Kind: w.kind, Field: w.field,
			Form: w.form, Clock: "running", AtMs: w.at.Milliseconds(), InMs: (w.at - now).Milliseconds(), Reason: w.reason})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].AtMs != out[j].AtMs {
			return out[i].AtMs < out[j].AtMs
		}
		return out[i].Controller+out[i].ID < out[j].Controller+out[j].ID
	})
	return out
}

// Figures are the runtime's figures for status.
func (c *Controllers) Figures() []store.Figure {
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
	return append(out, store.Figure{Name: "controller_store_reads", Value: r.storeReads},
		store.Figure{Name: "controller_waits", Value: uint64(len(r.waits))},
		store.Figure{Name: "controller_retries", Value: r.failed},
		store.Figure{Name: "undeclared_reads", Value: r.violations},
		store.Figure{Name: "undeclared_writes_refused", Value: r.refusedWrites},
		store.Figure{Name: "feed_resumes", Value: r.resumes},
		store.Figure{Name: "feed_scans", Value: r.scans},
		store.Figure{Name: "feed_read_retries", Value: r.feedRetries},
		store.Figure{Name: "audit_decisions", Value: r.auditDecisions})
}
