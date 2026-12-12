package api

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// What a tenant has been charged (plans/write-budgets.md, slice 1): for the tenant asked and
// each tenant below it, the entries and bytes charged to it in each share, with the heaviest
// actors. A reply is one page of a walk of the tree, in pages each read at its own index
// (slice 3): the asked tenant, then each tenant below it, depth first, children by name.

// UsageHeaviest is how many actors a share lists by name; the rest are summed.
const UsageHeaviest = 3

// A page of usage visits at most UsagePage tenants unless the request asks for a limit, up to
// UsagePageMax. A tenant costs about five rows of the read's budget, more with many actors:
// 1,000 tenants fit the default 10,000.
const (
	UsagePage    = 500
	UsagePageMax = 1000
)

// UsageReply is the answer to GET /v1/usage.
type UsageReply struct {
	Tenant string    `json:"tenant"`
	Index  rev.Index `json:"index"` // the read's index
	// From is the first index charged, the bootstrap's. Zero only on a store made before
	// usage was counted, which the server refuses at start (P0521).
	From rev.Index `json:"from"`
	// Fixed is the bytes added to each entry's charge, beside its payload's length.
	Fixed int `json:"fixed"`
	// Tenants are, of the tenants this page visited, those with a charge or a budget, and the
	// tenant asked on the first page: depth first, children by name.
	Tenants []TenantUsage `json:"tenants"`
	// Visited is how many tenants this page read.
	Visited int `json:"visited"`
	// Truncated says there are tenants after this page; Next is the identity of the last
	// tenant it visited, which the next page is asked after. Each page is its own read, so
	// the pages together are not one snapshot.
	Truncated bool   `json:"truncated,omitempty"`
	Next      string `json:"next,omitempty"`
}

// TenantUsage is one tenant's charges.
type TenantUsage struct {
	Tenant string       `json:"tenant"`
	ID     ident.ID     `json:"id"`
	State  string       `json:"state"` // live, retiring or retired
	Shares []ShareUsage `json:"shares"`
	// Budgets are the tenant's write budgets, if it has any (plans/write-budgets.md, slice 2).
	Budgets []BudgetUsage `json:"budgets,omitempty"`
	// Draws is the tenant whose budget a write in this one is charged to: itself, the nearest
	// above it with a budget, or "" if none (slice 3).
	Draws string `json:"draws,omitempty"`
	// Memory is the tenant's memory quota, if it has one (plans/two-tenants.md, slice G4).
	Memory *MemoryUsage `json:"memory,omitempty"`
}

// MemoryUsage is a tenant's memory quota and what it holds of it, as plan charges it
// (admission.MemoryQuota): the declared memory of the live workloads in it and below it, down
// to the tenants below it with a quota, and those tenants' quotas. Nothing here is what the
// nodes hold.
type MemoryUsage struct {
	Quota     int64 `json:"quota"`     // bytes
	Workloads int64 `json:"workloads"` // bytes: the workloads' declared memory
	Below     int64 `json:"below"`     // bytes: the quotas of the tenants below it that have one
	Left      int64 `json:"left"`      // bytes: the quota less both, or 0 when they pass it
}

