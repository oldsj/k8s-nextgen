package controllers

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// What-if (plans/what-if.md, slice W1): what the controllers would decide at once if a node
// were silent, or rebooted. The answer comes from the controllers' own functions, evaluated
// and not applied as explain evaluates them, with a hypothesis laid over the five accessors
// that are the only way a function learns what a node says (runtime.go). There is no second
// model of the controllers: where a function cannot answer, the answer says "not predicted".
//
// Three controllers are evaluated: instances, diagnoses and outcomes, the ones that read an
// observation either hypothesis changes. Each is evaluated twice for every object a start
// invokes it for, in one view, at one reading of the clock and with each report read once:
// with the observations as they are, and under the hypothesis. Only answers that differ are
// consequences. A hypothesis is never written, and asking writes nothing, registers nothing
// and spends no decision budget. One what-if runs at a time.

// The forms of a hypothesis about a node.
const (
	FormSilent   = "silent"
	FormRebooted = "rebooted"
)

// WhatIfForms are the forms a what-if answers, in the order the refusal names them.
var WhatIfForms = []string{FormSilent, FormRebooted}

// WhatIfMaxObjects bounds the objects one what-if evaluates (plans/what-if.md, decision 13;
// not measured). Above it the what-if refuses and evaluates nothing.
const WhatIfMaxObjects = 5000

// ErrWhatIf marks a what-if the control plane refuses: a node or a form it does not know, or a
// store above the bound. The API answers it with 422.
var ErrWhatIf = errors.New("what-if refused")

// ErrWhatIfBusy marks a what-if refused because another is running. The API answers it with
// 409.
var ErrWhatIfBusy = errors.New("what-if busy")

// whatIfControllers are the controllers a what-if evaluates, by name; they run in the derived
// order whatever the order here.
var whatIfControllers = []string{"instances", "diagnoses", "outcomes"}

// reading is one reading for a whole what-if: of the clock (the running time, the last resume,
// and the wall time a report's age is measured to), and of the reports, each taken from the
// evidence store and the session registry the first time an evaluation asks for it and served
// from here to every later one. So the two evaluations of one object read the same reports,
// and differ only by the hypothesis laid over them. Evaluations run one after another, on one
// goroutine: the maps need no lock.
type reading struct {
	running, resume runclock.Running
	wall            time.Time

	healths   map[instGen]evidence.Health
	ends      map[instGen]endRead
	volumes   map[string]nodeproto.VolumeReport // by node and volume
	placeable map[string][]string               // by isolation class
	frames    map[instGen]framedRead
}

type framedRead struct {
	f  session.Framed
	ok bool
}

func (f *reading) framed(inst ident.ID, gen int64, read func(ident.ID, int64) (session.Framed, bool)) (session.Framed, bool) {
	k := instGen{inst, gen}
	if r, ok := f.frames[k]; ok {
		return r.f, r.ok
	}
	x, ok := read(inst, gen)
	f.frames[k] = framedRead{x, ok}
	return x, ok
}

type instGen struct {
	inst ident.ID
	gen  int64
}

type endRead struct {
	end evidence.End
	ok  bool
}

func newReading(running, resume runclock.Running) *reading {
	return &reading{running: running, resume: resume, wall: time.Now(), healths: map[instGen]evidence.Health{},
		ends: map[instGen]endRead{}, volumes: map[string]nodeproto.VolumeReport{}, placeable: map[string][]string{},
		frames: map[instGen]framedRead{}}
}

// health is the report about inst at gen as first read, with its age at the what-if's reading
// of the wall clock, not at the moment it was read (plans/what-if.md, fact 9). A report counted
// after the reading is as old as zero.
func (f *reading) health(inst ident.ID, gen int64, read func(ident.ID, int64) evidence.Health) evidence.Health {
	k := instGen{inst, gen}
	if h, ok := f.healths[k]; ok {
		return h
	}
	h := read(inst, gen)
	if h.Node != "" {
		h.Age = max(h.Age-time.Since(f.wall), 0)
	}
	f.healths[k] = h
	return h
}

func (f *reading) ended(inst ident.ID, gen int64, read func(ident.ID, int64) (evidence.End, bool)) (evidence.End, bool) {
	k := instGen{inst, gen}
	if e, ok := f.ends[k]; ok {
		return e.end, e.ok
	}
	e, ok := read(inst, gen)
	f.ends[k] = endRead{e, ok}
	return e, ok
}

func (f *reading) volume(node string, vol ident.ID, read func(string, ident.ID) nodeproto.VolumeReport) nodeproto.VolumeReport {
	k := node + "/" + vol.String()
	if r, ok := f.volumes[k]; ok {
		return r
	}
	r := read(node, vol)
	f.volumes[k] = r
	return r
}

func (f *reading) placeableFor(class string, read func(string) []string) []string {
	if n, ok := f.placeable[class]; ok {
		return slices.Clone(n)
	}
	n := read(class)
	f.placeable[class] = slices.Clone(n)
	return n
}

