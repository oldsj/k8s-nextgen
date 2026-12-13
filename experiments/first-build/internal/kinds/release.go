package kinds

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// The release compiler (plans/stage3.md, slice 1). A release opening a store an older release
// made compares what it needs with what the store holds, in one direction (decision 3): each
// of its seed kinds, and each field of those, must be in the store in a compatible shape, or is
// added. Kinds the store holds beyond the seed stay as they are. Its seed kinds are compiled
// against the stored revisions, so a field keeps its stored identity by name and a new field
// takes the stored next identity (decision 4). Decision 5 lists what is compatible; anything
// else is refused with a code.

// Refusal codes of a release's plan, after CheckKind's.
const (
	CodeStoreNewer    = "P0506" // the store's cluster version is above this release
	CodeSameRelease   = "P0507" // the store is at this release's version, and its seed kinds differ
	CodeFieldType     = "P0508" // a field's type changed
	CodeFieldRemoved  = "P0509" // a field removed
	CodeFieldRequired = "P0510" // a new field that is required, so it has no default
	CodeNarrowed      = "P0511" // a constraint narrowed, or a field made required
	CodeKindShape     = "P0512" // a kind's class, converges or copies changed
	CodeKindRemoved   = "P0513" // a kind the release made is missing from its seed
	CodeDiagnosisGone = "P0514" // a diagnosis code removed, or its facts changed
	CodeKindTaken     = "P0515" // a new seed kind's name is a kind someone else declared
	CodeNotCompatible = "P0516" // any other change: not on decision 5's list of compatible changes
	CodeNotApplied    = "P0517" // the finalize entry the plan builds fails the applier's own checks
)

// StoredKind is one kind the store holds in the root tenant, as the release compiler reads it.
type StoredKind struct {
	Rev       KindRev // its current revision
	ByRelease bool    // the release's actor wrote its kind object, last or before a person changed it
	// ReleaseFields are the fields of the revision the release last wrote, when a person has
	// changed the kind since (slice 3): a field the release never wrote is the person's, and
	// is kept. Nil when the release wrote the kind last.
	ReleaseFields []FieldID
}

// PlanLine is one change in a release's plan.
type PlanLine struct {
	Text string
	Code string // the refusal code, or "" for a compatible change
}

// Step is one kind's part of a release's plan.
type Step struct {
	Name string
	// From is the stored revision, nil for a new kind. To is the revision the finalize entry
	// writes: for a new kind without identities; for a changed kind with From's kind, name and
	// tenant, N one above From's and Extends set to From, and no identity of its own yet.
	From  *KindRev
	To    KindRev
	Lines []PlanLine
}

// New says whether the step adds a kind.
func (s Step) New() bool { return s.From == nil }

// ReleasePlan is the release compiler's answer: one step per kind that changes or is refused,
// in the seed's order, then the kinds the seed no longer has.
type ReleasePlan struct {
	Steps []Step
}

// Refused lists the refused changes.
func (p ReleasePlan) Refused() []PlanLine {
	var out []PlanLine
	for _, s := range p.Steps {
		for _, l := range s.Lines {
			if l.Code != "" {
				out = append(out, l)
			}
		}
	}
	return out
}

// SeedNames lists the seed's kinds, the kind that describes kinds first.
func SeedNames() []string {
	out := []string{"kind"}
	for _, k := range seedKinds {
		out = append(out, k.name)
	}
	return out
}

