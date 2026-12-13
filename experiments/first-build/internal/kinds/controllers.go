package kinds

import (
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strings"
)

// Controller declarations (ADR 0030; plans/controllers.md, slice 2). A controller states what
// it acts on, reads, observes, writes and waits for. The declaration is an object of the seed
// kind `controller`, in the root tenant, named as the controller is. The runtime builds its
// triggers and its order from the declarations, a controller's view gives it only what it
// declared, and admission refuses a decision row of a kind it did not declare.

// Refusal codes of a controller declaration.
const (
	CodeDeclCycle   = "P0801" // the declarations' reads and writes form a cycle
	CodeDeclUnknown = "P0802" // a kind, field, path, due field or diagnosis that does not exist
	CodeDeclPerson  = "P0803" // a declaration from anyone but the release: extensions are not built
)

// How a controller runs.
const (
	RunsRuntime = "runtime" // invoked by the runtime, for one object, on a trigger
	RunsTimed   = "timed"   // a timed pass, until its slice moves it onto the runtime
	RunsSession = "session" // decides from inside a node's session
)

// AnyKind in acts_on or a read's kind is every declared kind, a tenant's included.
const AnyKind = "*"

// A read's field is a field of its kind, or one of these two.
const (
	FieldState = ""  // the row's existence and state: it is made, begins to retire, is retired, or is moved
	FieldAny   = "*" // the row's revision: any change to it
)

// The observations a controller may read. They are reports held outside the log (ADR 0028).
// volume.backup (a node's report of a backup or restore run) and store.backup (the store's own
// backup, read from backup.last) are release 10's (plans/lose-the-machine.md, L0): a
// declaration may name them, and nothing reports them until L1. volume.asked (a person's ask
// for a backup now, held in memory) is release 13's (plans/release-13.md, decision 10): a
// declaration may name it, and nothing reports it until slice N.
var Observations = []string{"instance.readiness", "instance.state", "instance.execution", "volume.state", "node.session", "volume.backup", "store.backup", "volume.asked"}

// The forms a due time takes (plans/controllers.md, decision 7).
var DueForms = []string{
	"field",  // a field of a decision holds the time
	"entry",  // the running time of the entry that began the wait, plus a declared duration
	"period", // the running time of the record's last entry, plus whole check periods
	"report", // computed from a report, and kept in memory with it
}

// Durations are the declared durations a due time may name: timing.Settings' fields.
var Durations = []string{"settle", "progress_deadline", "reset_after", "child_oom", "refill"}

// PathFns are the release's named functions a path may use (plans/controllers.md, slice 5):
//
//	sign-in-key  from the root tenant's secret sign-in-key: every identity provider. Any
//	             other secret leads nowhere.
//	routes       every route in every tenant: for a read that rarely changes, such as a
//	             gateway's node or a tenant's default gateway.
var PathFns = []string{"sign-in-key", "routes"}

// DeclRead is one kind and field a controller reads, with the path from a changed row of that
// kind to the object the controller acts on. Own marks rows the controller itself wrote: such
// a read orders nothing.
//
// A path is steps joined by "/", walked from the changed row:
//
//	self                 the row is the object
//	field:NAME           the row's field NAME holds the object's identity
//	referrers:KIND.FIELD every object of KIND whose FIELD refers to the object reached so far
//	targets              every object the row refers to, now or just before the change
//	fn:NAME              a named function of the release
//	all                  every object the controller acts on, for a read that rarely changes
type DeclRead struct {
	Kind  string `json:"kind"`
	Field string `json:"field"`
	Path  string `json:"path"`
	Own   bool   `json:"-"`
}

// DeclDue is one due time: the kind and field that hold it, its form and its clock.
type DeclDue struct {
	Kind     string `json:"kind"`
	Field    string `json:"field"`
	Form     string `json:"form"`
	Clock    string `json:"clock"` // running | wall
	Duration string `json:"duration"`
}

// DeclCheck is one outside system a controller checks, with its period.
type DeclCheck struct {
	System   string `json:"system"`
	PeriodMs int64  `json:"period_ms"`
}

// Declaration is one controller's declaration.
type Declaration struct {
	Name      string
	Runs      string
	ActsOn    []string
	Reads     []DeclRead
	Observes  []string
	Writes    []string
	Due       []DeclDue
	Checks    []DeclCheck
	Diagnoses []string
	// The decision budget per object (slice 4 enforces it): Budget decisions in hand, and one
	// more every RefillMs of running time.
	Budget   int64
	RefillMs int64
}

