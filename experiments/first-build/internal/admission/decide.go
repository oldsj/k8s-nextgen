package admission

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Decision rejection codes (plans/stage2.md, "Decide").
const (
	CodeStale      = "D0101" // a row's Prev is not the stored revision
	CodeTarget     = "D0102" // the target is not live, or not retiring for a row that ends something
	CodeDecWriter  = "D0103" // an update of an object another controller writes
	CodeFacts      = "D0104" // a diagnosis's code or facts do not match its declaration
	CodeGeneration = "D0105" // a placement's generation is not the instance's plus one
	CodeNoSession  = "D0106" // a placement names a node with no session record
	CodeHeld       = "D0107" // a tombstone of an object something still holds
)

// The release's controllers. Each is an actor of its own in the fair queue and for request IDs.
const (
	Sessions     = "controller:sessions"
	Instances    = "controller:instances"
	Outcomes     = "controller:outcomes"
	Diagnoses    = "controller:diagnoses"
	Retirement   = "controller:retirement"
	Certificates = "controller:certificates"
	SecretsCheck = "controller:secrets"
	SignIn       = "controller:sign-in"
	Records      = "controller:records"
)

// Decision is what a controller sends: rows of decision kinds about one declared object, the
// target, and why. A node_session decision has no target.
type Decision struct {
	Tenant    ident.ID      `json:"tenant,omitzero"` // the target's tenant; zero for the root
	RequestID ident.ID      `json:"request_id,omitzero"`
	Target    ident.ID      `json:"target,omitzero"`
	Reason    string        `json:"reason"`
	Rows      []DecisionRow `json:"rows"`
	// The cause (plans/controllers.md, slice 2, decision 8): what invoked the controller, the
	// log index it read at, and the revision of its declaration. A controller that runs on
	// the runtime gives all three (D0109). They are part of the request's content, so a
	// request ID sent again with another cause is refused as a different request.
	Trigger *entry.Trigger `json:"trigger,omitempty"`
	ReadAt  rev.Index      `json:"read_at,omitzero"`
	DeclRev rev.Revision   `json:"decl_rev,omitzero"`
	// Unchanged are objects the decision was decided from and does not write, each at the
	// revision read. One that is at another revision when the decision commits refuses it as
	// stale (D0101), and the controller reads again (plans/release-11.md, "Build log: B fix").
	Unchanged []Unchanged `json:"unchanged,omitempty"`
}

// Unchanged is one object a decision was decided from, at the revision it was read at.
type Unchanged struct {
	ID  ident.ID     `json:"id"`
	Rev rev.Revision `json:"rev"`
}

// DecisionRow is one object a decision writes. Op is insert, update or tombstone. An insert
// may give the new object's identity, so rows of one decision can name each other; admission
// checks it is unused. An update gives only the fields it changes.
type DecisionRow struct {
	Op     string                     `json:"op"`
	Kind   string                     `json:"kind"`
	ID     ident.ID                   `json:"id,omitzero"`
	Name   string                     `json:"name"`
	Prev   rev.Revision               `json:"prev,omitzero"`
	Fields map[string]json.RawMessage `json:"fields,omitempty"`
}

// decisionName is a decision row's name: an object name, or one with "/" and "." in it, such
// as "api/0" or "api/0.3".
var decisionName = regexp.MustCompile(`^[a-z0-9][a-z0-9./_-]{0,252}$`)

// targetField names, per decision kind, the field that holds the identity of the declared
// object its rows belong to. node_session belongs to no declared object.
var targetField = map[string]string{"placement": "workload", "instance": "workload", "outcome": "target", "diagnosis": "target",
	"volume_node": "volume", "certificate": "domain", "provider_metadata": "provider", "dns_record": "domain"}

// MaxReason bounds a decision's reason, in bytes.
const MaxReason = 1024