// PlanRelease compares this release's seed with the kinds the store's root tenant holds,
// stored by name. taken names, for each seed kind the root does not hold, the tenants below
// it that hold a kind of that name.
func PlanRelease(stored map[string]StoredKind, taken map[string][]string) ReleasePlan {
	var p ReleasePlan
	defs := seedDefs()
	inSeed := map[string]bool{}
	for i, want := range defs {
		inSeed[want.Name] = true
		have, ok := stored[want.Name]
		if !ok {
			st := Step{Name: want.Name, To: want}
			if ts := taken[want.Name]; len(ts) > 0 {
				st.Lines = append(st.Lines, PlanLine{Code: CodeKindTaken,
					Text: fmt.Sprintf("+ kind %s: tenant %s holds a kind of that name", want.Name, strings.Join(ts, ", "))})
			} else {
				st.Lines = append(st.Lines, PlanLine{Text: fmt.Sprintf("+ kind %s: %s, %d fields", want.Name, want.Class, len(want.Fields))})
			}
			p.Steps = append(p.Steps, st)
			continue
		}
		from := have.Rev
		head := fmt.Sprintf("~ kind %s revision %d -> %d", want.Name, from.N, from.N+1)
		if !have.ByRelease {
			p.Steps = append(p.Steps, Step{Name: want.Name, From: &from, Lines: []PlanLine{{Code: CodeKindTaken,
				Text: fmt.Sprintf("~ kind %s: the root tenant declares it, not the release", want.Name)}}})
			continue
		}
		var to KindRev
		var lines []PlanLine
		if want.Name == "kind" {
			to, lines = kindKindAgainst(from)
		} else {
			var rej []Rejection
			to, rej = compile(json.RawMessage(seedKinds[i-1].def), &from, true)
			for _, r := range rej {
				lines = append(lines, PlanLine{Code: r.Code, Text: fmt.Sprintf("    %s: %s", r.Field, r.Message)})
			}
			// A field a person added to the kind after the release wrote it stays as it is.
			if have.ReleaseFields != nil && len(rej) == 0 {
				for _, f := range from.Fields {
					if _, ok := to.Field(f.ID); !ok && !slices.Contains(have.ReleaseFields, f.ID) {
						to.Fields = append(to.Fields, f)
					}
				}
				to.Migration = from.Migration
			}
		}
		if len(lines) == 0 {
			lines = classify(from, to)
		}
		if len(lines) == 0 {
			continue
		}
		to.ID, to.N, to.Extends = ident.ID{}, from.N+1, from.ID
		p.Steps = append(p.Steps, Step{Name: want.Name, From: &from, To: to,
			Lines: append([]PlanLine{{Text: head}}, lines...)})
	}
	var gone []string
	for name, sk := range stored {
		if !inSeed[name] && sk.ByRelease {
			gone = append(gone, name)
		}
	}
	sort.Strings(gone)
	for _, name := range gone {
		from := stored[name].Rev
		p.Steps = append(p.Steps, Step{Name: name, From: &from, Lines: []PlanLine{{Code: CodeKindRemoved,
			Text: fmt.Sprintf("- kind %s: the release made it and its seed no longer has it; a release does not remove a kind in this build", name)}}})
	}
	return p
}

// kindKindAgainst is the kind that describes kinds, as this release compiles it, at the
// stored revision's identities. CheckKind refuses it, so it is compared field by field: its
// identities are constants the code reads, and must be the stored ones.
func kindKindAgainst(stored KindRev) (KindRev, []PlanLine) {
	want := kindKind()
	var bad []PlanLine
	for _, f := range want.Fields {
		if sf, ok := stored.FieldByName(f.Name); ok && sf.ID != f.ID {
			bad = append(bad, PlanLine{Code: CodeNotCompatible,
				Text: fmt.Sprintf("    %s (field %d): this release reads it as field %d", f.Name, sf.ID, f.ID)})
		} else if sf, ok := stored.Field(f.ID); ok && sf.Name != f.Name {
			bad = append(bad, PlanLine{Code: CodeNotCompatible,
				Text: fmt.Sprintf("    %s (field %d): this release reads that field as %s", sf.Name, sf.ID, f.Name)})
		}
	}
	want.ID, want.Kind, want.Name, want.Tenant, want.N = stored.ID, stored.Kind, stored.Name, stored.Tenant, stored.N
	want.NextField = max(want.NextField, stored.NextField)
	return want, bad
}

