package view

import (
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Explanation is what explain returns (plans/stage2.md, "Explain"): the subject asked about,
// the changeset if there is one, and one story per target. It is data; the CLI prints it.
type Explanation struct {
	Subject   string          `json:"subject"` // "changeset 01a3..." | "object 01a4..."
	Changeset *ChangesetFacts `json:"changeset,omitempty"`
	Targets   []Story         `json:"targets"`
}

// ChangesetFacts are the changeset's own record.
type ChangesetFacts struct {
	ID        string `json:"id"`
	Tenant    string `json:"tenant"`
	Writer    string `json:"writer"`
	Agent     string `json:"agent,omitempty"`
	RequestID string `json:"request_id,omitempty"`
	Approval  string `json:"approval,omitempty"`
	Changes   int    `json:"changes"`
	Index     string `json:"index"`
}

// Story is what happened to one target: the object now, the revision the changeset applied,
// its outcome, the decisions about that revision, what its executions reported, what evidence
// is missing, and its diagnoses. Every line names its source: a log index, or a node, session
// and report.
type Story struct {
	Object    ObjectFacts    `json:"object"`
	NameNow   string         `json:"name_now,omitempty"` // the identity the name resolves to now, if another
	Applied   string         `json:"applied,omitempty"`  // "rev 1.1 at index 1.12"
	Outcome   string         `json:"outcome,omitempty"`  // "superseded by <changeset>"
	Decisions []DecisionFact `json:"decisions"`
	Ran       []string       `json:"ran"`
	Late      []string       `json:"late,omitempty"`
	Missing   []string       `json:"missing"`
	Diagnosis []string       `json:"diagnosis,omitempty"`
	// Declared holds, for each line of Diagnosis at the same place, the source position kept
	// on the revision that diagnosis is about, as "path:line", or "" for none (slice 3 of
	// plans/stage5.md). It is a list beside Diagnosis so that Diagnosis keeps its form.
	Declared []string `json:"declared,omitempty"`
	// HeldBy says, for a retiring object, what holds it now: each referrer, by identity and
	// state, and each decision that belongs to it and still holds something. Empty once
	// nothing holds it: its tombstone is next.
	HeldBy []string `json:"held_by,omitempty"`
	// Secrets says, for a workload, each secret it uses by name: the version it runs, and a
	// newer version that waits for `secret roll` or that a hold keeps it from. Names and
	// version numbers only: an explanation never holds a value (plans/two-tenants.md, R1.5).
	Secrets []string `json:"secrets,omitempty"`
	// Controllers says, for an object explained by itself, why each controller that acts on
	// its kind has or has not acted (slice 3 of plans/controllers.md).
	Controllers *ControllerSection `json:"controllers,omitempty"`
}

// ControllerSection is explain's "controllers" section for one object: each controller that
// acts on the object's kind, in the derived order, with its last decision from the store, its
// function evaluated at the read point and not applied, and what this run's memory holds.
type ControllerSection struct {
	// The read point: the log index the section was read and evaluated at, and that index's
	// commit time. RunningMs is the cluster's running clock then, which due times are on.
	ReadIndex string `json:"read_index"`
	ReadTime  string `json:"read_time"`
	RunningMs int64  `json:"running_ms"`
	// AtRest: nothing is pending or running for the object, no invocation has failed, and
	// every controller has nothing to do or waits for a due time. Quiescent is the first of
	// those alone (ADR 0030), and comes from this run's memory.
	AtRest    bool   `json:"at_rest"`
	Quiescent bool   `json:"quiescent"`
	Summary   string `json:"summary"`
	// Runtime holds what this run's memory says that concerns no one controller: a change
	// feed that stands still, an audit scan that ended without a verdict.
	Runtime     []string           `json:"runtime,omitempty"`
	Controllers []ControllerAnswer `json:"controllers"`
	// Error is set, and nothing else, when the section could not be computed: the read's
	// budget ran out, or a read failed. The rest of the explanation was read before it.
	Error string `json:"error,omitempty"`
}

// ControllerAnswer is one controller's part of the section.
type ControllerAnswer struct {
	Controller string `json:"controller"`
	Place      int    `json:"place"` // in the derived order; 1 runs first
	// From the store: its last decision about the object, and that decision's cause.
	Last      *DecisionFact `json:"last,omitempty"`
	LastCause string        `json:"last_cause,omitempty"`
	// Evaluated now: decide | nothing | waiting | held | failed, and the lines that say what
	// it would decide, why it has nothing to do, what it waits on, until when, and what ends
	// the wait, or what holds its decision and until when.
	Answer string   `json:"answer"`
	Now    []string `json:"now"`
	// From this run's memory: a pending or running invocation, the last one, a failed one
	// with its error, the due time registered. Empty after a restart until the start's
	// invocations have run.
	Memory []string `json:"memory,omitempty"`
}

// Cause is a decision's cause in words, as `decisions --cause` and explain print it: what
// invoked the controller, the index it read at and its declaration's revision. "" for a
// decision that recorded none.
func Cause(v store.View, d store.DecisionRecord) string { return CauseIn(v, d, nil) }

// CauseIn is Cause for a reader that may not read every tenant: a change to an object of a
// tenant may refuses is named "an object this token may not read", with its index and without
// its identity (plans/two-tenants.md, slice R1, its fallback). A nil may reads every tenant.
func CauseIn(v store.View, d store.DecisionRecord, may func(tenant ident.ID) bool) string {
	if d.Trigger == nil {
		return ""
	}
	t := *d.Trigger
	what := t.String()
	if t.Kind == entry.TriggerChange && may != nil {
		if tn, _, err := v.Owner(t.Row); err != nil || !may(tn) {
			return fmt.Sprintf("a change at %s to an object this token may not read; read at %s; declaration revision %s", t.Index, d.ReadAt, d.DeclRev)
		}
	}
	if t.Kind == entry.TriggerChange {
		what = fmt.Sprintf("a change at %s to %s", t.Index, t.Row)
		if o, err := v.ObjectByID(t.Row); err == nil {
			if kr, err := v.KindRev(o.KindRev); err == nil {
				what = fmt.Sprintf("a change at %s to %s %s (%s)", t.Index, kr.Name, o.Name, t.Row)
			}
		}
	}
	return fmt.Sprintf("%s; read at %s; declaration revision %s", what, d.ReadAt, d.DeclRev)
}

type ObjectFacts struct {
	Kind  string `json:"kind"`
	Name  string `json:"name"`
	ID    string `json:"id"`
	State string `json:"state"` // live | retiring | retired
	Rev   string `json:"rev"`
}

// DecisionFact is one decision about the target, as `decisions` prints it.
type DecisionFact struct {
	Index      string              `json:"index"`
	Controller string              `json:"controller"`
	Reason     string              `json:"reason"`
	Rows       []store.DecisionRow `json:"rows"`
}

func (d DecisionFact) String() string {
	rows := make([]string, 0, len(d.Rows))
	for _, r := range d.Rows {
		s := string(r.Op) + " " + r.Kind + " " + r.Name
		if r.Note != "" {
			s += " " + r.Note
		}
		rows = append(rows, s)
	}
	return fmt.Sprintf("%s %s: %s [%s]", d.Index, d.Controller, d.Reason, strings.Join(rows, ", "))
}

// Explainer holds what explain reads besides the one view it is given: the evidence, and when
// this control plane started (reports from before it are not kept). Each object's history is
// read through that view, never a second read.
type Explainer struct {
	Live    Live
	Started time.Time
	// StartIndex is the log index when this control plane started. A generation placed at or
	// before it may have had reports this run never saw.
	StartIndex rev.Index
	// Holds lists what holds a retiring object, as lines (admission.Holds: the rule is
	// admission's, and this package does not import it).
	Holds func(v store.View, id ident.ID) ([]string, error)
	// Controllers gives the controllers section for one object, read through the same view
	// (controllers.Explain: this package does not import the runtime). Nil gives none.
	Controllers func(v store.View, id ident.ID) (*ControllerSection, error)
}

// ByChangeset explains a changeset: one story per outcome's target.
func (e Explainer) ByChangeset(v store.View, k Kinds, cs ident.ID) (Explanation, error) {
	rec, ok, err := v.Changeset(cs)
	if err != nil {
		return Explanation{}, err
	}
	if !ok {
		return Explanation{}, fmt.Errorf("changeset %s: %w", cs, store.ErrNotFound)
	}
	ex := Explanation{Subject: "changeset " + cs.String(), Changeset: &ChangesetFacts{ID: cs.String(), Writer: v.ActorName(rec.Writer),
		Agent: AgentName(v, rec.Agent), Changes: rec.Changes, Index: rec.Index.String()}}
	if t, err := v.TenantByID(rec.Tenant); err == nil {
		ex.Changeset.Tenant = t.Path
	}
	if !rec.RequestID.IsZero() {
		ex.Changeset.RequestID = rec.RequestID.String()
	}
	if !rec.Approval.IsZero() {
		ex.Changeset.Approval = rec.Approval.String()
	}
	outs, err := v.Outcomes(cs)
	if err != nil {
		return ex, err
	}
	for _, o := range outs {
		s, err := e.story(v, k, ID(k.Outcome, o, "target"), cs, &o)
		if err != nil {
			return ex, err
		}
		ex.Targets = append(ex.Targets, s)
	}
	return ex, nil
}

// ByRequest explains the changeset a request committed.
func (e Explainer) ByRequest(v store.View, k Kinds, actor string, req ident.ID) (Explanation, error) {
	id, err := ActorByName(v, actor)
	if err != nil {
		return Explanation{}, err
	}
	r, ok, err := v.Request(id, req)
	if err != nil {
		return Explanation{}, err
	}
	if !ok || r.Changeset.IsZero() {
		return Explanation{}, fmt.Errorf("request %s by %s committed no changeset: %w", req, actor, store.ErrNotFound)
	}
	ex, err := e.ByChangeset(v, k, r.Changeset)
	ex.Subject = fmt.Sprintf("request %s by %s, changeset %s", req, actor, r.Changeset)
	return ex, err
}

// ByObject explains one object across all its revisions.
func (e Explainer) ByObject(v store.View, k Kinds, id ident.ID) (Explanation, error) {
	s, err := e.story(v, k, id, ident.ID{}, nil)
	if err != nil {
		return Explanation{}, err
	}
	if e.Controllers != nil {
		// A section that cannot be computed says so in its own lines: what explain read
		// before it stands.
		if s.Controllers, err = e.Controllers(v, id); err != nil {
			s.Controllers = &ControllerSection{Error: err.Error(), Controllers: []ControllerAnswer{}}
		}
	}
	return Explanation{Subject: "object " + id.String(), Targets: []Story{s}}, nil
}

// story tells what happened to target. With a changeset, it covers the revision the
// changeset wrote, up to the next changeset that wrote the target.
func (e Explainer) story(v store.View, k Kinds, target, cs ident.ID, out *store.Object) (Story, error) {
	st := Story{Decisions: []DecisionFact{}, Ran: []string{}, Missing: []string{}}
	o, err := v.ObjectByID(target)
	if err != nil {
		return st, err
	}
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return st, err
	}
	st.Object = ObjectFacts{Kind: kr.Name, Name: o.Name, ID: o.ID.String(), State: o.State.String(), Rev: o.Rev.String()}
	if o.State != store.Live {
		if now, err := v.Object(o.Tenant, o.Kind, o.Name); err == nil && now.ID != o.ID {
			st.NameNow = now.ID.String()
		}
	}
	if o.State == store.Retiring && e.Holds != nil {
		if st.HeldBy, err = e.Holds(v, o.ID); err != nil {
			return st, err
		}
	}
	// The range of the log this story covers.
	var from, until rev.Index
	appliedRev := ""
	var hist []store.Object // read once, for a changeset's range or a diagnosis's position
	if !cs.IsZero() {
		if hist, err = v.History(target); err != nil {
			return st, err
		}
		for i, h := range hist {
			if h.Changeset != cs {
				continue
			}
			st.Applied = fmt.Sprintf("rev %s at index %s", h.Rev, h.Index)
			appliedRev = h.Rev.String()
			from = h.Index
			for _, n := range hist[i+1:] {
				if !n.Changeset.IsZero() && n.Changeset != cs {
					until = n.Index
					break
				}
			}
			break
		}
	}
	var outEv map[string]string // the outcome decision's evidence: the report that converged it
	if out != nil {
		switch state := Str(k.Outcome, *out, "state"); state {
		case "superseded":
			st.Outcome = "superseded by " + Str(k.Outcome, *out, "superseded_by")
		case "progressing":
			st.Outcome = "progressing"
		default:
			st.Outcome = fmt.Sprintf("%s at %s", state, out.Index)
			if r := Str(k.Outcome, *out, "reason"); r != "" {
				st.Outcome += ": " + r
			}
			ev := map[string]string{}
			JSON(k.Outcome, *out, "evidence", &ev)
			if ev["generation"] != "" {
				outEv = ev
				st.Outcome += fmt.Sprintf(": generation %s on %s, session %s, report %s, ready for %s ms",
					ev["generation"], ev["node"], ev["session"], ev["seq"], ev["ready_for_ms"])
			}
		}
	}
	recs, err := v.Decisions(from, store.DecisionFilter{Target: target}, 0)
	if err != nil {
		return st, err
	}
	gens := map[int64]placed{} // the generations placed in range
	for _, r := range recs {
		if !until.IsZero() && r.Index.Compare(until) >= 0 {
			break
		}
		st.Decisions = append(st.Decisions, DecisionFact{Index: r.Index.String(), Controller: v.ActorName(r.Controller), Reason: r.Reason, Rows: r.Rows})
	}
	if kr.Name == "workload" {
		if st.Secrets, err = secretLines(v, k, kr, o); err != nil {
			return st, err
		}
		e.ran(v, k, target, &st, gens, from, until, outEv)
		ds, err := Diagnoses(v, k, target)
		if err != nil {
			return st, err
		}
		for _, d := range ds {
			if appliedRev != "" && Str(k.Diagnosis, d, "target_rev") != appliedRev {
				continue
			}
			code := Str(k.Diagnosis, d, "code")
			line := "error[" + code + "]"
			if decl, ok := k.Workload.Diagnosis(code); ok {
				line = diag.Render(decl, Facts(k, d)).Line()
			}
			state := Str(k.Diagnosis, d, "state")
			if state == "ended" {
				state = "ended " + Str(k.Diagnosis, d, "end_reason")
			}
			st.Diagnosis = append(st.Diagnosis, fmt.Sprintf("%s (%s, at %s)", line, state, d.Index))
			rv := Str(k.Diagnosis, d, "target_rev")
			if hist == nil && rv != o.Rev.String() {
				if hist, err = v.History(target); err != nil {
					return st, err
				}
			}
			at, err := declaredAt(v, o, rv, hist)
			if err != nil {
				return st, err
			}
			st.Declared = append(st.Declared, at)
		}
		if !slices.ContainsFunc(st.Declared, func(s string) bool { return s != "" }) {
			st.Declared = nil
		}
	}
	return st, nil
}