// hypothesis is what a what-if lays over the observations: a node and a form. It is never
// written, and it changes nothing but what the five accessors answer.
type hypothesis struct {
	node, form string
	// onNode is every live instance whose row places it on the node, in any state.
	onNode map[ident.ID]bool
	// placed is what the evidence store's counting reads as placed on the node, from the same
	// read (view.Placements.Placed): the instances a new boot's inventory loses.
	placed map[ident.ID]evidence.Placed
	// classes are the isolation classes the node's last Hello in this run named; nil when none
	// was heard since the control plane started.
	classes []string
}

// health: silent, a report about an instance on the node stays as the evidence store keeps it
// and judges nothing (unknown and stale, the last report kept); rebooted, no report is about
// it since the boot (unknown).
func (h *hypothesis) health(inst ident.ID, gen int64, live evidence.Health) evidence.Health {
	if !h.onNode[inst] {
		return live
	}
	if h.form == FormRebooted {
		return evidence.Health{State: evidence.Unknown, Generation: gen}
	}
	if live.Node != "" {
		live.State, live.Stale, live.StaleAt = evidence.Unknown, true, time.Time{}
	}
	return live
}

// ended: rebooted, each execution counting reads as placed on the node, with no end counted
// for its generation, is lost and restarted, as the evidence store counts a new boot's first
// inventory (count.go, "Executions missing from the full inventory"). The new session's
// number is not known: it reads as zero. Silent, ends already counted stand and none is added.
func (h *hypothesis) ended(inst ident.ID, gen int64, live evidence.End, ok bool) (evidence.End, bool) {
	if ok || h.form != FormRebooted {
		return live, ok
	}
	p, placed := h.placed[inst]
	if !placed || p.Generation != gen {
		return live, ok
	}
	return evidence.End{Generation: gen, Lost: !p.Retiring, Restarted: true, Node: h.node,
		Exec: nodeproto.Execution{Instance: inst, Generation: gen, State: "stopped"}}, true
}

// volume: rebooted, the node has reported no volume since the boot. Silent, its reports stand.
func (h *hypothesis) volume(node string, live nodeproto.VolumeReport) nodeproto.VolumeReport {
	if h.form == FormRebooted && node == h.node {
		return nodeproto.VolumeReport{}
	}
	return live
}

// placeable: silent, the node is not placeable. Rebooted, it is, for the classes its last Hello
// named, and for any class when none is asked.
func (h *hypothesis) placeable(class string, live []string) []string {
	out := slices.DeleteFunc(slices.Clone(live), func(n string) bool { return n == h.node })
	if h.form == FormRebooted && (class == "" || slices.Contains(h.classes, class)) {
		out = append(out, h.node)
		slices.Sort(out)
	}
	return out
}

// WhatIfAnswer is a what-if's answer, as data. Each list holds figures first, so a script
// compares them and never a sentence (plans/what-if.md, decision 6).
type WhatIfAnswer struct {
	Node      string `json:"node"`
	Form      string `json:"form"`
	ReadIndex string `json:"read_index"`
	ReadTime  string `json:"read_time"`
	RunningMs int64  `json:"running_ms"` // the one reading of the running clock
	// Instances: each instance on the node, each workload with no instance placed, and any other
	// workload whose controller:instances answer differs.
	Instances []WhatIfInstance `json:"instances"`
	// Diagnoses that would open or end, by code, where the answer differs.
	Diagnoses []WhatIfDiagnosis `json:"diagnoses"`
	// Outcomes still progressing: whether each would converge or fail, and when.
	Outcomes []WhatIfOutcome `json:"outcomes"`
	// Others are the remaining answers that differ: due times, or a decision about an object
	// that is not a workload.
	Others []WhatIfOther `json:"others"`
	// NotPrinted: for each object one controller would decide about first, the controllers after
	// it, which are not evaluated: their input would be that decision.
	NotPrinted []string `json:"not_printed"`
	// What is on the node as the store records it: facts, not predictions.
	Volumes  []nodeproto.Volume `json:"volumes"`
	Gateways []string           `json:"gateways"`
	// The count of what was evaluated, and the limits every answer carries.
	Objects     int      `json:"objects"`
	Evaluations int      `json:"evaluations"`
	Unchanged   int      `json:"unchanged"`
	Changed     int      `json:"changed"`
	Failed      int      `json:"failed"`
	FailedWhy   []string `json:"failed_why"`
	TookMs      int64    `json:"took_ms"` // how long this what-if held its reader
	// DecideNow: decisions the controllers would make with the observations as they are. Any one
	// means the cluster is not at rest, and the answer may be overtaken by it.
	DecideNow []string `json:"decide_now"`
	Limits    []string `json:"limits"`
}

