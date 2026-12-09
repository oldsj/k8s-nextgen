package view

import (
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// AgentName is an agent's own name, "agent-a", from its identity; "" for none.
func AgentName(v store.View, id ident.ID) string {
	if id.IsZero() {
		return ""
	}
	n := strings.TrimSuffix(v.ActorName(id), " (retired)")
	if _, a, ok := strings.Cut(n, " via "); ok {
		return a
	}
	return n
}

// ActorByName finds the actor shown as name ("owner", "owner via agent-a",
// "controller:instances", "node:fake-a"), a live one before a retired one.
func ActorByName(v store.View, name string) (ident.ID, error) {
	actors, err := v.Actors()
	if err != nil {
		return ident.ID{}, err
	}
	var retired ident.ID
	for _, a := range actors {
		n := v.ActorName(a.ID)
		if n == name && a.State == store.Live {
			return a.ID, nil
		}
		if strings.TrimSuffix(n, " (retired)") == name {
			retired = a.ID
		}
	}
	if !retired.IsZero() {
		return retired, nil
	}
	return ident.ID{}, fmt.Errorf("no actor %q: %w", name, store.ErrNotFound)
}