// Decide admits one controller decision in a turn. The turn is keyed by the target's tenant
// and the controller, so a controller is one actor among the tenant's writers.
func (a *Admitter) Decide(ctx context.Context, p authz.Principal, d Decision) (Result, error) {
	if p.Controller == "" {
		return Result{}, reject(CodeOp, "", "%s is not a controller; only controllers decide", p.Actor())
	}
	key := fairq.Key{Tenant: d.Tenant, Actor: p.Controller}
	if key.Tenant.IsZero() {
		if v, err := a.s.Read(ctx, a.o.Budget); err == nil {
			if t, err := v.Tenant(kinds.RootTenant); err == nil {
				key.Tenant = t.ID
			}
			v.Close()
		}
	}
	return a.run(ctx, key, a.o.Budget, func(ctx context.Context, v store.View) (*entry.Entry, Result, error) {
		p, err := a.resolve(v, p)
		if err != nil {
			return nil, Result{}, err
		}
		content := decideHash(d)
		if res, done, err := a.replay(v, p, d.RequestID, content); done || err != nil {
			return nil, res, err
		}
		e, res, err := a.decide(v, p, d)
		if err != nil {
			return nil, Result{}, err
		}
		if err := a.request(e, p, d.RequestID, content, res); err != nil {
			return nil, Result{}, err
		}
		return e, res, nil
	})
}

// decideHash is the request content of a decision: the operation "decide", so a request ID
// cannot answer a changeset and a decision both, and the decision as received.
func decideHash(d Decision) entry.Hash {
	b, _ := json.Marshal(struct {
		Op       string   `json:"op"`
		Decision Decision `json:"decision"`
	}{"decide", d})
	if c, err := kinds.Canonical(b); err == nil {
		b = c
	}
	return entry.Sum(b)
}

// decided is one row as admission will write it.
type decided struct {
	kr   kinds.KindRev
	row  entry.Row
	vals map[kinds.FieldID]kinds.Value // every field after the row
}

