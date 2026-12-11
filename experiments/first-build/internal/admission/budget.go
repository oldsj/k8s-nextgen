package admission

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Write budgets at admission (plans/write-budgets.md, slices 2 and 3). A tenant with a write
// budget has two levels that the applier keeps (store/levels.go). A changeset or approval in
// it, or in a tenant below it with no budget of its own, draws on that budget: the nearest at
// or above its tenant (store.Draws). It is refused with Q0102 while the changes level,
// refilled to the running clock's reading, is at or below zero; an entry the changes level
// never refuses (store.AlwaysAdmitted) is refused with CodeAllowance while the allowance is. The check is made twice: before the request joins the fair queue, so that a tenant in
// debt takes no turns, and inside the turn, after the entry is encoded, against the turn's
// view, which holds every earlier entry. Only the second decides; the first can only refuse
// on a level that was already spent. A refusal proposes nothing, writes nothing, and leaves
// the request ID unused, as every rejection does (ADR 0027).
//
// The reading of the running clock: admission refills the level to store.RunningNow, a
// reading the next entry's stamp is never below. So the level the applier computes before the
// entry's charge, at the entry's own running time, is at least the level admission saw, and
// every committed refusable entry had its level above zero at its running time: the invariant
// nextgen debug budgets checks from the log.

// CodeBudget refuses a changeset or approval whose tenant's write budget is spent.
const CodeBudget = "Q0102"

// CodeAllowance refuses a delete, or a change to a child's budget, while the allowance of the
// budget it draws on is spent (slice 3).
const CodeAllowance = "Q0104"

// Spent is the refusal of a write whose budget is spent: Q0102, HTTP 429 with Retry-After.
// Charge is 0 when it was refused before its turn, before it was evaluated. Allowance is set
// for a refusal by the allowance: CodeAllowance.
type Spent struct {
	Tenant    ident.ID
	Path      string
	From      string // the tenant written in, when it is below Path
	Rate      int64  // bytes a minute
	Level     int64  // bytes, at the reading
	Charge    int64  // bytes, or 0 before the turn
	Retry     time.Duration
	Before    bool // refused before the queue
	Allowance bool
}

// Code is the refusal's code.
func (e *Spent) Code() string {
	if e.Allowance {
		return CodeAllowance
	}
	return CodeBudget
}

func (e *Spent) Error() string {
	var b strings.Builder
	what := "write budget"
	if e.Allowance {
		what = "write budget's allowance for deletes and child budgets"
	}
	fmt.Fprintf(&b, "error[%s] tenant %s has spent its %s: its level is %d bytes, refilling at %d bytes a minute",
		e.Code(), e.Path, what, e.Level, e.Rate)
	if e.Rate <= 0 {
		b.WriteString(" (the budgets of the tenants below it hold all of it: lower one to write here)")
	}
	if e.From != "" {
		fmt.Fprintf(&b, "; a write in %s draws on the budget of %s", e.From, e.Path)
	}
	if e.Before {
		b.WriteString("; refused before its turn")
	} else {
		fmt.Fprintf(&b, "; this changeset would be charged about %d bytes", e.Charge)
	}
	fmt.Fprintf(&b, "; nothing was written; retry after %d ms", e.Retry.Milliseconds())
	return b.String()
}

// budgetFigures are the refusals since the process started, for status.
type budgetFigures struct {
	before, inTurn atomic.Int64
}

// BudgetRefusals are the Q0102 refusals since the process started: before the queue, and in
// a turn.
func (a *Admitter) BudgetRefusals() (before, inTurn int64) {
	return a.bf.before.Load(), a.bf.inTurn.Load()
}

// writesTo says whether a turn's key is a person's or an agent's, whose writes a write budget
// refuses: not a controller's, not the release's.
func writesTo(key fairq.Key) bool {
	return key.Actor != "release" && !strings.HasPrefix(key.Actor, "controller:")
}

