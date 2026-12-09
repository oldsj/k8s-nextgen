package view

import (
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// The control plane's own secrets (plans/c4-sign-in.md, "Build log: fixes from the second
// independent check"). A secret is the control plane's own when a controller made it, which
// its record says: the secret's writer is that controller, and no one else can become its
// writer. In the root tenant the names in derive.ReservedSecret are the control plane's own
// whether or not the secret exists yet.
//
// For such a secret: no workload, domain or identity provider may name it; no person or agent
// may set, stage, roll, reveal or destroy it; and its value is given to no workload.

// OwnSecret tells whose a secret is. made is the controller that made it ("" when a person
// did, or it does not exist: o nil). reserved is the controller its name belongs to in the
// root tenant ("" for any other name or tenant).
func OwnSecret(v store.View, root bool, name string, o *store.Object) (made, reserved string) {
	if o != nil {
		if w := v.ActorName(o.Writer); strings.HasPrefix(w, "controller:") {
			made = strings.TrimSuffix(w, " (retired)")
		}
	}
	if root {
		reserved = derive.ReservedSecret(name)
	}
	return made, reserved
}

// Own is the controller a secret belongs to, by who made it or by its name; "" for an
// ordinary secret.
func Own(v store.View, root bool, name string, o *store.Object) string {
	made, reserved := OwnSecret(v, root, name, o)
	if made != "" {
		return made
	}
	return reserved
}

// versionBy names who wrote a version: a controller's name, or an actor's as ActorName shows it.
func versionBy(v store.View, by string) string {
	if id, err := ident.Parse(by); err == nil {
		return strings.TrimSuffix(v.ActorName(id), " (retired)")
	}
	return by
}