// classify lists the changes from a stored revision to the release's, compiled against it,
// each compatible or refused under decision 5. None means the release needs nothing.
func classify(from, to KindRev) []PlanLine {
	var out []PlanLine
	ok := func(format string, a ...any) {
		out = append(out, PlanLine{Text: "    " + fmt.Sprintf(format, a...)})
	}
	refuse := func(code, format string, a ...any) {
		out = append(out, PlanLine{Code: code, Text: "    " + fmt.Sprintf(format, a...)})
	}
	if from.Class != to.Class {
		refuse(CodeKindShape, "class changes from %s to %s", from.Class, to.Class)
	}
	if from.Converges != to.Converges {
		refuse(CodeKindShape, "converges changes from %s to %s", from.Converges, to.Converges)
	}
	if !slices.Equal(from.Copies, to.Copies) {
		refuse(CodeKindShape, "copies change from %v to %v", from.Copies, to.Copies)
	}
	for _, f := range from.Fields {
		t, has := to.Field(f.ID)
		if !has {
			refuse(CodeFieldRemoved, "- %s (field %d): a release does not remove a field in this build", f.Name, f.ID)
			continue
		}
		for _, l := range fieldChanges(f, t) {
			out = append(out, PlanLine{Text: "    " + l.Text, Code: l.Code})
		}
	}
	for _, t := range to.Fields {
		if _, has := from.Field(t.ID); has {
			continue
		}
		if t.Required {
			refuse(CodeFieldRequired, "+ %s (field %d): %s, required: a required field has no default, so objects made before it would have no value", t.Name, t.ID, shortType(t.Type))
			continue
		}
		d := "no default"
		if t.Default != nil {
			d = "default " + string(Display(t, *t.Default))
		}
		ok("+ %s (field %d): %s, %s", t.Name, t.ID, shortType(t.Type), d)
		if t.Indexed {
			ok("+ index on %s (field %d)", t.Name, t.ID)
		}
	}
	for _, d := range from.Diagnoses {
		nd, has := to.Diagnosis(d.Code)
		switch {
		case !has:
			refuse(CodeDiagnosisGone, "- diagnosis %s: a release does not remove a diagnosis code", d.Code)
		case !sameJSON(d.Facts, nd.Facts):
			refuse(CodeDiagnosisGone, "~ diagnosis %s: its facts change; a stored diagnosis keeps the facts it was written with", d.Code)
		case !sameJSON(d, nd):
			ok("~ diagnosis %s: reworded", d.Code)
		}
	}
	for _, nd := range to.Diagnoses {
		if _, has := from.Diagnosis(nd.Code); !has {
			ok("+ diagnosis %s", nd.Code)
		}
	}
	return out
}

// fieldChanges compares one field that both revisions hold.
func fieldChanges(f, t Field) []PlanLine {
	var out []PlanLine
	name := fmt.Sprintf("%s (field %d)", f.Name, f.ID)
	if sameField(f, t) {
		return nil
	}
	if added, refused, ok := subFieldsAdded(name, f.Type, t.Type); ok {
		if len(refused) > 0 {
			return refused
		}
		for _, s := range added {
			out = append(out, PlanLine{Text: fmt.Sprintf("+ sub-field %s (field %d) of %s: %s, not required, no default", s.Name, s.ID, name, shortType(s.Type))})
		}
		// The rest of the field is compared as if its records had held the new sub-fields all
		// along: anything else that changes is judged by the rules below.
		rest := f
		elem := *f.Type.Elem
		elem.Fields = t.Type.Elem.Fields
		rest.Type.Elem = &elem
		return append(out, fieldChanges(rest, t)...)
	}
	if !sameKind(f.Type, t.Type) {
		if subs := subFieldTypeChanges(name, f.Type, t.Type); len(subs) > 0 {
			return subs
		}
		return []PlanLine{{Code: CodeFieldType, Text: fmt.Sprintf("~ %s: its type changes from %s to %s", name, shortType(f.Type), shortType(t.Type))}}
	}
	if IsRecordList(f.Type) && !sameJSON(f.Type.Elem.Fields, t.Type.Elem.Fields) {
		return []PlanLine{{Code: CodeNotCompatible, Text: fmt.Sprintf("~ %s: its records' sub-fields change; not brought forward in this build", name)}}
	}
	if w, n := widening(f.Type, t.Type); n != "" {
		out = append(out, PlanLine{Code: CodeNarrowed, Text: fmt.Sprintf("~ %s: narrowed (%s)", name, n)})
	} else if w != "" {
		out = append(out, PlanLine{Text: fmt.Sprintf("~ %s: widened (%s)", name, w)})
	}
	switch {
	case !f.Required && t.Required:
		out = append(out, PlanLine{Code: CodeNarrowed, Text: fmt.Sprintf("~ %s: becomes required", name)})
	case f.Required && !t.Required:
		out = append(out, PlanLine{Text: fmt.Sprintf("~ %s: widened (no longer required)", name)})
	}
	if !sameJSON(f.Default, t.Default) && !(f.Required && !t.Required) {
		if l, ok := defaultChanges(name, f, t); ok {
			out = append(out, l)
		} else {
			out = append(out, PlanLine{Code: CodeNotCompatible, Text: fmt.Sprintf("~ %s: its default changes; not brought forward in this build", name)})
		}
	}
	if f.Effect != t.Effect {
		out = append(out, PlanLine{Code: CodeNotCompatible, Text: fmt.Sprintf("~ %s: its effect changes from %s to %s; not brought forward in this build", name, f.Effect, t.Effect)})
	}
	switch {
	case !f.Indexed && t.Indexed:
		out = append(out, PlanLine{Text: fmt.Sprintf("+ index on %s", name)})
	case f.Indexed && !t.Indexed:
		out = append(out, PlanLine{Text: fmt.Sprintf("- index on %s", name)})
	}
	if len(out) == 0 {
		out = append(out, PlanLine{Code: CodeNotCompatible, Text: fmt.Sprintf("~ %s: changes in a way this build does not bring forward", name)})
	}
	return out
}