// ActsOnKind says whether the controller acts on objects of the kind named name.
func (d Declaration) ActsOnKind(name string, declared bool) bool {
	return slices.Contains(d.ActsOn, name) || (declared && slices.Contains(d.ActsOn, AnyKind))
}

// ReadsField says whether the declaration lists kind.field. declared says the kind is of the
// declared class, which AnyKind matches.
func (d Declaration) ReadsField(kind, field string, declared bool) bool {
	for _, r := range d.Reads {
		if (r.Kind == kind || (declared && r.Kind == AnyKind)) && r.Field == field {
			return true
		}
	}
	return false
}

// ReadsKind says whether the declaration lists any read of the kind.
func (d Declaration) ReadsKind(kind string, declared bool) bool {
	for _, r := range d.Reads {
		if r.Kind == kind || (declared && r.Kind == AnyKind) {
			return true
		}
	}
	return false
}

// OwnOnly says whether every read of the kind is of the controller's own rows.
func (d Declaration) OwnOnly(kind string) bool {
	n := 0
	for _, r := range d.Reads {
		if r.Kind == kind {
			if !r.Own {
				return false
			}
			n++
		}
	}
	return n > 0
}

type readJSON struct {
	Kind  string `json:"kind"`
	Field string `json:"field"`
	Path  string `json:"path"`
	Own   string `json:"own"`
}

// Fields is the declaration as an object's fields, by name: what the seed writes.
func (d Declaration) Fields() map[string]json.RawMessage {
	raw := func(v any) json.RawMessage { b, _ := json.Marshal(v); return b }
	list := func(xs []string) json.RawMessage { return raw(append([]string{}, xs...)) }
	reads := []readJSON{}
	for _, r := range d.Reads {
		own := "no"
		if r.Own {
			own = "yes"
		}
		reads = append(reads, readJSON{r.Kind, r.Field, r.Path, own})
	}
	return map[string]json.RawMessage{"runs": raw(d.Runs), "acts_on": list(d.ActsOn), "reads": raw(reads),
		"observes": list(d.Observes), "writes": list(d.Writes), "due": raw(append([]DeclDue{}, d.Due...)),
		"checks": raw(append([]DeclCheck{}, d.Checks...)), "diagnoses": list(d.Diagnoses),
		"budget": raw(d.Budget), "refill_ms": raw(d.RefillMs)}
}

// ParseDeclaration reads a declaration from a `controller` object's stored fields.
func ParseDeclaration(kr KindRev, name string, fields map[FieldID]Value) (Declaration, error) {
	d := Declaration{Name: name}
	str := func(n string) string {
		f, _ := kr.FieldByName(n)
		if v := fields[f.ID]; v.Str != nil {
			return *v.Str
		}
		return ""
	}
	num := func(n string) int64 {
		f, _ := kr.FieldByName(n)
		if v := fields[f.ID]; v.Int != nil {
			return *v.Int
		}
		return 0
	}
	var err error
	list := func(n string, out any) {
		f, ok := kr.FieldByName(n)
		if v := fields[f.ID]; ok && v.JSON != nil && err == nil {
			if e := json.Unmarshal(RecordsByName(f.Type, v).JSON, out); e != nil {
				err = fmt.Errorf("controller %s: its %s: %w", name, n, e)
			}
		}
	}
	d.Runs, d.Budget, d.RefillMs = str("runs"), num("budget"), num("refill_ms")
	var reads []readJSON
	list("acts_on", &d.ActsOn)
	list("reads", &reads)
	list("observes", &d.Observes)
	list("writes", &d.Writes)
	list("due", &d.Due)
	list("checks", &d.Checks)
	list("diagnoses", &d.Diagnoses)
	for _, r := range reads {
		d.Reads = append(d.Reads, DeclRead{Kind: r.Kind, Field: r.Field, Path: r.Path, Own: r.Own == "yes"})
	}
	return d, err
}

// PathStep is one step of a read's path.
type PathStep struct {
	Op          string // self | field | referrers | targets | fn | all
	Arg         string // field: the field; fn: the function
	Kind, Field string // referrers: the referring kind and its reference field
}

// ParsePath splits a path into its steps. It checks the form only.
func ParsePath(p string) ([]PathStep, error) {
	var out []PathStep
	for _, s := range strings.Split(p, "/") {
		op, arg, _ := strings.Cut(s, ":")
		st := PathStep{Op: op, Arg: arg}
		switch op {
		case "self", "targets", "all":
			if arg != "" {
				return nil, fmt.Errorf("step %q takes no argument", s)
			}
		case "field", "fn":
			if arg == "" {
				return nil, fmt.Errorf("step %q names nothing", s)
			}
		case "referrers":
			k, f, ok := strings.Cut(arg, ".")
			if !ok || k == "" || f == "" {
				return nil, fmt.Errorf("step %q is not referrers:KIND.FIELD", s)
			}
			st.Kind, st.Field = k, f
		default:
			return nil, fmt.Errorf("unknown step %q; a step is self, field:NAME, referrers:KIND.FIELD, targets, fn:NAME or all", s)
		}
		out = append(out, st)
	}
	return out, nil
}