// WhatIfInstance is one instance's or workload's verdict under the hypothesis.
type WhatIfInstance struct {
	Tenant   string `json:"tenant"`
	Workload string `json:"workload"`
	Instance string `json:"instance,omitempty"`
	// Verb: restarts, placed, stays, waits, stops, backoff, decides, or not predicted.
	Verb  string `json:"verb"`
	State string `json:"state,omitempty"` // the instance's state now, or after the decision for stops
	Node  string `json:"node,omitempty"`  // where it is, or is placed
	From  int64  `json:"from,omitempty"`  // the generation now
	To    int64  `json:"to,omitempty"`    // the generation the decision places
	// Reason is the placement's reason: lost, first, revision, failure, lifted.
	Reason         string `json:"reason,omitempty"`
	Failures       int64  `json:"failures"` // failures in a row after the decision
	FailuresBefore int64  `json:"failures_before"`
	LastEnd        string `json:"last_end,omitempty"` // the end the decision records: restarted, lost, exit, ...
	// LastEndRecord is the whole last end the decision records, as JSON, without the session:
	// the new session of a rebooted node is not known.
	LastEndRecord string `json:"last_end_record,omitempty"`
	WaitsFor      string `json:"waits_for,omitempty"`
	Volume        string `json:"volume,omitempty"` // the pinned volume that keeps it on WaitsFor
	HeldUntilMs   int64  `json:"held_until_ms,omitempty"`
	Why           string `json:"why"`
	Changed       bool   `json:"changed"`
}

// WhatIfDiagnosis is a diagnosis that would open or end under the hypothesis.
type WhatIfDiagnosis struct {
	Tenant   string `json:"tenant"`
	Workload string `json:"workload"`
	Verb     string `json:"verb"` // opens or ends
	Code     string `json:"code"`
	Why      string `json:"why"`
}

// WhatIfOutcome is a progressing outcome's verdict under the hypothesis.
type WhatIfOutcome struct {
	Tenant    string `json:"tenant"`
	Kind      string `json:"kind"`
	Object    string `json:"object"`
	Changeset string `json:"changeset,omitempty"`
	TargetRev string `json:"target_rev,omitempty"`
	// Verb: converges, fails (now), decides, fails at (DueMs: its instance is on the silent
	// node, so no report can converge it first), unchanged (the hypothesis does not change the
	// answer: its deadline at DueMs, and a report's due time at ReportDueMs when there is one),
	// or not predicted.
	Verb        string `json:"verb"`
	DueMs       int64  `json:"due_ms,omitempty"`
	ReportDueMs int64  `json:"report_due_ms,omitempty"`
	Why         string `json:"why"`
	Changed     bool   `json:"changed"`
}

// WhatIfOther is an answer that differs and fits none of the lists above.
type WhatIfOther struct {
	Controller string `json:"controller"`
	Tenant     string `json:"tenant"`
	Kind       string `json:"kind"`
	Object     string `json:"object"`
	Now        string `json:"now"`  // the answer with the observations as they are
	Then       string `json:"then"` // under the hypothesis
}

func refuse(format string, a ...any) error {
	return fmt.Errorf("%w: %s", ErrWhatIf, fmt.Sprintf(format, a...))
}

