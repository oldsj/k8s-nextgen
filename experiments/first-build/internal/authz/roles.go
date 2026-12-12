package authz

import (
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// Roles (plans/two-tenants.md, decisions 1, 2 and 4, and slice G1). A role is held on a tenant
// and holds in the tenants below it too. What a role allows is this table, fixed in the
// release; a grant object names an actor, a role and a tenant, and nothing else.
//
// Two ops are not in the table. Admin is the cluster's own (snapshot, restore, node remove,
// volume replace, audit, secret adopt, the test hooks): it needs admin held on the root,
// through a token whose line holds on the root. Node opens a node's own session (Authorize).
var roleOps = map[string][]Op{
	"admin": {Read, Plan, Apply, Approve},
	// "reader": {Read}, // slice T0 (release 10) adds reader to grant.role; this row comes with it.
}

// RootPath is the root tenant's path.
const RootPath = "root"

// Grant is a role an actor holds on a tenant, the tenant by identity and by path.
type Grant struct {
	Role   string
	Tenant ident.ID
	Path   string // "root", "root/a", "root/a/b"
}

// LinePath is where the token's line holds, as a path: RootPath for the root tenant.
func (p Principal) LinePath() string {
	if p.Below() {
		return p.Tenant
	}
	return RootPath
}

// Within says whether tenant is above or one of the tenants below it, both as paths. It
// compares the paths only, so it reads nothing and answers the same for a tenant that does
// not exist as for one that does.
func Within(tenant, above string) bool {
	return tenant == above || strings.HasPrefix(tenant, above+"/")
}

// Allows says whether role allows op.
func Allows(role string, op Op) bool { return slices.Contains(roleOps[role], op) }

// HeldOn is the first of held that allows op on tenant and is held on floor or above it: a
// grant below the token's line does not count, so a token never reaches further than its
// line, whatever other grants its actor holds.
func HeldOn(held []Grant, op Op, tenant, floor string) (Grant, bool) {
	for _, g := range held {
		if Allows(g.Role, op) && Within(tenant, g.Path) && Within(floor, g.Path) {
			return g, true
		}
	}
	return Grant{}, false
}

// Check is the grant check for a request of op in tenant, by p, whose actor holds held. The
// API runs it at the request against the live store (Authorize), and admission runs it again
// in the write's turn on the turn's view; the turn's decides (decision 4). tenant "" is the
// line's own tenant: the API checks a write whose tenant is in its body once before the body
// is read, and again with the body's tenant.
//
// It allows op when the token's line holds on tenant or above it, and the actor holds a role
// that allows op on the line's tenant or above it. Admin on the root, through a root line,
// allows every op but Node, whatever the path. Every refusal is A0101 and names the actor, the
// op and the tenant it was given, and nothing of any other tenant.
func Check(p Principal, held []Grant, tenant string, op Op) error {
	line := p.LinePath()
	if tenant == "" {
		tenant = line
	}
	if p.Node != "" {
		return fmt.Errorf("error[%w] %s may not %s: a node's token opens its node's session and nothing else", ErrDenied, p.Actor(), op)
	}
	if line == RootPath && hasRoot(held, "admin") {
		return nil
	}
	if op == Admin || op == Node {
		return fmt.Errorf("error[%w] %s may not %s in tenant %s: it has no grant of the role admin on the root tenant through a token whose line holds on the root", ErrDenied, p.Actor(), op, tenant)
	}
	if !Within(tenant, line) {
		return fmt.Errorf("error[%w] %s may not %s in tenant %s: this token holds on %s, so it acts in %s and the tenants below it only", ErrDenied, p.Actor(), op, tenant, line, line)
	}
	if _, ok := HeldOn(held, op, tenant, line); ok {
		return nil
	}
	if line == RootPath {
		return fmt.Errorf("error[%w] %s may not %s in tenant %s: it has no grant of the role admin on the root tenant", ErrDenied, p.Actor(), op, tenant)
	}
	return fmt.Errorf("error[%w] %s may not %s in tenant %s: it holds no role that allows %s on %s or a tenant above it", ErrDenied, p.Actor(), op, tenant, op, line)
}

// hasRoot says whether held holds role on the root tenant.
func hasRoot(held []Grant, role string) bool {
	return slices.ContainsFunc(held, func(g Grant) bool { return g.Role == role && g.Path == RootPath })
}