// Edge is one edge of the order: Writer writes Kind, which Reader reads through Field.
type Edge struct {
	Writer, Reader, Kind, Field string
}

func (e Edge) String() string {
	f := e.Kind
	if e.Field != FieldState && e.Field != FieldAny {
		f += "." + e.Field
	}
	return fmt.Sprintf("%s writes %s, which %s reads (%s)", e.Writer, e.Kind, e.Reader, f)
}

// Edges lists the order's edges: a controller that writes a kind runs before one that reads
// it. A read of the controller's own rows is not an edge. One edge is kept per pair and kind.
func Edges(ds []Declaration) []Edge {
	var out []Edge
	seen := map[[3]string]bool{}
	for _, w := range ds {
		for _, k := range w.Writes {
			for _, r := range ds {
				if r.Name == w.Name {
					continue
				}
				for _, rd := range r.Reads {
					if rd.Kind != k || rd.Own || seen[[3]string{w.Name, r.Name, k}] {
						continue
					}
					seen[[3]string{w.Name, r.Name, k}] = true
					out = append(out, Edge{Writer: w.Name, Reader: r.Name, Kind: k, Field: rd.Field})
				}
			}
		}
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		return a.Writer+"\x00"+a.Reader+"\x00"+a.Kind < b.Writer+"\x00"+b.Reader+"\x00"+b.Kind
	})
	return out
}

// Order is the derived order: the topological order of Edges, ties broken by name. cycle is
// the edges of one cycle, when the declarations have one; the order is then nil.
func Order(ds []Declaration) (order []string, cycle []Edge) {
	edges := Edges(ds)
	in := map[string]int{}
	for _, d := range ds {
		in[d.Name] = 0
	}
	for _, e := range edges {
		in[e.Reader]++
	}
	done := map[string]bool{}
	for len(order) < len(ds) {
		next := ""
		for _, d := range ds {
			if !done[d.Name] && in[d.Name] == 0 && (next == "" || d.Name < next) {
				next = d.Name
			}
		}
		if next == "" {
			break
		}
		done[next] = true
		order = append(order, next)
		for _, e := range edges {
			if e.Writer == next {
				in[e.Reader]--
			}
		}
	}
	if len(order) == len(ds) {
		return order, nil
	}
	// What is left has a cycle. Every controller left has an edge into it from another one
	// left, so walking such edges backwards must come round.
	left := func(n string) bool { _, ok := in[n]; return ok && !done[n] }
	var start string
	for _, d := range ds {
		if left(d.Name) && (start == "" || d.Name < start) {
			start = d.Name
		}
	}
	into := func(n string) Edge {
		for _, e := range edges {
			if e.Reader == n && left(e.Writer) {
				return e
			}
		}
		return Edge{}
	}
	at := map[string]int{}
	var walk []Edge
	for n := start; ; {
		if i, ok := at[n]; ok {
			cycle = walk[i:]
			break
		}
		at[n] = len(walk)
		e := into(n)
		walk = append(walk, e)
		n = e.Writer
	}
	slices.Reverse(cycle)
	return nil, cycle
}