// defaultChanges is release 13's compatible change to a field's default (plans/release-13.md,
// decision 15): a field that is required in neither revision, with a default in both, takes a
// new default. ok says the change has that form. A default added where there was none, or
// taken away, is not this change, and stays refused (P0516).
//
// It is sound because of where a default is used. Admission fills a field's default when an
// object is written (Validate), and the applier writes every field of an insert (the store's
// insertComplete), so a stored row holds a value of its own and never reads the kind's
// default. A column keeps the SQL default it was added with (the store's extendTable adds
// columns only for new fields), so a row from before the field was added reads what it read.
// Every stored object therefore keeps its value; an object written from then on without the
// field takes the new default, and its plan marks the field as defaulted.
func defaultChanges(name string, f, t Field) (PlanLine, bool) {
	if f.Required || t.Required || f.Default == nil || t.Default == nil {
		return PlanLine{}, false
	}
	return PlanLine{Text: fmt.Sprintf("~ %s: its default changes from %s to %s; objects keep their values",
		name, defaultWords(f), defaultWords(t))}, true
}

// defaultWords is a field's default as a person writes it: a duration in the largest whole
// unit of h, m and s, else in ms; any other value as Display gives it.
func defaultWords(f Field) string {
	v := *f.Default
	if f.Type.Base == "quantity" && f.Type.Unit == "duration" && v.Int != nil {
		ms := *v.Int
		switch {
		case ms > 0 && ms%3_600_000 == 0:
			return fmt.Sprintf("%dh", ms/3_600_000)
		case ms > 0 && ms%60_000 == 0:
			return fmt.Sprintf("%dm", ms/60_000)
		case ms > 0 && ms%1000 == 0:
			return fmt.Sprintf("%ds", ms/1000)
		}
		return fmt.Sprintf("%dms", ms)
	}
	return string(Display(f, v))
}

