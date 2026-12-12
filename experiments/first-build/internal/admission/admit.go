package admission

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Plan evaluates a changeset on its own view, outside the queue, and proposes nothing.
func (a *Admitter) Plan(ctx context.Context, p authz.Principal, r PlanRequest) (Plan, error) {
	v, err := a.s.Read(ctx, a.budget(&r.Changeset, false))
	if err != nil {
		return Plan{}, err
	}
	defer v.Close()
	if err := mayWrite(v, p, r.Tenant, authz.Plan); err != nil { // grants.go
		return Plan{}, err
	}
	ev, err := a.evaluate(v, p, r.Tenant, r.Changeset, ident.ID{})
	if err != nil {
		return Plan{}, err
	}
	pl := ev.plan
	pl.Rejections = append([]kinds.Rejection{}, ev.rej...)
	if pl.Objects == nil {
		pl.Objects = []ObjectDiff{}
	}
	if pl.References == nil {
		pl.References = []RefPlan{}
	}
	return pl, nil
}

// Apply admits a changeset, or the changeset an approval holds, in one turn.
func (a *Admitter) Apply(ctx context.Context, p authz.Principal, r ApplyRequest) (Result, error) {
	if (r.Changeset == nil) == r.Approval.IsZero() {
		return Result{}, &Rejected{[]kinds.Rejection{{Code: CodeOp, Message: "give a changeset or an approval, not both or neither"}}}
	}
	pass := mayPass(r.Changeset)
	if !r.Approval.IsZero() {
		pass = a.approvalMayPass(ctx, r.Approval)
	}
	return a.turn(ctx, p, r.Tenant, a.budget(r.Changeset, !r.Approval.IsZero()), pass, r.RequestID, func(ctx context.Context, v store.View) (*entry.Entry, Result, error) {
		p, err := a.resolve(v, p)
		if err != nil {
			return nil, Result{}, err
		}
		if err := mayWrite(v, p, r.Tenant, authz.Apply); err != nil { // grants.go
			return nil, Result{}, err
		}
		content := contentHash("apply", r.Tenant, r.Changeset, r.Approval)
		if res, done, err := a.replay(v, p, r.RequestID, content); done || err != nil {
			return nil, res, err
		}
		cs := r.Changeset
		var approved *store.ApprovalRecord
		if !r.Approval.IsZero() {
			ap, err := v.Approval(r.Approval)
			if errors.Is(err, store.ErrNotFound) {
				return nil, Result{}, reject(CodeNoApproval, "", "no approval %s", r.Approval)
			}
			if err != nil {
				return nil, Result{}, err
			}
			t, err := v.Tenant(r.Tenant)
			if err != nil || t.ID != ap.Tenant {
				return nil, Result{}, reject(CodeNoApproval, "", "approval %s is for another tenant", r.Approval)
			}
			// An approval is for a named proposer: only they, directly or through their agent,
			// apply it, and they are the writer of what it creates.
			if ap.For != p.WriterID() {
				return nil, Result{}, reject(CodeNotFor, "", "approval %s is for %s; only %s, or an agent acting for them, may apply it",
					r.Approval, v.ActorName(ap.For), v.ActorName(ap.For))
			}
			if err := approverHolds(v, ap, t.Path); err != nil { // grants.go
				return nil, Result{}, err
			}
			cs = &Changeset{}
			if err := json.Unmarshal(ap.Input, cs); err != nil {
				return nil, Result{}, fmt.Errorf("approval %s: its input: %w", r.Approval, err)
			}
			approved = &ap
		}
		ev, err := a.evaluate(v, p, r.Tenant, *cs, r.Approval)
		if err != nil {
			return nil, Result{}, err
		}
		if len(ev.rej) > 0 {
			return nil, Result{}, &Rejected{ev.rej}
		}
		if approved != nil && approved.DiffHash != ev.hash {
			return nil, Result{}, reject(CodeApprovalDiff, "", "the diff is not the one approved in %s\n%s", r.Approval,
				describeDiff(v, approved.Diff, ev.diff))
		}
		res := ev.result()
		if res.Objects == nil {
			res.Objects = []ObjectResult{}
		}
		if ev.entry == nil {
			res.Unchanged = true
			return nil, res, nil
		}
		res.Changeset = ev.entry.Changeset.ID
		if err := a.request(ev.entry, p, r.RequestID, content, res); err != nil {
			return nil, Result{}, err
		}
		ev.entry.Changeset.RequestID = r.RequestID
		return ev.entry, res, nil
	})
}

