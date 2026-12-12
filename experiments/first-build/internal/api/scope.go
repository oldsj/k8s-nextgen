package api

import (
	"net/http"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// A tenant's own reads beyond objects (plans/two-tenants.md, decision 14, slices R1 and R2):
// explain, what-if, changesets, decisions, the workload view, subscribe and the secret lists
// check a read's scope as get and list do. A token whose line holds below the root reads them
// for its tenant and those below it; a tenant it may not read and one that does not exist get
// one answer, H0101, and an answer it may read leaves every other tenant out with no count.

// tenantIn resolves the tenant path in v for the request. For a scoped token, a tenant it may
// not read and one that does not exist get the same answer, H0101; for a token that reads
// everything, the store's own error stands.
func tenantIn(v store.View, r *http.Request, path string) (store.Tenant, error) {
	t, err := v.Tenant(path)
	if err != nil {
		return store.Tenant{}, hide(r, false, err)
	}
	if ok, err := mayRead(v, r, t.ID); err != nil || !ok {
		return store.Tenant{}, hide(r, true, orElse(err, store.ErrNotFound))
	}
	return t, nil
}

// objectIn resolves an object by tenant, kind and name for the request, as tenantIn does the
// tenant: a scoped token gets H0101 for a tenant it may not read, a secret, and anything that
// does not exist.
func objectIn(v store.View, r *http.Request, tenant, kind, name string) (store.Object, error) {
	if tenant == "" || kind == "" {
		return store.Object{}, bad("tenant and kind are required")
	}
	t, err := tenantIn(v, r, tenant)
	if err != nil {
		return store.Object{}, err
	}
	if !mayReadKind(r, kind) {
		return store.Object{}, hide(r, true, store.ErrNotFound)
	}
	kr, err := v.Kind(t.ID, kind)
	if err != nil {
		return store.Object{}, hide(r, false, err)
	}
	o, err := v.Object(t.ID, kr.Kind, name)
	if err != nil {
		return store.Object{}, hide(r, false, err)
	}
	return o, nil
}

// readsTenant is tenantIn in a view of its own, for a handler that reads through another.
func (s *Server) readsTenant(r *http.Request, path string) error {
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	_, err = tenantIn(v, r, path)
	return err
}

// scoped says whether the request's token reads less than everything.
func scoped(r *http.Request) bool {
	sc := scopeOf(r)
	return sc != nil && !sc.All
}

// mayShow is mayRead as a predicate for a line that names an object of tenant t: a failed read
// shows nothing.
func mayShow(v store.View, r *http.Request, t ident.ID) bool {
	ok, err := mayRead(v, r, t)
	return err == nil && ok
}