func (a *Admitter) decide(v store.View, p authz.Principal, d Decision) (*entry.Entry, Result, error) {
	var rej []kinds.Rejection
	bad := func(code, object, format string, args ...any) {
		rej = append(rej, kinds.Rejection{Code: code, Object: object, Message: fmt.Sprintf(format, args...)})
	}
	done := func() (*entry.Entry, Result, error) { return nil, Result{}, &Rejected{rej} }
	switch {
	case len(d.Rows) == 0:
		bad(CodeOp, "", "a decision writes at least one row")
	case len(d.Rows) > a.o.MaxChanges:
		bad(CodeTooMany, "", "%d rows, over the limit of %d", len(d.Rows), a.o.MaxChanges)
	case len(d.Unchanged) > a.o.MaxChanges:
		bad(CodeTooMany, "", "%d unchanged objects, over the limit of %d", len(d.Unchanged), a.o.MaxChanges)
	case d.Reason == "" || len(d.Reason) > MaxReason:
		bad(CodeOp, "", "a decision's reason is 1 to %d bytes, got %d", MaxReason, len(d.Reason))
	}
	if len(rej) > 0 {
		return done()
	}
	// The controller's declaration: the kinds it may write, and the cause it must record.
	if err := checkDeclared(v, p.Controller, d, bad); err != nil {
		return nil, Result{}, err
	}
	if len(rej) > 0 {
		return done()
	}
	// What it was decided from is as it was read, in commit order (D0101).
	for _, u := range d.Unchanged {
		if cur, err := v.ObjectByID(u.ID); err != nil && !errors.Is(err, store.ErrNotFound) {
			return nil, Result{}, err
		} else if cur.Rev != u.Rev {
			bad(CodeStale, cur.Name, "stale: the object %s is at rev %s, decided from %s", u.ID, cur.Rev, u.Rev)
		}
	}
	if len(rej) > 0 {
		return done()
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, Result{}, err
	}
	tenant := d.Tenant
	if tenant.IsZero() {
		tenant = root.ID
	}
	gen := v.Index().Gen

	// The target: the declared object the rows are about.
	var target store.Object
	var targetKR kinds.KindRev
	if !d.Target.IsZero() {
		target, err = v.ObjectByID(d.Target)
		if errors.Is(err, store.ErrNotFound) {
			bad(CodeTarget, d.Target.String(), "there is no object %s", d.Target)
			return done()
		}
		if err != nil {
			return nil, Result{}, err
		}
		if targetKR, err = v.KindRev(target.KindRev); err != nil {
			return nil, Result{}, err
		}
		if targetKR.Class != kinds.Declared || target.Tenant != tenant {
			bad(CodeTarget, d.Target.String(), "%s %s is not a declared object of the decision's tenant", targetKR.Name, target.Name)
			return done()
		}
	}

	// Each row: its kind, op, writer, revision and fields.
	ids := map[ident.ID]bool{}
	var rows []*decided
	byID := map[ident.ID]*decided{}
	for i, r := range d.Rows {
		at := fmt.Sprintf("row %d (%s %s)", i+1, r.Kind, r.Name)
		if !r.ID.IsZero() && ids[r.ID] {
			bad(CodeTwice, r.Name, "%s: the object %s is written twice in one decision", at, r.ID)
			continue
		}
		var dr *decided
		var ok bool
		switch entry.Op(r.Op) {
		case entry.Insert:
			dr, ok, err = a.decideInsert(v, p, root, tenant, gen, r, at, target, targetKR, bad)
		case entry.Update:
			dr, ok, err = a.decideUpdate(v, p, root, gen, r, at, target, bad)
		case entry.Tombstone:
			dr, ok, err = a.decideTombstone(v, p, gen, r, at, d.Target, bad)
		default:
			bad(CodeOp, r.Name, "%s: unknown op %q; a decision inserts, updates or tombstones", at, r.Op)
		}
		if err != nil {
			return nil, Result{}, err
		}
		if !ok {
			continue
		}
		ids[dr.row.ID] = true
		rows = append(rows, dr)
		byID[dr.row.ID] = dr
	}
	if len(rej) > 0 {
		return done()
	}

	// The target's state allows each row (D0102).
	for _, dr := range rows {
		if msg := allowed(target, d.Target.IsZero(), dr); msg != "" {
			bad(CodeTarget, dr.row.Name, "%s", msg)
		}
	}
	// The kinds' own rules: facts (D0104), generations (D0105), sessions (D0106).
	for _, dr := range rows {
		switch dr.kr.Name {
		case "diagnosis":
			if err := checkDiagnosis(targetKR, dr, bad); err != nil {
				return nil, Result{}, err
			}
		case "placement":
			if dr.row.Op != entry.Insert {
				continue
			}
			if err := a.checkPlacement(v, root, dr, byID, bad); err != nil {
				return nil, Result{}, err
			}
		}
	}
	if len(rej) > 0 {
		return done()
	}

	// The entry: the rows, each new row's belongs-to reference, and the decision record.
	dec := &entry.Decision{ID: ident.New(), Tenant: tenant, Target: d.Target, Controller: p.ID,
		RequestID: d.RequestID, Reason: d.Reason, Trigger: d.Trigger, ReadAt: d.ReadAt, DeclRev: d.DeclRev}
	e := &entry.Entry{V: entry.Format, Gen: gen, Type: entry.DecisionT, Decision: dec}
	res := Result{Decision: dec.ID, Objects: []ObjectResult{}}
	for _, dr := range rows {
		e.Rows = append(e.Rows, dr.row)
		dec.Notes = append(dec.Notes, note(dr))
		res.Objects = append(res.Objects, ObjectResult{Op: string(dr.row.Op), Kind: dr.kr.Name, Name: dr.row.Name, ID: dr.row.ID, Rev: dr.row.Rev})
		if dr.row.Op != entry.Insert || d.Target.IsZero() {
			continue
		}
		if f, ok := dr.kr.FieldByName(targetField[dr.kr.Name]); ok {
			e.Refs = append(e.Refs, entry.RefSet{From: dr.row.ID, Field: f.ID, Refs: []entry.Ref{{Pos: 0, Kind: target.Kind,
				Tenant: target.Tenant, Name: target.Name, Target: target.ID, Obl: entry.BelongsTo}}})
		}
	}
	return e, res, nil
}

// decisionKind resolves a row's kind among the release's decision kinds.
func decisionKind(v store.View, root store.Tenant, r DecisionRow, at string, bad func(code, object, format string, args ...any)) (kinds.KindRev, bool, error) {
	kr, err := v.Kind(root.ID, r.Kind)
	if errors.Is(err, store.ErrNotFound) {
		bad(CodeNoKind, r.Name, "%s: there is no kind %q", at, r.Kind)
		return kinds.KindRev{}, false, nil
	}
	if err != nil {
		return kinds.KindRev{}, false, err
	}
	if kr.Class != kinds.Decision || kr.Tenant != root.ID {
		bad(CodeOp, r.Name, "%s: %s is not a decision kind of the release; a controller writes decision kinds only", at, kr.Name)
		return kinds.KindRev{}, false, nil
	}
	return kr, true, nil
}