// CheckDeclarations checks a set of declarations against the kinds kind finds, and for a
// cycle. only, when not empty, limits the per-declaration checks to that one name; the cycle
// check always reads the whole set.
func CheckDeclarations(ds []Declaration, kind func(name string) (KindRev, bool), only string) []Rejection {
	var rej []Rejection
	for _, d := range ds {
		if only != "" && d.Name != only {
			continue
		}
		bad := func(field, format string, args ...any) {
			rej = append(rej, Rejection{Code: CodeDeclUnknown, Object: d.Name, Field: field, Message: fmt.Sprintf(format, args...)})
		}
		fieldOf := func(k KindRev, f string) bool {
			if f == FieldState || f == FieldAny {
				return true
			}
			_, ok := k.FieldByName(f)
			return ok
		}
		if !slices.Contains([]string{RunsRuntime, RunsTimed, RunsSession}, d.Runs) {
			bad("runs", "runs is %q; it is runtime, timed or session", d.Runs)
		}
		for i, a := range d.ActsOn {
			if a == AnyKind {
				continue
			}
			if k, ok := kind(a); !ok || k.Class != Declared {
				bad(fmt.Sprintf("acts_on[%d]", i), "there is no declared kind %q", a)
			}
		}
		for i, r := range d.Reads {
			at := fmt.Sprintf("reads[%d]", i)
			var k KindRev
			if r.Kind == AnyKind {
				if r.Field != FieldState && r.Field != FieldAny {
					bad(at+".field", "a read of every kind names no field of one, got %q", r.Field)
				}
			} else {
				var ok bool
				if k, ok = kind(r.Kind); !ok {
					bad(at+".kind", "there is no kind %q", r.Kind)
					continue
				}
				if !fieldOf(k, r.Field) {
					bad(at+".field", "kind %s has no field %q", r.Kind, r.Field)
				}
			}
			if r.Own && !slices.Contains(d.Writes, r.Kind) {
				bad(at+".own", "a read of its own rows of %s, a kind it does not declare it writes", r.Kind)
			}
			steps, err := ParsePath(r.Path)
			if err != nil {
				bad(at+".path", "path %q: %v", r.Path, err)
				continue
			}
			for j, s := range steps {
				switch s.Op {
				case "self":
					if j != 0 || !(r.Kind == AnyKind || d.ActsOnKind(r.Kind, k.Class == Declared)) {
						bad(at+".path", "path %q: self is the first step, on a kind the controller acts on", r.Path)
					}
				case "field":
					if j != 0 || r.Kind == AnyKind {
						bad(at+".path", "path %q: field:%s is the first step, on a named kind", r.Path, s.Arg)
					} else if _, ok := k.FieldByName(s.Arg); !ok {
						bad(at+".path", "path %q: kind %s has no field %q", r.Path, r.Kind, s.Arg)
					}
				case "referrers":
					rk, ok := kind(s.Kind)
					if !ok {
						bad(at+".path", "path %q: there is no kind %q", r.Path, s.Kind)
					} else if f, ok := rk.FieldByName(s.Field); !ok || !HoldsRefs(f) {
						bad(at+".path", "path %q: kind %s has no reference field %q", r.Path, s.Kind, s.Field)
					}
				case "fn":
					if !slices.Contains(PathFns, s.Arg) {
						bad(at+".path", "path %q: the release has no function %q", r.Path, s.Arg)
					}
				}
			}
		}
		for i, o := range d.Observes {
			if !slices.Contains(Observations, o) {
				bad(fmt.Sprintf("observes[%d]", i), "there is no observation %q; they are %s", o, strings.Join(Observations, ", "))
			}
		}
		for i, w := range d.Writes {
			if k, ok := kind(w); !ok || k.Class != Decision {
				bad(fmt.Sprintf("writes[%d]", i), "there is no decision kind %q", w)
			}
		}
		for i, du := range d.Due {
			at := fmt.Sprintf("due[%d]", i)
			if k, ok := kind(du.Kind); !ok {
				bad(at+".kind", "there is no kind %q", du.Kind)
			} else if !fieldOf(k, du.Field) {
				bad(at+".field", "kind %s has no due field %q", du.Kind, du.Field)
			}
			if !slices.Contains(DueForms, du.Form) {
				bad(at+".form", "there is no form %q; they are %s", du.Form, strings.Join(DueForms, ", "))
			}
			if du.Clock != "running" && du.Clock != "wall" {
				bad(at+".clock", "the clock is %q; it is running or wall", du.Clock)
			}
			if du.Duration != "" && !slices.Contains(Durations, du.Duration) {
				bad(at+".duration", "there is no declared duration %q; they are %s", du.Duration, strings.Join(Durations, ", "))
			}
		}
		for i, c := range d.Checks {
			if c.System == "" || c.PeriodMs <= 0 {
				bad(fmt.Sprintf("checks[%d]", i), "an outside check names a system and a period above 0")
			}
		}
		for i, code := range d.Diagnoses {
			found := false
			for _, a := range d.ActsOn {
				if k, ok := kind(a); ok {
					if _, ok := k.Diagnosis(code); ok {
						found = true
					}
				}
			}
			if !found {
				bad(fmt.Sprintf("diagnoses[%d]", i), "no kind it acts on declares diagnosis %s", code)
			}
		}
		if d.Budget < 1 || d.RefillMs < 1 {
			bad("budget", "the decision budget is %d with one more every %d ms; both are at least 1", d.Budget, d.RefillMs)
		}
	}
	if _, cycle := Order(ds); len(cycle) > 0 {
		var parts []string
		names := map[string]bool{}
		for _, e := range cycle {
			parts = append(parts, e.String())
			names[e.Writer] = true
		}
		obj := only
		if obj == "" || !names[obj] {
			obj = cycle[0].Writer
		}
		rej = append(rej, Rejection{Code: CodeDeclCycle, Object: obj,
			Message: "the declarations form a cycle, so no order can be derived: " + strings.Join(parts, "; ")})
	}
	return rej
}