// ran tells, per generation placed for the target, what the counted evidence and the late
// reports say. The evidence is in memory: it covers this control plane's run only. Where the
// outcome's decision recorded the report that converged it, that record stands in for the
// report, so the story never calls a report missing that a decision names.
func (e Explainer) ran(v store.View, k Kinds, target ident.ID, st *Story, gens map[int64]placed, from, until rev.Index, outEv map[string]string) {
	inst, has, err := InstanceOf(v, k, target)
	if err != nil || !has {
		st.Missing = append(st.Missing, "no instance was placed")
		return
	}
	ps, _ := v.Belonging(target, k.Placement.Kind)
	slices.SortFunc(ps, func(a, b store.Object) int { return a.Index.Compare(b.Index) })
	for _, p := range ps {
		if !from.IsZero() && p.Index.Compare(from) < 0 || !until.IsZero() && p.Index.Compare(until) >= 0 {
			continue
		}
		gens[Int(k.Placement, p, "generation")] = placed{Str(k.Placement, p, "node"), p.Index}
	}
	ev := e.Live.Evidence
	if ev == nil {
		return
	}
	keys := make([]int64, 0, len(gens))
	for g := range gens {
		keys = append(keys, g)
	}
	slices.Sort(keys)
	late := ev.Late(inst.ID)
	var earlier []string
	for _, g := range keys {
		node := gens[g].node
		counted := false
		if end, ok := ev.Ended(inst.ID, g); ok {
			counted = true
			what := "lost: missing from the node's inventory"
			if end.Restarted {
				what = "lost: node restarted"
			}
			if !end.Lost {
				what = "ended, " + end.Exec.State
				if x := end.Exec.Exit; x != nil {
					what += fmt.Sprintf(" with code %d after %s", x.Code, diag.Seconds(x.RanMs))
				}
			}
			st.Ran = append(st.Ran, fmt.Sprintf("generation %d on %s: %s (session %s, report %d)", g, node, what, end.Session, end.Seq))
		}
		if h := ev.Health(inst.ID, g); h.Node != "" {
			counted = true
			st.Ran = append(st.Ran, fmt.Sprintf("generation %d on %s: last counted report: %s", g, node, nowLine(h)))
		}
		for _, l := range late {
			if l.Generation != g {
				continue
			}
			st.Ran = append(st.Ran, fmt.Sprintf("generation %d on %s: late report (session %s, report %d, %s, at %s) counted for nothing (%s: %s)",
				g, l.Node, l.Session, l.Seq, l.State, l.At.Format("15:04:05.000"), l.Code, lateWhy(l.Code)))
		}
		if !counted && outEv["generation"] == strconv.FormatInt(g, 10) {
			counted = true
			st.Ran = append(st.Ran, fmt.Sprintf("generation %d on %s: ready for %s ms (session %s, report %s), as the outcome's decision records it",
				g, outEv["node"], outEv["ready_for_ms"], outEv["session"], outEv["seq"]))
		}
		before := !e.StartIndex.IsZero() && gens[g].at.Compare(e.StartIndex) <= 0
		switch {
		case before && counted:
			earlier = append(earlier, fmt.Sprintf("generation %d on %s", g, node))
		case before:
			earlier = append(earlier, fmt.Sprintf("generation %d on %s (none counted since)", g, node))
		case !counted:
			st.Missing = append(st.Missing, fmt.Sprintf("no counted report about generation %d on %s", g, node))
		}
	}
	if len(earlier) > 0 {
		st.Missing = append(st.Missing, fmt.Sprintf("reports from before this control plane started at %s (index %s) are not kept: %s",
			e.Started.Format("15:04:05.000"), e.StartIndex, strings.Join(earlier, ", ")))
	}
}

