package admission

import (
	"errors"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// What holds a retiring object (plans/controllers.md, slice 1, decision 3). A retirement
// completes, and its tombstone is written, only when nothing holds the object:
//
//   - a reference of the dependency obligation resolves to it, from any object: a retiring
//     referrer keeps its references until its own tombstone, so what it refers to is not
//     retired before it (ADR 0008, "dependents first");
//   - a decision that belongs to it still holds something, by the table below.
//
// Everything here is read from the store. A node's report takes part only once a controller
// has made it a decision: an instance stopped, a volume_node set aside.

// holding says, per decision kind, what a decision of that kind still holds for the declared
// object it belongs to: "" when it holds nothing. A kind that is not here never holds:
// outcome, placement, provider_metadata and node_session. The table is the release's code; the
// design has a decision kind declare its holding states as data, so that an extension's kind
// takes part (a shortcut, in the plan's build log).
var holding = map[string]func(kr kinds.KindRev, o store.Object) string{
	"instance": func(kr kinds.KindRev, o store.Object) string {
		node := view.Str(kr, o, "node")
		switch st := view.Str(kr, o, "state"); st {
		case "stopped", "done":
			return ""
		case "placed":
			return fmt.Sprintf("placed on node %s, which has not reported it stopped", node)
		default:
			return fmt.Sprintf("in state %s; controller:instances has not stopped it", st)
		}
	},
	"diagnosis": func(kr kinds.KindRev, o store.Object) string {
		if view.Str(kr, o, "state") != "open" {
			return ""
		}
		return fmt.Sprintf("%s, open; the controller that opened it has not ended it", view.Str(kr, o, "code"))
	},
	"volume_node": func(kr kinds.KindRev, o store.Object) string {
		if st := view.Str(kr, o, "state"); st != "" && st != "fixed" {
			return ""
		}
		return fmt.Sprintf("fixed on node %s, which has not reported the volume set aside", view.Str(kr, o, "node"))
	},
	"certificate": func(kr kinds.KindRev, o store.Object) string {
		// What the certificates loop ends for a deleted domain: a chain, or names an order
		// is still being made for.
		var names []string
		view.JSON(kr, o, "names", &names)
		if view.Str(kr, o, "chain") == "" && len(names) == 0 {
			return ""
		}
		return "its chain or names are still kept; controller:certificates has not ended it"
	},
	"dns_record": func(kr kinds.KindRev, o store.Object) string {
		if view.Str(kr, o, "status") != "kept" {
			return ""
		}
		return fmt.Sprintf("%s is still kept in zone %s; controller:records has not removed it", view.Str(kr, o, "host"), view.Str(kr, o, "zone"))
	},
}

// holdingKinds is holding's kinds in the order holds are listed.
var holdingKinds = []string{"instance", "volume_node", "certificate", "dns_record", "diagnosis"}

// Hold is one thing that holds a retiring object: a referrer, through a field, or a decision
// that belongs to it.
type Hold struct {
	Kind   string   `json:"kind"`
	Name   string   `json:"name"`
	ID     ident.ID `json:"id"`
	Tenant string   `json:"tenant,omitempty"` // a referrer's tenant, when not the object's own
	// A referrer: its state (live or retiring) and the field it refers through.
	State   string `json:"state,omitempty"`
	Through string `json:"through,omitempty"`
	// A decision: what it still holds.
	Why string `json:"why,omitempty"`
}

// String names a holder to a person. A referrer is named by identity and state, since a
// retiring object's name may already belong to a new object:
// "workload pg <identity> (retiring), through mounts[0].volume".
func (h Hold) String() string {
	if h.Through == "" {
		return fmt.Sprintf("%s %s, %s", h.Kind, h.Name, h.Why)
	}
	in := ""
	if h.Tenant != "" {
		in = " in " + h.Tenant
	}
	return fmt.Sprintf("%s %s %s%s (%s), through %s", h.Kind, h.Name, h.ID, in, h.State, h.Through)
}

// Holds lists what holds the object id: its referrers first, then its decisions. An empty
// list means its retirement may complete.
func Holds(v store.View, id ident.ID) ([]Hold, error) {
	o, err := v.ObjectByID(id)
	if err != nil {
		return nil, err
	}
	refs, err := v.Referrers(id)
	if err != nil {
		return nil, err
	}
	var out []Hold
	for _, r := range refs {
		h, err := referrerHold(v, o.Tenant, r)
		if err != nil {
			return nil, err
		}
		out = append(out, h)
	}
	ds, err := decisionHolds(v, id)
	return append(out, ds...), err
}

// ReferrerHold and DecisionHolds are Holds in two parts, for a reader that pages through the
// referrers (the referrers command, plans/referrers.md).
func ReferrerHold(v store.View, tenant ident.ID, r store.Referrer) (Hold, error) {
	return referrerHold(v, tenant, r)
}

func DecisionHolds(v store.View, id ident.ID) ([]Hold, error) { return decisionHolds(v, id) }

// referrerHold is the hold a dependency reference makes on its target, which is in tenant.
func referrerHold(v store.View, tenant ident.ID, r store.Referrer) (Hold, error) {
	fkr, err := v.KindRev(r.From.KindRev)
	if err != nil {
		return Hold{}, err
	}
	h := Hold{Kind: fkr.Name, Name: r.From.Name, ID: r.From.ID, State: r.From.State.String(),
		Through: kinds.RefAt(fieldName(fkr, r.Field), r.Pos)}
	if r.From.Tenant != tenant {
		ft, err := v.TenantByID(r.From.Tenant)
		if err != nil {
			return Hold{}, err
		}
		h.Tenant = ft.Path
	}
	return h, nil
}

// decisionHolds lists the decisions that belong to id and still hold something.
func decisionHolds(v store.View, id ident.ID) ([]Hold, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	var out []Hold
	for _, name := range holdingKinds {
		dk, err := v.Kind(root.ID, name)
		if errors.Is(err, store.ErrNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		objs, err := v.Belonging(id, dk.Kind)
		if err != nil {
			return nil, err
		}
		for _, o := range objs {
			if o.State != store.Live {
				continue
			}
			kr, err := v.KindRev(o.KindRev)
			if err != nil {
				return nil, err
			}
			if why := holding[name](kr, o); why != "" {
				out = append(out, Hold{Kind: name, Name: o.Name, ID: o.ID, Why: why})
			}
		}
	}
	return out, nil
}

// HoldLines is Holds as lines for a person, at most max of them, then how many more.
func HoldLines(hs []Hold, max int) []string {
	var out []string
	for i, h := range hs {
		if i == max {
			out = append(out, fmt.Sprintf("and %d more", len(hs)-max))
			break
		}
		out = append(out, h.String())
	}
	return out
}
