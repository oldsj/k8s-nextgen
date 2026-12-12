package admission

import (
	"fmt"
	"slices"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// A secret is attached only by its writer (plans/two-tenants.md, decision 10 and slice G2). An
// object may refer to a secret only when the object's writer is the secret's writer: a
// workload's secrets, a domain's credentials, the identity provider's client secret, a backup
// target's credential, and a reference to a secret in a kind a tenant declares. It is the rule
// reveal follows, and secret roll already refuses to move an object another actor wrote. An
// agent writes as its person, so its token may attach its person's secret and read the value
// from inside; plan says so under the object. Closing that is the first policy (decision 10).
//
// The check reads each referred secret once, by its identity, and only for the objects the
// changeset's own changes put. The objects a secret command's roll moves are checked by the
// roll (P0401). A secret the changeset makes is its writer's: only `secret set` makes one, and
// that changeset puts nothing else.

// checkSecretWriters refuses, with P0407, a reference to a secret another actor wrote, from an
// object the changeset puts. It adds to lines, keyed "kind/name", the one line plan prints
// under an object an agent's token attaches its person's secret to.
func checkSecretWriters(v store.View, rr *refResolver, p authz.Principal, objs []*pending, lines map[string][]string, add func(kinds.Rejection)) error {
	root := rr.t.ID == rr.t.Parent
	for _, pd := range objs {
		if pd.change == 0 || pd.newKR != nil || (pd.row.Op != entry.Insert && pd.row.Op != entry.Update) {
			continue
		}
		refs, err := rr.of(pd)
		if err != nil {
			return err
		}
		var attached []string
		for _, x := range refs {
			if x.use.Kind != "secret" || x.plan.State != "resolved" {
				continue
			}
			o, err := v.ObjectByID(x.ref.Target)
			if err != nil {
				return err
			}
			// One of the control plane's own is refused by its own rule (P0507), which says why.
			if made, _ := view.OwnSecret(v, root, o.Name, &o); made != "" {
				continue
			}
			if o.Writer == pd.row.Writer {
				attached = append(attached, o.Name)
				continue
			}
			mine, theirs := v.ActorName(pd.row.Writer), v.ActorName(o.Writer)
			add(kinds.Rejection{Code: CodeSecretWriter, Object: pd.row.Name, Field: refField(pd.kr, x.plan),
				Message: fmt.Sprintf("secret %s was written by %s, and this %s's writer is %s: an object refers only to a secret its own writer wrote",
					o.Name, theirs, pd.kr.Name, mine),
				Help: fmt.Sprintf("%s applies this %s, or %s sets a secret of their own and names it; handing a secret to another writer is not designed (ADR 0029, Open)",
					theirs, pd.kr.Name, mine)})
		}
		if p.Agent != "" && len(attached) > 0 {
			sort.Strings(attached)
			attached = slices.Compact(attached)
			key := pd.kr.Name + "/" + pd.row.Name
			lines[key] = append(lines[key], fmt.Sprintf("an agent's token attaches secret %s: agent %s, writing as %s, who wrote it; the agent can read the value from inside",
				strings.Join(attached, ", "), p.Agent, v.ActorName(pd.row.Writer)))
		}
	}
	return nil
}

// secretWaiting refuses, with P0407, a secret this changeset makes that would resolve a
// reference waiting for its name in an object another actor wrote: the reference resolves in
// the same entry (evaluate.go), so the secret would be attached by someone other than its
// writer.
func secretWaiting(v store.View, pd *pending, w store.Referrer, add func(kinds.Rejection)) {
	if pd.kr.Name != "secret" || w.From.Writer == pd.row.Writer {
		return
	}
	add(kinds.Rejection{Code: CodeSecretWriter, Object: pd.row.Name,
		Message: fmt.Sprintf("%s refers to secret %s and was written by %s, and this secret's writer would be %s: an object refers only to a secret its own writer wrote",
			w.From.Name, pd.row.Name, v.ActorName(w.From.Writer), v.ActorName(pd.row.Writer)),
		Help: fmt.Sprintf("%s sets the secret, or %s is changed to name another", v.ActorName(w.From.Writer), w.From.Name)})
}

// refField is where a reference sits, as a refusal names the field: a plain field by its name,
// a list's element or a record's sub-field by its position, a map's by its key.
func refField(kr kinds.KindRev, rp RefPlan) string {
	switch {
	case rp.Key != "":
		return fmt.Sprintf("%s[%q]", rp.Field, rp.Key)
	case strings.Contains(rp.Field, "."):
		return kinds.RefAt(rp.Field, rp.Pos)
	}
	if f, ok := kr.FieldByName(rp.Field); ok && f.Type.Base == "list" {
		return kinds.RefAt(rp.Field, rp.Pos)
	}
	return rp.Field
}
