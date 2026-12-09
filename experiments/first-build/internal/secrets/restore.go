package secrets

import (
	"context"
	"errors"

	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Unopened is one version the store names whose value the provider does not give back:
// missing from the sealed file, or there but not opening under the root key.
type Unopened struct {
	Tenant  string // the tenant's path
	Name    string
	Version int64
	Missing bool   // the sealed file does not hold it
	Why     string // for one that is held: never a value
}

// OpenAll opens every version the store names, in every tenant, with the root key, and
// throws each value away. It returns how many opened and each that did not. A destroyed
// version is not expected and not counted. It writes nothing, to the store or the provider:
// `nextgen restore` runs it on a copy before anything is put in place, where the server's own
// check (Missing, then R0501) runs only once the server takes changes, and opens no value.
func (s *Service) OpenAll(ctx context.Context) (opened int, bad []Unopened, err error) {
	err = s.each(ctx, func(t store.Tenant, o store.Object, _ int64, versions []view.SecretVersion) {
		for _, x := range versions {
			if x.DestroyedAt != "" {
				continue
			}
			fields, gerr := s.Provider.Get(t.ID, o.Name, x.N)
			switch {
			case gerr == nil:
				clearAll(fields)
				opened++
			case errors.Is(gerr, ErrNoVersion):
				bad = append(bad, Unopened{Tenant: t.Path, Name: o.Name, Version: x.N, Missing: true})
			default:
				bad = append(bad, Unopened{Tenant: t.Path, Name: o.Name, Version: x.N, Why: gerr.Error()})
			}
		}
	})
	return opened, bad, err
}

// Empty is a provider that holds nothing and opens nothing: what a backup without a sealed
// file gives. Get answers ErrNoVersion for every version.
func Empty() *File { return &File{data: fileData{Values: map[string]string{}}} }
