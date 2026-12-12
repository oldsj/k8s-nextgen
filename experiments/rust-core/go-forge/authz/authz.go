// Package authz is the Go shape of the Rust slice's proof: a struct with an unexported field
// and one function that makes it.
package authz

import "strings"

// ReadProof says the caller may read one tenant. Only MayRead fills it in.
type ReadProof struct{ tenant string }

// MayRead returns a proof that a token scoped to scope may read tenant.
func MayRead(scope, tenant string) (ReadProof, bool) {
	if tenant != scope && !strings.HasPrefix(tenant, scope+"/") {
		return ReadProof{}, false
	}
	return ReadProof{tenant: tenant}, true
}

func (p ReadProof) Tenant() string { return p.tenant }

// View is a read view handed to a controller's function.
type View struct{ objects map[string]string }

func NewView() View { return View{objects: map[string]string{"api": "busybox:1.37"}} }

// Objects gives the view's objects to read.
func (v View) Objects() map[string]string { return v.objects }