// Approve evaluates a changeset in a turn and commits an approval entry holding its input, its
// canonical diff and the diff's hash.
func (a *Admitter) Approve(ctx context.Context, p authz.Principal, r ApproveRequest) (Result, error) {
	return a.turn(ctx, p, r.Tenant, a.budget(&r.Changeset, false), false, r.RequestID, func(ctx context.Context, v store.View) (*entry.Entry, Result, error) {
		p, err := a.resolve(v, p)
		if err != nil {
			return nil, Result{}, err
		}
		if err := mayWrite(v, p, r.Tenant, authz.Approve); err != nil { // grants.go; the proposer is checked when it applies
			return nil, Result{}, err
		}
		content := contentHash("approve", r.Tenant, &r.Changeset, ident.ID{})
		if r.For != "" {
			content = contentHash("approve for "+r.For, r.Tenant, &r.Changeset, ident.ID{})
		}
		if res, done, err := a.replay(v, p, r.RequestID, content); done || err != nil {
			return nil, res, err
		}
		// The diff is evaluated as the proposer will apply it: they are the writer.
		forID, as := p.WriterID(), p
		if r.For != "" {
			if forID, err = proposer(v, r.For); err != nil {
				return nil, Result{}, err
			}
			// The approver's line bounds what a refusal names (names.go, routes.go).
			as = authz.Principal{Person: r.For, ID: forID, Tenant: p.Tenant}
		}
		ev, err := a.evaluate(v, as, r.Tenant, r.Changeset, ident.ID{})
		if err != nil {
			return nil, Result{}, err
		}
		if len(ev.rej) > 0 {
			return nil, Result{}, &Rejected{ev.rej}
		}
		input, err := json.Marshal(r.Changeset)
		if err != nil {
			return nil, Result{}, err
		}
		ap := &entry.Approval{ID: ident.New(), Tenant: ev.tenant.ID, Writer: p.WriterID(), Agent: p.AgentID(), For: forID,
			Input: input, Diff: ev.diff, DiffHash: ev.hash, Policies: []string{}}
		e := &entry.Entry{V: entry.Format, Gen: v.Index().Gen, Type: entry.ApprovalT, Approval: ap}
		res := Result{Approval: ap.ID, Objects: ev.objects}
		if res.Objects == nil {
			res.Objects = []ObjectResult{}
		}
		if err := a.request(e, p, r.RequestID, content, res); err != nil {
			return nil, Result{}, err
		}
		return e, res, nil
	})
}

type turnFunc func(ctx context.Context, v store.View) (*entry.Entry, Result, error)

// budget is the read budget of a changeset's turn. A change to a kind reads every object of
// it in one read (slice 3), as the server's own walks do, under store.ScanBudget; so does an
// approval's turn, whose changeset is read inside it.
func (a *Admitter) budget(cs *Changeset, approval bool) store.Budget {
	if approval {
		return store.ScanBudget
	}
	if cs != nil {
		for _, c := range cs.Changes {
			if c.Kind == "kind" {
				return store.ScanBudget
			}
		}
	}
	return a.o.Budget
}