// budgetBefore refuses a person's or agent's request before it joins the queue when its
// tenant's level is already at or below zero. A request whose ID p has already used goes to
// its turn instead, which returns the stored reply of a committed request (ADR 0027), or
// P0701 for other content: one more row read, only while the level is spent.
func (a *Admitter) budgetBefore(ctx context.Context, key fairq.Key, p authz.Principal, id ident.ID) error {
	if !writesTo(key) {
		return nil
	}
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return err
	}
	defer v.Close()
	h, bg, ok, err := store.Draws(v, key.Tenant)
	if err != nil || !ok {
		return err
	}
	if sp := spent(bg.Levels[0], a.s.RunningNow()); sp != nil {
		if !id.IsZero() {
			if rp, err := a.resolve(v, p); err == nil {
				if _, ok, err := v.Request(rp.ID, id); err == nil && ok {
					return nil
				}
			}
		}
		sp.Before = true
		paths(v, sp, h, key.Tenant)
		a.bf.before.Add(1)
		return sp
	}
	return nil
}

// budgetInTurn refuses e, encoded in size bytes, when the budget it draws on is spent, read in
// the turn's view v and refilled to the running clock's reading: its changes level, for a
// refusable entry, or its allowance, for one the changes level never refuses.
func (a *Admitter) budgetInTurn(v store.View, e *entry.Entry, size int) error {
	if e.Changeset == nil && e.Approval == nil {
		return nil // decisions are charged and not checked in this slice
	}
	tenant, actor, _ := store.Charge(e, ident.ID{})
	h, bg, ok, err := store.Draws(v, tenant)
	if err != nil || !ok || actor == bg.Release {
		return err // the release's entries are charged to no level (store.StepLevels)
	}
	always, err := a.alwaysAdmitted(v, e, bg.Release)
	if err != nil {
		return err
	}
	l := bg.Levels[0]
	if always {
		if len(bg.Allowance) == 0 {
			return nil // a level written before the allowance was kept
		}
		l = bg.Allowance[0]
	}
	sp := spent(l, a.s.RunningNow())
	if sp == nil {
		return nil
	}
	sp.Allowance = always
	sp.Charge = store.ChargeBytes(size)
	paths(v, sp, h, tenant)
	a.bf.inTurn.Add(1)
	return sp
}

// paths names the tenant whose budget is spent, h, and the one written in, t, when it differs.
func paths(v store.View, sp *Spent, h, t ident.ID) {
	sp.Path = h.String()
	if tt, err := v.TenantByID(h); err == nil {
		sp.Path = tt.Path
	}
	if t != h {
		sp.From = t.String()
		if tt, err := v.TenantByID(t); err == nil {
			sp.From = tt.Path
		}
	}
}

// alwaysAdmitted is the list of what a spent write budget never refuses, in one place: the
// store's rule (store.AlwaysAdmitted), which the offline check applies to the log too. A
// changeset whose every change is a delete; one whose only changes are to child tenants'
// budget fields; every entry by the release's actor.
func (a *Admitter) alwaysAdmitted(v store.View, e *entry.Entry, release ident.ID) (bool, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return false, err
	}
	return store.AlwaysAdmitted(e, root.ID, release, v.KindRev)
}

// approvalMayPass says whether the changeset approval id holds may be one a spent budget never
// refuses (mayPass), read before the queue; false if it cannot be read, so the check before
// the queue applies.
func (a *Admitter) approvalMayPass(ctx context.Context, id ident.ID) bool {
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return false
	}
	defer v.Close()
	ap, err := v.Approval(id)
	if err != nil {
		return false
	}
	cs := &Changeset{}
	return json.Unmarshal(ap.Input, cs) == nil && mayPass(cs)
}

// mayPass says, from a changeset's shape alone, whether it may be one a spent budget never
// refuses: every change a delete, or a put of a tenant (a child's budget, say). Such a
// request skips the check before the queue; the check in its turn decides. So a tenant in
// debt can still spend turns on requests of this shape that are then refused, within its
// share of the queue, as it can with any request that is rejected in its turn.
func mayPass(cs *Changeset) bool {
	if cs == nil || len(cs.Changes) == 0 {
		return false
	}
	for _, c := range cs.Changes {
		if c.Op != "delete" && c.Kind != "tenant" {
			return false
		}
	}
	return true
}

// spent is the refusal for level l read at running time run, or nil while it is above zero. A
// level with a rate of 0 never refills: its retry is a minute, the time a change of the
// budgets below it might take.
func spent(l store.Level, run int64) *Spent {
	if l.At(run) > 0 {
		return nil
	}
	retry := time.Duration(l.AboveIn(run)) * time.Millisecond
	if l.AboveIn(run) < 0 {
		retry = time.Minute
	}
	return &Spent{Tenant: l.Tenant, Rate: l.Rate, Level: store.Bytes(l.At(run)), Retry: retry}
}