type placed struct {
	node string
	at   rev.Index
}

// secretLines are a workload's Story.Secrets: for each secret it uses, the version the store
// recorded for it and the secret's newest, read from the secret object in the workload's own
// tenant (a reference resolves nowhere else). A secret that is gone says so.
func secretLines(v store.View, k Kinds, kr kinds.KindRev, w store.Object) ([]string, error) {
	refs, rec := FSecretRefs(kr, w)
	var out []string
	seen := map[string]bool{}
	for _, ref := range refs {
		if seen[ref.Secret] {
			continue
		}
		seen[ref.Secret] = true
		runs := rec[ref.Secret]
		so, err := v.Object(w.Tenant, k.Secret.Kind, ref.Secret)
		if errors.Is(err, store.ErrNotFound) {
			out = append(out, fmt.Sprintf("secret %s: runs version %d; the secret is gone", ref.Secret, runs))
			continue
		}
		if err != nil {
			return nil, err
		}
		skr, err := v.KindRev(so.KindRev)
		if err != nil {
			return nil, err
		}
		latest, _ := SecretVersions(skr, so)
		switch {
		case ref.Version > 0 && latest > runs:
			out = append(out, fmt.Sprintf("secret %s: held at version %d by its reference; version %d is newer", ref.Secret, runs, latest))
		case latest > runs:
			out = append(out, fmt.Sprintf("secret %s: runs version %d; version %d is staged and waits for `nextgen secret roll %s` to move it", ref.Secret, runs, latest, ref.Secret))
		default:
			out = append(out, fmt.Sprintf("secret %s: runs version %d, its newest", ref.Secret, runs))
		}
	}
	return out, nil
}

func lateWhy(code string) string {
	switch code {
	case "E0103":
		return "it names a generation that is not the instance's current one"
	case "E0104":
		return "not fresh, so it does not judge current state"
	case "E0105":
		return "the workload was retiring; a report counts only toward stopping"
	}
	return "refused"
}
