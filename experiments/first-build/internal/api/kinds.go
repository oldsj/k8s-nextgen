package api

import (
	"context"
	"net/http"
	"net/url"
	"sort"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// KindsReply is the answer to GET /v1/kinds?tenant=T (plans/stage5.md, decision 4): every kind
// revision the tenant sees, the current revision of each kind declared in the tenant or in a
// tenant above it, read from one view at one index. The command-line tool generates types
// from it and evaluates a source file against it.
type KindsReply struct {
	Tenant string          `json:"tenant"` // its path
	Index  rev.Index       `json:"index"`
	Kinds  []kinds.KindRev `json:"kinds"` // sorted by name
}

// kindsRoute answers GET /v1/kinds. Any token that may read the tenant may read the kinds it
// sees, those declared above it included: a changeset in the tenant can already use them.
// Kind names do not shadow (P0207), so the kinds a tenant sees are a plain union up the tree.
func (s *Server) kindsRoute(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	tenant := r.URL.Query().Get("tenant")
	if tenant == "" {
		return bad("tenant is required")
	}
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	t, err := v.Tenant(tenant)
	if err != nil {
		return hide(r, false, err)
	}
	if ok, err := mayRead(v, r, t.ID); err != nil || !ok {
		return hide(r, true, orElse(err, store.ErrNotFound))
	}
	kk, err := v.Kind(t.ID, "kind")
	if err != nil {
		return err
	}
	out := KindsReply{Tenant: t.Path, Index: v.Index(), Kinds: []kinds.KindRev{}}
	at := t
	for range store.MaxTenantDepth + 1 {
		for pos := (store.Position{}); !pos.Done(); {
			var page []store.Object
			if page, pos, err = v.List(at.ID, kk.Kind, pos, 0); err != nil {
				return err
			}
			for _, o := range page {
				if o.State != store.Live {
					continue
				}
				kr, err := v.Kind(at.ID, o.Name)
				if err != nil {
					return err
				}
				out.Kinds = append(out.Kinds, kr)
			}
		}
		if at.Parent == at.ID {
			break // the root
		}
		if at, err = v.TenantByID(at.Parent); err != nil {
			return err
		}
	}
	sort.Slice(out.Kinds, func(i, j int) bool { return out.Kinds[i].Name < out.Kinds[j].Name })
	return writeJSON(w, out)
}

// Kinds reads every kind revision the tenant sees, at one index.
func (c *Client) Kinds(ctx context.Context, tenant string) (KindsReply, error) {
	var out KindsReply
	err := c.get(ctx, "/v1/kinds", url.Values{"tenant": {tenant}}, &out)
	return out, err
}
