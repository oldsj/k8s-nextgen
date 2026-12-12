package session

import (
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// An instance's tenant (plans/two-tenants.md, N2, decision 13). From protocol version 14 each
// assignment carries its workload's tenant path below the root, and the node puts the
// executions of each tenant directly under the root in one cgroup of their own, with an equal
// CPU weight. A session below nodeproto.TenantSince is sent no tenant: its agent keeps the
// layout it had, one cgroup for each execution under the node's own.

// tenantPaths fills each instance's Tenant from its workload's tenant, read from v: ["a"] for
// tenant a, ["a", "x"] for a's tenant x, and nothing for the root's.
func tenantPaths(v store.View, set []nodeproto.Assignment) error {
	paths := map[ident.ID][]string{}
	for i := range set {
		p, ok := paths[set[i].Workload]
		if !ok {
			w, err := v.ObjectByID(set[i].Workload)
			if err != nil {
				return err
			}
			t, err := v.TenantByID(w.Tenant)
			if err != nil {
				return err
			}
			p = belowRoot(t.Path)
			paths[set[i].Workload] = p
		}
		set[i].Tenant = p
	}
	return nil
}

// belowRoot is a tenant path's names below the root: "root/a/x" is ["a", "x"], "root" is none.
func belowRoot(path string) []string {
	parts := strings.Split(path, "/")
	if len(parts) == 0 || parts[0] != kinds.RootTenant {
		return nil
	}
	return parts[1:]
}
