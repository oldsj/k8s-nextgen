package admission

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Rejection codes admission adds to the type system's.
const (
	CodeTwice        = "P0201" // one object named twice in a changeset
	CodeNoKind       = "P0202" // the kind does not resolve up the tenant tree
	CodeOp           = "P0203" // an unknown op
	CodeNoTenant     = "P0204" // the tenant does not exist
	CodeNoObject     = "P0205" // a delete of an object that is not there
	CodeNotDeclared  = "P0206" // the kind's class is not declared
	CodeShadow       = "P0207" // a tenant kind takes a name a kind above or below it uses
	CodeTooDeep      = "P0208" // a tenant deeper than store.MaxTenantDepth below the root
	CodeDepended     = "P0301" // a delete while a dependency resolves to the object
	CodeWriter       = "P0401" // the object's writer is someone else
	CodeSchemaBudget = "P0601" // the schema budget
	CodeTooMany      = "P0602" // more than MaxChanges changes
	CodeTooBig       = "P0603" // the entry is over entry.MaxBytes
	CodeTenantBudget = "P0604" // the tenant budget
	CodeBudgetTree   = "P0605" // a write budget that does not fit the budgets above or below it
	CodeRequestID    = "P0701" // a request ID reused for other content
	CodeApprovalDiff = "P0702" // the approved diff is not the diff now
	CodeNoApproval   = "P0703" // no such approval, or one for another tenant
	CodeHoldLeftOut  = "P0523" // a put that leaves hold out while the workload is held (release 7)
)

// holdLeftOut is P0523's sentence: the workload is held, since when and by whom, and what
// lifts the hold or keeps it.
func holdLeftOut(v store.View, kr kinds.KindRev, cur store.Object, st string) string {
	since := st
	if h, ok, err := view.HoldOf(v, view.Kinds{Workload: kr}, cur); err == nil && ok {
		since = h.Line()
	}
	return fmt.Sprintf(`%s is held: %s. This put leaves "hold" out, and its default "none" would lift the hold, so it is refused and nothing is written. Lifting the hold takes a changeset that sets "hold": "none"; to change %s and keep it held, set "hold": %q`,
		cur.Name, since, cur.Name, st)
}

// instanceNow is what a workload's instance is before the change, for plan's hold lines: none
// placed, a job that is done (and whether the revision after the change runs it again), or
// one a lift places again.
func instanceNow(v store.View, pd *pending) (derive.Instance, error) {
	if pd.row.Op == entry.Insert {
		return derive.NoInstance, nil
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return 0, err
	}
	inst, has, err := view.InstanceOf(v, k, pd.row.ID)
	if err != nil || !has {
		return derive.NoInstance, err
	}
	if view.Str(k.Instance, inst, "state") != "done" {
		return derive.Stoppable, nil
	}
	p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
	if err != nil {
		return 0, err
	}
	if derive.Runs(view.Named(k.Placement, p), view.Named(pd.kr, store.Object{Fields: pd.vals})) {
		return derive.DoneStays, nil
	}
	return derive.DoneRuns, nil
}

// evaluation is one changeset checked against one view, and the entry it would write.
type evaluation struct {
	tenant   store.Tenant
	entry    *entry.Entry // nil when nothing changes
	plan     Plan
	objects  []ObjectResult
	outcomes int
	rej      []kinds.Rejection
	diff     json.RawMessage
	hash     entry.Hash

	newKindRevs []kinds.KindRev
	migrations  []*migration // changes to existing kinds (migrate.go)
	rewritten   int
	// retired are the deletes this entry also retires, with the tombstone's revision.
	retired map[ident.ID]rev.Revision
}

// result is what an applied changeset answers: its objects, each delete this entry retired
// shown as "retired" at its tombstone's revision, and what the others wait for.
func (ev *evaluation) result() Result {
	res := Result{Objects: []ObjectResult{}, Outcomes: ev.outcomes, Rewritten: ev.rewritten, Warnings: ev.plan.Warnings, Waits: ev.plan.Waits}
	for _, o := range ev.objects {
		if r, ok := ev.retired[o.ID]; ok && o.Op == string(entry.Retire) {
			o.Op, o.Rev = "retired", r
		}
		res.Objects = append(res.Objects, o)
	}
	return res
}

// pending is one object the changeset writes.
type pending struct {
	change int
	kr     kinds.KindRev
	row    entry.Row
	vals   map[kinds.FieldID]kinds.Value // every field after the change
	newKR  *kinds.KindRev                // for a new kind
}

type nameKey struct {
	kind ident.ID
	name string
}