func (a *Admitter) decideInsert(v store.View, p authz.Principal, root store.Tenant, tenant ident.ID, gen rev.Gen, r DecisionRow, at string,
	target store.Object, targetKR kinds.KindRev, bad func(code, object, format string, args ...any)) (*decided, bool, error) {
	kr, ok, err := decisionKind(v, root, r, at, bad)
	if !ok || err != nil {
		return nil, false, err
	}
	if !decisionName.MatchString(r.Name) {
		bad(kinds.CodeName, r.Name, "%s: %q is not a valid decision row name", at, r.Name)
		return nil, false, nil
	}
	id := r.ID
	if id.IsZero() {
		id = ident.New()
	} else if _, err := v.ObjectByID(id); err == nil {
		bad(CodeTwice, r.Name, "%s: the identity %s is already used", at, id)
		return nil, false, nil
	} else if !errors.Is(err, store.ErrNotFound) {
		return nil, false, err
	}
	if !r.Prev.IsZero() {
		bad(CodeStale, r.Name, "%s: an insert has no previous revision, got %s", at, r.Prev)
		return nil, false, nil
	}
	tf := targetField[kr.Name]
	if tf != "" && target.ID.IsZero() {
		bad(CodeTarget, r.Name, "%s: a %s belongs to a declared object; the decision names no target", at, kr.Name)
		return nil, false, nil
	}
	fields := map[string]json.RawMessage{}
	for k, raw := range r.Fields {
		fields[k] = raw
	}
	if tf != "" {
		if raw, ok := fields[tf]; ok {
			var s string
			if json.Unmarshal(raw, &s) != nil || s != target.ID.String() {
				bad(CodeTarget, r.Name, "%s: %s is %s, not the decision's target %s", at, tf, raw, target.ID)
				return nil, false, nil
			}
		}
		fields[tf], _ = json.Marshal(target.ID.String())
	}
	// Copied facts come from the target revision admission reads, whatever the row says.
	for _, c := range kr.Copies {
		delete(fields, fieldOf(c))
	}
	vals, rj := kinds.Validate(kr, fields)
	for _, x := range rj {
		x.Object = r.Name
		x.Message = at + ": " + x.Message
		bad(x.Code, x.Object, "%s", x.Message)
	}
	if len(rj) > 0 {
		return nil, false, nil
	}
	if len(kr.Copies) > 0 {
		for _, c := range kr.Copies {
			src, name := kindOf(c), fieldOf(c)
			if targetKR.Name != src {
				bad(CodeTarget, r.Name, "%s: a %s copies %s facts; the target is a %s", at, kr.Name, src, targetKR.Name)
				return nil, false, nil
			}
			sf, _ := targetKR.FieldByName(name)
			df, _ := kr.FieldByName(name)
			vals[df.ID] = kinds.Recopy(sf.Type, df.Type, target.Fields[sf.ID]) // records re-keyed by name
		}
		if f, ok := kr.FieldByName("workload_rev"); ok {
			vals[f.ID] = kinds.StrValue(target.Rev.String())
		}
	}
	row := entry.Row{Op: entry.Insert, KindRev: kr.ID, ID: id, Tenant: tenant, Name: r.Name,
		Rev: rev.Revision{Gen: gen, N: 1}, Writer: p.ID, Set: vals}
	return &decided{kr: kr, row: row, vals: vals}, true, nil
}