// turn waits for the actor's turn in the tenant, runs f on a fresh view, and proposes what f
// returns. Once the turn starts it runs to its reply whatever the client does. A person's or
// agent's request is refused before it queues while its tenant's write budget is spent,
// unless pass says its changeset may be one a spent budget never refuses, or its request ID
// has a stored reply, which its turn returns (budget.go).
func (a *Admitter) turn(ctx context.Context, p authz.Principal, tenant string, b store.Budget, pass bool, id ident.ID, f turnFunc) (Result, error) {
	key, err := a.key(ctx, p, tenant)
	if err != nil {
		return Result{}, err
	}
	if !pass {
		if err := a.budgetBefore(ctx, key, p, id); err != nil {
			return Result{}, err
		}
	}
	return a.run(ctx, key, b, f)
}

// ancestors are a tenant's ancestors from the root down, the root included and the tenant
// left out, for the fair queue. A tenant it cannot read goes directly under the queue's top.
func (a *Admitter) ancestors(ctx context.Context, tenant ident.ID) ([]ident.ID, error) {
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	var up []ident.ID
	t, err := v.TenantByID(tenant)
	for i := 0; err == nil && t.Parent != t.ID && i < 64; i++ {
		if t, err = v.TenantByID(t.Parent); err == nil {
			up = append(up, t.ID)
		}
	}
	if errors.Is(err, store.ErrNotFound) {
		return nil, reject(CodeNoTenant, tenant.String(), "no such tenant")
	}
	if err != nil {
		// A failed read must not flatten the tree: the request would queue as a top-level
		// tenant beside every real one. It is refused, and the client retries.
		return nil, fmt.Errorf("the tenant's ancestry could not be read: %w", err)
	}
	slices.Reverse(up)
	return up, nil
}

// run waits for key's turn, runs f on a fresh view, and proposes what f returns.
func (a *Admitter) run(ctx context.Context, key fairq.Key, b store.Budget, f turnFunc) (Result, error) {
	up, err := a.ancestors(ctx, key.Tenant)
	if err != nil {
		return Result{}, err
	}
	t, err := a.q.WaitIn(ctx, up, key)
	if err != nil {
		return Result{}, err
	}
	defer t.End()
	ctx = context.WithoutCancel(ctx)
	v, err := a.s.Read(ctx, b)
	if err != nil {
		return Result{}, err
	}
	e, res, err := f(ctx, v)
	if err != nil || e == nil {
		v.Close()
		return res, err
	}
	enc, err := entry.Encode(e)
	if errors.Is(err, entry.ErrTooBig) || err == nil && len(enc) > entry.MaxBytes {
		// An update carries each changed field's old value as well as its new one, so the
		// limit is on old and new together: an object over about half the cap can be updated
		// only by shrinking it a lot, or deleted.
		v.Close()
		why := ""
		for _, r := range e.Rows {
			if len(r.Old) > 0 {
				why = "; an update counts each changed field's old value as well as its new one"
				break
			}
		}
		return Result{}, reject(CodeTooBig, "", "the entry is %d bytes, over the limit of %d%s", len(enc), entry.MaxBytes, why)
	} else if err != nil {
		v.Close()
		return Result{}, err
	}
	// The write budget, against the turn's view: the one check that decides (budget.go).
	err = a.budgetInTurn(v, e, len(enc))
	v.Close()
	if err != nil {
		return Result{}, err
	}
	crashpoint.Hit("admit-propose")
	cctx, cancel := context.WithTimeout(ctx, a.o.CommitDeadline)
	defer cancel()
	c, err := a.s.Commit(cctx, e)
	if err != nil {
		a.o.Fatal(fmt.Errorf("the entry's fate is unknown (commit deadline %v): %w", a.o.CommitDeadline, err))
		return Result{}, err
	}
	if c.Failed != "" {
		return Result{}, fmt.Errorf("the entry failed to apply at index %s: %s", c.Index, c.Failed)
	}
	res.Index = c.Index
	return res, nil
}