// subFieldsAdded is release 11's compatible change to a list of records (plans/release-11.md,
// decision 11): the records gain sub-fields. ok says the change has that form: both are lists of
// records, the new list holds more sub-fields, and the stored ones come first, each the same by
// identity, name, type, required and default. added are the new sub-fields; refused names each
// that is required or has a default, which the release does not bring forward.
//
// It is sound because of how a record is stored and read. A stored record is one JSON object
// keyed by sub-field identity (RecordsByID), in the field's one column, whose type does not
// change, so the store's extending revision is accepted (store.extendTable) and no row is
// rewritten. A record written before holds no key for a new sub-field, and an absent sub-field
// holds nothing, so the record reads as it did: by identity, by name and through a reference
// (none is set). A new sub-field's identity is the stored revision's next one, and the
// compiler never gives an identity a field or sub-field has held (compile). What it does not
// allow is why the two conditions hold: a required sub-field would be absent from every older
// record, and a sub-field's default is filled only when a record is written (record), so an
// older record would read none where a newer one reads the default.
func subFieldsAdded(name string, f, t Type) (added []SubField, refused []PlanLine, ok bool) {
	if !IsRecordList(f) || !IsRecordList(t) || len(t.Elem.Fields) <= len(f.Elem.Fields) {
		return nil, nil, false
	}
	for i, s := range f.Elem.Fields {
		if !sameJSON(s, t.Elem.Fields[i]) {
			return nil, nil, false
		}
	}
	for _, s := range t.Elem.Fields[len(f.Elem.Fields):] {
		switch {
		case s.Required:
			refused = append(refused, PlanLine{Code: CodeFieldRequired, Text: fmt.Sprintf("+ sub-field %s (field %d) of %s: required: the records made before it would have no value", s.Name, s.ID, name)})
		case s.Default != nil:
			refused = append(refused, PlanLine{Code: CodeNotCompatible, Text: fmt.Sprintf("+ sub-field %s (field %d) of %s: has a default, which is filled only when a record is written, so the records made before it would read none; not brought forward in this build", s.Name, s.ID, name)})
		default:
			added = append(added, s)
		}
	}
	return added, refused, true
}

// subFieldTypeChanges names, for two lists of records whose sub-fields keep their identities
// and names, each sub-field whose type changes (release 3's references inside records, for
// one). Any other change to the records gives none, and the field's own line stands.
func subFieldTypeChanges(name string, f, t Type) []PlanLine {
	if !IsRecordList(f) || !IsRecordList(t) || len(f.Elem.Fields) != len(t.Elem.Fields) {
		return nil
	}
	var out []PlanLine
	for i := range f.Elem.Fields {
		x, y := f.Elem.Fields[i], t.Elem.Fields[i]
		if x.ID != y.ID || x.Name != y.Name {
			return nil
		}
		if !sameKind(x.Type, y.Type) {
			out = append(out, PlanLine{Code: CodeFieldType, Text: fmt.Sprintf("~ %s: its sub-field %s (field %d) changes type from %s to %s",
				name, x.Name, x.ID, shortType(x.Type), shortType(y.Type))})
		}
	}
	return out
}

// sameKind says whether two types store the same thing: the same base, unit and reference
// target, down through elements, and records with the same sub-fields by identity, name and
// type. Constraints may differ: widening compares them.
func sameKind(a, b Type) bool {
	if a.Base != b.Base || a.Unit != b.Unit || a.Ref != b.Ref || (a.Elem == nil) != (b.Elem == nil) || len(a.Fields) != len(b.Fields) {
		return false
	}
	for i := range a.Fields {
		x, y := a.Fields[i], b.Fields[i]
		if x.ID != y.ID || x.Name != y.Name || !sameKind(x.Type, y.Type) {
			return false
		}
	}
	return a.Elem == nil || sameKind(*a.Elem, *b.Elem)
}