func (a *Admitter) decideUpdate(v store.View, p authz.Principal, root store.Tenant, gen rev.Gen, r DecisionRow, at string,
	target store.Object, bad func(code, object, format string, args ...any)) (*decided, bool, error) {
	kr, ok, err := decisionKind(v, root, r, at, bad)
	if !ok || err != nil {
		return nil, false, err
	}
	cur, err := v.ObjectByID(r.ID)
	if errors.Is(err, store.ErrNotFound) || (err == nil && cur.Kind != kr.Kind) {
		bad(CodeNoObject, r.Name, "%s: there is no %s %s", at, kr.Name, r.ID)
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	if r.Name == "" {
		at = strings.Replace(at, " )", " "+cur.Name+")", 1)
	}
	if cur.Writer != p.ID {
		bad(CodeDecWriter, cur.Name, "%s: its writer is %s, not %s", at, v.ActorName(cur.Writer), p.Controller)
		return nil, false, nil
	}
	if cur.Rev != r.Prev {
		bad(CodeStale, cur.Name, "stale: %s %s is at rev %s, decided from %s", kr.Name, cur.Name, cur.Rev, r.Prev)
		return nil, false, nil
	}
	if r.Name != "" && r.Name != cur.Name {
		bad(CodeOp, cur.Name, "%s: an update keeps the name %s", at, cur.Name)
		return nil, false, nil
	}
	ckr, err := v.KindRev(cur.KindRev)
	if err != nil {
		return nil, false, err
	}
	tf := targetField[kr.Name]
	if tf != "" {
		f, _ := ckr.FieldByName(tf)
		if s := cur.Fields[f.ID].Str; s == nil || *s != target.ID.String() {
			bad(CodeTarget, cur.Name, "%s: it belongs to %v, not the decision's target %s", at, strOr(cur.Fields[f.ID]), target.ID)
			return nil, false, nil
		}
		if _, ok := r.Fields[tf]; ok {
			bad(CodeOp, cur.Name, "%s: %s is set when the %s is made", at, tf, kr.Name)
			return nil, false, nil
		}
	}
	copied := []string{}
	for _, c := range ckr.Copies {
		copied = append(copied, fieldOf(c))
	}
	if len(copied) > 0 {
		copied = append(copied, "workload_rev")
	}
	for _, name := range copied {
		if _, ok := r.Fields[name]; ok {
			bad(CodeOp, cur.Name, "%s: %s is a copied fact, set when the %s is made", at, name, kr.Name)
			return nil, false, nil
		}
	}
	vals, rj := kinds.ValidateSome(ckr, r.Fields)
	for _, x := range rj {
		bad(x.Code, cur.Name, "%s: %s", at, x.Message)
	}
	if len(rj) > 0 {
		return nil, false, nil
	}
	set, old := map[kinds.FieldID]kinds.Value{}, map[kinds.FieldID]kinds.Value{}
	after := map[kinds.FieldID]kinds.Value{}
	for id, x := range cur.Fields {
		after[id] = x
	}
	for id, x := range vals {
		if !kinds.Equal(cur.Fields[id], x) {
			set[id], old[id] = x, cur.Fields[id]
			after[id] = x
		}
	}
	row := entry.Row{Op: entry.Update, KindRev: cur.KindRev, ID: cur.ID, Tenant: cur.Tenant, Name: cur.Name,
		Rev: cur.Rev.Next(gen), Prev: cur.Rev, Writer: p.ID, Set: set, Old: old}
	return &decided{kr: ckr, row: row, vals: after}, true, nil
}

// decideTombstone ends the target's retirement. Only controller:retirement writes one, for
// the decision's own target, of any declared kind, once it is retiring and nothing holds it
// (holds.go). The writer stays the person's.
func (a *Admitter) decideTombstone(v store.View, p authz.Principal, gen rev.Gen, r DecisionRow, at string, targetID ident.ID,
	bad func(code, object, format string, args ...any)) (*decided, bool, error) {
	if p.Controller != Retirement {
		bad(CodeOp, r.Name, "%s: only %s writes a tombstone", at, Retirement)
		return nil, false, nil
	}
	if r.ID != targetID || targetID.IsZero() {
		bad(CodeTarget, r.Name, "%s: a tombstone is of the decision's target", at)
		return nil, false, nil
	}
	cur, err := v.ObjectByID(r.ID)
	if err != nil {
		return nil, false, err
	}
	kr, err := v.KindRev(cur.KindRev)
	if err != nil {
		return nil, false, err
	}
	if cur.State != store.Retiring {
		bad(CodeTarget, cur.Name, "%s: %s %s is %s; only a retiring object is tombstoned", at, kr.Name, cur.Name, cur.State)
		return nil, false, nil
	}
	if cur.Rev != r.Prev {
		bad(CodeStale, cur.Name, "stale: %s %s is at rev %s, decided from %s", kr.Name, cur.Name, cur.Rev, r.Prev)
		return nil, false, nil
	}
	// Nothing holds it (D0107): no dependency reference resolves to it, and no decision that
	// belongs to it still holds something. Read here, in commit order, so a reference or a
	// decision written since the controller looked refuses the tombstone.
	hs, err := Holds(v, cur.ID)
	if err != nil {
		return nil, false, err
	}
	if len(hs) > 0 {
		bad(CodeHeld, cur.Name, "%s: %s %s is held by %s", at, kr.Name, cur.Name, strings.Join(HoldLines(hs, 4), "; "))
		return nil, false, nil
	}
	row := entry.Row{Op: entry.Tombstone, KindRev: cur.KindRev, ID: cur.ID, Tenant: cur.Tenant, Name: cur.Name,
		Rev: cur.Rev.Next(gen), Prev: cur.Rev, Writer: cur.Writer, Set: map[kinds.FieldID]kinds.Value{}}
	return &decided{kr: kr, row: row, vals: cur.Fields}, true, nil
}

// allowed says why the target's state refuses a row, or "". A live target takes any row. A
// retiring one takes what stops or ends something: updates of instances, placements and
// diagnoses, outcome rows, and the tombstone; nothing new is placed or opened. A retired one
// takes outcome updates only.
func allowed(target store.Object, none bool, dr *decided) string {
	if none {
		if dr.kr.Name != "node_session" {
			return fmt.Sprintf("a %s belongs to a declared object; the decision names no target", dr.kr.Name)
		}
		return ""
	}
	if dr.kr.Name == "node_session" {
		return "a node_session decision names no target"
	}
	switch target.State {
	case store.Live:
		if dr.row.Op == entry.Tombstone {
			return "the target is live; only a retiring object is tombstoned"
		}
		return ""
	case store.Retiring:
		if dr.row.Op == entry.Insert && dr.kr.Name != "outcome" {
			return fmt.Sprintf("the target %s is retiring: nothing new is placed or opened for it", target.Name)
		}
		return ""
	}
	if dr.kr.Name == "outcome" && dr.row.Op == entry.Update {
		return ""
	}
	return fmt.Sprintf("the target %s is retired: only its outcomes are still written", target.Name)
}

// checkDiagnosis checks a diagnosis row's code and facts against the declaration on the
// target's kind (D0104).
func checkDiagnosis(targetKR kinds.KindRev, dr *decided, bad func(code, object, format string, args ...any)) error {
	codeF, _ := dr.kr.FieldByName("code")
	factsF, _ := dr.kr.FieldByName("facts")
	_, codeSet := dr.row.Set[codeF.ID]
	_, factsSet := dr.row.Set[factsF.ID]
	if dr.row.Op == entry.Update && !codeSet && !factsSet {
		return nil
	}
	code := strOr(dr.vals[codeF.ID])
	decl, ok := targetKR.Diagnosis(code)
	if !ok {
		bad(CodeFacts, dr.row.Name, "the kind %s declares no diagnosis %s", targetKR.Name, code)
		return nil
	}
	facts := map[string]string{}
	if j := dr.vals[factsF.ID].JSON; j != nil {
		if err := json.Unmarshal(j, &facts); err != nil {
			return fmt.Errorf("diagnosis %s: its facts: %w", dr.row.Name, err)
		}
	}
	for _, m := range kinds.CheckFacts(decl, facts) {
		bad(CodeFacts, dr.row.Name, "%s", m)
	}
	return nil
}

// checkPlacement checks a new placement: its generation is the instance's plus one (D0105),
// and its node has a session record (D0106).
func (a *Admitter) checkPlacement(v store.View, root store.Tenant, dr *decided, byID map[ident.ID]*decided,
	bad func(code, object, format string, args ...any)) error {
	get := func(kr kinds.KindRev, vals map[kinds.FieldID]kinds.Value, name string) kinds.Value {
		f, _ := kr.FieldByName(name)
		return vals[f.ID]
	}
	instID, err := ident.Parse(strOr(get(dr.kr, dr.vals, "instance")))
	if err != nil {
		bad(CodeGeneration, dr.row.Name, "its instance %q is not an identity", strOr(get(dr.kr, dr.vals, "instance")))
		return nil
	}
	pgen := intOr(get(dr.kr, dr.vals, "generation"))
	var stored int64
	var written *decided
	if w, ok := byID[instID]; ok {
		written = w
		if w.row.Op == entry.Update {
			old, ok := w.row.Old[fieldID(w.kr, "generation")]
			if !ok {
				old = get(w.kr, w.vals, "generation")
			}
			stored = intOr(old)
		}
	} else {
		cur, err := v.ObjectByID(instID)
		if errors.Is(err, store.ErrNotFound) {
			bad(CodeGeneration, dr.row.Name, "its instance %s does not exist", instID)
			return nil
		}
		if err != nil {
			return err
		}
		ikr, err := v.KindRev(cur.KindRev)
		if err != nil {
			return err
		}
		if ikr.Name != "instance" {
			bad(CodeGeneration, dr.row.Name, "%s is a %s, not an instance", instID, ikr.Name)
			return nil
		}
		stored = intOr(get(ikr, cur.Fields, "generation"))
	}
	if pgen != stored+1 {
		bad(CodeGeneration, dr.row.Name, "generation %d; the instance is at generation %d, so the next is %d", pgen, stored, stored+1)
	}
	if written != nil {
		if g := intOr(get(written.kr, written.vals, "generation")); g != pgen {
			bad(CodeGeneration, dr.row.Name, "generation %d; the instance in this decision says %d", pgen, g)
		}
	}
	node := get(dr.kr, dr.vals, "node")
	sk, err := v.Kind(root.ID, "node_session")
	if err != nil {
		return err
	}
	for _, w := range byID {
		if w.kr.Kind == sk.Kind && kinds.Equal(get(w.kr, w.vals, "node"), node) {
			return nil
		}
	}
	got, err := v.ByIndex(sk.Kind, node)
	if err != nil {
		return err
	}
	if len(got) == 0 {
		bad(CodeNoSession, dr.row.Name, "the node %s has no session record", strOr(node))
	}
	return nil
}

// note is a row's line in the decision's display.
func note(dr *decided) string {
	get := func(name string) string {
		f, ok := dr.kr.FieldByName(name)
		if !ok {
			return ""
		}
		x := dr.vals[f.ID]
		switch {
		case x.Str != nil:
			return *x.Str
		case x.Int != nil:
			return fmt.Sprint(*x.Int)
		}
		return ""
	}
	if dr.row.Op == entry.Tombstone {
		return "retired"
	}
	join := func(parts ...string) string {
		out := ""
		for i := 0; i+1 < len(parts); i += 2 {
			if parts[i+1] == "" {
				continue
			}
			if out != "" {
				out += " "
			}
			if parts[i] != "" {
				out += parts[i] + " "
			}
			out += parts[i+1]
		}
		return out
	}
	switch dr.kr.Name {
	case "node_session":
		return join("node", get("node"), "incarnation", get("incarnation"))
	case "placement":
		return join("", get("reason"), "node", get("node"), "generation", get("generation"))
	case "volume_node":
		return join("node", get("node"), "", get("state"))
	case "certificate":
		return join("not_after", get("not_after"), "renew_at", get("renew_at"))
	case "provider_metadata":
		// A failed attempt is marked: the row records no read, only the step record's count
		// and the next attempt's due time.
		if f := get("failures"); f != "" && f != "0" {
			return join("issuer", get("issuer"), "checked_at", get("checked_at"), "failed attempts", f, "due_ms", get("due_ms"))
		}
		return join("issuer", get("issuer"), "checked_at", get("checked_at"))
	case "instance":
		s := join("", get("state"), "generation", get("generation"), "node", get("node"))
		if f := get("failures"); f != "" && f != "0" {
			s += " " + join("failures", f, "backoff_ms", get("backoff_ms"))
		}
		return s
	case "outcome":
		return join("", get("state"), "superseded_by", get("superseded_by"))
	case "diagnosis":
		if get("state") == "ended" {
			return join("", get("code"), "", "ended", "", get("end_reason"))
		}
		return join("", get("code"), "", get("state"))
	}
	return ""
}

func fieldID(kr kinds.KindRev, name string) kinds.FieldID {
	f, _ := kr.FieldByName(name)
	return f.ID
}

func kindOf(copy string) string {
	k, _, _ := cutDot(copy)
	return k
}

func fieldOf(copy string) string {
	_, f, _ := cutDot(copy)
	return f
}

func cutDot(s string) (string, string, bool) {
	if i := slices.Index([]byte(s), '.'); i >= 0 {
		return s[:i], s[i+1:], true
	}
	return s, "", false
}

func strOr(v kinds.Value) string {
	if v.Str != nil {
		return *v.Str
	}
	return ""
}

func intOr(v kinds.Value) int64 {
	if v.Int != nil {
		return *v.Int
	}
	return 0
}