// The seed's declarations.

// copied are the workload facts a placement copies (derive.Copies): what "runs this revision"
// compares.
var copied = []string{"image", "command", "ports", "isolation", "lifecycle", "memory", "env", "mounts", "secrets", "secret_versions", "user", "files"}

func rd(kind, path string, own bool, fields ...string) []DeclRead {
	var out []DeclRead
	for _, f := range fields {
		out = append(out, DeclRead{Kind: kind, Field: f, Path: path, Own: own})
	}
	return out
}

func cat(xs ...[]DeclRead) []DeclRead {
	var out []DeclRead
	for _, x := range xs {
		out = append(out, x...)
	}
	return out
}

// holdReads are what admission.Holds reads of the decisions that may hold a retiring object.
func holdReads() []DeclRead {
	return cat(
		rd("volume_node", "field:volume", false, FieldState, "state", "node"),
		rd("certificate", "field:domain", false, FieldState, "chain", "names"),
		rd("dns_record", "field:domain", false, FieldState, "status", "host", "zone"))
}

// DefaultBudget and DefaultRefillMs are the decision budget every seed declaration states
// (plans/controllers.md, slice 4, which enforces it).
const (
	DefaultBudget   = 20
	DefaultRefillMs = 30_000
)

// The declared periods of the two outside checks on the runtime, in ms (decision 7, form 3).
const (
	SecretProviderPeriodMs = 600_000 // the secret provider, asked about one secret's versions
	IssuerPeriodMs         = 600_000 // an identity provider's description and keys
)