// WhatIf answers what controller:instances, controller:diagnoses and controller:outcomes would
// decide at once if node were silent or rebooted. It holds one of the store's readers while it
// evaluates, and changes nothing.
func (c *Controllers) WhatIf(ctx context.Context, node, form string) (*WhatIfAnswer, error) {
	r := c.rt
	if c.ctx == nil || c.o.Sessions == nil || c.o.Evidence == nil {
		return nil, refuse("the controllers have not started, or this control plane keeps no reports or sessions: a what-if needs the running control plane")
	}
	if !slices.Contains(WhatIfForms, form) {
		return nil, refuse("no form %q: a what-if about a node asks `what-if node NAME silent` (its session is lost and it reports nothing more) or `what-if node NAME rebooted` (it joins again with a new boot and no execution kept). `removed` is not built (plans/what-if.md, W4)", form)
	}
	// One what-if at a time. Each holds one of the API's four readers for its whole evaluation,
	// which grows with the store (about 6 s at 1,500 workloads), so asks at once could hold
	// every reader and refuse applies and reads meanwhile. A second is refused at once.
	if !c.whatIfRunning.CompareAndSwap(false, true) {
		return nil, fmt.Errorf("%w: a what-if is running now, and one runs at a time so that asking never holds more than one of the API's readers: ask again when it has answered", ErrWhatIfBusy)
	}
	defer c.whatIfRunning.Store(false)
	began := time.Now()
	// The node's record and what this run heard from it, read before the what-if's own view is
	// opened: the registry reads the store with a read of its own.
	info, known, err := c.o.Sessions.Node(ctx, node)
	if err != nil {
		return nil, err
	}
	clk := newReading(c.running(), c.lastResume())
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	// The slow-what-if test fault: an ask whose node and form are its object name, as
	// b/rebooted, holds its reader ENTRIES ms longer, so a script can ask while one runs.
	r.mu.Lock()
	slow := r.fault("runtime", "slow-what-if", node+"/"+form)
	r.mu.Unlock()
	if slow != nil {
		select {
		case <-time.After(time.Duration(slow.entries) * time.Millisecond):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	k := c.k
	if !known {
		names := []string{}
		if nss, err := view.NodeSessions(v, k); err == nil {
			for _, ns := range nss {
				names = append(names, ns.Object.Name)
			}
		}
		sort.Strings(names)
		list := "none"
		if len(names) > 0 {
			list = strings.Join(names, ", ")
		}
		return nil, refuse("node %q is not known to this control plane: no node_session records it and no agent under that name has connected. The nodes it knows: %s. Ask `what-if node NAME silent|rebooted` with one of them", node, list)
	}

	h := &hypothesis{node: node, form: form, onNode: map[ident.ID]bool{}, placed: map[ident.ID]evidence.Placed{}}
	if info.Run != "" {
		h.classes = info.Classes
	}
	insts, err := v.ByIndex(k.Instance.Kind, kinds.StrValue(node))
	if err != nil {
		return nil, err
	}
	for _, in := range insts {
		if in.State != store.Retired && view.Str(k.Instance, in, "node") == node {
			h.onNode[in.ID] = true
		}
	}
	for _, p := range (view.Placements{V: v, K: k}).Placed(node) {
		h.placed[p.Instance] = p
	}

	ids, err := c.startSet(v)
	if err != nil {
		return nil, err
	}
	if len(ids) > WhatIfMaxObjects {
		return nil, refuse("the store holds %d objects a start invokes the controllers for, above the %d one what-if evaluates; nothing was evaluated", len(ids), WhatIfMaxObjects)
	}
	ans := &WhatIfAnswer{Node: node, Form: form, ReadIndex: v.Index().String(), RunningMs: time.Duration(clk.running).Milliseconds(),
		Instances: []WhatIfInstance{}, Diagnoses: []WhatIfDiagnosis{}, Outcomes: []WhatIfOutcome{}, Others: []WhatIfOther{},
		NotPrinted: []string{}, Gateways: []string{}, FailedWhy: []string{}, DecideNow: []string{}, Objects: len(ids)}
	if ms, err := v.CommitTimeAt(v.Index()); err == nil {
		ans.ReadTime = store.FormatTime(ms)
	}

	var ctls []*controller
	for _, name := range r.places {
		if slices.Contains(whatIfControllers, name) && r.byName[name] != nil {
			ctls = append(ctls, r.byName[name])
		}
	}
	for _, id := range ids {
		o, err := v.ObjectByID(id)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				continue
			}
			return nil, err
		}
		kr, err := c.kindRev(v, o.KindRev)
		if err != nil {
			return nil, err
		}
		tenant := ""
		if t, err := v.TenantByID(o.Tenant); err == nil {
			tenant = t.Path
		}
		decidedBy := ""
		var after []string
		for _, ctl := range ctls {
			if !ctl.decl.ActsOnKind(kr.Name, kr.Class == kinds.Declared) {
				continue
			}
			if decidedBy != "" {
				after = append(after, ctl.p.Controller)
				continue
			}
			base, berr := c.evaluate(ctx, v, ctl, id, clk, nil)
			then, herr := c.evaluate(ctx, v, ctl, id, clk, h)
			ans.Evaluations += 2
			if berr == nil {
				for _, d := range base.decisions {
					ans.DecideNow = append(ans.DecideNow, fmt.Sprintf("%s about %s %s/%s: %s", ctl.p.Controller, kr.Name, tenant, o.Name, d.Reason))
				}
			}
			changed := berr != nil || herr != nil || base.canon() != then.canon()
			switch {
			case berr != nil || herr != nil:
				ans.Failed++
				e := herr
				if e == nil {
					e = berr
				}
				ans.FailedWhy = append(ans.FailedWhy, fmt.Sprintf("%s for %s %s/%s: %s", ctl.p.Controller, kr.Name, tenant, o.Name, oneLine(e)))
			case changed:
				ans.Changed++
			default:
				ans.Unchanged++
			}
			listed := false
			switch {
			case ctl.name == "instances" && o.Kind == k.Workload.Kind:
				vi, show, err := c.instanceVerdict(v, o, tenant, h, then, herr, changed)
				if err != nil {
					return nil, err
				}
				if show {
					ans.Instances = append(ans.Instances, vi)
				}
				listed = show
			case ctl.name == "diagnoses" && herr == nil && changed && len(then.decisions) > 0:
				ds, err := c.diagnosisVerdicts(v, o, tenant, then)
				if err != nil {
					return nil, err
				}
				ans.Diagnoses = append(ans.Diagnoses, ds...)
				listed = len(ds) > 0
			case ctl.name == "outcomes":
				vo, show, err := c.outcomeVerdict(v, o, kr.Name, tenant, ans.RunningMs, h, then, herr, changed)
				if err != nil {
					return nil, err
				}
				if show {
					ans.Outcomes = append(ans.Outcomes, vo)
				}
				listed = show
			}
			if changed && !listed && berr == nil && herr == nil {
				ans.Others = append(ans.Others, WhatIfOther{Controller: ctl.p.Controller, Tenant: tenant, Kind: kr.Name, Object: o.Name,
					Now: base.summary(), Then: then.summary()})
			}
			if herr == nil && len(then.decisions)+len(then.withheld) > 0 {
				decidedBy = ctl.p.Controller
			}
		}
		if len(after) > 0 {
			ans.NotPrinted = append(ans.NotPrinted, fmt.Sprintf("%s for %s %s/%s: not predicted, because %s would decide about it first, and their input would be that decision, which one evaluation does not have",
				strings.Join(after, " and "), kr.Name, tenant, o.Name, decidedBy))
		}
	}

	// What is on the node as the store records it: facts, not predictions.
	if ans.Volumes, err = view.NodeVolumes(v, k, node); err != nil {
		return nil, err
	}
	gws, err := view.Gateways(v, k, node)
	if err != nil {
		return nil, err
	}
	for _, g := range gws {
		hosts := []string{}
		for _, rt := range g.Routes {
			hosts = append(hosts, rt.Host)
		}
		line := fmt.Sprintf("%s (%s), address %s", g.Name, g.Class, g.Address)
		if len(hosts) > 0 {
			line += ", routes " + strings.Join(hosts, ", ")
		}
		ans.Gateways = append(ans.Gateways, line)
	}
	ans.TookMs = time.Since(began).Milliseconds()
	ans.Limits = whatIfLimits(ans, h, info)
	return ans, nil
}