// key is a changeset's turn in the fair queue: the tenant's identity and the actor. A tenant
// that does not resolve is refused P0204 here, before it takes a turn: queued under no tenant,
// it would rank beside every real tenant at the top of the tree. A failed read is an error, for
// the same reason.
func (a *Admitter) key(ctx context.Context, p authz.Principal, tenant string) (fairq.Key, error) {
	key := fairq.Key{Actor: p.Actor()}
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return key, err
	}
	defer v.Close()
	t, err := v.Tenant(tenant)
	if errors.Is(err, store.ErrNotFound) {
		return key, reject(CodeNoTenant, tenant, "no such tenant")
	}
	if err != nil {
		return key, err
	}
	key.Tenant = t.ID
	return key, nil
}

// replay returns the stored reply if (actor, id) has one for the same content, and P0701 if
// it has one for other content.
func (a *Admitter) replay(v store.View, p authz.Principal, id ident.ID, content entry.Hash) (Result, bool, error) {
	if id.IsZero() {
		return Result{}, false, nil
	}
	sr, ok, err := v.Request(p.ID, id)
	if err != nil || !ok {
		return Result{}, false, err
	}
	if sr.Content != content {
		return Result{}, true, reject(CodeRequestID, "", "request ID %s was used by %s for other content, at index %s", id, p.Actor(), sr.Index)
	}
	var res Result
	if err := json.Unmarshal(sr.Reply, &res); err != nil {
		return Result{}, true, fmt.Errorf("request %s: its stored reply: %w", id, err)
	}
	res.Replayed, res.Index = true, sr.Index
	return res, true, nil
}

// request stores the reply under (actor, id) in the entry. The log index is read from the
// stored row on a replay, never patched into the reply.
func (a *Admitter) request(e *entry.Entry, p authz.Principal, id ident.ID, content entry.Hash, res Result) error {
	if id.IsZero() {
		return nil
	}
	reply, err := json.Marshal(res)
	if err != nil {
		return err
	}
	e.Request = &entry.Request{Actor: p.ID, ID: id, Content: content, Reply: reply}
	return nil
}

// contentHash is the SHA-256 of canonical JSON of the operation (apply or approve), so one
// request ID cannot answer both, the tenant, the changeset as received, and
// the approval it names (decision 3).
func contentHash(op, tenant string, cs *Changeset, approval ident.ID) entry.Hash {
	b, _ := json.Marshal(struct {
		Op        string     `json:"op"`
		Tenant    string     `json:"tenant"`
		Changeset *Changeset `json:"changeset"`
		Approval  ident.ID   `json:"approval,omitzero"`
	}{op, tenant, cs, approval})
	if c, err := kinds.Canonical(b); err == nil {
		b = c
	}
	return entry.Sum(b)
}

func reject(code, object, format string, args ...any) error {
	return &Rejected{[]kinds.Rejection{{Code: code, Object: object, Message: fmt.Sprintf(format, args...)}}}
}

// Figures are admission's and the queue's figures, for status.
func (a *Admitter) Figures() []store.Figure {
	st := a.q.Stats()
	waiting := 0
	for _, n := range st.Waiting {
		waiting += n
	}
	ms := func(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }
	return []store.Figure{
		{Name: "admit_commit_deadline_ms", Value: a.o.CommitDeadline.Milliseconds()},
		{Name: "admit_schema_budget", Value: a.o.SchemaBudget},
		{Name: "admit_turns", Value: st.Served},
		{Name: "admit_waiting", Value: waiting},
		{Name: "admit_over_share", Value: st.OverShare},
		{Name: "admit_recent_turns", Value: st.RecentTurns},
		{Name: "admit_recent_p50_ms", Value: ms(st.RecentP50)},
		{Name: "admit_recent_max_ms", Value: ms(st.RecentMax)},
		{Name: "admit_budget_refused_before", Value: a.bf.before.Load()},
		{Name: "admit_budget_refused_in_turn", Value: a.bf.inTurn.Load()},
	}
}

// TenantPath names a tenant by path, for messages such as Q0101's.
func (a *Admitter) TenantPath(ctx context.Context, id ident.ID) string {
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return id.String()
	}
	defer v.Close()
	t, err := v.TenantByID(id)
	if err != nil {
		return id.String()
	}
	return t.Path
}