// SeedDeclarations are the release's ten declarations, in the order of Controllers. The four
// workload controllers, secrets, sign-in and backups run on the runtime. The certificates and
// records loops and the sessions controller state only what they write, until their own slices
// move them.
func SeedDeclarations() []Declaration {
	ds := []Declaration{
		{Name: "sessions", Runs: RunsSession, Writes: []string{"node_session"}},
		{Name: "instances", Runs: RunsRuntime, ActsOn: []string{"workload", "volume"},
			Reads: cat(
				// hold: a held workload's instance is stopped and none is placed (release 7); its
				// wait names the stop grace the node stops it with. cut_off (release 12): whether
				// the workload is placed on another node while its node is silent
				// (plans/release-12.md, decision 2); slice R builds what reads it.
				rd("workload", "self", false, append([]string{FieldState, "hold", "stop_grace", "cut_off"}, copied...)...),
				// A retired workload no longer refers to its volumes: a deleted one may then be set aside.
				rd("workload", "targets", false, FieldState),
				rd("volume", "self", false, FieldState, "class", "replacements"),
				rd("volume", "referrers:workload.mounts", false, FieldState, "class", "replacements"),
				rd("instance", "field:workload", true, FieldState, "workload", "generation", "placement", "state", "failures", "backoff_ms", "due_ms", "node", "address"),
				rd("placement", "field:workload", true, append([]string{FieldState, "instance", "node", "generation", "reason", "backoff_ms", "workload_rev"}, copied...)...),
				rd("volume_node", "field:volume", true, FieldState, "volume", "node", "replacement", "contents", "state"),
				rd("volume_node", "field:volume/referrers:workload.mounts", true, FieldState, "node", "replacement", "contents"),
				// A node's record changes when it joins, is taken over or is removed.
				rd("node_session", "all", false, FieldState, "node", "state", "incarnation", "agent", "key", "boot", "replaced"),
				// Release 11 (plans/release-11.md, "What the second node asks", 4): the memory
				// placed on each node, from every placement, so that a workload is placed on a
				// node with room and one that waits for room is invoked when a placement goes
				// (plans/second-node.md, slice P). Each placement this controller writes then
				// invokes it for every workload; one already placed decides nothing.
				rd("placement", "all", true, FieldState, "node", "memory")),
			Observes: []string{"instance.readiness", "instance.state", "instance.execution", "volume.state", "node.session"},
			Writes:   []string{"instance", "placement", "volume_node"},
			Due: []DeclDue{
				{Kind: "instance", Field: "due_ms", Form: "field", Clock: "running"},
				{Kind: "instance", Field: "failures", Form: "report", Clock: "running", Duration: "reset_after"}}},
		{Name: "outcomes", Runs: RunsRuntime, ActsOn: []string{AnyKind},
			Reads: cat(
				rd(AnyKind, "self", false, FieldState),
				// hold: a hold's outcome converges once the instance is held.
				rd("workload", "self", false, append([]string{"hold"}, copied...)...),
				rd("outcome", "field:target", true, FieldState, "changeset", "target", "target_rev", "state"),
				// last_end: a job's outcome converges on its exit 0, which last_end records.
				rd("instance", "field:workload", false, FieldState, "generation", "state", "placement", "node", "last_end"),
				rd("placement", "field:workload", false, append([]string{FieldState}, copied...)...),
				// target_rev: an outcome copies an open diagnosis only when it names the outcome's
				// revision.
				rd("diagnosis", "field:target", false, FieldState, "target", "state", "code", "facts", "target_rev"),
				holdReads()),
			Observes: []string{"instance.readiness", "instance.state"},
			Writes:   []string{"outcome"},
			Due: []DeclDue{
				{Kind: "outcome", Field: FieldState, Form: "entry", Clock: "running", Duration: "progress_deadline"},
				{Kind: "outcome", Field: "state", Form: "report", Clock: "running", Duration: "settle"}}},
		{Name: "diagnoses", Runs: RunsRuntime, ActsOn: []string{"workload"},
			Reads: cat(
				// A diagnosis is keyed by code and revision, so any change to the workload is read.
				// It also reads the facts a placement copies, to tell whether the instance's
				// placement runs the current revision: a report judges only a revision that runs.
				// hold: R0113 is open while the workload is held, and the workload's history says
				// since when and by whom. cut_off (release 12): R0117's words, and whether it opens
				// on a workload that declares replace-now (plans/release-12.md, decision 14).
				rd("workload", "self", false, append([]string{FieldAny, FieldState, "ready_within", "calls", "hold", "cut_off"}, copied...)...),
				// A workload that is made or goes is read by the workloads that call it.
				rd("workload", "referrers:workload.calls", false, FieldState),
				// last_end (release 13, R0119): each end the instance recorded says whether that
				// generation was ever ready and for how long, from its history.
				rd("instance", "field:workload", false, FieldState, "generation", "state", "placement", "node", "last_end"),
				rd("instance", "field:workload/referrers:workload.calls", false, FieldState, "generation"),
				rd("placement", "field:workload", false, append([]string{FieldState, "workload_rev"}, copied...)...),
				rd("diagnosis", "field:target", true, FieldState, "target", "target_rev", "code", "state"),
				rd("diagnosis", "field:target/referrers:workload.calls", true, FieldState, "state", "code"),
				rd("volume", "referrers:workload.mounts", false, FieldState, "class", "replacements"),
				rd("volume_node", "field:volume/referrers:workload.mounts", false, FieldState, "node", "replacement")),
			Observes: []string{"instance.readiness", "instance.state", "instance.execution", "node.session"},
			Writes:   []string{"diagnosis"},
			Due: []DeclDue{
				{Kind: "workload", Field: "ready_within", Form: "report", Clock: "running"},
				{Kind: "diagnosis", Field: "code", Form: "report", Clock: "running", Duration: "child_oom"},
				{Kind: "diagnosis", Field: FieldState, Form: "entry", Clock: "running", Duration: "refill"}},
			// R0117 (release 11): the workload's node is silent (plans/second-node.md, slice P). It
			// needs no new read: whether a node is heard is the node.session observation above.
			// R0118 (release 12): an instance has no path to a node it needs, from the session's
			// record read as the node.session observation (plans/release-12.md, decision 12).
			// R0119 (release 13): a changeset removed a declared call and the workload has failed
			// since (plans/release-13.md, decision 18), from the workload's history of calls, its
			// instance's history of generations and recorded ends (last_end, above) and its own
			// diagnoses, read above. It does not read the workload's outcomes, as the plan has it:
			// controller:outcomes reads diagnosis, so a read of outcome here is a cycle (P0801)
			// and no order can be derived ("Build log: S0", "Build log: D").
			Diagnoses: []string{"R0101", "R0102", "R0103", "R0104", "R0105", "R0106", "R0107", "R0108", "R0109", "R0110", "R0111", "R0112", "R0113", "R0114", "R0115", "R0117", "R0118", "R0119"}},
		{Name: "retirement", Runs: RunsRuntime, ActsOn: []string{AnyKind},
			Reads: cat(
				rd(AnyKind, "self", false, FieldState),
				// A referrer that is retired, or rewritten, no longer holds what it referred to.
				rd(AnyKind, "targets", false, FieldState),
				rd("instance", "field:workload", false, FieldState, "state", "node"),
				rd("diagnosis", "field:target", false, FieldState, "state", "code"),
				holdReads())},
		{Name: "certificates", Runs: RunsTimed, Writes: []string{"certificate", "diagnosis"}},
		// A secret: the provider holds every version the store names. Nothing is recorded but
		// an open R0501. The provider has no change feed: it is asked on a period anchored at
		// the secret's last entry.
		{Name: "secrets", Runs: RunsRuntime, ActsOn: []string{"secret"},
			Reads: cat(
				rd("secret", "self", false, FieldState, "version", "versions"),
				rd("diagnosis", "field:target", true, FieldState, "target", "code", "state", "facts")),
			Writes:    []string{"diagnosis"},
			Due:       []DeclDue{{Kind: "secret", Field: FieldState, Form: "period", Clock: "running"}},
			Checks:    []DeclCheck{{System: "secret-provider", PeriodMs: SecretProviderPeriodMs}},
			Diagnoses: []string{"R0501"}},
		// An identity provider: its recorded description and keys are what the issuer serves,
		// and the sign-in key has one version per rotation. provider_metadata is the step
		// record. A route: R0212 while its gateway's node cannot be sent it. A gateway with a
		// sign-in host: the sign-in key exists, for the built-in sign-in. A sign_in: its node is
		// sent the set again when it is made and at its end (plans/first-fifteen-minutes.md,
		// slice 7).
		{Name: "sign-in", Runs: RunsRuntime, ActsOn: []string{"identity_provider", "route", "gateway", "sign_in"},
			Reads: cat(
				rd("gateway", "self", false, FieldState, "sign_in_host"),
				// made (release 11, plans/release-11.md, Part 2): a code's five minutes run from
				// when the sign-in was made, not from its end less its lifetime.
				rd("sign_in", "self", false, FieldState, "ends", "made"),
				// attempt_rev compares the provider's revision, so any change to it is read.
				rd("identity_provider", "self", false, FieldAny, FieldState, "issuer", "ca", "key_rotations"),
				rd("provider_metadata", "field:provider", true, FieldState, "provider", "issuer", "authorization_endpoint", "token_endpoint",
					"end_session_endpoint", "jwks_uri", "token_auth", "algs", "scopes", "pkce", "jwks", "jwks_sha256", "checked_at",
					"attempt_rev", "failures", "last_error", "due_ms", "waiting_on"),
				rd("secret", "fn:sign-in-key", false, FieldState, "version", "versions"),
				rd("route", "self", false, FieldState, "who", "gateway"),
				rd("gateway", "fn:routes", false, FieldState, "node"),
				rd("tenant", "fn:routes", false, "gateway"),
				rd("diagnosis", "field:target", true, FieldState, "target", "target_rev", "code", "state")),
			Observes: []string{"node.session"},
			Writes:   []string{"provider_metadata", "diagnosis"},
			Due: []DeclDue{
				{Kind: "provider_metadata", Field: "due_ms", Form: "field", Clock: "running"},
				{Kind: "provider_metadata", Field: FieldState, Form: "period", Clock: "running"},
				{Kind: "sign_in", Field: "ends", Form: "field", Clock: "wall"}},
			Checks:    []DeclCheck{{System: "issuer", PeriodMs: IssuerPeriodMs}},
			Diagnoses: []string{"R0601", "R0602", "R0603", "R0604", "R0606", "R0212"}},
		{Name: "records", Runs: RunsTimed, Writes: []string{"dns_record", "diagnosis"}},
		BackupsDeclaration(),
	}
	for i := range ds {
		ds[i].Budget, ds[i].RefillMs = DefaultBudget, DefaultRefillMs
	}
	return ds
}