// BudgetUsage is one write budget's level, refilled to the running time of the reply.
type BudgetUsage struct {
	Share    string `json:"share"`    // changes: people's and agents' writes
	Rate     int64  `json:"rate"`     // bytes a minute: its own rate, the budget less what is held below
	Capacity int64  `json:"capacity"` // bytes: ten minutes of the rate
	Level    int64  `json:"level"`    // bytes, now; at or below zero refuses (Q0102)
	// AboveInMS is how many ms of running time the level takes to be above zero; 0 if it is,
	// and -1 if it never will at its rate (0: the budgets below hold all of it).
	AboveInMS int64 `json:"above_in_ms"`
	Running   int64 `json:"running"` // the running time in ms the level is read at
	// Budget is the tenant's write_budget, and Held what the budgets below it hold of it
	// (slice 3). The allowance refills at the whole budget and bounds the deletes and
	// changes of child budgets the level never refuses.
	Budget            int64 `json:"budget"`
	Held              int64 `json:"held"`
	AllowanceLevel    int64 `json:"allowance_level"`
	AllowanceCapacity int64 `json:"allowance_capacity"`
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

// usage answers GET /v1/usage?tenant=T, with limit and after. A token whose line holds below
// the root reads its own tenant and those below it. For any other tenant it gets the answer a
// missing tenant gets, decided from the path alone before the store is read, and then again by
// identity, as get decides it, before any read whose cost depends on the tenant (ADR 0022).
//
// The walk is depth first, children by name, listed one at a time, so a page stops after
// limit tenants wherever it is. The next page, after=ID, starts again from the tenant ID: the
// tenants from the asked one down to it are read again, and the walk goes on with ID's
// children, then its next sibling's, and so on up. ID must be below the asked tenant. A tenant
// added on a branch a page has passed is not shown; one added ahead of it is.
func (s *Server) usage(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	path := q.Get("tenant")
	if path == "" {
		return bad("tenant is required")
	}
	limit := UsagePage
	if ls, ok := q["limit"]; ok {
		n, err := strconv.Atoi(ls[0])
		if err != nil || n < 1 || n > UsagePageMax {
			return bad("limit %s: a number from 1 to %d", echo(ls[0]), UsagePageMax)
		}
		limit = n
	}
	var after ident.ID
	if a := q.Get("after"); a != "" {
		id, err := ident.Parse(a)
		if err != nil {
			return bad("after %s: a tenant's identity, as a truncated reply's next gives it", echo(a))
		}
		after = id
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
	run := s.Store.RunningNow()
	// A frame is a tenant whose children are still being walked: pos is after the last one.
	type frame struct {
		id    ident.ID
		path  string
		depth int
		draws string // the path of the budget a write in it draws on
		pos   store.Position
	}
	var stack []frame
	// visit reads one tenant's usage, levels and memory quota, and adds it to the page if it has any.
	visit := func(id ident.ID, path string, state store.State, depth int, draws string, asked bool) (frame, error) {
		out.Visited++
		u, err := v.Usage(id)
		if err != nil {
			return frame{}, err
		}
		out.From = u.From
		bg, err := v.Budgets(id)
		if err != nil {
			return frame{}, err
		}
		if len(bg.Levels) > 0 {
			draws = path
		}
		// Its memory quota, charged as plan charges it (admission/quota.go).
		var mem *MemoryUsage
		if state == store.Live {
			tt, err := v.TenantByID(id)
			if err != nil {
				return frame{}, err
			}
			q, wl, below, err := admission.MemoryQuota(v, tt)
			if err != nil {
				return frame{}, err
			}
			if q > 0 {
				mem = &MemoryUsage{Quota: q, Workloads: wl, Below: below, Left: max(0, q-wl-below)}
			}
		}
		if len(u.Rows) > 0 || len(bg.Levels) > 0 || mem != nil || asked {
			tu := tenantUsage(v, id, path, state, u.Rows)
			tu.Draws, tu.Memory = draws, mem
			for i, l := range bg.Levels {
				bu := BudgetUsage{Share: store.ShareChanges, Rate: l.Rate, Capacity: store.Bytes(l.Capacity()),
					Level: store.Bytes(l.At(run)), AboveInMS: l.AboveIn(run), Running: run, Budget: l.Rate}
				if i < len(bg.Allowance) {
					al := bg.Allowance[i]
					bu.Budget, bu.Held = al.Rate, al.Rate-l.Rate
					bu.AllowanceLevel, bu.AllowanceCapacity = store.Bytes(al.At(run)), store.Bytes(al.Capacity())
				}
				tu.Budgets = append(tu.Budgets, bu)
			}
			out.Tenants = append(out.Tenants, tu)
		}
		return frame{id: id, path: path, depth: depth, draws: draws}, nil
	}
	// The budget the asked tenant's parent draws on, for the first frame's.
	above := ""
	if t.Parent != t.ID {
		if h, _, ok, err := store.Draws(v, t.Parent); err != nil {
			return tooBig(t.Path, out.Visited, err)
		} else if ok {
			if ht, err := v.TenantByID(h); err == nil {
				above = ht.Path
			}
		}
	}
	if after.IsZero() {
		state := store.Live
		if t.ID != root.ID {
			o, err := v.ObjectByID(t.ID)
			if err != nil {
				return err
			}
			state = o.State
		}
		f, err := visit(t.ID, t.Path, state, 0, above, true)
		if err != nil {
			return tooBig(t.Path, out.Visited, err)
		}
		stack = append(stack, f)
	} else {
		// The tenants from the asked one down to after, each frame after the child on the way.
		var chain []store.Tenant
		for id := after; ; {
			tt, err := v.TenantByID(id)
			if err != nil || len(chain) > store.MaxTenantDepth {
				return bad("after %s: not a tenant below %s", after, t.Path)
			}
			chain = append(chain, tt)
			if id == t.ID {
				break
			}
			if tt.Parent == id {
				return bad("after %s: not a tenant below %s", after, t.Path)
			}
			id = tt.Parent
		}
		draws := above
		for i := len(chain) - 1; i >= 0; i-- {
			c := chain[i]
			bg, err := v.Budgets(c.ID)
			if err != nil {
				return tooBig(t.Path, out.Visited, err)
			}
			if len(bg.Levels) > 0 {
				draws = c.Path
			}
			f := frame{id: c.ID, path: c.Path, depth: len(chain) - 1 - i, draws: draws}
			if i > 0 {
				next := chain[i-1]
				f.pos = store.PositionAfter(next.Path[strings.LastIndex(next.Path, "/")+1:], next.ID)
			}
			stack = append(stack, f)
		}
	}
	last := after
	if after.IsZero() {
		last = t.ID
	}
	for len(stack) > 0 && out.Visited < limit {
		top := &stack[len(stack)-1]
		if top.depth >= store.MaxTenantDepth {
			stack = stack[:len(stack)-1]
			continue
		}
		kids, _, err := v.List(top.id, tk.Kind, top.pos, 1)
		if err != nil {
			return tooBig(t.Path, out.Visited, err)
		}
		if len(kids) == 0 {
			stack = stack[:len(stack)-1]
			continue
		}
		c := kids[0]
		top.pos = store.PositionAfter(c.Name, c.ID)
		if c.ID == top.id {
			continue // the root tenant's object is listed in the root itself
		}
		f, err := visit(c.ID, top.path+"/"+c.Name, c.State, top.depth+1, top.draws, false)
		if err != nil {
			return tooBig(t.Path, out.Visited, err)
		}
		last = c.ID
		stack = append(stack, f)
	}
	if len(stack) > 0 {
		out.Truncated, out.Next = true, last.String()
	}
	return writeJSON(w, out)
}

// tooBig says what to do when a page passes the read's budget: ask for a smaller one. Other
// errors pass through.
func tooBig(path string, tenants int, err error) error {
	if !errors.Is(err, store.ErrBudget) {
		return err
	}
	return fmt.Errorf("a page of the usage of %s stopped after %d tenants: %w; ask for a smaller --limit", path, tenants, err)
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

// Usage reads one page of what a tenant and those below it have been charged. limit nil takes
// the server's page; after "" is the first page.
func (c *Client) Usage(ctx context.Context, tenant string, limit *string, after string) (UsageReply, error) {
	var out UsageReply
	q := url.Values{"tenant": {tenant}}
	if limit != nil {
		q.Set("limit", *limit)
	}
	if after != "" {
		q.Set("after", after)
	}
	err := c.get(ctx, "/v1/usage", q, &out)
	return out, err
}
