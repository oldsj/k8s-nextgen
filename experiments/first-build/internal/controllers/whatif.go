package controllers

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/timing"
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

// FormMissing is the form of a hypothesis about a volume (plans/what-if.md, W3): the node it is
// fixed on reports it missing when told it exists.
const FormMissing = "missing"

// WhatIfForms are the forms a what-if about a node answers, in the order the refusal names
// them.
var WhatIfForms = []string{FormSilent, FormRebooted}

// WhatIfVolumeForms are the forms a what-if about a volume answers.
var WhatIfVolumeForms = []string{FormMissing}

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
	silences  map[string]silence // by node (silence.go)
}

func (f *reading) silence(node string, read func(string) silence) silence {
	if s, ok := f.silences[node]; ok {
		return s
	}
	s := read(node)
	f.silences[node] = s
	return s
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
		frames: map[instGen]framedRead{}, silences: map[string]silence{}}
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

// hypothesis is what a what-if lays over the observations: a node and a form, or a volume and
// a form. It is never written, and it changes nothing but what the five accessors answer.
type hypothesis struct {
	node, form string
	// onNode is every live instance whose row places it on the node, in any state.
	onNode map[ident.ID]bool
	// placed is what the evidence store's counting reads as placed on the node, from the same
	// read (view.Placements.Placed): the instances a new boot's inventory loses. Under the
	// volume form, only those whose workload mounts the volume, whose workload is not retiring
	// and that have no end counted for their generation: the executions the node is told to
	// run with the volume attached.
	placed map[ident.ID]evidence.Placed
	// classes are the isolation classes the node's last Hello in this run named; nil when none
	// was heard since the control plane started.
	classes []string

	// The volume form (plans/what-if.md, W3). node is the node the volume is fixed on, "" when
	// none; told says the node is told the volume's contents exist (Volume.existing), and only
	// then is anything laid over the observations: a node told to make the volume never
	// reports it missing. mounters are the live workloads that mount it.
	vol      ident.ID
	volName  string // as answers print it, wi/db
	told     bool
	mounters map[ident.ID]bool

	// scope narrows the answer to the tenants a token reads; nil is the whole answer.
	scope *WhatIfScope
}

// nodeWords is what a hypothesis about a volume says the node reported of it: what a node says
// when it cannot find a volume is its own, and is not known ahead.
func (h *hypothesis) nodeWords() string {
	return h.volName + " (what the node says of it is not known ahead)"
}

// failedExec is the execution the node reports when it cannot start inst at gen because the
// volume is missing, as the fake node and the agent report it: failed, with the volume named.
func (h *hypothesis) failedExec(inst ident.ID, gen int64) nodeproto.Execution {
	return nodeproto.Execution{Instance: inst, Generation: gen, State: "failed", VolumeMissing: h.vol, VolumeError: h.nodeWords(),
		PortsAccepting: []nodeproto.PortResult{}, Listening: []int{}}
}

// missingAt says whether the volume form lays its failed execution over inst at gen.
func (h *hypothesis) missingAt(inst ident.ID, gen int64) bool {
	p, ok := h.placed[inst]
	return h.form == FormMissing && ok && p.Generation == gen
}