// BackupsDeclaration is controller:backups's declaration as plans/lose-the-machine.md (L0)
// gives it. L0 wrote it ahead and left it out of the seed (plans/release-10-shapes.md, section
// 3); L1, which builds the function (internal/controllers/backups.go), seeds it. On an older
// store, the finalize entry of the raise writes it (PlanDeclarations).
//
// It acts on a volume and on the backup target (R0901, the store's own backup, is on the
// target); reads the volume's four backup fields, the target, the volume's node and its own
// volume_backup rows and diagnoses; observes volume.backup and store.backup; writes
// volume_backup and diagnosis; and waits on volume_backup.due_ms on the wall clock, so a
// control plane that was stopped does not hide a missed run.
//
// Release 11 (plans/release-11.md, Part 2) adds what L1 and L6 found it lacked: the volume's
// node's contents, so that a volume's first run is ordered only once its node reports it made;
// the hold and mounts of each workload that mounts the volume, reached from the workload by
// what it refers to, so that no run is ordered while every such workload is held; and the
// target's own wall-clock due time, at which R0901 opens.
//
// Release 13 (plans/release-13.md, "The shapes, exactly") adds, by the path all, every
// volume's backup fields, node and record, and every workload's calls, mounts and hold, from
// which slice T1 finds a volume's backup set; the record's newest_set; and the observations
// volume.asked (slice N's ask) and node.session (a node's protocol version). Until T1 and N
// the function reads none of them, and each such change only invokes it for every volume and
// the target, which decides what it decided before.
func BackupsDeclaration() Declaration {
	return Declaration{Name: "backups", Runs: RunsRuntime, ActsOn: []string{"volume", "backup_target"},
		Reads: cat(
			rd("volume", "self", false, FieldState, "backup", "backup_every", "backup_keep", "from_backup"),
			rd("backup_target", "self", false, FieldState, "protocol", "address", "credential", "ca", "continues"),
			rd("backup_target", "all", false, FieldState, "address", "credential", "ca", "continues"),
			rd("volume_node", "field:volume", false, FieldState, "volume", "node", "state", "contents"),
			rd("workload", "targets", false, FieldState, "hold", "mounts"),
			rd("volume_backup", "field:volume", true, FieldState, "volume", "newest", "newest_at", "newest_bytes", "listed", "run", "run_at",
				"failures", "last_error", "due_ms", "made_from", "made_from_at", "made_from_store", "newest_set"),
			rd("diagnosis", "field:target", true, FieldState, "target", "code", "state", "facts"),
			// Release 13 (plans/release-13.md, "The shapes, exactly"): a volume's backup set is
			// the volumes whose workloads are joined by declared calls, so a change to any
			// volume, its node, its record, or a workload's calls, mounts or hold can change
			// another volume's set. These reads take the path all, every volume and the target.
			rd("volume", "all", false, FieldState, "backup", "backup_every", "backup_keep", "from_backup"),
			rd("volume_node", "all", false, FieldState, "volume", "node", "state", "contents"),
			rd("volume_backup", "all", true, FieldState, "volume", "newest", "newest_at", "newest_bytes", "listed", "run", "run_at",
				"failures", "last_error", "due_ms", "made_from", "made_from_at", "made_from_store", "newest_set"),
			rd("workload", "all", false, FieldState, "calls", "mounts", "hold")),
		// volume.asked (release 13, decision 10) is a person's ask for a backup now; node.session
		// gives the node's protocol version, below 17 of which a set is not ordered (decision 8).
		Observes: []string{"volume.backup", "store.backup", "volume.asked", "node.session"},
		Writes:   []string{"volume_backup", "diagnosis"},
		Due: []DeclDue{
			{Kind: "volume_backup", Field: "due_ms", Form: "field", Clock: "wall"},
			{Kind: "backup_target", Field: FieldState, Form: "field", Clock: "wall"}},
		Diagnoses: []string{"R0307", "R0308", "R0901"},
		Budget:    DefaultBudget, RefillMs: DefaultRefillMs}
}