// describeDiff names what differs between an approved canonical diff and the current one, a
// line per field or reference, then prints both.
func describeDiff(v store.View, approved, now json.RawMessage) string {
	type cobj struct {
		Op     string                     `json:"op"`
		Tenant string                     `json:"tenant"`
		Kind   string                     `json:"kind"`
		Name   string                     `json:"name"`
		ID     any                        `json:"id"`
		Fields map[string]json.RawMessage `json:"fields"`
		Refs   []struct {
			Field kinds.FieldID   `json:"field"`
			Pos   int             `json:"pos"`
			Name  string          `json:"name"`
			To    json.RawMessage `json:"to"`
		} `json:"refs"`
	}
	type cdiff struct {
		Objects  []cobj          `json:"objects"`
		Resolves json.RawMessage `json:"resolves"`
	}
	var a, b cdiff
	json.Unmarshal(approved, &a)
	json.Unmarshal(now, &b)
	key := func(o cobj) string { return o.Tenant + "/" + o.Kind + "/" + o.Name }
	fieldName := func(o cobj, id kinds.FieldID) string {
		if t, err := v.Tenant(o.Tenant); err == nil {
			if kr, err := v.Kind(t.ID, o.Kind); err == nil {
				if n, ok := kinds.RefFieldName(kr, id); ok {
					return n
				}
			}
		}
		return fmt.Sprintf("field %d", id)
	}
	var lines []string
	add := func(format string, args ...any) { lines = append(lines, fmt.Sprintf(format, args...)) }
	byKey := map[string]cobj{}
	for _, o := range b.Objects {
		byKey[key(o)] = o
	}
	seen := map[string]bool{}
	for _, o := range a.Objects {
		k := key(o)
		seen[k] = true
		n, ok := byKey[k]
		if !ok {
			add("%s %s: approved %s, now not changed", o.Kind, o.Name, o.Op)
			continue
		}
		if fmt.Sprint(o.Op, o.ID) != fmt.Sprint(n.Op, n.ID) {
			add("%s %s: approved %s of %v, now %s of %v", o.Kind, o.Name, o.Op, o.ID, n.Op, n.ID)
		}
		for id, av := range o.Fields {
			if bv, ok := n.Fields[id]; !ok || string(av) != string(bv) {
				var fid kinds.FieldID
				fmt.Sscan(id, &fid)
				add("%s.%s (field %s): approved %s, now %s", o.Name, fieldName(o, fid), id, av, orNone(bv))
			}
		}
		for id, bv := range n.Fields {
			if _, ok := o.Fields[id]; !ok {
				var fid kinds.FieldID
				fmt.Sscan(id, &fid)
				add("%s.%s (field %s): approved no change, now %s", o.Name, fieldName(o, fid), id, bv)
			}
		}
		refs := map[string]string{}
		for _, r := range n.Refs {
			refs[fmt.Sprint(r.Field, "/", r.Pos)] = string(r.To)
		}
		for _, r := range o.Refs {
			got, ok := refs[fmt.Sprint(r.Field, "/", r.Pos)]
			if !ok || got != string(r.To) {
				add("%s.%s -> %s: approved %s, now %s", o.Name, kinds.RefAt(fieldName(o, r.Field), r.Pos), r.Name, r.To, orNone(json.RawMessage(got)))
			}
		}
	}
	for _, o := range b.Objects {
		if !seen[key(o)] {
			add("%s %s: approved no change, now %s", o.Kind, o.Name, o.Op)
		}
	}
	if string(a.Resolves) != string(b.Resolves) {
		add("resolved references: approved %s, now %s", a.Resolves, b.Resolves)
	}
	add("approved diff: %s", approved)
	add("current diff:  %s", now)
	return strings.Join(lines, "\n")
}

func orNone(b json.RawMessage) string {
	if len(b) == 0 {
		return "none"
	}
	return string(b)
}
