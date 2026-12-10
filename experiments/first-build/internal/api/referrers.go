package api

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// What refers to an object (plans/referrers.md): every object whose dependency reference
// resolves to it, and the decisions that belong to it and would hold its retirement, from one
// read at one index.

// Referrer pages: 500 referrers by default, 1,000 at most. A page of 1,000 costs about 3,000
// rows of a person's read budget of 10,000: the reference, and the referrer's object.
const (
	ReferrersPage    = 500
	ReferrersPageMax = 1000
)

// The effect of a referrer on a delete of the object (ADR 0008).
const (
	EffectRefuses = "refuses" // a live referrer: a delete is refused (P0301)
	EffectWaits   = "waits"   // a retiring referrer's kept reference: a delete is accepted and waits
)

// ReferrersReply is the answer to GET /v1/referrers.
type ReferrersReply struct {
	Object RefObject `json:"object"`
	Index  rev.Index `json:"index"` // the read's index; each page is its own read
	// Total counts every dependency reference to the object, those withheld included.
	Total     int           `json:"total"`
	Referrers []RefReferrer `json:"referrers"`
	// Withheld counts the referrers on this page that the token may not read: in a tenant it
	// may not read, or of the kind secret. Counted, never shown. WithheldDecisions counts the
	// holding decisions it may not read the same way. Neither can be more than 0 in the first
	// build: a reference resolves in its referrer's tenant or in the root (plans/referrers.md).
	Withheld          int         `json:"withheld,omitempty"`
	Decisions         []RefHolder `json:"decisions"`
	WithheldDecisions int         `json:"withheld_decisions,omitempty"`
	Truncated         bool        `json:"truncated"`
	Next              string      `json:"next,omitempty"` // --after for the next page
}

// RefObject is the object asked about.
type RefObject struct {
	Kind   string   `json:"kind"`
	Name   string   `json:"name"`
	ID     ident.ID `json:"id"`
	Tenant string   `json:"tenant"`
	State  string   `json:"state"`
}

// RefReferrer is one dependency reference to the object.
type RefReferrer struct {
	Kind    string   `json:"kind"`
	Name    string   `json:"name"`
	ID      ident.ID `json:"id"`
	Tenant  string   `json:"tenant"`
	State   string   `json:"state"`   // live or retiring
	Through string   `json:"through"` // the field and position: calls[0], mounts[0].volume
	Effect  string   `json:"effect"`  // EffectRefuses or EffectWaits
	Key     string   `json:"key"`     // its place in the order, as --after takes it
}

// RefHolder is a decision that belongs to the object and holds its retirement: not a
// reference. A delete waits for it and is never refused by it.
type RefHolder struct {
	Kind string   `json:"kind"`
	Name string   `json:"name"`
	ID   ident.ID `json:"id"`
	Why  string   `json:"why"`
}

// refKey is a RefKey as text: IDENTITY/FIELD/POS.
func refKey(k store.RefKey) string { return fmt.Sprintf("%s/%d/%d", k.Src, k.Field, k.Pos) }

func parseRefKey(s string) (store.RefKey, error) {
	refuse := func() (store.RefKey, error) {
		return store.RefKey{}, bad("after %s: not a key from a referrers reply (IDENTITY/FIELD/POS)", echo(s))
	}
	parts := strings.Split(s, "/")
	if len(parts) != 3 {
		return refuse()
	}
	id, err := ident.Parse(parts[0])
	f, err1 := strconv.ParseUint(parts[1], 10, 31)
	p, err2 := strconv.ParseUint(parts[2], 10, 31)
	if err != nil || err1 != nil || err2 != nil {
		return refuse()
	}
	return store.RefKey{Src: id, Field: kinds.FieldID(f), Pos: int(p)}, nil
}

// echo quotes a refused parameter for its message: at most its first 40 bytes, with its
// length when it is longer, so a long value is not sent back whole.
func echo(s string) string {
	if len(s) <= 40 {
		return fmt.Sprintf("%q", s)
	}
	return fmt.Sprintf("%q... (%d bytes)", s[:40], len(s))
}

