package secrets

import (
	"context"
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// ProviderLimit is the default provider's limit, stated wherever the provider is named
// (design.md, principle 4).
const ProviderLimit = "an encrypted file beside the store; it protects a copied store directory or a backup, and nothing against root on the control-plane machine"

// Info is what `secret show` and `secret list` say of one secret: its fields, its versions,
// who changed each, what runs which version, and when a value was last revealed. It never
// holds a value.
type Info struct {
	Tenant   string        `json:"tenant"`
	Name     string        `json:"name"`
	Writer   string        `json:"writer"`
	Own      string        `json:"own,omitempty"`      // the controller that made it, for one of the control plane's own
	Reserved string        `json:"reserved,omitempty"` // the controller its name is reserved for, when someone else made it
	Provider string        `json:"provider"`
	Limit    string        `json:"provider_limit"`
	Latest   int64         `json:"latest"`
	Fields   []string      `json:"fields"`   // the latest version's
	Versions []VersionInfo `json:"versions"` // newest first
	Unused   bool          `json:"unused"`   // nothing runs any version
	Created  string        `json:"created"`  // when version 1 was written
	Revealed string        `json:"revealed"` // "never", or when a value was last revealed
}

// VersionInfo is one version. Revealed is nil when its value was never revealed.
type VersionInfo struct {
	N         int64    `json:"n"`
	At        string   `json:"at"`
	By        string   `json:"by"`
	Agent     string   `json:"agent,omitempty"`
	How       string   `json:"how"`
	Fields    []string `json:"fields"`
	Destroyed *Stamp   `json:"destroyed,omitempty"`
	Revealed  *Stamp   `json:"revealed,omitempty"`
	UsedBy    []User   `json:"used_by"`
}

// Stamp is when something was done and by whom.
type Stamp struct {
	At string `json:"at"`
	By string `json:"by"`
}

// User is one object that runs a version.
type User struct {
	Kind string `json:"kind"`
	Name string `json:"name"`
	Held bool   `json:"held"` // it declares the version, so `secret set` does not move it
}

// Show describes one secret; List every secret of a tenant, by name.
func (s *Service) Show(ctx context.Context, tenant, name string) (Info, error) {
	is, err := s.infos(ctx, tenant, name)
	if err != nil {
		return Info{}, err
	}
	if len(is) == 0 {
		return Info{}, fmt.Errorf("no secret %s in tenant %s: %w", name, tenant, store.ErrNotFound)
	}
	return is[0], nil
}

func (s *Service) List(ctx context.Context, tenant string) ([]Info, error) {
	return s.infos(ctx, tenant, "")
}

func (s *Service) infos(ctx context.Context, tenant, only string) ([]Info, error) {
	v, err := s.Store.Read(ctx, s.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	k, err := view.LoadKinds(v)
	if err != nil {
		return nil, err
	}
	t, err := v.Tenant(tenant)
	if err != nil {
		return nil, fmt.Errorf("tenant %s: %w", tenant, err)
	}
	// What runs which version: the tenant's workloads, by their recorded versions, and in
	// the root tenant the certificates, by the key version each names.
	type use struct {
		secret string
		n      int64
	}
	users := map[use][]User{}
	if err := list(v, t.ID, k.Workload.Kind, func(w store.Object) error {
		if w.State != store.Live {
			return nil
		}
		wkr, err := v.KindRev(w.KindRev)
		if err != nil {
			return err
		}
		refs, rec := view.FSecretRefs(wkr, w)
		for sn, n := range rec {
			held := slices.ContainsFunc(refs, func(r view.SecretRef) bool { return r.Secret == sn && r.Version > 0 })
			users[use{sn, n}] = append(users[use{sn, n}], User{Kind: "workload", Name: w.Name, Held: held})
		}
		return nil
	}); err != nil {
		return nil, err
	}
	if t.ID == k.Root {
		if err := list(v, t.ID, k.Certificate.Kind, func(c store.Object) error {
			if sn := view.Str(k.Certificate, c, "key_secret"); c.State == store.Live && sn != "" {
				u := use{sn, view.Int(k.Certificate, c, "key_version")}
				users[u] = append(users[u], User{Kind: "certificate", Name: c.Name})
			}
			return nil
		}); err != nil {
			return nil, err
		}
		if err := list(v, t.ID, k.Domain.Kind, func(d store.Object) error {
			if d.State != store.Live {
				return nil
			}
			dkr, err := v.KindRev(d.KindRev)
			if err != nil {
				return err
			}
			for sn, n := range view.DomainSecretVersions(dkr, d) {
				users[use{sn, n}] = append(users[use{sn, n}], User{Kind: "domain", Name: d.Name})
			}
			return nil
		}); err != nil {
			return nil, err
		}
		// The identity provider, by the version recorded for its client secret (C4).
		ps, err := view.Providers(v, k)
		if err != nil {
			return nil, err
		}
		for _, p := range ps {
			if p.SecretVersion > 0 {
				u := use{p.Secret, p.SecretVersion}
				users[u] = append(users[u], User{Kind: "identity_provider", Name: p.Object.Name})
			}
		}
	}
	actor := func(id string) string {
		if x, err := ident.Parse(id); err == nil {
			return strings.TrimSuffix(v.ActorName(x), " (retired)")
		}
		return id
	}
	out := []Info{}
	add := func(o store.Object) error {
		okr, err := v.KindRev(o.KindRev)
		if err != nil {
			return err
		}
		latest, vs := view.SecretVersions(okr, o)
		in := Info{Tenant: t.Path, Name: o.Name, Writer: v.ActorName(o.Writer), Provider: "file", Limit: ProviderLimit,
			Latest: latest, Fields: []string{}, Versions: []VersionInfo{}, Unused: true, Revealed: "never"}
		if made, reserved := view.OwnSecret(v, t.ID == t.Parent, o.Name, &o); made != "" {
			in.Own = made
		} else {
			in.Reserved = reserved
		}
		for i := len(vs) - 1; i >= 0; i-- {
			x := vs[i]
			vi := VersionInfo{N: x.N, At: x.At, By: actor(x.By), How: x.How, Fields: x.FieldNames(), UsedBy: users[use{o.Name, x.N}]}
			if x.Agent != "" {
				vi.Agent = view.AgentName(v, mustID(x.Agent))
			}
			if vi.UsedBy == nil {
				vi.UsedBy = []User{}
			}
			if len(vi.UsedBy) > 0 {
				in.Unused = false
			}
			if x.DestroyedAt != "" {
				vi.Destroyed = &Stamp{At: x.DestroyedAt, By: actor(x.DestroyedBy)}
			}
			if x.RevealedAt != "" {
				vi.Revealed = &Stamp{At: x.RevealedAt, By: actor(x.RevealedBy)}
				if in.Revealed == "never" || x.RevealedAt > in.Revealed {
					in.Revealed = x.RevealedAt
				}
			}
			if x.N == latest {
				in.Fields = x.FieldNames()
			}
			if x.N == 1 {
				in.Created = x.At
			}
			in.Versions = append(in.Versions, vi)
		}
		out = append(out, in)
		return nil
	}
	if only != "" {
		o, err := v.Object(t.ID, k.Secret.Kind, only)
		if err != nil {
			return nil, fmt.Errorf("secret %s in tenant %s: %w", only, tenant, err)
		}
		return out, add(o)
	}
	err = list(v, t.ID, k.Secret.Kind, func(o store.Object) error {
		if o.State != store.Live {
			return nil
		}
		return add(o)
	})
	return out, err
}

func mustID(s string) ident.ID {
	id, _ := ident.Parse(s)
	return id
}

// list calls f for every object of a kind in a tenant, by name.
func list(v store.View, tenant, kind ident.ID, f func(store.Object) error) error {
	var after store.Position
	for {
		os, nextPos, err := v.List(tenant, kind, after, 0)
		if err != nil {
			return err
		}
		for _, o := range os {
			if err := f(o); err != nil {
				return err
			}
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}
	return nil
}