// health: silent, a report about an instance on the node stays as the evidence store keeps it
// and judges nothing (unknown and stale, the last report kept); rebooted, no report is about
// it since the boot (unknown). Missing, an instance that mounts the volume reads as the fresh
// report of its failed execution: not ready.
func (h *hypothesis) health(inst ident.ID, gen int64, live evidence.Health) evidence.Health {
	if h.form == FormMissing {
		if h.missingAt(inst, gen) {
			return evidence.Health{State: evidence.NotReady, Generation: gen, Node: h.node, Exec: h.failedExec(inst, gen)}
		}
		return live
	}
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
// Missing, an instance that mounts the volume, with no end counted, reads as an execution the
// node reported failed because the volume is missing; its session reads as zero.
func (h *hypothesis) ended(inst ident.ID, gen int64, live evidence.End, ok bool) (evidence.End, bool) {
	if !ok && h.missingAt(inst, gen) {
		return evidence.End{Generation: gen, Node: h.node, Exec: h.failedExec(inst, gen)}, true
	}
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
// Missing, the node the volume is fixed on reports it missing, when it is told it exists.
func (h *hypothesis) volume(node string, vol ident.ID, live nodeproto.VolumeReport) nodeproto.VolumeReport {
	if h.form == FormMissing {
		if h.told && node == h.node && vol == h.vol {
			return nodeproto.VolumeReport{Volume: vol, State: "missing", Error: h.nodeWords()}
		}
		return live
	}
	if h.form == FormRebooted && node == h.node {
		return nodeproto.VolumeReport{}
	}
	return live
}

// placeable: silent, the node is not placeable. Rebooted, it is, for the classes its last Hello
// named, and for any class when none is asked. Missing changes no node's session.
func (h *hypothesis) placeable(class string, live []string) []string {
	if h.form == FormMissing {
		return live
	}
	out := slices.DeleteFunc(slices.Clone(live), func(n string) bool { return n == h.node })
	if h.form == FormRebooted && (class == "" || slices.Contains(h.classes, class)) {
		out = append(out, h.node)
		slices.Sort(out)
	}
	return out
}

// silence: silent, the node's session is lost (the form's own words): it has no connection
// open and its session has expired as of the what-if's reading of the clock, so what follows an
// expiry follows now: a workload placed there that declares cut_off: replace-now and mounts no
// volume is placed again on another node, and R0117 opens on each other one. It is silent since that
// reading, or since the controllers saw it go if it is silent already. Rebooted, it has
// joined again and is not silent. Missing, the node the volume is fixed on is taken to be up
// and reporting (the answer's limits say so); any other node is as it is.
func (h *hypothesis) silence(node string, live silence, wall time.Time, now runclock.Running) silence {
	if node != h.node {
		return live
	}
	switch h.form {
	case FormSilent:
		if live.silent { // silent already: since when, as the controllers saw it go
			return silence{silent: true, since: live.since, seen: live.seen, until: now}
		}
		return silence{silent: true, since: wall, seen: true, until: now}
	default:
		return silence{}
	}
}

// WhatIfAnswer is a what-if's answer, as data. Each list holds figures first, so a script
// compares them and never a sentence (plans/what-if.md, decision 6).
type WhatIfAnswer struct {
	Node string `json:"node"` // the node asked about, or the node the volume asked about is fixed on
	Form string `json:"form"`
	// Volume is the volume asked about, as wi/db, under the volume form; empty for a node.
	Volume string `json:"volume,omitempty"`
	// Told is what the node is told of the volume, as the store records it: a fact, not a
	// prediction. Set under the volume form.
	Told *WhatIfTold `json:"told,omitempty"`
	// Nothing says, in words, why nothing would change, when no answer differs and none failed.
	// Set under the volume form.
	Nothing string `json:"nothing,omitempty"`
	// NoSession says, in words, that the node the volume is fixed on has no session now, so
	// nothing in the answer happens until it joins again. Set under the volume form.
	NoSession string `json:"no_session,omitempty"`
	// Unaffected are the live workloads, as root/wi/w1, for which every answer of the three
	// controllers is the same with and without the hypothesis, whether listed above or not. Set
	// under the volume form.
	Unaffected []string `json:"unaffected,omitempty"`
	ReadIndex  string   `json:"read_index"`
	ReadTime   string   `json:"read_time"`
	RunningMs  int64    `json:"running_ms"` // the one reading of the running clock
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
	// Volume is the pinned volume that keeps it on WaitsFor, or, under the volume form, the
	// volume its last end names missing.
	Volume      string `json:"volume,omitempty"`
	BackoffMs   int64  `json:"backoff_ms,omitempty"` // the backoff a decision puts it in
	HeldUntilMs int64  `json:"held_until_ms,omitempty"`
	Why         string `json:"why"`
	Changed     bool   `json:"changed"`
	// When, under the volume form, says when the end named would come and what its figures
	// would be instead: the hypothesis ends the generation running now, but a running execution
	// does not end when its volume goes, so the real end comes at a later start.
	When string `json:"when,omitempty"`
}

// WhatIfDiagnosis is a diagnosis that would open or end under the hypothesis.
type WhatIfDiagnosis struct {
	Tenant   string            `json:"tenant"`
	Workload string            `json:"workload"`
	Verb     string            `json:"verb"` // opens or ends
	Code     string            `json:"code"`
	Facts    map[string]string `json:"facts,omitempty"` // an opening's facts
	// Before names the controllers that would decide about the object first, when this answer
	// was read in the view before their decisions (the volume form only).
	Before string `json:"before,omitempty"`
	Why    string `json:"why"`
}

// WhatIfTold is what the node a volume is fixed on is told of it, as the store records it, and
// the change that would tell it otherwise.
type WhatIfTold struct {
	Tenant string `json:"tenant"`
	Volume string `json:"volume"`
	Class  string `json:"class"`
	Node   string `json:"node,omitempty"` // fixed on; empty when fixed on none
	// Existing: the node is told the contents exist, so it never makes the volume empty.
	Existing bool `json:"existing"`
	// Reported is what the node last reported of the volume in this run: made, attached,
	// missing, aside, or empty when nothing.
	Reported string `json:"reported,omitempty"`
	// Session: the node has a session with an open connection now.
	Session bool   `json:"session"`
	Change  string `json:"change,omitempty"` // the command that changes what the node is told
	// Note says, when the contents are existing, that Change is not a suggestion, what running
	// it tells the node, and what the node then does with a volume it still holds.
	Note string `json:"note,omitempty"`
	Why  string `json:"why"`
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
	Before      string `json:"before,omitempty"` // as WhatIfDiagnosis.Before
	Why         string `json:"why"`
	Changed     bool   `json:"changed"`
}

// WhatIfOther is an answer that differs and fits none of the lists above.
type WhatIfOther struct {
	Controller string `json:"controller"`
	Tenant     string `json:"tenant"`
	Kind       string `json:"kind"`
	Object     string `json:"object"`
	Now        string `json:"now"`              // the answer with the observations as they are
	Then       string `json:"then"`             // under the hypothesis
	Before     string `json:"before,omitempty"` // as WhatIfDiagnosis.Before
}

func refuse(format string, a ...any) error {
	return fmt.Errorf("%w: %s", ErrWhatIf, fmt.Sprintf(format, a...))
}

// WhatIfScope narrows a what-if's answer to the tenants a token may read (plans/two-tenants.md,
// decision 14 and slice R1). The answer then holds the instances, diagnoses, outcomes and
// other answers about objects of those tenants only, and the volumes and routes on the node
// of those tenants only; its counts are of those objects, and the first line of its limits
// says that answers about other tenants are not shown, without saying whether there are any.
// Nil is the whole answer, for a token that reads every tenant.
type WhatIfScope struct {
	// Path is the token's line, as root/a: the tenant it reads, with those below it.
	Path string
	// May says whether the token reads tenant, in the what-if's own view.
	May func(v store.View, tenant ident.ID) (bool, error)
}

// shows says whether the answer may show what belongs to tenant.
func (s *WhatIfScope) shows(v store.View, tenant ident.ID) (bool, error) {
	if s == nil {
		return true, nil
	}
	return s.May(v, tenant)
}

// showsID says whether the answer may show the object id: whether its tenant is shown. An
// object that is not there is not shown.
func (s *WhatIfScope) showsID(v store.View, id ident.ID) (bool, error) {
	if s == nil {
		return true, nil
	}
	t, _, err := v.Owner(id)
	if errors.Is(err, store.ErrNotFound) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return s.May(v, t)
}

// line is the one line a narrowed answer says about what it leaves out, first in its limits.
func (s *WhatIfScope) line() string {
	return fmt.Sprintf("answers about tenants other than %s and those below it are not shown, and nothing here says whether there are any: this token reads %s and the tenants below it (plans/two-tenants.md, decision 14)", s.Path, s.Path)
}

// WhatIf answers what controller:instances, controller:diagnoses and controller:outcomes would
// decide at once if node were silent or rebooted. It holds one of the store's readers while it
// evaluates, and changes nothing. A scope narrows the answer to the tenants a token reads.
func (c *Controllers) WhatIf(ctx context.Context, node, form string, scope *WhatIfScope) (*WhatIfAnswer, error) {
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
	if !known && scope != nil {
		// The nodes are the cluster's own: a token below the root is not told their names.
		return nil, refuse("node %q is not known to this control plane: no node_session records it and no agent under that name has connected. Ask `what-if node NAME silent|rebooted` with the node an instance of yours runs on", node)
	}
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

	h := &hypothesis{node: node, form: form, onNode: map[ident.ID]bool{}, placed: map[ident.ID]evidence.Placed{}, scope: scope}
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

	ans, err := c.evaluateAll(ctx, v, clk, h)
	if err != nil {
		return nil, err
	}

	// What is on the node as the store records it: facts, not predictions. A narrowed answer
	// keeps the volumes and routes of the tenants it shows, and a gateway only when it serves
	// one of their routes.
	nvs, err := view.NodeVolumes(v, k, node)
	if err != nil {
		return nil, err
	}
	ans.Volumes = []nodeproto.Volume{}
	for _, nv := range nvs {
		if ok, err := scope.showsID(v, nv.ID); err != nil {
			return nil, err
		} else if ok {
			ans.Volumes = append(ans.Volumes, nv)
		}
	}
	gws, err := view.Gateways(v, k, node)
	if err != nil {
		return nil, err
	}
	for _, g := range gws {
		hosts := []string{}
		for _, rt := range g.Routes {
			if ok, err := scope.showsID(v, rt.ID); err != nil {
				return nil, err
			} else if ok {
				hosts = append(hosts, rt.Host)
			}
		}
		if scope != nil && len(hosts) == 0 {
			continue
		}
		line := fmt.Sprintf("%s (%s), address %s", g.Name, g.Class, g.Address)
		if len(hosts) > 0 {
			line += ", routes " + strings.Join(hosts, ", ")
		}
		ans.Gateways = append(ans.Gateways, line)
	}
	ans.TookMs = time.Since(began).Milliseconds()
	ans.Limits = whatIfLimits(ans, h, info, c.o.Timing)
	if scope != nil {
		ans.Limits = append([]string{scope.line()}, ans.Limits...)
	}
	return ans, nil
}

// WhatIfVolume answers what controller:instances, controller:diagnoses and controller:outcomes
// would decide at once if the node volume name of tenant is fixed on reported it missing when
// told it exists (plans/what-if.md, W3). It holds one of the store's readers while it
// evaluates, and changes nothing.
// A scope narrows the answer; the API checks that it reads tenant before it asks.
func (c *Controllers) WhatIfVolume(ctx context.Context, tenant, name, form string, scope *WhatIfScope) (*WhatIfAnswer, error) {
	if c.ctx == nil || c.o.Sessions == nil || c.o.Evidence == nil {
		return nil, refuse("the controllers have not started, or this control plane keeps no reports or sessions: a what-if needs the running control plane")
	}
	if !slices.Contains(WhatIfVolumeForms, form) {
		return nil, refuse("no form %q for a volume: a what-if about a volume asks `what-if volume NAME missing --tenant T` (the node it is fixed on reports it missing when told it exists)", form)
	}
	if !c.whatIfRunning.CompareAndSwap(false, true) {
		return nil, fmt.Errorf("%w: a what-if is running now, and one runs at a time so that asking never holds more than one of the API's readers: ask again when it has answered", ErrWhatIfBusy)
	}
	defer c.whatIfRunning.Store(false)
	began := time.Now()
	clk := newReading(c.running(), c.lastResume())
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	k := c.k
	// The volume is looked up in the tenant asked and nowhere else, and a refusal names only
	// that tenant: nothing of another tenant is shown, as the API's reads refuse. A name or
	// tenant as asked is printed by asName, so a control character in it is never echoed raw.
	t, err := v.Tenant(tenant)
	if errors.Is(err, store.ErrNotFound) {
		return nil, refuse("no tenant %s: ask `what-if volume NAME missing --tenant T` with a tenant that holds the volume", asName(tenant))
	}
	if err != nil {
		return nil, err
	}
	vol, err := v.Object(t.ID, k.Volume.Kind, name)
	if err != nil && !errors.Is(err, store.ErrNotFound) {
		return nil, err
	}
	if err != nil || vol.State != store.Live {
		names := []string{}
		vols, lerr := store.ListAll(v, t.ID, k.Volume.Kind)
		if lerr != nil {
			return nil, lerr
		}
		for _, o := range vols {
			if o.State == store.Live && view.FStr(k.Volume, o, kinds.VolumeClass) == "pinned" {
				names = append(names, o.Name)
			}
		}
		sort.Strings(names)
		list := "none"
		if len(names) > 0 {
			list = strings.Join(names, ", ")
		}
		return nil, refuse("no volume %s in %s. The pinned volumes in %s: %s. Ask `what-if volume NAME missing --tenant %s` with one of them", asName(name), t.Path, t.Path, list, t.Path)
	}
	class := view.FStr(k.Volume, vol, kinds.VolumeClass)
	if class != "pinned" {
		return nil, refuse("volume %s in %s is a %s volume: only a pinned volume is fixed on a node, and the hypothesis is about the node it is fixed on", asName(name), t.Path, class)
	}

	// From here the names are the store's, which the rule for names keeps to lower-case letters,
	// digits and hyphens; asName changes none of them, and is kept as a guard.
	display := asName(strings.TrimPrefix(t.Path+"/", kinds.RootTenant+"/") + name)
	h := &hypothesis{form: form, vol: vol.ID, volName: display, onNode: map[ident.ID]bool{}, placed: map[ident.ID]evidence.Placed{},
		mounters: map[ident.ID]bool{}, scope: scope}
	told := &WhatIfTold{Tenant: t.Path, Volume: name, Class: class, Change: fmt.Sprintf("volume replace %s --empty --tenant %s", asName(name), asName(t.Path))}
	// The node is told the contents exist when the volume's node record says existing and no
	// `volume replace --empty` came after it (view.NodeVolumes, the flag every Assign carries).
	rec, fixed, err := view.VolumeNodeRecord(v, k, vol.ID)
	if err != nil {
		return nil, err
	}
	if fixed {
		h.node, told.Node = view.Str(k.VolumeNode, rec, "node"), view.Str(k.VolumeNode, rec, "node")
		nvs, err := view.NodeVolumes(v, k, h.node)
		if err != nil {
			return nil, err
		}
		for _, nv := range nvs {
			if nv.ID == vol.ID {
				h.told, told.Existing = nv.Existing, nv.Existing
			}
		}
		told.Reported = clk.volume(h.node, vol.ID, c.o.Evidence.Volume).State
		// Whether the node has a session now, from the registry's memory: it reads no store, so
		// it does not nest a read inside this view.
		told.Session = slices.Contains(clk.placeableFor("", c.o.Sessions.PlaceableFor), h.node)
	}
	ws, err := store.ListAll(v, t.ID, k.Workload.Kind)
	if err != nil {
		return nil, err
	}
	var users []string
	for _, w := range ws {
		if w.State != store.Live {
			continue
		}
		for _, m := range view.FMounts(k.Workload, w) {
			if m.Volume == name {
				h.mounters[w.ID] = true
				users = append(users, w.Name)
			}
		}
	}
	// The executions the node is told to run with the volume attached: an instance placed on
	// the volume's node, of a workload that mounts it and is not retiring, with no end counted
	// for its generation. A held, done, waiting or backoff instance is not placed
	// (view.Placements.Placed), so nothing is laid over it.
	var hit []string
	if h.told {
		for _, p := range (view.Placements{V: v, K: k}).Placed(h.node) {
			inst, err := v.ObjectByID(p.Instance)
			if err != nil {
				continue
			}
			if !h.mounters[view.ID(k.Instance, inst, "workload")] || p.Retiring {
				continue
			}
			if _, ended := clk.ended(p.Instance, p.Generation, c.o.Evidence.Ended); ended {
				continue
			}
			h.placed[p.Instance] = p
			hit = append(hit, inst.Name)
		}
	}
	var noSession string
	switch {
	case !fixed:
		told.Why = fmt.Sprintf("volume %s is fixed on no node: no node is told of it, so none can report it missing. The first placement of a workload that mounts it fixes it there with contents new, and that node makes it", display)
	case !h.told:
		told.Why = fmt.Sprintf("node %s is told that volume %s's contents are new (not yet reported made there, or `volume replace --empty` came after), and a node told so never reports the volume missing: it mounts the volume as it is when it still holds it, and makes it, empty, when it cannot find it. So the hypothesis does not hold now", h.node, display)
	default:
		told.Why = fmt.Sprintf("node %s is told that volume %s's contents exist (it reported the volume made there), so it never makes it empty: a node that cannot find it reports it missing and does not start the instance. No controller changes that", h.node, display)
		// The command is named for what it does, never as a step to take: it is printed whenever
		// the contents are existing, data there or not. What a node does when told the contents
		// are new is the agent's (agent/volumes.go, volume.LVM.Ensure, volume.MountOwned) and the
		// fake node's (fakenode.SyncVolumes): a volume it still holds is kept as it is.
		guard := fmt.Sprintf("node %s last reported it %s", h.node, orNothing(told.Reported))
		if !told.Session {
			guard = fmt.Sprintf("node %s has no session now, so the API would accept it now", h.node)
		}
		told.Note = fmt.Sprintf("not a suggestion: `%s` is the one command that changes what node %s is told, and it is for a volume whose data is known to be lost. Running it tells node %s that the volume's contents are new. A node that still holds the volume (on the agent, its logical volume with a filesystem on it) keeps it and mounts it as it is, with its data; a node that cannot find it makes it, empty, and so does one that finds a blank device. Nothing copies or restores data. The API refuses it while node %s has a session and reports the volume present (made or attached); %s",
			told.Change, h.node, h.node, h.node, guard)
	}
	if fixed && !told.Session {
		// Said at the top of the answer: everything below waits for the node to join again.
		noSession = fmt.Sprintf("node %s has no session now: it reports nothing while it is away, so none of this happens until it joins again. The answer is what the controllers would decide once it is back and reports volume %s missing; what they decide while it stays away is asked as `what-if node %s silent`", h.node, display, h.node)
	}

	ans, err := c.evaluateAll(ctx, v, clk, h)
	if err != nil {
		return nil, err
	}
	ans.Volume, ans.Told, ans.NoSession = display, told, noSession
	if fixed {
		nvs, err := view.NodeVolumes(v, k, h.node)
		if err != nil {
			return nil, err
		}
		for _, nv := range nvs {
			if nv.ID == vol.ID {
				ans.Volumes = append(ans.Volumes, nv)
			}
		}
	}
	if ans.Changed == 0 && ans.Failed == 0 {
		why := "every answer of the three controllers is the same with and without the hypothesis"
		switch {
		case !fixed || !h.told:
			why = told.Why
		case len(users) == 0:
			why = fmt.Sprintf("no workload mounts volume %s, so no instance would end and no diagnosis would open; %s", display, why)
		case len(hit) == 0:
			why = fmt.Sprintf("no workload that mounts volume %s (%s) has an execution placed on node %s now: a held, done, waiting or backoff instance runs nothing the node would start, so no end is laid over it, and what its next start meets is not predicted; %s",
				display, strings.Join(users, ", "), h.node, why)
		}
		ans.Nothing = "nothing would change: " + why
	}
	ans.TookMs = time.Since(began).Milliseconds()
	ans.Limits = whatIfVolumeLimits(ans, h, len(hit))
	if scope != nil {
		ans.Limits = append([]string{scope.line()}, ans.Limits...)
	}
	return ans, nil
}

// volumeWhen says, for an instance the volume form lays an end over, when that end would come
// and with what figures. The hypothesis ends gen, the generation running now; but a running
// execution does not end when its volume goes, so the volume's end comes at a later start, and
// its figures depend on how gen ends. Two ways are computed, by controller:instances' own rule:
// after a revision, which resets the failures in a row, and after gen fails first, as in a crash
// loop. Which comes is the workload's, and is not predicted.
func (c *Controllers) volumeWhen(gen, failures int64) string {
	if failures == 0 {
		return fmt.Sprintf("not at once. A running execution does not end when its volume goes: the figures are for an end of generation %d, the one it runs now, but the volume's end comes at a later start. After a revision, which resets the failures in a row, it is with failures 1 and backoff %d ms, as named; if generation %d fails first, it is at generation %d with failures 2 and backoff %d ms",
			gen, c.backoffMs(1), gen, gen+1, c.backoffMs(2))
	}
	return fmt.Sprintf("these figures may be one generation behind. Its failures in a row are %d now, and a running execution does not end when its volume goes: the figures are for an end of generation %d, the one it runs now, but the volume's end comes at a later start. If generation %d fails first, as in a crash loop, the end is at generation %d with failures %d and backoff %d ms; after a revision, which resets the failures in a row, it is with failures 1 and backoff %d ms",
		failures, gen, gen, gen+1, failures+2, c.backoffMs(failures+2), c.backoffMs(1))
}

// backoffMs is the backoff controller:instances puts an instance in at its failures-th failure
// in a row (instances.go): the base, doubled for each failure after the first, capped.
func (c *Controllers) backoffMs(failures int64) int64 {
	b := c.o.Timing.BackoffBase
	for i := int64(1); i < failures && b < c.o.Timing.BackoffCap; i++ {
		b *= 2
	}
	return min(b, c.o.Timing.BackoffCap).Milliseconds()
}

// asName is a name as the what-if prints it: as it is when every character is printable and
// none is a space, a quote or a backslash; otherwise quoted, with Go's escapes, so a control or
// escape character in a name asked is never written raw to a terminal.
func asName(s string) string {
	odd := func(r rune) bool { return !unicode.IsPrint(r) || r == ' ' || r == '"' || r == '\\' }
	if s != "" && utf8.ValidString(s) && strings.IndexFunc(s, odd) < 0 {
		return s
	}
	return strconv.Quote(s)
}

func orNothing(s string) string {
	if s == "" {
		return "nothing in this run"
	}
	return s
}

// evaluateAll evaluates the controllers twice for every object a start invokes them for, with
// the observations as they are and under h, in one view at one reading, and gives the answer
// without its facts and limits. Above the bound it refuses and evaluates nothing.
func (c *Controllers) evaluateAll(ctx context.Context, v store.View, clk *reading, h *hypothesis) (*WhatIfAnswer, error) {
	r, k := c.rt, c.k
	ids, err := c.startSet(v)
	if err != nil {
		return nil, err
	}
	if len(ids) > WhatIfMaxObjects && h.scope != nil {
		// A narrowed answer gives no count of what the whole store holds.
		return nil, refuse("the store holds more objects a start invokes the controllers for than the %d one what-if evaluates; nothing was evaluated", WhatIfMaxObjects)
	}
	if len(ids) > WhatIfMaxObjects {
		return nil, refuse("the store holds %d objects a start invokes the controllers for, above the %d one what-if evaluates; nothing was evaluated", len(ids), WhatIfMaxObjects)
	}
	ans := &WhatIfAnswer{Node: h.node, Form: h.form, ReadIndex: v.Index().String(), RunningMs: time.Duration(clk.running).Milliseconds(),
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
	if h.scope != nil {
		ans.Objects = 0 // counted below: the objects of the tenants shown
	}
	for _, id := range ids {
		o, err := v.ObjectByID(id)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				continue
			}
			return nil, err
		}
		if h.scope != nil {
			// An object of a tenant the answer does not show is not evaluated, so nothing of it
			// reaches a list, a count or a line.
			ok, err := h.scope.shows(v, o.Tenant)
			if err != nil {
				return nil, err
			}
			if !ok {
				continue
			}
			ans.Objects++
		}
		kr, err := c.kindRev(v, o.KindRev)
		if err != nil {
			return nil, err
		}
		tenant := ""
		if t, err := v.TenantByID(o.Tenant); err == nil {
			tenant = t.Path
		}
		// deciders are the controllers that would decide about the object under the
		// hypothesis, in order. Under a hypothesis about a node, the controllers after the first
		// are not evaluated: their input would be that decision. Under the volume form they are,
		// in the same view, because the one report it lays over is read by each of them; an
		// answer the hypothesis does not change is not printed, as before, and one it changes
		// is marked as read before those decisions.
		var deciders, after []string
		affected := false
		for _, ctl := range ctls {
			if !ctl.decl.ActsOnKind(kr.Name, kr.Class == kinds.Declared) {
				continue
			}
			if len(deciders) > 0 && h.form != FormMissing {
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
			if len(deciders) > 0 && !changed {
				ans.Unchanged++
				after = append(after, ctl.p.Controller)
				continue
			}
			before := strings.Join(deciders, " and ")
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
				for i := range ds {
					ds[i].Before = before
				}
				ans.Diagnoses = append(ans.Diagnoses, ds...)
				listed = len(ds) > 0
			case ctl.name == "outcomes":
				vo, show, err := c.outcomeVerdict(v, o, kr.Name, tenant, ans.RunningMs, h, then, herr, changed)
				if err != nil {
					return nil, err
				}
				if show {
					vo.Before = before
					ans.Outcomes = append(ans.Outcomes, vo)
				}
				listed = show
			}
			if changed && !listed && berr == nil && herr == nil {
				ans.Others = append(ans.Others, WhatIfOther{Controller: ctl.p.Controller, Tenant: tenant, Kind: kr.Name, Object: o.Name,
					Now: base.summary(), Then: then.summary(), Before: before})
			}
			affected = affected || changed
			if herr == nil && len(then.decisions)+len(then.withheld) > 0 {
				deciders = append(deciders, ctl.p.Controller)
			}
		}
		switch {
		case len(after) > 0 && h.form == FormMissing:
			ans.NotPrinted = append(ans.NotPrinted, fmt.Sprintf("%s for %s %s/%s: read before the decisions of %s, its answer is the same with and without the hypothesis; after them it is not predicted, because those decisions would be its input, which one evaluation does not have",
				strings.Join(after, " and "), kr.Name, tenant, o.Name, strings.Join(deciders, " and ")))
		case len(after) > 0:
			ans.NotPrinted = append(ans.NotPrinted, fmt.Sprintf("%s for %s %s/%s: not predicted, because %s would decide about it first, and their input would be that decision, which one evaluation does not have",
				strings.Join(after, " and "), kr.Name, tenant, o.Name, strings.Join(deciders, " and ")))
		}
		if h.form == FormMissing && !affected && o.Kind == k.Workload.Kind && o.State == store.Live {
			ans.Unaffected = append(ans.Unaffected, tenant+"/"+o.Name)
		}
	}
	sort.Strings(ans.Unaffected)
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
	if h.form == FormMissing {
		// The volume's workloads, and any other answer that differs.
		show = changed || h.mounters[w.ID]
	}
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
	if n, ok := num(instRow, "backoff_ms"); ok {
		out.BackoffMs = n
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
	if h.form == FormMissing && h.mounters[w.ID] && out.LastEnd == "volume" {
		out.Volume = h.volName
		if _, laid := h.placed[inst.ID]; laid && has {
			out.When = c.volumeWhen(out.From, out.FailuresBefore)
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
				var facts map[string]string
				json.Unmarshal(r.Fields["facts"], &facts)
				out = append(out, WhatIfDiagnosis{Tenant: tenant, Workload: w.Name, Verb: "opens", Code: code, Facts: facts, Why: d.Reason})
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
func whatIfLimits(a *WhatIfAnswer, h *hypothesis, info session.Info, t timing.Settings) []string {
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
		fmt.Sprintf("forms not asked: %s; `removed` (node remove, and every move to another node but a replace-now workload's under silent) is not built; a hypothesis about a volume is asked as `what-if volume NAME missing --tenant T`", other),
		"not covered: retirement, secrets and sign-in, which read no observation either form changes in one evaluation; sessions (when a session expires, a second agent taking the name over), certificates and records; whether admission would accept each decision, and whether a write budget would hold it",
	}
	for _, f := range a.FailedWhy {
		l = append(l, "not predicted, its evaluation failed: "+f)
	}
	if a.Form == FormSilent {
		l = append(l, fmt.Sprintf("node %s's session is taken as lost: no connection open and the session expired, as of the reading of the wall clock. So what happens once the session expires happens now: %s after the node was last heard, and never within %s of a start or resume of the control plane. A workload placed there that is not held or done, declares cut_off: replace-now and mounts no volume is placed again on another placeable node, as its next generation with reason lost; R0117 opens on it only when no other node can take it. R0117 opens on each other workload placed there that is not held or done, and it stays: nothing else is placed again while a node is only silent; `node remove %s` places a workload with no volume on another node", h.node, secs(t.Expiry), secs(t.Grace()), h.node))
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

// whatIfVolumeLimits are the limits every answer about a volume carries (plans/what-if.md, W3);
// hit is how many executions the hypothesis lays a failure over.
func whatIfVolumeLimits(a *WhatIfAnswer, h *hypothesis, hit int) []string {
	l := []string{
		fmt.Sprintf("read at index %s (committed %s); the running clock was read once, at %d ms, and every evaluation reads that one time", a.ReadIndex, a.ReadTime, a.RunningMs),
		"one evaluation: what controller:instances, controller:diagnoses and controller:outcomes decide at once, and nothing after; what the node then does and the decision the next report leads to (a restart after the backoff, which meets the same missing volume) are not predicted",
		"reports as of now: each report this control plane holds is read once, when an evaluation first asks for it during this what-if, and every later evaluation reads that one",
	}
	if h.told {
		l = append(l,
			fmt.Sprintf("the hypothesis: node %s reports volume %s missing when it is told the volume exists, as a node reports it when it starts an execution that mounts the volume. It is laid over the generation each such instance runs now (%d of them), as an execution the node reported failed because the volume is missing, with session 0.0.0, and over the node's report of the volume. A running execution is not ended by its node when its volume goes: the end comes at its next start, a later generation, and its decision is the one named here only if its failures in a row are then what they are now. Each such instance's line says, under when, what the end would be after a revision and after a failure first", h.node, h.volName, hit),
			fmt.Sprintf("the node's own words are not known ahead: the end and the diagnosis read %q where the node would give its reason", h.nodeWords()),
			fmt.Sprintf("node %s is taken to be up and reporting, whether or not it has a session now (the top of the answer says when it has none): a silent node reports nothing, and that is asked as `what-if node %s silent`", h.node, h.node),
			"an instance that is held, done, waiting or in backoff, or whose workload is retiring, runs no execution the node would start now: no end is laid over it, and what its next start meets is not predicted",
			"controller:diagnoses and controller:outcomes are evaluated for an object even after controller:instances would decide about it, in the same view, because the report the hypothesis lays over is read by each of them. The runtime runs them after controller:instances' decision is committed, which this what-if does not lay over the view (plans/what-if.md, W4): an answer read so is marked as read before that decision, and one the hypothesis does not change is not printed",
		)
	} else {
		why := "the node it is fixed on is told its contents are new"
		if h.node == "" {
			why = "it is fixed on no node"
		}
		l = append(l, "the hypothesis does not hold now: "+why+", so no node would report it missing, and nothing is laid over the observations")
	}
	l = append(l,
		fmt.Sprintf("%d objects, %d evaluations: %d answers unchanged, %d differ, %d failed", a.Objects, a.Evaluations, a.Unchanged, a.Changed, a.Failed),
		fmt.Sprintf("cost: one what-if runs at a time, and a second asked meanwhile is refused at once; this one held one of the API's four readers for %d ms. A what-if about a volume was not measured at any size", a.TookMs),
		"forms not asked: a hypothesis about a node, `what-if node NAME silent|rebooted`; `removed` is not built",
		"not covered: retirement, secrets and sign-in; sessions, certificates and records; whether the volume's data can be brought back; whether admission would accept each decision, and whether a write budget would hold it",
	)
	for _, f := range a.FailedWhy {
		l = append(l, "not predicted, its evaluation failed: "+f)
	}
	if len(a.DecideNow) > 0 {
		l = append(l, fmt.Sprintf("with the observations as they are, %d decisions are due now, so the cluster is not at rest and the answer may be overtaken by them: %s",
			len(a.DecideNow), strings.Join(a.DecideNow, "; ")))
	}
	return l
}