// referrers answers GET /v1/referrers?tenant=T&kind=K&name=N, or ?id=ID, with limit and after.
// A token whose line holds below the root asks only about an object it may read, decided as
// get decides it, before any read whose cost depends on the object (ADR 0022).
func (s *Server) referrers(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	limit := ReferrersPage
	if ls, ok := q["limit"]; ok {
		l := ls[0]
		n, err := strconv.Atoi(l)
		if err != nil || n < 1 || n > ReferrersPageMax {
			return bad("limit %s: a number from 1 to %d", echo(l), ReferrersPageMax)
		}
		limit = n
	}
	var after store.RefKey
	if a := q.Get("after"); a != "" {
		k, err := parseRefKey(a)
		if err != nil {
			return err
		}
		after = k
	}
	var oid ident.ID
	if id := q.Get("id"); id != "" {
		x, err := ident.Parse(id)
		if err != nil {
			return bad("id %s: not an identity (8-4-4-4-12 hexadecimal digits)", echo(id))
		}
		oid = x
	}
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	var o store.Object
	if !oid.IsZero() {
		if err := scopeID(v, r, oid); err != nil {
			return err
		}
		if o, err = v.ObjectByID(oid); err != nil {
			return hide(r, false, err)
		}
	} else {
		t, kr, err := kindIn(v, q.Get("tenant"), q.Get("kind"))
		if err != nil {
			return hide(r, false, err)
		}
		if ok, merr := mayRead(v, r, t.ID); merr != nil || !ok || !mayReadKind(r, kr.Name) {
			return hide(r, true, orElse(merr, store.ErrNotFound))
		}
		if o, err = v.Object(t.ID, kr.Kind, q.Get("name")); err != nil {
			return hide(r, false, fmt.Errorf("%s %s in %s: %w", kr.Name, q.Get("name"), t.Path, err))
		}
	}
	if ok, err := mayRead(v, r, o.Tenant); err != nil || !ok {
		return hide(r, true, orElse(err, store.ErrNotFound))
	}
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return err
	}
	ot, err := v.TenantByID(o.Tenant)
	if err != nil {
		return err
	}
	out := ReferrersReply{Object: RefObject{Kind: kr.Name, Name: o.Name, ID: o.ID, Tenant: ot.Path, State: o.State.String()},
		Index: v.Index(), Referrers: []RefReferrer{}, Decisions: []RefHolder{}}
	if out.Total, err = v.ReferrerCount(o.ID); err != nil {
		return err
	}
	// One more than the page, to know whether the page is the last.
	refs, err := v.ReferrersPage(o.ID, after, limit+1)
	if err != nil {
		return err
	}
	if len(refs) > limit {
		refs, out.Truncated = refs[:limit], true
	}
	tenants := map[ident.ID]string{o.Tenant: ot.Path}
	readable := map[ident.ID]bool{o.Tenant: true}
	for _, ref := range refs {
		h, err := admission.ReferrerHold(v, o.Tenant, ref)
		if err != nil {
			return err
		}
		ok, seen := readable[ref.From.Tenant]
		if !seen {
			if ok, err = mayRead(v, r, ref.From.Tenant); err != nil {
				return err
			}
			readable[ref.From.Tenant] = ok
		}
		if !ok || !mayReadKind(r, h.Kind) {
			out.Withheld++
			continue
		}
		path, seen := tenants[ref.From.Tenant]
		if !seen {
			t, err := v.TenantByID(ref.From.Tenant)
			if err != nil {
				return err
			}
			path, tenants[ref.From.Tenant] = t.Path, t.Path
		}
		effect := EffectRefuses
		if ref.From.State != store.Live {
			effect = EffectWaits
		}
		out.Referrers = append(out.Referrers, RefReferrer{Kind: h.Kind, Name: h.Name, ID: h.ID, Tenant: path, State: h.State,
			Through: h.Through, Effect: effect, Key: refKey(store.RefKey{Src: ref.From.ID, Field: ref.Field, Pos: ref.Pos})})
	}
	if out.Truncated {
		last := refs[len(refs)-1]
		out.Next = refKey(store.RefKey{Src: last.From.ID, Field: last.Field, Pos: last.Pos})
	}
	ds, err := admission.DecisionHolds(v, o.ID)
	if err != nil {
		return err
	}
	for _, d := range ds {
		// A decision is in its object's tenant; checked again for a scoped token all the same.
		if sc := scopeOf(r); sc != nil && !sc.All {
			t, _, err := v.Owner(d.ID)
			if err != nil {
				return err
			}
			if ok, err := mayRead(v, r, t); err != nil || !ok {
				if err != nil {
					return err
				}
				out.WithheldDecisions++
				continue
			}
		}
		out.Decisions = append(out.Decisions, RefHolder{Kind: d.Kind, Name: d.Name, ID: d.ID, Why: d.Why})
	}
	return writeJSON(w, out)
}

// Referrers reads what refers to an object: by tenant, kind and name, or by id when id is set.
// limit nil takes the server's page; after "" is the first page.
func (c *Client) Referrers(ctx context.Context, tenant, kind, name, id string, limit *string, after string) (ReferrersReply, error) {
	q := url.Values{}
	if id != "" {
		q.Set("id", id)
	} else {
		q.Set("tenant", tenant)
		q.Set("kind", kind)
		q.Set("name", name)
	}
	if limit != nil {
		q.Set("limit", *limit)
	}
	if after != "" {
		q.Set("after", after)
	}
	var out ReferrersReply
	err := c.get(ctx, "/v1/referrers", q, &out)
	return out, err
}