// widening says how b's constraints differ from a's, for two types of the same kind: what
// widens and what narrows, each as text, or "".
func widening(a, b Type) (wide, narrow string) {
	var w, n []string
	switch {
	case a.MaxLen == b.MaxLen:
	case b.MaxLen == 0 || (a.MaxLen != 0 && b.MaxLen > a.MaxLen):
		w = append(w, fmt.Sprintf("max_len %s -> %s", limit(a.MaxLen), limit(b.MaxLen)))
	default:
		n = append(n, fmt.Sprintf("max_len %s -> %s", limit(a.MaxLen), limit(b.MaxLen)))
	}
	bound := func(name string, x, y *int64, wider func(x, y int64) bool) {
		switch {
		case x == nil && y == nil, x != nil && y != nil && *x == *y:
		case y == nil || (x != nil && wider(*x, *y)):
			w = append(w, fmt.Sprintf("%s %s -> %s", name, ptrText(x), ptrText(y)))
		default:
			n = append(n, fmt.Sprintf("%s %s -> %s", name, ptrText(x), ptrText(y)))
		}
	}
	bound("min", a.Min, b.Min, func(x, y int64) bool { return y < x })
	bound("max", a.Max, b.Max, func(x, y int64) bool { return y > x })
	var gone, added []string
	for _, v := range a.Values {
		if !contains(b.Values, v) {
			gone = append(gone, v)
		}
	}
	for _, v := range b.Values {
		if !contains(a.Values, v) {
			added = append(added, v)
		}
	}
	if len(gone) > 0 {
		n = append(n, "values lose "+strings.Join(gone, ", "))
	}
	if len(added) > 0 {
		w = append(w, "values add "+strings.Join(added, ", "))
	}
	if a.Elem != nil && b.Elem != nil {
		ew, en := widening(*a.Elem, *b.Elem)
		if ew != "" {
			w = append(w, "elements: "+ew)
		}
		if en != "" {
			n = append(n, "elements: "+en)
		}
	}
	return strings.Join(w, "; "), strings.Join(n, "; ")
}

func limit(n int) string {
	if n == 0 {
		return "none"
	}
	return fmt.Sprint(n)
}

func ptrText(x *int64) string {
	if x == nil {
		return "none"
	}
	return fmt.Sprint(*x)
}

// shortType names a type in a plan line: "string", "list of string", "ref to workload".
func shortType(t Type) string {
	s := t.Base
	switch {
	case t.Base == "ref":
		s = "ref to " + t.Ref
	case t.Unit != "":
		s += " (" + t.Unit + ")"
	case t.Base == "record":
		var names []string
		for _, f := range t.Fields {
			names = append(names, f.Name)
		}
		s = "record {" + strings.Join(names, ", ") + "}"
	}
	if t.Elem != nil {
		s += " of " + shortType(*t.Elem)
	}
	return s
}

func sameJSON(a, b any) bool {
	ja, _ := json.Marshal(a)
	jb, _ := json.Marshal(b)
	return bytes.Equal(ja, jb)
}