// startSet is every object a start invokes the runtime's controllers for (scanAll): every
// workload, every retiring object, and the target of every outcome still progressing.
func (c *Controllers) startSet(v store.View) ([]ident.ID, error) {
	ws, err := view.Workloads(v, c.k)
	if err != nil {
		return nil, err
	}
	rs, err := v.Retiring()
	if err != nil {
		return nil, err
	}
	prog, err := v.Where(c.k.Outcome.Kind, "state", kinds.StrValue("progressing"))
	if err != nil {
		return nil, err
	}
	var ids []ident.ID
	seen := map[ident.ID]bool{}
	add := func(id ident.ID) {
		if !id.IsZero() && !seen[id] {
			seen[id] = true
			ids = append(ids, id)
		}
	}
	for _, w := range ws {
		add(w.ID)
	}
	for _, o := range rs {
		add(o.ID)
	}
	for _, o := range prog {
		add(view.ID(c.k.Outcome, o, "target"))
	}
	return ids, nil
}

// evaluate runs ctl's function for the object id at v as explain does, not applied, with the
// what-if's clock and, when h is set, its hypothesis over the observations. A read outside the
// declaration, or a wait on something the declaration does not list, is an evaluation that
// failed: an invocation would fail and propose nothing.
func (c *Controllers) evaluate(ctx context.Context, v store.View, ctl *controller, id ident.ID, clk *reading, h *hypothesis) (*evaluation, error) {
	r := c.rt
	ev := &evaluation{}
	in := &invocation{c: c, ctx: ctx, ctl: ctl, obj: id, trig: entry.Trigger{Kind: "what-if"}, at: v.Index(),
		v: view.NewDeclared(keepOpen{v}, ctl.decl.Declaration), dry: ev, reading: clk, hyp: h}
	r.mu.Lock()
	if w := r.waits[pair{ctl.name, id}]; w != nil {
		in.prev = &wait{at: w.at, kind: w.kind, field: w.field, form: w.form, reason: w.reason}
	}
	r.mu.Unlock()
	var err error
	if in.o, err = in.v.ObjectByID(id); err == nil {
		err = c.call(in)
	}
	if errors.Is(err, errHeld) {
		err = nil // the hold is the answer
	}
	if err != nil {
		return ev, err
	}
	if vs := in.v.Violations(); len(vs) > 0 {
		return ev, fmt.Errorf("error[%s] it would read %s, which its declaration does not list: an invocation would fail and propose nothing",
			CodeUndeclaredRead, strings.Join(vs, ", "))
	}
	if len(ev.bad) > 0 {
		return ev, fmt.Errorf("it waits on %s, which its declaration does not list: nothing would end that wait", strings.Join(ev.bad, ", "))
	}
	return ev, nil
}

// canon is what an evaluation would do, for comparing two of them: each decision by its rows,
// each hold and each due time. New identities, which differ at every evaluation, are named
// "new", and a new instance's address, chosen from its identity, is left out. Why it waits on
// a read, and why it has nothing to do, are explanations, not consequences.
func (e *evaluation) canon() string {
	var b strings.Builder
	rows := func(tag string, d admission.Decision) {
		fresh := map[string]bool{}
		for _, r := range d.Rows {
			if r.Op == "insert" && !r.ID.IsZero() {
				fresh[`"`+r.ID.String()+`"`] = true
			}
		}
		fmt.Fprintf(&b, "%s target %s\n", tag, d.Target)
		for _, r := range d.Rows {
			id := r.ID.String()
			if r.Op == "insert" {
				id = "new"
			}
			keys := make([]string, 0, len(r.Fields))
			for f := range r.Fields {
				if r.Op == "insert" && f == "address" {
					continue
				}
				keys = append(keys, f)
			}
			sort.Strings(keys)
			fmt.Fprintf(&b, "  %s %s %s %s prev %s", r.Op, r.Kind, r.Name, id, r.Prev)
			for _, f := range keys {
				val := string(r.Fields[f])
				if fresh[val] {
					val = "new"
				}
				fmt.Fprintf(&b, " %s=%s", f, val)
			}
			b.WriteString("\n")
		}
	}
	for _, d := range e.decisions {
		rows("decide", d)
	}
	for _, d := range e.withheld {
		rows("withheld", d)
	}
	for _, h := range e.holds {
		fmt.Fprintf(&b, "hold until %d by %s\n", h.until.Milliseconds(), h.why)
	}
	for _, w := range e.dues {
		fmt.Fprintf(&b, "due %d %s.%s %s\n", w.at.Milliseconds(), w.kind, w.field, w.form)
	}
	for _, s := range e.steps {
		fmt.Fprintf(&b, "step %s\n", s)
	}
	return b.String()
}