// evaluate runs every check on cs against v, and builds the entry. It writes nothing.
func (a *Admitter) evaluate(v store.View, p authz.Principal, tenantPath string, cs Changeset, approval ident.ID) (*evaluation, error) {
	ev := &evaluation{}
	ev.plan.ReadAt = v.Index()
	reject := func(code, object, field, format string, args ...any) {
		ev.rej = append(ev.rej, kinds.Rejection{Code: code, Object: object, Field: field, Message: fmt.Sprintf(format, args...)})
	}
	t, err := v.Tenant(tenantPath)
	if errors.Is(err, store.ErrNotFound) {
		reject(CodeNoTenant, tenantPath, "", "no such tenant")
		return ev, nil
	}
	if err != nil {
		return nil, err
	}
	ev.tenant = t
	if len(cs.Changes) > a.o.MaxChanges {
		reject(CodeTooMany, "", "", "%d changes, over the limit of %d", len(cs.Changes), a.o.MaxChanges)
		return ev, nil
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	kindKind, err := v.Kind(root.ID, "kind")
	if err != nil {
		return nil, err
	}
	outcomeKR, err := v.Kind(root.ID, "outcome")
	if err != nil {
		return nil, err
	}
	gen := v.Index().Gen
	if p, err = a.resolve(v, p); err != nil {
		return nil, err
	}
	writer := p.WriterID()
	outcomesP, err := a.resolve(v, authz.Principal{Controller: Outcomes})
	if err != nil {
		return nil, err
	}

	var objs []*pending
	kindHist := map[ident.ID][]store.Object{} // kind objects histories, read for rewriteWarning
	seen := map[string]int{}                  // kind/name -> change number
	creates := map[nameKey]ident.ID{}
	deletes := map[ident.ID]*pending{}
	for i, c := range cs.Changes {
		n := i + 1
		if c.Op != "put" && c.Op != "delete" {
			reject(CodeOp, c.Name, "", "change %d: unknown op %q; ops are put and delete", n, c.Op)
			continue
		}
		if !kinds.ValidName(c.Name) {
			reject(kinds.CodeName, c.Name, "", "change %d: %q is not a valid name", n, c.Name)
			continue
		}
		if first, ok := seen[c.Kind+"/"+c.Name]; ok {
			reject(CodeTwice, c.Name, "", "named twice in one changeset (changes %d and %d)", first, n)
			continue
		}
		seen[c.Kind+"/"+c.Name] = n
		kr, err := v.Kind(t.ID, c.Kind)
		if errors.Is(err, store.ErrNotFound) {
			reject(CodeNoKind, c.Name, "", "there is no kind %q in tenant %s or above it", c.Kind, t.Path)
			continue
		}
		if err != nil {
			return nil, err
		}
		if kr.Class != kinds.Declared {
			reject(CodeNotDeclared, c.Name, "", "%s is a %s kind; only controllers write its objects", kr.Name, kr.Class)
			continue
		}
		if c.Kind == "secret" && !p.SecretSet && c.Op != "delete" {
			reject(CodeSecretOnly, c.Name, "", "secret objects are written by nextgen secret set only, which keeps the value out of the store")
			continue
		}
		// A sign_in is written by `sign-in admit` and deleted by `sign-in end`, each inside the
		// server (signin.go, plans/first-fifteen-minutes.md, slice 7). No token carries the flag.
		if kr.Name == "sign_in" && kr.Tenant == root.ID && !p.SignInAdmit {
			reject(CodeSignInWriter, c.Name, "", "a sign_in is written only by `nextgen sign-in admit`, for the person whose own token sent it, and deleted only by `nextgen sign-in end`")
			continue
		}
		if (c.Kind == "actor" || c.Kind == "grant" || c.Kind == "node") && !p.Release {
			reject(CodeEnrolOnly, c.Name, "", "%s objects are written by enrolment only, from the token file at start", c.Kind)
			continue
		}
		if !c.ID.IsZero() && !(p.Release && c.Kind == "actor") {
			reject(CodeOp, c.Name, "", "change %d: only enrolment gives an object its identity", n)
			continue
		}
		if c.Kind == "tenant" && c.Op == "put" {
			if d := strings.Count(t.Path, "/") + 1; d > store.MaxTenantDepth {
				reject(CodeTooDeep, c.Name, "", "tenant %s/%s would be %d deep below the root; tenants nest at most %d deep",
					t.Path, c.Name, d, store.MaxTenantDepth)
				continue
			}
		}
		if c.Kind == "kind" {
			// The writer rule holds for a kind as for any object (ADR 0004, "kinds included"),
			// before anything about the change is read: a person changes only a kind they
			// wrote, and so never runs a migration of someone else's kind. A kind the release
			// declared is the one exception: a person may add fields to it (P0519 refuses the
			// rest), and becomes its kind object's writer (found by slice 3's verification).
			if ko, err := v.Object(t.ID, kindKind.Kind, c.Name); err == nil {
				rel, err := a.resolve(v, authz.Principal{Release: true})
				if err != nil {
					return nil, err
				}
				if ko.Writer != writer && ko.Writer != rel.ID {
					reject(CodeWriter, c.Name, "", "its writer is %s", v.ActorName(ko.Writer))
					continue
				}
			} else if !errors.Is(err, store.ErrNotFound) {
				return nil, err
			}
			pd, mig, err := a.kindChange(v, t, kindKind, c, n, gen, writer, reject)
			if err != nil {
				return nil, err
			}
			if pd != nil {
				objs = append(objs, pd)
				ev.entryKindRev(pd)
				if mig == nil {
					creates[nameKey{kindKind.Kind, c.Name}] = pd.row.ID
				}
			}
			if mig != nil {
				ev.migrations = append(ev.migrations, mig)
			}
			continue
		}

		cur, err := v.Object(t.ID, kr.Kind, c.Name)
		exists := err == nil
		if err != nil && !errors.Is(err, store.ErrNotFound) {
			return nil, err
		}
		if exists && cur.Writer != writer && !adopts(v, t, kr, cur, p) {
			if made, _ := view.OwnSecret(v, t.ID == t.Parent, cur.Name, &cur); kr.Name == "secret" && made != "" {
				reject(CodeOwnSecret, c.Name, "", "secret %s is the control plane's own, made by %s: nobody else sets, stages, rolls, reveals or destroys it", c.Name, made)
				continue
			}
			reject(CodeWriter, c.Name, "", "its writer is %s", v.ActorName(cur.Writer))
			continue
		}
		if exists {
			w, err := rewriteWarning(v, t, kr, cur, kindHist)
			if err != nil {
				return nil, err
			}
			if w != "" {
				ev.plan.Warnings = append(ev.plan.Warnings, w)
			}
		}
		if c.Op == "delete" {
			// A kind a tenant below the root declared, whose objects nothing converges, has
			// nothing to stop: its delete is a retire (stage 3, slice 2's demonstration).
			own := false
			if kr.Class == kinds.Declared && kr.Converges == "commit" {
				if kt, err := v.TenantByID(kr.Tenant); err == nil && kt.Parent != kt.ID {
					own = true
				}
			}
			// A secret's delete is planned so that a reference to it refuses it by the one rule
			// (P0301), and is then refused as not built (below, after the dependencies): its
			// values would stay in the provider under its name.
			// A gateway's delete is planned so that the routes and tenants that name it refuse
			// it by the one rule (plans/typed-references.md, slice 3).
			// A file_content's delete is planned so that P0409 refuses it by name (shapes11.go).
			if !own && kr.Name != "workload" && kr.Name != "volume" && kr.Name != "route" && kr.Name != "domain" && kr.Name != "gateway" && kr.Name != "secret" && kr.Name != "backup_target" && kr.Name != "file_content" && !(p.Release && (kr.Name == "actor" || kr.Name == "grant" || kr.Name == "node")) && !(p.SignInAdmit && kr.Name == "sign_in") {
				reject(kinds.CodeKindChange, c.Name, "", "delete exists for workloads, volumes, routes, domains, gateways, the backup target and the kinds a tenant below the root declares only in this stage, not %s", kr.Name)
				continue
			}
			if !exists {
				reject(CodeNoObject, c.Name, "", "there is no live %s %s to delete", kr.Name, c.Name)
				continue
			}
			pd := &pending{change: n, kr: kr, vals: cur.Fields, row: entry.Row{Op: entry.Retire, KindRev: cur.KindRev, ID: cur.ID,
				Tenant: t.ID, Name: c.Name, Rev: cur.Rev.Next(gen), Prev: cur.Rev, Writer: writer}}
			objs = append(objs, pd)
			deletes[cur.ID] = pd
			continue
		}
		vals, rej := kinds.Validate(kr, c.Fields)
		for _, r := range rej {
			r.Object = c.Name
			ev.rej = append(ev.rej, r)
		}
		if len(rej) > 0 {
			continue
		}
		if !exists {
			id := c.ID
			if id.IsZero() {
				id = ident.New()
			}
			pd := &pending{change: n, kr: kr, vals: vals, row: entry.Row{Op: entry.Insert, KindRev: kr.ID, ID: id,
				Tenant: t.ID, Name: c.Name, Rev: rev.Revision{Gen: gen, N: 1}, Writer: writer, Source: c.Source, Set: vals}}
			objs = append(objs, pd)
			creates[nameKey{kr.Kind, c.Name}] = pd.row.ID
			continue
		}
		if kr.Name == "workload" {
			// A held workload is lifted only by a changeset that names "hold": "none" (release
			// 7). A put that leaves hold out would lift it by the default, so it is refused.
			if f, ok := kr.FieldByName(kinds.WorkloadHold.Name); ok {
				if hv := cur.Fields[f.ID]; hv.Str != nil && *hv.Str != "" && *hv.Str != "none" {
					if whole, _ := kinds.Defaulted(f, c.Fields); whole {
						reject(CodeHoldLeftOut, c.Name, f.Name, "%s", holdLeftOut(v, kr, cur, *hv.Str))
						continue
					}
				}
			}
		}
		if kr.Name == "volume" {
			// A put that leaves from_backup out of a made volume keeps it (frombackup.go).
			if err := keepSpentFromBackup(v, kr, cur, c.Fields, vals); err != nil {
				return nil, err
			}
		}
		set, old := map[kinds.FieldID]kinds.Value{}, map[kinds.FieldID]kinds.Value{}
		for _, f := range kr.Fields {
			if !kinds.Equal(cur.Fields[f.ID], vals[f.ID]) {
				set[f.ID], old[f.ID] = vals[f.ID], cur.Fields[f.ID]
			}
		}
		if len(set) == 0 {
			ev.plan.Objects = append(ev.plan.Objects, ObjectDiff{Op: "unchanged", Kind: kr.Name, Name: c.Name, ID: cur.ID, Fields: []FieldDiff{}})
			continue
		}
		objs = append(objs, &pending{change: n, kr: kr, vals: vals, row: entry.Row{Op: entry.Update, KindRev: cur.KindRev, ID: cur.ID,
			Tenant: t.ID, Name: c.Name, Rev: cur.Rev.Next(gen), Prev: cur.Rev, Writer: writer, Source: c.Source, Set: set, Old: old}})
	}

	// Kind changes: every object of the kind is read in the kind's revision before the change,
	// so a changeset that changes a kind writes no object of it besides.
	for _, m := range ev.migrations {
		for _, pd := range objs {
			if pd.newKR == nil && pd.kr.Kind == m.ch.From.Kind {
				reject(kinds.CodeStep, pd.row.Name, "", "this changeset changes kind %s; write its objects in another changeset", m.ch.From.Name)
			}
		}
		if err := a.scan(v, t, m, gen, reject); err != nil {
			return nil, err
		}
	}

	// References are resolved once, here, for the entry and for the checks that read a
	// reference's target.
	rr := newRefResolver(v, t, root, creates, deletes)
	rr.line = p.LinePath()
	// The edge: every route the changeset puts or leaves behind is checked against the store
	// after it, and what plan prints under each route is found.
	routeLines, err := a.checkRoutes(v, t, rr, objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) })
	if err != nil {
		return nil, err
	}
	if err := checkNames(v, t, rr, objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) }); err != nil { // names.go
		return nil, err
	}
	volumeLines, err := a.checkVolumes(v, t, rr, objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) })
	if err != nil {
		return nil, err
	}
	backupLines, backupWarns, err := a.checkBackups(v, t, root, objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) }) // backups.go
	if err != nil {
		return nil, err
	}
	ev.plan.Warnings = append(ev.plan.Warnings, backupWarns...)
	checkOutside(objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) })
	fileLines, filesSet := checkFiles(objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) })
	frame, frameWarns, err := frameLines(v, filesSet)
	if err != nil {
		return nil, err
	}
	for name, ls := range frame {
		fileLines[name] = append(fileLines[name], ls...)
	}
	ev.plan.Warnings = append(ev.plan.Warnings, frameWarns...)
	if err := a.checkControllers(v, root, objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) }); err != nil {
		return nil, err
	}
	replaceLines, err := checkReplace(v, t, objs, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) })
	if err != nil {
		return nil, err
	}

	// Secrets: the version each workload runs is recorded, and a secret command's roll moves
	// the workloads that run it. This may add and remove pending objects.
	secretLines, err := a.checkSecrets(v, t, rr, p, cs, writer, gen, &objs, ev, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) })
	if err != nil {
		return nil, err
	}
	// What the two-tenants checks print under an object (secretwriters.go, quota.go).
	more := map[string][]string{}
	if err := checkSecretWriters(v, rr, p, objs, more, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) }); err != nil {
		return nil, err
	}
	// Declared files stored once (files.go, plans/release-11.md, F1). This may add and remove
	// pending objects.
	if err := storeFiles(v, t, root, rr, &objs, ev, fileLines, writer, gen, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) }); err != nil {
		return nil, err
	}

	// References, by the resolver's rule (refs.go): a name this changeset creates resolves to
	// the new object; a name it deletes resolves to nothing; any other name to the live object
	// of that kind in the tenant.
	e := &entry.Entry{V: entry.Format, Gen: gen, Type: entry.ChangesetT}
	rewritten := map[[2]any]bool{} // (from, field) whose refs this entry replaces
	newRefs := map[ident.ID]map[kinds.FieldID][]entry.Ref{}
	for _, pd := range objs {
		if pd.kr.ID == kindKind.ID {
			continue
		}
		// A delete's row writes no reference set: a retiring object keeps the references it
		// has until the entry that writes its tombstone, where the applier removes them
		// (plans/controllers.md, slice 1).
		var fields map[kinds.FieldID]kinds.Value
		if pd.row.Op == entry.Insert || pd.row.Op == entry.Update {
			fields = pd.row.Set
		}
		// One set per identity a written field owns: the field's own, or each reference
		// sub-field's for a list of records (plans/typed-references.md, decision 1).
		byField := map[kinds.FieldID][]entry.Ref{}
		for _, f := range pd.kr.Fields {
			if _, ok := fields[f.ID]; ok {
				for _, id := range kinds.RefFieldIDs(f) {
					byField[id] = []entry.Ref{}
				}
			}
		}
		// The references of the fields written, as the resolver found them: a written field's
		// identities are byField's keys.
		resolved, err := rr.of(pd)
		if err != nil {
			return nil, err
		}
		for _, x := range resolved {
			if _, ok := byField[x.use.Field]; !ok {
				continue
			}
			byField[x.use.Field] = append(byField[x.use.Field], x.ref)
			ev.plan.References = append(ev.plan.References, x.plan)
		}
		for _, f := range pd.kr.Fields {
			for _, id := range kinds.RefFieldIDs(f) {
				refs, ok := byField[id]
				if !ok {
					continue
				}
				e.Refs = append(e.Refs, entry.RefSet{From: pd.row.ID, Field: id, Refs: refs})
				rewritten[[2]any{pd.row.ID, id}] = true
				if newRefs[pd.row.ID] == nil {
					newRefs[pd.row.ID] = map[kinds.FieldID][]entry.Ref{}
				}
				newRefs[pd.row.ID][id] = refs
			}
		}
	}

	// Deletes (plans/controllers.md, slice 1, decisions 1 and 2). A live referrer refuses the
	// delete (P0301), unless this changeset deletes it too or rewrites the field without the
	// target. A retiring referrer does not refuse it: the delete is accepted and waits, and
	// the plan says for what. An object is held while a dependency reference resolves to it
	// from an object this entry does not retire, or while a decision that belongs to it still
	// holds something (holds.go). A delete of an object nothing holds retires it in this
	// entry: a tombstone row follows its retire row. Dependents first: a referrer deleted in
	// the same changeset holds its target exactly when it is held itself.
	depended := map[ident.ID]bool{}
	held := map[ident.ID]bool{}
	type sameSet struct {
		from ident.ID
		line string
	}
	inSet := map[ident.ID][]sameSet{}
	for _, pd := range objs {
		if pd.row.Op != entry.Retire {
			continue
		}
		id := pd.row.ID
		refs, err := v.Referrers(id)
		if err != nil {
			return nil, err
		}
		for _, r := range refs {
			if rewritten[[2]any{r.From.ID, r.Field}] && !targets(newRefs[r.From.ID][r.Field], id) {
				continue
			}
			if deletes[r.From.ID] != nil || r.From.State != store.Live {
				h, err := referrerHold(v, t.ID, r)
				if err != nil {
					return nil, err
				}
				h.State = store.Retiring.String() // as it is once this entry applies
				line := fmt.Sprintf("%s waits for %s", pd.row.Name, h)
				if deletes[r.From.ID] != nil {
					inSet[id] = append(inSet[id], sameSet{r.From.ID, line})
				} else {
					held[id] = true
					ev.plan.Waits = append(ev.plan.Waits, line)
				}
				continue
			}
			fkr, err := v.KindRev(r.From.KindRev)
			if err != nil {
				return nil, err
			}
			through := kinds.RefAt(fieldName(fkr, r.Field), r.Pos)
			if r.From.Tenant != t.ID {
				// A referrer in another tenant: a reference to a kind that lives only in the
				// root (decision 5). A changeset writes one tenant, so it is changed first.
				ft, err := v.TenantByID(r.From.Tenant)
				if err != nil {
					return nil, err
				}
				reject(CodeDepended, pd.row.Name, "", "%s %s %s in %s depends on it through %s; change or delete %s in %s first",
					fkr.Name, r.From.Name, r.From.ID, ft.Path, through, r.From.Name, ft.Path)
			} else {
				reject(CodeDepended, pd.row.Name, "", "%s %s %s depends on it through %s; change or delete %s in the same changeset",
					fkr.Name, r.From.Name, r.From.ID, through, r.From.Name)
			}
			depended[id] = true
		}
		ds, err := decisionHolds(v, id)
		if err != nil {
			return nil, err
		}
		if len(ds) > 0 {
			held[id] = true
		}
	}
	for again := true; again; {
		again = false
		for id := range deletes {
			if held[id] {
				continue
			}
			for _, s := range inSet[id] {
				if held[s.from] {
					held[id], again = true, true
					break
				}
			}
		}
	}
	for _, pd := range objs {
		if pd.row.Op != entry.Retire {
			continue
		}
		for _, s := range inSet[pd.row.ID] {
			if held[s.from] {
				ev.plan.Waits = append(ev.plan.Waits, s.line)
			}
		}
	}
	for id, pd := range deletes {
		if pd.kr.Name == "secret" && !depended[id] {
			reject(CodeSecretOnly, pd.row.Name, "", "a secret object is not deleted by apply or delete in this stage: its values would stay in the provider; destroy each version with nextgen secret destroy %s --version N --tenant %s", pd.row.Name, t.Path)
		}
	}

	// Waiting references to a name this changeset creates resolve in this entry.
	for _, pd := range objs {
		if pd.row.Op != entry.Insert {
			continue
		}
		waiting, err := v.Waiting(t.ID, pd.kr.Kind, pd.row.Name)
		if err != nil {
			return nil, err
		}
		for _, w := range waiting {
			if rewritten[[2]any{w.From.ID, w.Field}] {
				continue
			}
			// A retiring object keeps the references it has and gains none: its waiting
			// reference stays unresolved, so a new object is not held by one on its way out.
			if w.From.State != store.Live {
				continue
			}
			secretWaiting(v, pd, w, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) })
			e.Resolves = append(e.Resolves, entry.Resolve{From: w.From.ID, Field: w.Field, Pos: w.Pos, Target: pd.row.ID})
		}
	}

	// The schema budget.
	need := 0
	for _, kr := range ev.newKindRevs {
		var prev *kinds.KindRev
		for _, m := range ev.migrations {
			if m.ch.To.ID == kr.ID && !kr.Extends.IsZero() {
				prev = &m.ch.From
			}
		}
		need += store.SchemaObjectsDelta(prev, kr)
	}
	if need > 0 {
		have, err := v.SchemaObjects()
		if err != nil {
			return nil, err
		}
		if have+need > a.o.SchemaBudget {
			reject(CodeSchemaBudget, ev.newKindRevs[0].Name, "", "needs %d schema objects; the file has %d of a budget of %d",
				need, have, a.o.SchemaBudget)
		}
	}
	// The tenant budget: the server's own reads walk every tenant (store.ScanBudget), so the
	// count is held here, when the write is planned, and never met at the next start.
	newTenants, tenantKind := 0, ident.ID{}
	for _, pd := range objs {
		if pd.row.Op == entry.Insert && pd.kr.Name == "tenant" {
			newTenants++
			tenantKind = pd.kr.Kind
		}
	}
	if newTenants > 0 {
		have, err := v.LiveCount(tenantKind)
		if err != nil {
			return nil, err
		}
		if have+newTenants > a.o.TenantBudget {
			reject(CodeTenantBudget, "tenant", "", "adds %d tenants; the store holds %d of a budget of %d",
				newTenants, have, a.o.TenantBudget)
		}
	}
	if err := a.budgetTree(v, t, root.ID, objs, reject); err != nil {
		return nil, err
	}
	if err := checkMemory(v, t, rr, objs, more, func(r kinds.Rejection) { ev.rej = append(ev.rej, r) }); err != nil { // quota.go
		return nil, err
	}
	if len(ev.rej) > 0 {
		return ev, nil
	}

	// The rows, the outcomes and the plan's display.
	csID := ident.New()
	stateF, _ := outcomeKR.FieldByName("state")
	for _, pd := range objs {
		e.Rows = append(e.Rows, pd.row)
		ev.objects = append(ev.objects, ObjectResult{Op: string(pd.row.Op), Kind: pd.kr.Name, Name: pd.row.Name, ID: pd.row.ID, Rev: pd.row.Rev})
		// A delete of an object nothing holds retires it here: the tombstone row follows the
		// retire row, so every retired object has a retiring revision. Its writer stays the
		// one who deleted it. The applier removes the object's references with it.
		retired := pd.row.Op == entry.Retire && !held[pd.row.ID]
		if retired {
			tomb := entry.Row{Op: entry.Tombstone, KindRev: pd.row.KindRev, ID: pd.row.ID, Tenant: pd.row.Tenant, Name: pd.row.Name,
				Rev: pd.row.Rev.Next(gen), Prev: pd.row.Rev, Writer: pd.row.Writer}
			e.Rows = append(e.Rows, tomb)
			if ev.retired == nil {
				ev.retired = map[ident.ID]rev.Revision{}
			}
			ev.retired[pd.row.ID] = tomb.Rev
		}
		od := ObjectDiff{Op: string(pd.row.Op), Kind: pd.kr.Name, Name: pd.row.Name, Fields: []FieldDiff{}}
		if pd.row.Op != entry.Insert {
			od.ID = pd.row.ID
		}
		dispKR := pd.kr
		for _, f := range dispKR.Fields {
			nv, ok := pd.row.Set[f.ID]
			if !ok {
				continue
			}
			// A declared file's content is not printed (files.go): the field shows its count and
			// bytes, and the lines under the workload each file's size and digest.
			files := pd.kr.Name == "workload" && f.Name == kinds.WorkloadFiles.Name || pd.kr.Name == "file_content"
			display := kinds.Display
			if files {
				display = filesDisplay
			}
			fd := FieldDiff{ID: f.ID, Name: f.Name, New: display(f, nv)}
			if pd.newKR == nil && pd.change > 0 && pd.row.Op != entry.Retire {
				fd.Default, fd.DefaultIn = kinds.Defaulted(f, cs.Changes[pd.change-1].Fields)
			}
			if ov, ok := pd.row.Old[f.ID]; ok {
				fd.Old = display(f, ov)
				if !files {
					fd.Elements = kinds.ElementChanges(f, ov, nv)
				}
				if pd.kr.Converges == "controller" {
					fd.Effect = derive.Effect(f)
				}
			}
			od.Fields = append(od.Fields, fd)
		}
		if pd.kr.Name == "workload" {
			lc := ""
			if f, ok := pd.kr.FieldByName(kinds.WorkloadLifecycle.Name); ok && pd.vals[f.ID].Str != nil {
				lc = *pd.vals[f.ID].Str
			}
			od.Derives = derive.Lines(string(pd.row.Op), pd.row.Name, lc)
			// A hold set or lifted (release 7): what stops, and what starts.
			if f, ok := pd.kr.FieldByName(kinds.WorkloadHold.Name); ok {
				if nv, set := pd.row.Set[f.ID]; set {
					old, nw := "", ""
					if ov, ok := pd.row.Old[f.ID]; ok && ov.Str != nil {
						old = *ov.Str
					}
					if nv.Str != nil {
						nw = *nv.Str
					}
					inst, err := instanceNow(v, pd)
					if err != nil {
						return nil, err
					}
					od.Derives = append(od.Derives, derive.HoldLines(string(pd.row.Op), pd.row.Name, old, nw, inst)...)
				}
			}
			if f, ok := pd.kr.FieldByName(kinds.WorkloadMemory.Name); ok && pd.vals[f.ID].Int != nil && pd.row.Op != entry.Retire {
				od.Derives = append(od.Derives, derive.MemoryLine(*pd.vals[f.ID].Int))
			}
			od.Derives = append(od.Derives, volumeLines[pd.row.Name]...)
			od.Derives = append(od.Derives, fileLines[pd.row.Name]...)
		}
		if pd.kr.Name == "route" {
			od.Derives = append(od.Derives, routeLines[pd.row.Name]...)
		}
		if pd.kr.Name == "domain" {
			od.Derives = append(od.Derives, routeLines["domain/"+pd.row.Name]...)
		}
		if pd.kr.Name == "gateway" || pd.kr.Name == "identity_provider" { // sign-in at the gateway (signin.go)
			od.Derives = append(od.Derives, routeLines[pd.kr.Name+"/"+pd.row.Name]...)
		}
		if pd.kr.Name == "volume" {
			od.Derives = append(od.Derives, replaceLines[pd.row.Name]...)
		}
		if pd.kr.Name == "volume" || pd.kr.Name == "backup_target" || pd.kr.Name == "workload" { // what becomes of its backups (backups.go)
			od.Derives = append(od.Derives, backupLines[pd.kr.Name+"/"+pd.row.Name]...)
		}
		od.Derives = append(od.Derives, secretLines[pd.kr.Name+"/"+pd.row.Name]...)
		od.Derives = append(od.Derives, more[pd.kr.Name+"/"+pd.row.Name]...)
		ev.plan.Objects = append(ev.plan.Objects, od)

		// The object's earlier progressing outcome, if any, is superseded by this changeset:
		// only the current revision's changeset can hold one.
		if pd.row.Op != entry.Insert && pd.kr.Converges == "controller" {
			rows, err := a.supersede(v, pd.row.ID, csID, gen, outcomesP.ID)
			if err != nil {
				return nil, err
			}
			e.Rows = append(e.Rows, rows...)
		}

		// A put's outcome converges at commit for a kind nothing converges. A delete's
		// converges when the object is retired, for every kind (decision 4): here, when this
		// entry retires it; else by controller:outcomes, once its tombstone is written.
		state := "progressing"
		if pd.kr.Converges == "commit" {
			state = "converged"
		}
		if pd.row.Op == entry.Retire {
			state = "progressing"
			if retired {
				state = "converged"
			}
		}
		vals := map[kinds.FieldID]kinds.Value{}
		for _, f := range outcomeKR.Fields {
			vals[f.ID] = kinds.AbsentValue()
		}
		set := func(name, s string) {
			if f, ok := outcomeKR.FieldByName(name); ok {
				vals[f.ID] = kinds.StrValue(s)
			}
		}
		set("changeset", csID.String())
		set("target", pd.row.ID.String())
		set("target_rev", pd.row.Rev.String())
		vals[stateF.ID] = kinds.StrValue(state)
		e.Rows = append(e.Rows, entry.Row{Op: entry.Insert, KindRev: outcomeKR.ID, ID: ident.New(), Tenant: t.ID,
			Name: pd.row.Name, Rev: rev.Revision{Gen: gen, N: 1}, Writer: outcomesP.ID, Set: vals})
		ev.outcomes++
	}
	// A kind change's move rows, with no outcome each (decision 16), and the references of
	// the fields it drops.
	var known []kinds.KindRev
	for _, m := range ev.migrations {
		for _, r := range m.rows {
			r.KindRev = m.ch.To.ID
			e.Rows = append(e.Rows, r)
		}
		e.Refs = append(e.Refs, m.refs...)
		known = append(known, m.ch.From)
		ev.rewritten += len(m.rows)
	}
	e.KindRevs = ev.newKindRevs
	diff, hash, err := entry.Canonical(e, store.Names(v))
	if err != nil {
		return nil, err
	}
	ev.diff, ev.hash = diff, hash
	ev.plan.Canonical, ev.plan.DiffHash = diff, hash.String()
	if len(objs) == 0 {
		return ev, nil
	}
	e.Changeset = &entry.Changeset{ID: csID, Tenant: t.ID, Writer: writer, Agent: p.AgentID(), Approval: approval,
		DiffHash: hash, Changes: len(objs)}
	if len(ev.migrations) > 0 {
		// The entry is checked as the applier will check it, and its size against the
		// migration limit, before anything is proposed.
		b, err := json.Marshal(e)
		if err != nil {
			return nil, err
		}
		for _, m := range ev.migrations {
			if m.ch.Rewrite {
				m.plan.EntryBytes, m.plan.Limit = len(b), MigrationMaxBytes
			}
		}
		if ev.rewritten > 0 && len(b) > MigrationMaxBytes {
			reject(CodeTooBig, ev.migrations[0].ch.From.Name, "", "the migration's entry is %d bytes, over the limit of %d bytes for a migration (half the entry cap of %d); a kind with this much data cannot change incompatibly in this build",
				len(b), MigrationMaxBytes, entry.MaxBytes)
		}
		check := &entry.Entry{V: e.V, Gen: e.Gen, Type: e.Type, KindRevs: e.KindRevs}
		for _, r := range e.Rows {
			if r.Op == entry.Move {
				check.Rows = append(check.Rows, r)
			}
		}
		if err := store.CheckEntry(check, known); err != nil {
			reject(kinds.CodeNotApplied, ev.migrations[0].ch.From.Name, "", "the entry would not apply: %v", err)
		}
		for _, m := range ev.migrations {
			ev.plan.Migrations = append(ev.plan.Migrations, m.plan)
		}
		if len(ev.rej) > 0 {
			return ev, nil
		}
	}
	ev.entry = e
	return ev, nil
}

