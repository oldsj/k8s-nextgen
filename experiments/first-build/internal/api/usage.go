package api

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// What a tenant has been charged (plans/write-budgets.md, slice 1): for the tenant asked and
// each tenant below it, the entries and bytes charged to it in each share, with the heaviest
// actors, from one read at one index.

// UsageHeaviest is how many actors a share lists by name; the rest are summed.
const UsageHeaviest = 3

// UsageReply is the answer to GET /v1/usage.
type UsageReply struct {
	Tenant string    `json:"tenant"`
	Index  rev.Index `json:"index"` // the read's index
	// From is the first index charged, the bootstrap's. Zero only on a store made before
	// usage was counted, which the server refuses at start (P0521).
	From rev.Index `json:"from"`
	// Fixed is the bytes added to each entry's charge, beside its payload's length.
	Fixed int `json:"fixed"`
	// Tenants are the tenant asked and every tenant below it with a charge, by path.
	Tenants []TenantUsage `json:"tenants"`
}

// TenantUsage is one tenant's charges.
type TenantUsage struct {
	Tenant string       `json:"tenant"`
	ID     ident.ID     `json:"id"`
	State  string       `json:"state"` // live, retiring or retired
	Shares []ShareUsage `json:"shares"`
	// Budgets are the tenant's write budgets, if it has any (plans/write-budgets.md, slice 2).
	Budgets []BudgetUsage `json:"budgets,omitempty"`
}

// BudgetUsage is one write budget's level, refilled to the running time of the reply.
type BudgetUsage struct {
	Share    string `json:"share"`    // changes: people's and agents' writes
	Rate     int64  `json:"rate"`     // bytes a minute
	Capacity int64  `json:"capacity"` // bytes: ten minutes of the rate
	Level    int64  `json:"level"`    // bytes, now; at or below zero refuses (Q0102)
	// AboveInMS is how many ms of running time the level takes to be above zero; 0 if it is.
	AboveInMS int64 `json:"above_in_ms"`
	Running   int64 `json:"running"` // the running time in ms the level is read at
}

// ShareUsage is one share of one tenant: changes or decisions.
type ShareUsage struct {
	Share    string       `json:"share"`
	Entries  int64        `json:"entries"`
	Bytes    int64        `json:"bytes"`
	Heaviest []ActorUsage `json:"heaviest"` // by bytes, most first, then by name
	// The actors not listed, and what they were charged together.
	Others        int   `json:"others,omitempty"`
	OthersEntries int64 `json:"others_entries,omitempty"`
	OthersBytes   int64 `json:"others_bytes,omitempty"`
}

// ActorUsage is what one actor was charged in one share of one tenant.
type ActorUsage struct {
	Actor   string   `json:"actor"` // as ActorName shows it: owner, controller:instances, release
	ID      ident.ID `json:"id"`
	Entries int64    `json:"entries"`
	Bytes   int64    `json:"bytes"`
}

