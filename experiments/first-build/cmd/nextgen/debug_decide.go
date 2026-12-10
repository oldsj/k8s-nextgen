package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// debugDecide runs Decide in-process on a fresh store: the seed, a tenant and a workload by the
// owner, a node session, then controller:instances places the workload's instance. It prints
// committed, then replayed for the same request, then D0101 for an update from a stale
// revision.
func debugDecide(args []string) int {
	fs := flag.NewFlagSet("debug decide", flag.ContinueOnError)
	dir := fs.String("dir", "", "the store's directory; empty for a new temporary one, removed after")
	if err := fs.Parse(args); err != nil {
		return exitError
	}
	if err := runDecide(*dir); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug decide:", err)
		return exitError
	}
	return exitOK
}

func runDecide(dir string) error {
	if dir == "" {
		d, err := os.MkdirTemp("", "nextgen-decide.")
		if err != nil {
			return err
		}
		defer os.RemoveAll(d)
		dir = d
	}
	s, err := store.Open(dir, store.Options{})
	if err != nil {
		return err
	}
	defer s.Close()
	fatal := errors.New("")
	adm := admission.New(s, fairq.New(fairq.Options{}), admission.Options{Fatal: func(err error) { fatal = err }})
	ctx := context.Background()
	if _, err := adm.Run(ctx); err != nil {
		return err
	}
	owner := authz.Principal{Person: "owner", Roles: []string{"admin"}}
	apply := func(tenant, js string) (admission.Result, error) {
		var cs admission.Changeset
		if err := json.Unmarshal([]byte(js), &cs); err != nil {
			return admission.Result{}, err
		}
		return adm.Apply(ctx, owner, admission.ApplyRequest{Tenant: tenant, RequestID: ident.New(), Changeset: &cs})
	}
	if _, err := apply(kinds.RootTenant, `{"changes":[{"op":"put","kind":"tenant","name":"demo"}]}`); err != nil {
		return fmt.Errorf("tenant demo: %w", err)
	}
	wr, err := apply(kinds.RootTenant+"/demo", `{"changes":[{"op":"put","kind":"workload","name":"api","fields":
		{"image":"docker.io/library/busybox:1.37","command":["sleep","3600"],"ports":[{"port":8080}],"env":{"DB_HOST":"db.internal"}}}]}`)
	if err != nil {
		return fmt.Errorf("workload api: %w", err)
	}
	workload := wr.Objects[0]
	fmt.Printf("owner applied workload api %s rev %s at index %s\n", workload.ID, workload.Rev, wr.Index)

	raw := func(v any) json.RawMessage { b, _ := json.Marshal(v); return b }
	dec := causing{adm, s}
	sessions := authz.Principal{Controller: admission.Sessions}
	sr, err := dec.Decide(ctx, sessions, admission.Decision{RequestID: ident.New(), Reason: "fake-a joined",
		Rows: []admission.DecisionRow{{Op: "insert", Kind: "node_session", Name: "fake-a", Fields: map[string]json.RawMessage{
			"node": raw("fake-a"), "incarnation": raw(ident.New().String()), "agent": raw("debug decide")}}}})
	if err != nil {
		return fmt.Errorf("node_session: %w", err)
	}
	fmt.Printf("controller:sessions: node_session fake-a at index %s\n", sr.Index)

	// The first placement: an instance and its placement, naming each other by identity.
	instances := authz.Principal{Controller: admission.Instances}
	instID, placeID := ident.New(), ident.New()
	d := admission.Decision{Tenant: tenantOf(s, workload.ID), RequestID: ident.New(), Target: workload.ID,
		Reason: "first placement of api/0 on fake-a",
		Rows: []admission.DecisionRow{
			{Op: "insert", Kind: "instance", ID: instID, Name: "api/0", Fields: map[string]json.RawMessage{
				"generation": raw(1), "placement": raw(placeID.String()), "state": raw("placed"), "node": raw("fake-a")}},
			{Op: "insert", Kind: "placement", ID: placeID, Name: "api/0.1", Fields: map[string]json.RawMessage{
				"instance": raw(instID.String()), "node": raw("fake-a"), "generation": raw(1), "reason": raw("first"),
				"image": raw("ignored: admission copies it")}},
		}}
	d = dec.cause(ctx, instances, d) // once: the same request again must carry the same cause
	res, err := dec.Decide(ctx, instances, d)
	if err != nil {
		return fmt.Errorf("the first placement: %w", err)
	}
	if res.Replayed {
		return errors.New("the first placement was a replay")
	}
	fmt.Printf("committed decision %s at index %s: %s\n", res.Decision, res.Index, objects(res))
	if err := showPlacement(s, placeID); err != nil {
		return err
	}

	again, err := dec.Decide(ctx, instances, d)
	if err != nil {
		return fmt.Errorf("the same request again: %w", err)
	}
	if !again.Replayed || again.Decision != res.Decision {
		return fmt.Errorf("the same request again was not replayed: %+v", again)
	}
	fmt.Printf("replayed decision %s from index %s\n", again.Decision, again.Index)

	// An update from the instance's current revision, then one from the revision before it.
	first := res.Objects[0].Rev
	up := func(prev rev.Revision, state string) (admission.Result, error) {
		return dec.Decide(ctx, instances, admission.Decision{Tenant: d.Tenant, RequestID: ident.New(), Target: workload.ID,
			Reason: "api/0 is " + state, Rows: []admission.DecisionRow{{Op: "update", Kind: "instance", ID: instID, Prev: prev,
				Fields: map[string]json.RawMessage{"state": raw(state)}}}})
	}
	ok, err := up(first, "stopped")
	if err != nil {
		return fmt.Errorf("the update from %s: %w", first, err)
	}
	fmt.Printf("committed update of api/0 from rev %s to %s\n", first, ok.Objects[0].Rev)
	_, err = up(first, "placed")
	var rj *admission.Rejected
	if !errors.As(err, &rj) || len(rj.Rejections) == 0 || rj.Rejections[0].Code != admission.CodeStale {
		return fmt.Errorf("the update from the stale %s was not refused with D0101: %v", first, err)
	}
	fmt.Println(rj.Rejections[0])

	// The other refusals, each a decision that must not commit.
	cur := ok.Objects[0].Rev
	refuse := func(want string, p authz.Principal, dd admission.Decision) error {
		dd.Tenant, dd.RequestID = d.Tenant, ident.New()
		if dd.Target.IsZero() {
			dd.Target = workload.ID
		}
		_, err := dec.Decide(ctx, p, dd)
		var rj *admission.Rejected
		if !errors.As(err, &rj) || rj.Rejections[0].Code != want {
			return fmt.Errorf("want %s, got %v", want, err)
		}
		fmt.Println(rj.Rejections[0])
		return nil
	}
	diagnoses := authz.Principal{Controller: admission.Diagnoses}
	newPlacement := func(gen int, node string) admission.DecisionRow {
		return admission.DecisionRow{Op: "insert", Kind: "placement", Name: "api/0.x", Fields: map[string]json.RawMessage{
			"instance": raw(instID.String()), "node": raw(node), "generation": raw(gen), "reason": raw("failure")}}
	}
	diag := func(code string, facts map[string]string) admission.DecisionRow {
		return admission.DecisionRow{Op: "insert", Kind: "diagnosis", Name: "api/0", Fields: map[string]json.RawMessage{
			"target_rev": raw(workload.Rev.String()), "code": raw(code), "state": raw("open"), "facts": raw(facts)}}
	}
	for _, c := range []struct {
		code string
		p    authz.Principal
		d    admission.Decision
	}{
		{admission.CodeDecWriter, diagnoses, admission.Decision{Reason: "not mine", Rows: []admission.DecisionRow{{Op: "update",
			Kind: "instance", ID: instID, Prev: cur, Fields: map[string]json.RawMessage{"state": raw("placed")}}}}},
		{admission.CodeGeneration, instances, admission.Decision{Reason: "skips a generation", Rows: []admission.DecisionRow{newPlacement(3, "fake-a")}}},
		{admission.CodeNoSession, instances, admission.Decision{Reason: "no such node", Rows: []admission.DecisionRow{newPlacement(2, "fake-z")}}},
		{admission.CodeFacts, diagnoses, admission.Decision{Reason: "undeclared", Rows: []admission.DecisionRow{diag("R0199", map[string]string{})}}},
		{admission.CodeFacts, diagnoses, admission.Decision{Reason: "a fact missing", Rows: []admission.DecisionRow{
			diag("R0104", map[string]string{"workload": "api", "code": "1", "ran": "4000"})}}},
	} {
		if err := refuse(c.code, c.p, c.d); err != nil {
			return err
		}
	}
	dr, err := dec.Decide(ctx, diagnoses, admission.Decision{Tenant: d.Tenant, RequestID: ident.New(), Target: workload.ID,
		Reason: "api exited after ready", Rows: []admission.DecisionRow{diag("R0104",
			map[string]string{"workload": "api", "code": "1", "ran": "4000", "ready_for": "3000"})}})
	if err != nil {
		return fmt.Errorf("a well-formed diagnosis: %w", err)
	}
	fmt.Printf("committed diagnosis R0104 at index %s\n", dr.Index)

	// The owner deletes the workload: nothing new is placed for it, and retirement tombstones it.
	del, err := apply(kinds.RootTenant+"/demo", `{"changes":[{"op":"delete","kind":"workload","name":"api"}]}`)
	if err != nil {
		return fmt.Errorf("delete api: %w", err)
	}
	if err := refuse(admission.CodeTarget, instances, admission.Decision{Reason: "after the delete",
		Rows: []admission.DecisionRow{newPlacement(2, "fake-a")}}); err != nil {
		return err
	}
	retire := authz.Principal{Controller: admission.Retirement}
	tr, err := dec.Decide(ctx, retire, admission.Decision{Tenant: d.Tenant, RequestID: ident.New(), Target: workload.ID,
		Reason: "api/0 stopped", Rows: []admission.DecisionRow{{Op: "tombstone", Kind: "workload", ID: workload.ID, Name: "api", Prev: del.Objects[0].Rev}}})
	if err != nil {
		return fmt.Errorf("the tombstone: %w", err)
	}
	fmt.Printf("committed tombstone of workload api at index %s\n", tr.Index)
	v, err := s.Read(ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	o, err := v.ObjectByID(workload.ID)
	if err != nil {
		v.Close()
		return err
	}
	fmt.Printf("workload api is %s, writer %s\n", o.State, o.Writer)
	recs, err := v.Decisions(rev.Index{}, store.DecisionFilter{Target: workload.ID}, 0)
	v.Close()
	if err != nil {
		return err
	}
	fmt.Printf("%d decisions about workload api\n", len(recs))
	if fatal.Error() != "" {
		return fatal
	}
	return nil
}

func tenantOf(s store.Store, id ident.ID) ident.ID {
	v, err := s.Read(context.Background(), store.DefaultBudget)
	if err != nil {
		return ident.ID{}
	}
	defer v.Close()
	o, err := v.ObjectByID(id)
	if err != nil {
		return ident.ID{}
	}
	return o.Tenant
}

func objects(r admission.Result) string {
	out := ""
	for i, o := range r.Objects {
		if i > 0 {
			out += ", "
		}
		out += fmt.Sprintf("%s %s %s rev %s", o.Op, o.Kind, o.Name, o.Rev)
	}
	return out
}

// showPlacement prints the placement's copied facts, as admission filled them.
func showPlacement(s store.Store, id ident.ID) error {
	v, err := s.Read(context.Background(), store.DefaultBudget)
	if err != nil {
		return err
	}
	defer v.Close()
	o, err := v.ObjectByID(id)
	if err != nil {
		return err
	}
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return err
	}
	for _, name := range []string{"image", "ports", "workload_rev"} {
		f, _ := kr.FieldByName(name)
		fmt.Printf("  placement %s %s = %s\n", o.Name, name, kinds.Display(f, o.Fields[f.ID]))
	}
	return nil
}

// causing proposes a decision with the cause admission requires of a controller that runs on
// the runtime (D0109): here the start of the control plane, read at the store's index, with
// the revision of the controller's declaration.
type causing struct {
	adm *admission.Admitter
	s   store.Store
}

func (c causing) cause(ctx context.Context, p authz.Principal, d admission.Decision) admission.Decision {
	v, err := c.s.Read(ctx, store.DefaultBudget)
	if err != nil {
		return d
	}
	defer v.Close()
	if decl, ok, err := admission.Declaration(v, p.Controller); err == nil && ok && decl.Runs == kinds.RunsRuntime && d.Trigger == nil {
		d.Trigger, d.ReadAt, d.DeclRev = &entry.Trigger{Kind: entry.TriggerStart}, v.Index(), decl.Rev
	}
	return d
}

func (c causing) Decide(ctx context.Context, p authz.Principal, d admission.Decision) (admission.Result, error) {
	return c.adm.Decide(ctx, p, c.cause(ctx, p, d))
}