func targets(refs []entry.Ref, id ident.ID) bool {
	for _, r := range refs {
		if r.Target == id {
			return true
		}
	}
	return false
}

// fieldName names a field, or a record's sub-field as "field.sub", for people.
func fieldName(kr kinds.KindRev, id kinds.FieldID) string {
	n, _ := kinds.RefFieldName(kr, id)
	return n
}

// kindChange checks a put of a kind object in tenant t. It returns the kind object's insert,
// or its update and the change to an existing kind (slice 3), or nil if the kind is unchanged
// or refused.
func (a *Admitter) kindChange(v store.View, t store.Tenant, kindKind kinds.KindRev, c Change, n int, gen rev.Gen,
	writer ident.ID, reject func(code, object, field, format string, args ...any)) (*pending, *migration, error) {
	if c.Op == "delete" {
		reject(kinds.CodeKindChange, c.Name, "", "deleting a kind is not built in this stage")
		return nil, nil, nil
	}
	var prev *kinds.KindRev
	cur, err := v.Kind(t.ID, c.Name)
	switch {
	case err == nil && cur.Tenant == t.ID:
		prev = &cur
	case err == nil:
		above, terr := v.TenantByID(cur.Tenant)
		if terr != nil {
			return nil, nil, terr
		}
		reject(CodeShadow, c.Name, "", "tenant %s above uses the kind name %s", above.Path, c.Name)
		return nil, nil, nil
	case !errors.Is(err, store.ErrNotFound):
		return nil, nil, err
	}
	if prev == nil {
		// And below: no tenant under t may already use the name.
		below, err := a.kindBelow(v, t, c.Name)
		if err != nil {
			return nil, nil, err
		}
		if below != "" {
			reject(CodeShadow, c.Name, "", "tenant %s below uses the kind name %s", below, c.Name)
			return nil, nil, nil
		}
	}
	in, _ := json.Marshal(c.Fields)
	var got kinds.KindRev
	var ch *kinds.Change
	var rej []kinds.Rejection
	if prev == nil {
		got, rej = kinds.CheckKind(in, nil)
	} else if ch, rej = kinds.CheckKindChange(in, *prev); ch != nil {
		got = ch.To
		if t.ID == t.Parent { // a kind of the root: the seed's fields are the release's
			rej = append(rej, kinds.CheckSeedChange(*prev, ch)...)
		}
	}
	for _, r := range rej {
		if r.Object == "" {
			r.Object = c.Name
		}
		reject(r.Code, r.Object, r.Field, "%s", r.Message)
	}
	if len(rej) > 0 || (prev != nil && ch == nil) {
		return nil, nil, nil // refused, or identical to the kind as it is
	}
	// Reference targets in the kind must exist (ADR 0001), or be the kind itself: a field's
	// own, its element's, and each reference sub-field's of a list of records, named field.sub.
	type refTarget struct{ field, kind string }
	var targets []refTarget
	for _, f := range got.Fields {
		target := f.Type.Ref
		if f.Type.Elem != nil {
			target = f.Type.Elem.Ref
		}
		targets = append(targets, refTarget{f.Name, target})
		if kinds.IsRecordList(f.Type) {
			for _, s := range f.Type.Elem.Fields {
				if s.Type.Base == "ref" {
					targets = append(targets, refTarget{f.Name + "." + s.Name, s.Type.Ref})
				}
			}
		}
	}
	for _, rt := range targets {
		if rt.kind == "" || rt.kind == c.Name {
			continue
		}
		if _, err := v.Kind(t.ID, rt.kind); errors.Is(err, store.ErrNotFound) {
			reject(CodeNoKind, c.Name, rt.field, "refers to the kind %q, which tenant %s cannot see", rt.kind, t.Path)
		} else if err != nil {
			return nil, nil, err
		}
	}
	if ch == nil {
		got.ID, got.Kind, got.Name, got.Tenant = ident.New(), ident.New(), c.Name, t.ID
		vals := got.ObjectValues(kindKind)
		return &pending{change: n, kr: kindKind, vals: vals, row: entry.Row{Op: entry.Insert, KindRev: kindKind.ID,
			ID: got.Kind, Tenant: t.ID, Name: c.Name, Rev: rev.Revision{Gen: gen, N: 1}, Writer: writer, Set: vals},
			newKR: &got}, nil, nil
	}
	// A change to the kind: its object's update, written by the person who changes it, and
	// the new revision, with an identity of its own.
	obj, err := v.Object(t.ID, kindKind.Kind, c.Name)
	if err != nil {
		return nil, nil, err
	}
	ch.To.ID = ident.New()
	got = ch.To
	vals := got.ObjectValues(kindKind)
	set, old := map[kinds.FieldID]kinds.Value{}, map[kinds.FieldID]kinds.Value{}
	for _, f := range kindKind.Fields {
		if !kinds.Equal(obj.Fields[f.ID], vals[f.ID]) {
			set[f.ID], old[f.ID] = vals[f.ID], obj.Fields[f.ID]
		}
	}
	pd := &pending{change: n, kr: kindKind, vals: vals, row: entry.Row{Op: entry.Update, KindRev: obj.KindRev, ID: obj.ID,
		Tenant: t.ID, Name: c.Name, Rev: obj.Rev.Next(gen), Prev: obj.Rev, Writer: writer, Source: c.Source, Set: set, Old: old},
		newKR: &got}
	return pd, &migration{ch: ch, pd: pd, obj: obj}, nil
}

