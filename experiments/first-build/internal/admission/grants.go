package admission

import (
	"errors"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// The grant check in the turn (plans/two-tenants.md, decision 4 and slice G1). A person's or
// agent's write is authorized on the view it is admitted against, so authorization is in
// commit order (ADR 0027): a grant retired by an earlier entry refuses the write, one that
// waited in the queue included. The API runs the same check at the request (authz.Check
// through Grants.Authorize), so a refused actor takes no turn; this one decides. Controllers
// and the release are the seed's actors and are not checked against grants.

// GrantsOf reads actor's live grants on v, each with its tenant's path. A grant whose tenant
// does not resolve is left out: it allows nothing.
func GrantsOf(v store.View, actor ident.ID) ([]authz.Grant, error) {
	gs, err := v.Grants()
	if err != nil {
		return nil, err
	}
	var out []authz.Grant
	for _, g := range gs {
		if g.Actor != actor {
			continue
		}
		t, err := v.TenantByID(g.Tenant)
		if errors.Is(err, store.ErrNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		out = append(out, authz.Grant{Role: g.Role, Tenant: g.Tenant, Path: t.Path})
	}
	return out, nil
}

// mayWrite is the grant check for p's op in tenant, on v: authz.Check with p's grants as v
// holds them. A refusal says it was read in the write's turn, at v's index.
func mayWrite(v store.View, p authz.Principal, tenant string, op authz.Op) error {
	if p.Controller != "" || p.Release {
		return nil
	}
	held, err := GrantsOf(v, p.ID)
	if err != nil {
		return err
	}
	if err := authz.Check(p, held, tenant, op); err != nil {
		return fmt.Errorf("%w (the grants were read on the view at index %s, the one this write is admitted against)", err, v.Index())
	}
	return nil
}

// approverHolds is decision 5's "one the actor gave no longer counts": an approval applied
// needs its approver to hold, in the turn that applies it, a role that allows approve on the
// approval's tenant or above it. The approver is the agent that gave it, if one did, else its
// writer. The caller has checked that the approval is for this tenant and this proposer, so
// the refusal names nothing the applier may not read.
func approverHolds(v store.View, ap store.ApprovalRecord, tenant string) error {
	who := ap.Writer
	if !ap.Agent.IsZero() {
		who = ap.Agent
	}
	held, err := GrantsOf(v, who)
	if err != nil {
		return err
	}
	if _, ok := authz.HeldOn(held, authz.Approve, tenant, tenant); ok {
		return nil
	}
	return fmt.Errorf("error[%w] approval %s does not count: it was given by %s, who holds no role that allows approve on %s or a tenant above it now (the grants were read on the view at index %s, the one this write is admitted against)",
		authz.ErrDenied, ap.ID, v.ActorName(who), tenant, v.Index())
}