// summary is an evaluation's answer in one line.
func (e *evaluation) summary() string {
	switch {
	case len(e.holds) > 0:
		return fmt.Sprintf("held: %s, until %d ms on the running clock", e.holds[0].reason, e.holds[0].until.Milliseconds())
	case len(e.decides) > 0:
		return "decides: " + strings.Join(e.decides, "; ")
	case len(e.dues) > 0:
		var ws []string
		for _, w := range e.dues {
			ws = append(ws, fmt.Sprintf("%s (due at %d ms, %s.%s, %s)", w.reason, w.at.Milliseconds(), w.kind, w.field, w.form))
		}
		return "waits: " + strings.Join(ws, "; ")
	case len(e.reads) > 0:
		return "waits " + e.reads[0].what
	case len(e.idle) > 0:
		return "nothing to do: " + strings.Join(e.idle, "; ")
	}
	return "its function returned no decision and no wait"
}

// why is what an evaluation that decides nothing says, in one line.
func (e *evaluation) why() string {
	var parts []string
	parts = append(parts, e.idle...)
	for _, r := range e.reads {
		parts = append(parts, "it waits "+r.what)
	}
	for _, w := range e.dues {
		parts = append(parts, fmt.Sprintf("it waits until %d ms on the running clock: %s", w.at.Milliseconds(), w.reason))
	}
	if len(parts) == 0 {
		return "its function returned no decision and no wait"
	}
	return strings.Join(parts, "; ")
}

// instanceVerdict is controller:instances' answer for workload w under the hypothesis, as a
// verdict. show says whether it is listed: an instance on the node, a workload with no instance
// placed, or an answer that differs.
func (c *Controllers) instanceVerdict(v store.View, w store.Object, tenant string, h *hypothesis, ev *evaluation, evErr error, changed bool) (WhatIfInstance, bool, error) {
	k := c.k
	out := WhatIfInstance{Tenant: tenant, Workload: w.Name, Changed: changed}
	inst, has, err := view.InstanceOf(v, k, w.ID)
	if err != nil {
		return out, false, err
	}
	if has {
		out.Instance, out.State = inst.Name, view.Str(k.Instance, inst, "state")
		out.Node, out.From = view.Str(k.Instance, inst, "node"), view.Int(k.Instance, inst, "generation")
		out.Failures = view.Int(k.Instance, inst, "failures")
		out.FailuresBefore = out.Failures
	}
	show := changed || !has || out.Node == h.node || out.State == "waiting"
	if w.State == store.Retired || (!has && w.State != store.Live) {
		show = changed
	}
	if evErr != nil {
		out.Verb, out.Why = "not predicted", "its evaluation failed: "+oneLine(evErr)
		return out, show, nil
	}
	d, held := admission.Decision{}, false
	switch {
	case len(ev.decisions) > 0:
		d = ev.decisions[0]
	case len(ev.withheld) > 0:
		d, held = ev.withheld[0], true
		if len(ev.holds) > 0 {
			out.HeldUntilMs = ev.holds[0].until.Milliseconds()
		}
	default:
		out.Verb, out.Why = "stays", ev.why()
		for _, rd := range ev.reads {
			if strings.HasPrefix(rd.read, "node.session") {
				out.Verb = "waits"
				pins, err := c.pins(v, w)
				if err != nil {
					return out, show, err
				}
				if n := pinnedNode(pins); n != "" {
					out.WaitsFor = n
					for _, p := range pins {
						if p.node == n {
							out.Volume = p.vol.Name
							break
						}
					}
				}
			}
		}
		return out, show, nil
	}
	out.Why = d.Reason
	if held {
		out.Why += fmt.Sprintf(" (held by its decision budget until %d ms on the running clock)", out.HeldUntilMs)
	}
	var instRow, placeRow *admission.DecisionRow
	for i := range d.Rows {
		switch rr := &d.Rows[i]; {
		case rr.Kind == "instance" && instRow == nil:
			instRow = rr
		case rr.Kind == "placement" && rr.Op == "insert" && placeRow == nil:
			placeRow = rr
		}
	}
	str := func(r *admission.DecisionRow, f string) string {
		var s string
		if r != nil {
			json.Unmarshal(r.Fields[f], &s)
		}
		return s
	}
	num := func(r *admission.DecisionRow, f string) (int64, bool) {
		var n int64
		if r == nil || r.Fields[f] == nil {
			return 0, false
		}
		return n, json.Unmarshal(r.Fields[f], &n) == nil
	}
	if n, ok := num(instRow, "failures"); ok {
		out.Failures = n
	}
	var end map[string]string
	if instRow != nil && instRow.Fields["last_end"] != nil {
		json.Unmarshal(instRow.Fields["last_end"], &end)
		out.LastEnd = end["reason"]
		delete(end, "session")
		if b, err := json.Marshal(end); err == nil {
			out.LastEndRecord = string(b)
		}
	}
	switch {
	case instRow != nil && instRow.Op == "insert":
		out.Verb, out.Instance, out.Node, out.To, out.Reason = "placed", instRow.Name, str(instRow, "node"), 1, str(placeRow, "reason")
	case instRow != nil && placeRow != nil:
		out.Verb, out.Reason, out.Node = "restarts", str(placeRow, "reason"), str(placeRow, "node")
		out.To, _ = num(placeRow, "generation")
	case instRow != nil && (str(instRow, "state") == "stopped" || str(instRow, "state") == "held" || str(instRow, "state") == "done"):
		out.Verb, out.State = "stops", str(instRow, "state")
	case instRow != nil && str(instRow, "state") == "waiting":
		out.Verb, out.State = "waits", "waiting"
	case instRow != nil && str(instRow, "state") == "backoff":
		out.Verb, out.State = "backoff", "backoff"
	default:
		out.Verb = "decides"
	}
	return out, show, nil
}