// entryKindRev records a kind revision the changeset creates.
func (ev *evaluation) entryKindRev(pd *pending) {
	if pd.newKR != nil {
		ev.newKindRevs = append(ev.newKindRevs, *pd.newKR)
	}
}

// kindBelow returns the path of a tenant under t that holds a kind named name, or "".
func (a *Admitter) kindBelow(v store.View, t store.Tenant, name string) (string, error) {
	ids, err := v.KindTenants(name)
	if err != nil {
		return "", err
	}
	for _, id := range ids {
		if id == t.ID {
			continue
		}
		cur := id
		for depth := 0; depth <= 64; depth++ {
			u, err := v.TenantByID(cur)
			if err != nil {
				return "", err
			}
			if u.ID == u.Parent { // the root
				break
			}
			if u.Parent == t.ID {
				below, err := v.TenantByID(id)
				if err != nil {
					return "", err
				}
				return below.Path, nil
			}
			cur = u.Parent
		}
	}
	return "", nil
}

// supersede writes the updates that mark target's progressing outcomes superseded by the
// changeset csID. It reads the outcomes of the changeset that wrote target's current revision.
func (a *Admitter) supersede(v store.View, target, csID ident.ID, gen rev.Gen, outcomes ident.ID) ([]entry.Row, error) {
	cur, err := v.ObjectByID(target)
	if err != nil {
		return nil, err
	}
	if cur.Changeset.IsZero() {
		return nil, nil
	}
	outs, err := v.Outcomes(cur.Changeset)
	if err != nil {
		return nil, err
	}
	var rows []entry.Row
	for _, o := range outs {
		kr, err := v.KindRev(o.KindRev)
		if err != nil {
			return nil, err
		}
		get := func(name string) string {
			f, _ := kr.FieldByName(name)
			if s := o.Fields[f.ID].Str; s != nil {
				return *s
			}
			return ""
		}
		if get("target") != target.String() || get("state") != "progressing" {
			continue
		}
		stateF, _ := kr.FieldByName("state")
		byF, _ := kr.FieldByName("superseded_by")
		set := map[kinds.FieldID]kinds.Value{stateF.ID: kinds.StrValue("superseded"), byF.ID: kinds.StrValue(csID.String())}
		old := map[kinds.FieldID]kinds.Value{stateF.ID: o.Fields[stateF.ID], byF.ID: o.Fields[byF.ID]}
		rows = append(rows, entry.Row{Op: entry.Update, KindRev: o.KindRev, ID: o.ID, Tenant: o.Tenant, Name: o.Name,
			Rev: o.Rev.Next(gen), Prev: o.Rev, Writer: outcomes, Set: set, Old: old})
	}
	return rows, nil
}

// adopts says whether controller p may become the writer of cur, a secret someone else made:
// only in the root tenant, only under the name reserved for that controller, and only once
// every version in it has been destroyed, so no value anyone chose remains. It is how a name
// taken before names were reserved comes back to the control plane (view/ownsecrets.go).
func adopts(v store.View, t store.Tenant, kr kinds.KindRev, cur store.Object, p authz.Principal) bool {
	if kr.Name != "secret" || t.ID != t.Parent || p.Controller == "" || derive.ReservedSecret(cur.Name) != p.Controller {
		return false
	}
	okr, err := v.KindRev(cur.KindRev)
	if err != nil {
		return false
	}
	_, versions := view.SecretVersions(okr, cur)
	for _, x := range versions {
		if x.DestroyedAt == "" {
			return false
		}
	}
	return true
}
