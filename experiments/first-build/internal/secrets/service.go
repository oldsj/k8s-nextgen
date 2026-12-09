package secrets

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Service sets secrets and reads them for controllers, inside the server.
//
// A version is pinned by number: version N is the Nth value set, and the store records N and
// who set it. A content hash is not recorded, because a hash of a short value can be guessed
// offline by anyone who can read the store.
type Service struct {
	Store    store.Store
	Admit    *admission.Admitter
	Provider *File
	Budget   store.Budget

	mu sync.Mutex // one set at a time, so two sets cannot take one version number
}

// Reply is what secret set and its plan answer. It never holds the value.
type Reply struct {
	Plan    admission.Plan    `json:"plan"`
	Changed bool              `json:"changed"`
	Version int64             `json:"version"` // the version the value is, or would be
	Result  *admission.Result `json:"result,omitempty"`
}

// The line plan shows for a secret's value. The value itself is never shown.
const (
	lineChanged   = "value: changed (the value is never shown)"
	lineUnchanged = "value: unchanged, the same as version %d"
)

// Set plans, and unless planOnly applies, a new version of secret name in tenant (a path),
// whose value is value. The same value as the current version writes nothing. The value
// reaches the provider before the store names its version, so the store never names a
// version the provider lacks; a set whose changeset then fails leaves a version nothing names,
// which the next set replaces.
func (s *Service) Set(ctx context.Context, p authz.Principal, tenant, name string, value []byte, planOnly bool) (Reply, error) {
	if len(value) == 0 {
		return Reply{}, errors.New("the value is empty")
	}
	if len(value) > MaxValue {
		return Reply{}, fmt.Errorf("the value is %d bytes; a secret holds at most %d", len(value), MaxValue)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	tid, cur, versions, err := s.current(ctx, tenant, name)
	if err != nil {
		return Reply{}, err
	}
	writer := p.WriterID().String()
	if p.Controller != "" {
		writer = p.Controller // a controller's actor identity is resolved at apply
	}
	sp := p
	sp.SecretSet = true
	// The plan of a new version runs first. A rejected plan answers before the value is
	// compared with anything, so it says nothing about the value: one who may plan but not
	// set learns nothing by offering guesses.
	newVersions := map[string]string{}
	for k, v := range versions {
		newVersions[k] = v
	}
	newVersions["v"+strconv.FormatInt(cur+1, 10)] = writer
	cs := s.changeset(name, cur+1, newVersions)
	pl, err := s.Admit.Plan(ctx, sp, admission.PlanRequest{Tenant: tenant, Changeset: cs})
	if err != nil {
		return Reply{}, err
	}
	if len(pl.Rejections) > 0 {
		return Reply{Plan: pl}, nil
	}
	// A current version the provider lacks, as after a restore without the sealed file, is
	// replaced: the new value is a new version.
	changed := true
	if cur > 0 {
		old, err := s.Provider.Get(tid, name, cur)
		switch {
		case errors.Is(err, ErrNoVersion):
		case err != nil:
			return Reply{}, err
		default:
			changed = subtle.ConstantTimeCompare(old, value) != 1
		}
	}
	next := cur + 1
	if !changed {
		next = cur
		cs = s.changeset(name, cur, versions)
		if pl, err = s.Admit.Plan(ctx, sp, admission.PlanRequest{Tenant: tenant, Changeset: cs}); err != nil {
			return Reply{}, err
		}
		if len(pl.Rejections) > 0 {
			return Reply{Plan: pl}, nil
		}
	}
	for i := range pl.Objects {
		if pl.Objects[i].Kind == "secret" && pl.Objects[i].Name == name {
			if changed {
				pl.Objects[i].Derives = append(pl.Objects[i].Derives, lineChanged)
			} else {
				pl.Objects[i].Derives = append(pl.Objects[i].Derives, fmt.Sprintf(lineUnchanged, cur))
			}
		}
	}
	r := Reply{Plan: pl, Changed: changed, Version: next}
	if planOnly || len(pl.Rejections) > 0 || !changed {
		return r, nil
	}
	if err := s.Provider.Put(tid, name, next, value); err != nil {
		return Reply{}, err
	}
	res, err := s.Admit.Apply(ctx, sp, admission.ApplyRequest{Tenant: tenant, RequestID: ident.New(), Changeset: &cs})
	if err != nil {
		return Reply{}, err
	}
	r.Result = &res
	return r, nil
}

func (s *Service) changeset(name string, version int64, versions map[string]string) admission.Changeset {
	v, _ := json.Marshal(version)
	vs, _ := json.Marshal(versions)
	return admission.Changeset{Changes: []admission.Change{{Op: "put", Kind: "secret", Name: name,
		Fields: map[string]json.RawMessage{"version": v, "versions": vs}}}}
}

// current reads the secret's tenant identity, its current version (0 for none) and its
// versions map.
func (s *Service) current(ctx context.Context, tenant, name string) (ident.ID, int64, map[string]string, error) {
	v, err := s.Store.Read(ctx, s.Budget)
	if err != nil {
		return ident.ID{}, 0, nil, err
	}
	defer v.Close()
	t, err := v.Tenant(tenant)
	if err != nil {
		return ident.ID{}, 0, nil, fmt.Errorf("tenant %s: %w", tenant, err)
	}
	versions := map[string]string{}
	kr, err := v.Kind(t.ID, "secret")
	if err != nil {
		return ident.ID{}, 0, nil, err
	}
	o, err := v.Object(t.ID, kr.Kind, name)
	if errors.Is(err, store.ErrNotFound) {
		return t.ID, 0, versions, nil
	}
	if err != nil {
		return ident.ID{}, 0, nil, err
	}
	view.FJSON(kr, o, kinds.SecretVersions, &versions)
	return t.ID, view.FInt(kr, o, kinds.SecretVersion), versions, nil
}

// Read gives the current version of secret name in tenant (a path) and its value: the read
// path for controllers inside the server. Nothing outside the server calls it.
func (s *Service) Read(ctx context.Context, tenant, name string) ([]byte, int64, error) {
	tid, cur, _, err := s.current(ctx, tenant, name)
	if err != nil {
		return nil, 0, err
	}
	if cur == 0 {
		return nil, 0, fmt.Errorf("no secret %s in tenant %s: %w", name, tenant, store.ErrNotFound)
	}
	b, err := s.Provider.Get(tid, name, cur)
	return b, cur, err
}

// ReadVersion gives version n of secret name in tenant (a path): for a reader that pinned a
// version, such as a certificate that names its key's.
func (s *Service) ReadVersion(ctx context.Context, tenant, name string, n int64) ([]byte, error) {
	tid, cur, _, err := s.current(ctx, tenant, name)
	if err != nil {
		return nil, err
	}
	if cur == 0 || n < 1 || n > cur {
		return nil, fmt.Errorf("no version %d of secret %s in tenant %s: %w", n, name, tenant, store.ErrNotFound)
	}
	return s.Provider.Get(tid, name, n)
}

// Write sets secret name in tenant for a controller inside the server, and gives the version
// that holds value: the controllers' write path. An unchanged value keeps its version.
func (s *Service) Write(ctx context.Context, p authz.Principal, tenant, name string, value []byte) (int64, error) {
	r, err := s.Set(ctx, p, tenant, name, value, false)
	if err != nil {
		return 0, err
	}
	if len(r.Plan.Rejections) > 0 {
		return 0, fmt.Errorf("secret %s refused: %s", name, r.Plan.Rejections[0].Code+" "+r.Plan.Rejections[0].Message)
	}
	return r.Version, nil
}

// Missing is one version the store names that the provider does not hold.
type Missing struct {
	Tenant  string // the tenant's path
	Secret  ident.ID
	Name    string
	Version int64
	Current int64 // the secret's current version
}

// Missing lists every version the store names, in every tenant, that the provider lacks: the
// state after a store is restored without its sealed file, or with an older one.
func (s *Service) Missing(ctx context.Context) ([]Missing, error) {
	v, err := s.Store.Read(ctx, s.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	k, err := view.LoadKinds(v)
	if err != nil {
		return nil, err
	}
	ts, err := view.Tenants(v, k)
	if err != nil {
		return nil, err
	}
	var out []Missing
	for _, t := range ts {
		kr, err := v.Kind(t.ID, "secret")
		if err != nil {
			continue
		}
		after := ""
		for {
			os, err := v.List(t.ID, kr.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, o := range os {
				if o.State != store.Live {
					continue
				}
				okr, err := v.KindRev(o.KindRev)
				if err != nil {
					return nil, err
				}
				versions := map[string]string{}
				view.FJSON(okr, o, kinds.SecretVersions, &versions)
				cur := view.FInt(okr, o, kinds.SecretVersion)
				var ns []int64
				for key := range versions {
					if n, err := strconv.ParseInt(strings.TrimPrefix(key, "v"), 10, 64); err == nil {
						ns = append(ns, n)
					}
				}
				slices.Sort(ns)
				for _, n := range ns {
					if !s.Provider.Has(t.ID, o.Name, n) {
						out = append(out, Missing{Tenant: t.Path, Secret: o.ID, Name: o.Name, Version: n, Current: cur})
					}
				}
			}
			if len(os) < 1000 {
				break
			}
			after = os[len(os)-1].Name
		}
	}
	return out, nil
}