// diagnosisVerdicts are the diagnoses controller:diagnoses would open or end for w under the
// hypothesis.
func (c *Controllers) diagnosisVerdicts(v store.View, w store.Object, tenant string, ev *evaluation) ([]WhatIfDiagnosis, error) {
	k := c.k
	open, hasOpen, err := view.OpenDiagnosis(v, k, w.ID)
	if err != nil {
		return nil, err
	}
	var out []WhatIfDiagnosis
	for _, d := range ev.decisions {
		for _, r := range d.Rows {
			if r.Kind != "diagnosis" {
				continue
			}
			var code, state string
			json.Unmarshal(r.Fields["code"], &code)
			json.Unmarshal(r.Fields["state"], &state)
			switch {
			case r.Op == "insert":
				out = append(out, WhatIfDiagnosis{Tenant: tenant, Workload: w.Name, Verb: "opens", Code: code, Why: d.Reason})
			case state == "ended":
				if code == "" && hasOpen && r.ID == open.ID {
					code = view.Str(k.Diagnosis, open, "code")
				}
				out = append(out, WhatIfDiagnosis{Tenant: tenant, Workload: w.Name, Verb: "ends", Code: code, Why: d.Reason})
			}
		}
	}
	return out, nil
}

// outcomeVerdict is controller:outcomes' answer for object o under the hypothesis: whether its
// progressing outcome converges or fails, and when. An outcome whose answer is that nothing is
// to do (none progressing) is not listed.
func (c *Controllers) outcomeVerdict(v store.View, o store.Object, kind, tenant string, runningMs int64, h *hypothesis, ev *evaluation, evErr error, changed bool) (WhatIfOutcome, bool, error) {
	k := c.k
	out := WhatIfOutcome{Tenant: tenant, Kind: kind, Object: o.Name, Changed: changed}
	var cur store.Object
	var ok bool
	var err error
	if o.Kind == k.Workload.Kind && o.State == store.Live {
		cur, ok, err = view.CurrentOutcome(v, k, o)
	} else {
		var outs []store.Object
		outs, err = c.progressing(v, o)
		if len(outs) > 0 {
			cur, ok = outs[len(outs)-1], true
		}
	}
	if err != nil {
		return out, false, err
	}
	if ok {
		out.Changeset, out.TargetRev = view.Str(k.Outcome, cur, "changeset"), view.Str(k.Outcome, cur, "target_rev")
	}
	if evErr != nil {
		out.Verb, out.Why = "not predicted", "its evaluation failed: "+oneLine(evErr)
		return out, ok, nil
	}
	if !ok || view.Str(k.Outcome, cur, "state") != "progressing" {
		return out, false, nil
	}
	for _, d := range append(slices.Clone(ev.decisions), ev.withheld...) {
		for _, r := range d.Rows {
			if r.Kind != "outcome" {
				continue
			}
			var state string
			json.Unmarshal(r.Fields["state"], &state)
			out.Why = d.Reason
			switch state {
			case "converged":
				out.Verb = "converges"
			case "failed":
				out.Verb, out.DueMs = "fails", runningMs
			default:
				out.Verb = "decides"
			}
			if len(ev.holds) > 0 {
				out.Why += fmt.Sprintf(" (held by its decision budget until %d ms on the running clock)", ev.holds[0].until.Milliseconds())
			}
			return out, true, nil
		}
	}
	var entryDue, reportDue int64
	var entryWhy string
	for _, w := range ev.dues {
		switch {
		case w.kind == "outcome" && w.form == "entry" && (entryDue == 0 || w.at.Milliseconds() < entryDue):
			entryDue, entryWhy = w.at.Milliseconds(), w.reason
		case w.form == "report" && (reportDue == 0 || w.at.Milliseconds() < reportDue):
			reportDue = w.at.Milliseconds()
		}
	}
	// A workload's outcome converges only on a report about its instance. Whether that instance
	// is on the node asked about decides what the deadline means: a report from any other node
	// may still come, and what it would say is not predicted.
	onNode, from := false, "a report"
	if o.Kind == k.Workload.Kind && o.State == store.Live {
		inst, has, err := view.InstanceOf(v, k, o.ID)
		if err != nil {
			return out, false, err
		}
		if has {
			onNode = h.onNode[inst.ID]
			from = fmt.Sprintf("a report from node %s about generation %d", view.Str(k.Instance, inst, "node"), view.Int(k.Instance, inst, "generation"))
		}
	}
	switch {
	case entryDue > 0 && reportDue == 0 && onNode && h.form == FormSilent:
		// Only a report about its instance converges it, and the node that would send one
		// reports nothing more.
		out.Verb, out.DueMs = "fails at", entryDue
		out.Why = fmt.Sprintf("its instance is on node %s, which reports nothing more, so no report can converge it before its deadline: %s", h.node, entryWhy)
	case !changed:
		out.Verb, out.DueMs, out.ReportDueMs = "unchanged", entryDue, reportDue
		switch {
		case entryDue > 0 && reportDue > 0:
			out.Why = fmt.Sprintf("the hypothesis does not change its answer: it converges at %d ms if %s goes on saying ready, else it fails at %d ms: %s", reportDue, from, entryDue, entryWhy)
		case entryDue > 0:
			out.Why = fmt.Sprintf("the hypothesis does not change its answer: it fails at %d ms unless %s converges it first, and what that report would say is not predicted: %s", entryDue, from, entryWhy)
		default:
			out.Why = "the hypothesis does not change its answer, and its function named no deadline: " + ev.why()
		}
	default:
		out.Verb, out.DueMs = "not predicted", entryDue
		out.Why = fmt.Sprintf("its answer differs under the hypothesis (%s), and whether %s converges it before its deadline is not predicted", ev.summary(), from)
	}
	return out, true, nil
}