// The seed's pin (decision 7). A seed change made without a release bump would give two
// builds of one release different seeds, and decision 6 would refuse the second build's store
// only when it is opened. SeedHash is over what the seed fixes without identities: the kinds
// as compiled, the controllers and the release's actor. `debug seed --check` compares it with
// this release's pin. Every seed change is a new release: raise release.Version, and add the
// new hash here.
var SeedPins = map[int]string{
	1: "sha256:83ed4516b3d4e55cbb449144eccb37dd0bd6480a6d4462165ea2e7e65443ceba",
	2: "sha256:3f99d6e00ec7158866c0bfdd02e39d7925e6b4415e6abbd36ea598747d5f7d5c", // the kind that describes kinds gains migration (slice 3)
	// A workload's mounts[].volume and secrets[].secret become references, placement's copies
	// follow (plans/typed-references.md, slice 2); R0303 stays, reworded, for a volume a
	// retiring workload may still have mounted, and R0304 is reworded; a route's gateway and a
	// tenant's gateway become references (slice 3); a seed kind node, written by enrolment, and
	// a gateway's node a reference to it (slice 4, the last rewrite of this pin, decision 13).
	3: "sha256:6d3591c4d151c7540139674ec968893065561d0b6e7eb0bbc231608aba0d8ea0",
	// The controller model (plans/controllers.md), rewritten at each of its slices. Slice 1:
	// the volume kind loses R0303, since a retiring workload keeps its references, and
	// volume_node gains state (fixed, aside, lost). Release 4 starts on a fresh store: the
	// removed diagnosis refuses a release 3 store at start (P0514). Slice 2: a seed kind
	// controller with one declaration per controller, which the hash now covers, and
	// instance gains due_ms. No store at release 4 exists outside tests, so slice 2 needs no
	// path from slice 1's seed: a store is made fresh. Slice 4: the diagnoses controller's
	// declaration reads a placement's workload_rev and the facts a placement copies, on the
	// placement and on the workload, so that it judges a report only for a revision that runs;
	// and the outcomes controller's reads a diagnosis's target_rev, so that an outcome copies
	// an open diagnosis only when it names the outcome's revision.
	4: "sha256:d627fb5f9f869821ec2bdcb421984aedf3a4f54ecd2eb8737928aadec8a550de",
	// Write budgets (plans/write-budgets.md, slice 2): the tenant kind gains write_budget and
	// decision_budget. Release 5 starts on a fresh store: a store at cluster version 4 is
	// refused at start (P0521), since a release 4 build from before usage was counted may
	// have written it without charging. The pin covers the controller declarations as slice 4
	// of the controller model left them at release 4.
	5: "sha256:c5ae1e052ec90f2652ef7769c3fec53cce37da010bfad3efc2abb8927c5eaec3",
	// The controller model, slice 5, first half: the secrets and sign-in controllers'
	// declarations are filled in and run on the runtime, and provider_metadata gains the
	// fields of a step record (attempt_rev, failures, last_error, due_ms, waiting_on).
	6: "sha256:0ee8a35926254fc005c1d6fd2935f6a1545ff90328cc40ee8e15ffcc8a880f71",
	// The hold (plans/recoverable.md, B1): the workload gains hold (none, recovering) and
	// R0113; an instance may be held, and a job's that exited 0 is done; a placement's reason
	// may be lifted, and a diagnosis may end lifted. The instances, outcomes and diagnoses
	// controllers' declarations read the hold (instances also stop_grace, outcomes an
	// instance's last_end), so a release 6 store is refused at start (P0522).
	7: "sha256:fc30f37089892d73baf2712f960891d19c44b8ac74987378ec1193b2a7a0ded2",
	// Files in a workload (plans/home-cluster.md, 1.2): the workload gains files and the
	// placement copies them; R0114, and R0115 for files a node's assignment set withholds
	// for the frame. The placement's copies change, so a release 7 store is refused at start
	// (P0512), and with that set aside the instances, outcomes and diagnoses controllers'
	// declarations read the files (and diagnoses R0114 and R0115) (P0522).
	8: "sha256:76eb7574f16901e4806deece66b2400467ad5de1e86c8944ba152353ac299d22",
	// A route narrowed to groups (plans/home-cluster.md, 1.3): the route gains groups, an
	// optional list with an empty default that no controller reads. Nothing else in the seed
	// changes, so a release 8 store is carried forward by one finalize entry.
	9: "sha256:fa29b3f39356c1b73eb4fd6780dd5de96d104e77de5d4adb58e2c4fc1c0b7ef6",
	// Release 10's shapes (plans/release-10-shapes.md), for three plans at once: a domain's
	// certificates may be cluster; a grant's role may be reader; the tenant gains hostnames
	// and memory; the volume gains backup, backup_every, backup_keep and from_backup; three new
	// kinds, sign_in and backup_target (declared) and volume_backup (a decision); and the diagnoses
	// R0215 to R0220, R0307 to R0309, R0704 and R0901 to R0904. Plan refuses what is declared
	// and not built (admission/shapes10.go). Amended in place while the release was open
	// (plans/first-fifteen-minutes.md, slice 7): the sign-in controller's declaration acts on
	// gateway and sign_in too, reads a gateway's sign_in_host and a sign_in's ends, and has a
	// due on ends. The shapes' first pin was
	// sha256:53280be29448d421cf770f5d3a6ca0809bddc671fba73009b45cd513ae618cf5; no keeping
	// install took it. Amended again (plans/lose-the-machine.md, L1): controller:backups is
	// seeded, a tenth controller declaration. A release 8 or 9 store is carried forward: the
	// finalize entry writes both declarations with the kinds (plans/carry-forward.md, "Build
	// log: controller declarations"); before that it was refused at start (P0522).
	10: "sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20",
	// Release 11 (plans/release-11.md, slice S0), its whole seed first: the kind file_content;
	// the file record's last two sub-fields, content and size, on workload and placement, which
	// the release compiler brings forward (subFieldsAdded); tenant.files; R0117 on workload; R0210
	// and R0115 reworded; controller:backups reads volume_node.contents, workload.hold and
	// workload.mounts and has a due on the target; controller:sign-in reads sign_in.made;
	// controller:instances reads every placement's node and memory; controller:diagnoses lists
	// R0117. Plan refuses what is declared and not built (admission/shapes11.go). A release 10
	// store is carried forward in one finalize entry. This is S0's first pin: release 11 stays
	// open, amended in place, until an install that keeps its store takes it.
	11: "sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226",
	// Release 12 (plans/release-12.md, slice S0), its whole seed first: workload.cut_off (stay,
	// replace-now), live and not copied by the placement; node_session's mesh_key and
	// mesh_endpoint; R0118 on workload; R0117's help reworded, its facts unchanged;
	// controller:instances and controller:diagnoses read workload.cut_off, and
	// controller:diagnoses lists R0118. Plan refuses what is declared and not built
	// (admission/shapes12.go). A release 11 store is carried forward in one finalize entry. It
	// was built while release 11 was open: a change to release 11's seed before release 11
	// closes moves release 11's pin above and this one, both taken again from
	// `debug seed --check` (plans/release-12.md, "Build log: S0"). Amended in place while
	// release 12 is held (plans/release-12.md, "Build log: tidy"): R0118 gains the fact
	// lacking, the node its why names, and its help names that node, where it named the other
	// node whichever lacked the path. S0's first pin was
	// sha256:132f59ca6a6e5cfa5d85b70ef372c02d04ba4affde3619caebe99aef6c985546; no install took it.
	12: "sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b",
	// Release 13 (plans/release-13.md, slice S0), its whole seed first: volume.backup_every's
	// default 1h, where it was 24h, and backup_keep's 336, where it was 14, a change a release
	// now carries (decision 15); volume_backup.newest_set; R0119 on workload; R0113's help
	// reworded, its facts unchanged; controller:backups reads every volume's backup fields, node
	// and record and every workload's calls, mounts and hold by the path all, its records'
	// newest_set, and observes volume.asked and node.session; controller:diagnoses lists R0119,
	// and reads no outcome, which would be a cycle (P0801). A release 12 store is carried
	// forward in one finalize entry. Release 12 is taken, so its pin above does not move;
	// release 13 stays open, amended in place, until an install that keeps its store takes it.
	// Amended in place by slice D (plans/release-13.md, "Build log: D"): controller:diagnoses
	// also reads instance.last_end, to find the workload's last ready generation without its
	// outcomes. S0's pin was
	// sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0; no install took it.
	13: "sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f",
}