// CheckSeedDeclarations checks the seed's declarations against the seed's kinds: every name
// exists, no cycle, one declaration per controller, and every field of a declared kind that a
// declaration reads is in ReleaseReads, so a person's change to it is refused.
func CheckSeedDeclarations() error {
	defs := map[string]KindRev{}
	for _, kr := range seedDefs() {
		defs[kr.Name] = kr
	}
	ds := SeedDeclarations()
	if rej := CheckDeclarations(ds, func(n string) (KindRev, bool) { kr, ok := defs[n]; return kr, ok }, ""); len(rej) > 0 {
		return fmt.Errorf("the seed's controller declarations do not check: %v", rej)
	}
	if len(ds) != len(Controllers) {
		return fmt.Errorf("the seed has %d controllers and %d declarations", len(Controllers), len(ds))
	}
	listed := map[ReadField]bool{}
	for _, r := range ReleaseReads {
		listed[ReadField{r.Kind, r.FieldName}] = true
	}
	for i, d := range ds {
		if d.Name != Controllers[i] {
			return fmt.Errorf("the seed's declaration %d is %s, and its controller %d is %s", i, d.Name, i, Controllers[i])
		}
		for _, r := range d.Reads {
			if r.Kind == AnyKind || r.Field == FieldState || r.Field == FieldAny || defs[r.Kind].Class != Declared {
				continue
			}
			if !listed[ReadField{r.Kind, r.Field}] && !listed[ReadField{r.Kind, ""}] {
				return fmt.Errorf("controller %s reads %s.%s, which kinds.ReleaseReads lacks", d.Name, r.Kind, r.Field)
			}
		}
	}
	return nil
}