// whatIfLimits are the limits every answer carries (plans/what-if.md, W1).
func whatIfLimits(a *WhatIfAnswer, h *hypothesis, info session.Info) []string {
	other := FormRebooted
	if a.Form == FormRebooted {
		other = FormSilent
	}
	l := []string{
		fmt.Sprintf("read at index %s (committed %s); the running clock was read once, at %d ms, and every evaluation reads that one time; a report's age is measured to the same moment", a.ReadIndex, a.ReadTime, a.RunningMs),
		"one evaluation: what controller:instances, controller:diagnoses and controller:outcomes decide at once, and nothing after; what the node then does, whether an application starts and how long it takes, and the decision the next report leads to, are not predicted",
		"reports as of now: each report this control plane holds is read once, when an evaluation first asks for it during this what-if, and every later evaluation reads that one, so the two evaluations of one object read the same reports; a past moment's reports are not kept, so the same question cannot be asked of a past index",
		fmt.Sprintf("outcomes: `fails at` is said only of an outcome whose instance is on node %s under silent, where no report can come; for any other the deadline stands unless a report converges it first, and what that report would say is not predicted", h.node),
		fmt.Sprintf("%d objects, %d evaluations: %d answers unchanged, %d differ, %d failed", a.Objects, a.Evaluations, a.Unchanged, a.Changed, a.Failed),
		fmt.Sprintf("cost: one what-if runs at a time, and a second asked meanwhile is refused at once; this one held one of the API's four readers for %d ms. Measured on a laptop with fake nodes, silent took 0.7 s at 300 workloads, 5.4 to 6.6 s at 1,500 and 11.2 s at 5,000 with no instance placed; rebooted 0.2 s, 1.4 s and 2.3 s", a.TookMs),
		fmt.Sprintf("forms not asked: %s; `removed` (node remove, and every move to another node) is not built", other),
		"not covered: retirement, secrets and sign-in, which read no observation either form changes in one evaluation; sessions (a session expiring, a second agent taking the name over), certificates and records; whether admission would accept each decision, and whether a write budget would hold it",
	}
	for _, f := range a.FailedWhy {
		l = append(l, "not predicted, its evaluation failed: "+f)
	}
	if a.Form == FormRebooted {
		l = append(l, "the new boot's session is not known: each lost end is read with session 0.0.0")
		if info.Run == "" {
			l = append(l, fmt.Sprintf("node %s's isolation classes are not known to this run (no Hello since the control plane started): it is taken to be placeable for no class", h.node))
		} else {
			l = append(l, fmt.Sprintf("node %s is taken to join with the isolation classes of its last Hello in this run: %s", h.node, strings.Join(h.classes, ", ")))
		}
	}
	if len(a.DecideNow) > 0 {
		l = append(l, fmt.Sprintf("with the observations as they are, %d decisions are due now, so the cluster is not at rest and the answer may be overtaken by them: %s",
			len(a.DecideNow), strings.Join(a.DecideNow, "; ")))
	}
	return l
}