// SeedHash is "sha256:" and the hex SHA-256 of the seed's canonical form.
func SeedHash() string {
	b, err := json.Marshal(struct {
		Kinds       []KindRev `json:"kinds"`
		Controllers []string  `json:"controllers"`
		Release     string    `json:"release"`
		// Each controller's declaration, as its object's fields by name (controllers.go).
		Declarations []map[string]json.RawMessage `json:"declarations"`
	}{seedDefs(), Controllers, ReleaseActor, seedDeclarationFields()})
	if err != nil {
		panic(err)
	}
	if b, err = Canonical(b); err != nil {
		panic(err)
	}
	s := sha256.Sum256(b)
	return "sha256:" + hex.EncodeToString(s[:])
}

// seedDeclarationFields is each seed declaration as the seed writes it, with its name.
func seedDeclarationFields() []map[string]json.RawMessage {
	var out []map[string]json.RawMessage
	for _, d := range SeedDeclarations() {
		m := d.Fields()
		m["name"], _ = json.Marshal(d.Name)
		out = append(out, m)
	}
	return out
}

// CheckSeedPin says whether the seed is release version's pin, and whether the seed's
// controller declarations check (controllers.go).
func CheckSeedPin(version int) error {
	if err := CheckSeedDeclarations(); err != nil {
		return err
	}
	pin, ok := SeedPins[version]
	switch {
	case !ok:
		return fmt.Errorf("release %d has no seed pin; add SeedPins[%d] = %q in internal/kinds/release.go", version, version, SeedHash())
	case pin != SeedHash():
		return fmt.Errorf("the seed is %s, and release %d's pin is %s: a seed change needs a new release (raise release.Version and pin the new seed)", SeedHash(), version, pin)
	}
	return nil
}