// usage answers GET /v1/usage?tenant=T. A token whose line holds below the root reads its own
// tenant and those below it. For any other tenant it gets the answer a missing tenant gets,
// decided from the path alone before the store is read, and then again by identity, as get
// decides it, before any read whose cost depends on the tenant (ADR 0022).
func (s *Server) usage(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	path := r.URL.Query().Get("tenant")
	if path == "" {
		return bad("tenant is required")
	}
	if sc := scopeOf(r); sc != nil && !sc.All && path != sc.Path && !strings.HasPrefix(path, sc.Path+"/") {
		return hidden{}
	}
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	t, err := v.Tenant(path)
	if err != nil {
		return hide(r, false, err)
	}
	if ok, err := mayRead(v, r, t.ID); err != nil || !ok {
		return hide(r, true, orElse(err, store.ErrNotFound))
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return err
	}
	tk, err := v.Kind(root.ID, "tenant")
	if err != nil {
		return err
	}
	out := UsageReply{Tenant: t.Path, Index: v.Index(), Fixed: store.ChargeFixed, Tenants: []TenantUsage{}}
	// The tenant asked, then each tenant below it, retired ones included: their charges stay.
	type node struct {
		id    ident.ID
		path  string
		state store.State
		depth int
	}
	queue := []node{{t.ID, t.Path, store.Live, 0}}
	if t.ID != root.ID {
		o, err := v.ObjectByID(t.ID)
		if err != nil {
			return err
		}
		queue[0].state = o.State
	}
	seen := map[ident.ID]bool{t.ID: true}
	for len(queue) > 0 {
		n := queue[0]
		queue = queue[1:]
		u, err := v.Usage(n.id)
		if err != nil {
			return tooBig(t.Path, len(seen), err)
		}
		out.From = u.From
		bg, err := v.Budgets(n.id)
		if err != nil {
			return tooBig(t.Path, len(seen), err)
		}
		if len(u.Rows) > 0 || len(bg.Levels) > 0 || n.id == t.ID {
			tu := tenantUsage(v, n.id, n.path, n.state, u.Rows)
			for _, l := range bg.Levels {
				run := s.Store.RunningNow()
				tu.Budgets = append(tu.Budgets, BudgetUsage{Share: store.ShareChanges, Rate: l.Rate,
					Capacity: store.Bytes(l.Capacity()), Level: store.Bytes(l.At(run)), AboveInMS: l.AboveIn(run), Running: run})
			}
			out.Tenants = append(out.Tenants, tu)
		}
		if n.depth >= store.MaxTenantDepth {
			continue
		}
		for at := (store.Position{}); !at.Done(); {
			var page []store.Object
			if page, at, err = v.List(n.id, tk.Kind, at, 0); err != nil {
				return tooBig(t.Path, len(seen), err)
			}
			for _, c := range page {
				// The root tenant's object is listed in the root itself.
				if !seen[c.ID] {
					seen[c.ID] = true
					queue = append(queue, node{c.ID, n.path + "/" + c.Name, c.State, n.depth + 1})
				}
			}
		}
	}
	sort.SliceStable(out.Tenants, func(i, j int) bool { return out.Tenants[i].Tenant < out.Tenants[j].Tenant })
	return writeJSON(w, out)
}

// tooBig says what to do when the walk of a subtree passes the read's budget. The tenant and
// those below it are read in one read, with no page, so a tree of a few thousand tenants does
// not fit: about four rows a tenant against the default 10,000. Paging is slice 3's
// (plans/write-budgets.md). Other errors pass through.
func tooBig(path string, tenants int, err error) error {
	if !errors.Is(err, store.ErrBudget) {
		return err
	}
	return fmt.Errorf("the usage of %s and the tenants below it is read in one read, which stopped after %d tenants: %w; ask for the usage of a tenant below %s", path, tenants, err, path)
}

// tenantUsage sums one tenant's usage rows by share, the heaviest actors first.
func tenantUsage(v store.View, id ident.ID, path string, state store.State, rows []store.UsageRow) TenantUsage {
	tu := TenantUsage{Tenant: path, ID: id, State: state.String(), Shares: []ShareUsage{}}
	by := map[string][]ActorUsage{}
	var shares []string
	for _, x := range rows {
		if _, ok := by[x.Share]; !ok {
			shares = append(shares, x.Share)
		}
		by[x.Share] = append(by[x.Share], ActorUsage{Actor: v.ActorName(x.Actor), ID: x.Actor, Entries: x.Entries, Bytes: x.Bytes})
	}
	sort.Strings(shares)
	for _, sh := range shares {
		as := by[sh]
		sort.SliceStable(as, func(i, j int) bool {
			if as[i].Bytes != as[j].Bytes {
				return as[i].Bytes > as[j].Bytes
			}
			return as[i].Actor < as[j].Actor
		})
		su := ShareUsage{Share: sh}
		for i, a := range as {
			su.Entries += a.Entries
			su.Bytes += a.Bytes
			if i < UsageHeaviest {
				su.Heaviest = append(su.Heaviest, a)
			} else {
				su.Others++
				su.OthersEntries += a.Entries
				su.OthersBytes += a.Bytes
			}
		}
		tu.Shares = append(tu.Shares, su)
	}
	return tu
}

// Usage reads what a tenant and those below it have been charged.
func (c *Client) Usage(ctx context.Context, tenant string) (UsageReply, error) {
	var out UsageReply
	err := c.get(ctx, "/v1/usage", url.Values{"tenant": {tenant}}, &out)
	return out, err
}
