package admission

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The admit path (plans/first-fifteen-minutes.md, slice 7; decisions 4 and 6). A sign_in is
// written here only, inside the server, with the principal's SignInAdmit flag, which no token
// carries; every other write of one is refused P0408 (evaluate.go). What it allows:
//   - who: a person's own token, not an agent's or a node's, whose line holds on the root, and
//     whose person holds a role that allows read on the root (admin or reader), checked again
//     in the write's turn;
//   - what: one sign_in for that person and no other, with the code they typed, made now and
//     ending one lifetime later; their own sign-ins that have ended are deleted in the same
//     changeset;
//   - how many: at most derive.MaxLiveSignIns live for one person (CodeSignInCap);
//   - which code: one no live sign-in holds, whoever holds it (CodeSignInWriter, P0408). A code
//     names one browser, and a gateway given two sign-ins with one code lets that browser in as
//     either, so a second admit of a code would hand a browser already admitted to another
//     person. The check is made in the turn, which is one at a time, so of two admits of one
//     code at once one commits and the other is refused; the dry run that `admit` sends first
//     makes it too, so the refusal comes before the question.
//
// The code is checked for its form, and against the live sign-ins. The control plane cannot
// tell which browser shows it: the gateway derived it, and keeps nothing between requests.

// CodeSignInCap refuses a sign-in past the most one person may have live
// (plans/release-10-shapes.md, "Codes given out").
const CodeSignInCap = "Q0105"

// SignInAdmit is `nextgen sign-in admit`'s request.
type SignInAdmit struct {
	Code string `json:"code"`
	Dry  bool   `json:"dry,omitempty"` // say what admit would do, and write nothing
	// LifetimeMs is a shorter lifetime, which the API takes from a request under the test
	// hooks only.
	LifetimeMs int64 `json:"lifetime_ms,omitempty"`
}

// SignInAdmitted is what admit did, or on a dry run would do.
type SignInAdmitted struct {
	ID        ident.ID  `json:"id,omitzero"` // the sign_in's identity; zero on a dry run
	Name      string    `json:"name"`
	Person    string    `json:"person"`
	Made      string    `json:"made"`
	Ends      string    `json:"ends"`
	Gateways  []string  `json:"gateways"`             // the gateways with a sign-in host: each is sent it
	NoGateway string    `json:"no_gateway,omitempty"` // why no gateway is sent it
	Live      int       `json:"live"`                 // the person's live sign-ins, this one included
	Deleted   int       `json:"deleted"`              // their ended sign-ins this admit deletes
	Index     rev.Index `json:"index,omitzero"`
	Changeset ident.ID  `json:"changeset,omitzero"`
}

// personOnly refuses every principal but a person's own token whose line holds on the root.
func personOnly(p authz.Principal, what string) error {
	if p.Person == "" || p.Agent != "" || p.Node != "" || p.Controller != "" || p.Release {
		return fmt.Errorf("error[%w] only a person's own token may %s; this token is %s", authz.ErrDenied, what, p.Actor())
	}
	if p.Below() {
		return fmt.Errorf("error[%w] only a token whose line holds on the root may %s; this one holds on %s", authz.ErrDenied, what, p.Tenant)
	}
	return nil
}

// AdmitSignIn writes one sign-in for the person whose token sent the request: `nextgen
// sign-in admit CODE`. A refusal writes nothing.
func (a *Admitter) AdmitSignIn(ctx context.Context, p authz.Principal, r SignInAdmit) (SignInAdmitted, error) {
	if err := personOnly(p, "admit a sign-in"); err != nil {
		return SignInAdmitted{}, err
	}
	code, ok := derive.SignInCode(r.Code)
	if !ok {
		// The refusal does not repeat what was typed.
		return SignInAdmitted{}, &Rejected{[]kinds.Rejection{{Code: kinds.CodeRange, Field: "code",
			Message: fmt.Sprintf("a code is the %d characters the sign-in page shows, of %s (a hyphen or a space in the middle may be typed); what was given is not one", derive.SignInCodeLen, derive.SignInCodeAlphabet)}}}
	}
	life := time.Duration(derive.SignInLifetimeMs) * time.Millisecond
	if r.LifetimeMs > 0 && r.LifetimeMs < derive.SignInLifetimeMs {
		life = time.Duration(r.LifetimeMs) * time.Millisecond
	}
	var out SignInAdmitted
	res, err := a.turn(ctx, p, kinds.RootTenant, a.o.Budget, false, ident.ID{}, func(ctx context.Context, v store.View) (*entry.Entry, Result, error) {
		p, err := a.resolve(v, p)
		if err != nil {
			return nil, Result{}, err
		}
		if err := mayWrite(v, p, kinds.RootTenant, authz.Read); err != nil { // grants.go
			return nil, Result{}, err
		}
		k, err := view.LoadKinds(v)
		if err != nil {
			return nil, Result{}, err
		}
		all, err := view.AllSignIns(v, k)
		if err != nil {
			return nil, Result{}, err
		}
		now := time.Now().UTC()
		// A code a live sign-in holds is not admitted again, by anyone (plans/first-fifteen-
		// minutes.md, "Build log: sign1", F1). The refusal names no person and does not repeat
		// the code.
		for _, s := range all {
			if s.Code == code && s.Live(now) {
				return nil, Result{}, &Rejected{[]kinds.Rejection{{Code: CodeSignInWriter, Field: "code",
					Message: "this code is already admitted: a live sign-in holds it, and a code admits one browser once; load the sign-in page again for a new code, and admit that one"}}}
			}
		}
		cs := Changeset{}
		live := 0
		for _, s := range all {
			if s.Person != p.ID || s.Object.Writer != p.ID || s.Object.State != store.Live {
				continue
			}
			if s.Live(now) {
				live++
			} else if len(cs.Changes) < a.o.MaxChanges-1 {
				cs.Changes = append(cs.Changes, Change{Op: "delete", Kind: "sign_in", Name: s.Object.Name})
			}
		}
		if live >= derive.MaxLiveSignIns {
			return nil, Result{}, &Rejected{[]kinds.Rejection{{Code: CodeSignInCap, Field: "code",
				Message: fmt.Sprintf("%s has %d live sign-ins, the most one person may have; `nextgen sign-in list` shows them, `nextgen sign-in end ID` ends one, and each ends by itself at its end", p.Person, live)}}}
		}
		b := make([]byte, 8)
		if _, err := rand.Read(b); err != nil {
			return nil, Result{}, err
		}
		name := "si-" + hex.EncodeToString(b)
		made := now.Truncate(time.Second)
		ends := made.Add(life)
		fields := map[string]json.RawMessage{}
		for f, x := range map[string]string{"person": p.ID.String(), "code": code, "made": made.Format(time.RFC3339), "ends": ends.Format(time.RFC3339)} {
			fields[f], _ = json.Marshal(x)
		}
		cs.Changes = append([]Change{{Op: "put", Kind: "sign_in", Name: name, Fields: fields}}, cs.Changes...)
		pa := p
		pa.SignInAdmit = true
		ev, err := a.evaluate(v, pa, kinds.RootTenant, cs, ident.ID{})
		if err != nil {
			return nil, Result{}, err
		}
		if len(ev.rej) > 0 {
			return nil, Result{}, &Rejected{ev.rej}
		}
		out = SignInAdmitted{Name: name, Person: p.Person, Made: made.Format(time.RFC3339), Ends: ends.Format(time.RFC3339),
			Live: live + 1, Deleted: len(cs.Changes) - 1}
		if out.Gateways, out.NoGateway, err = builtInGateways(v, k); err != nil {
			return nil, Result{}, err
		}
		res := ev.result()
		if r.Dry || ev.entry == nil {
			return nil, res, nil
		}
		res.Changeset = ev.entry.Changeset.ID
		return ev.entry, res, nil
	})
	if err != nil {
		return SignInAdmitted{}, err
	}
	if !r.Dry {
		out.Index, out.Changeset = res.Index, res.Changeset
		for _, o := range res.Objects {
			if o.Kind == "sign_in" && o.Name == out.Name {
				out.ID = o.ID
			}
		}
	}
	return out, nil
}

// builtInGateways names the gateways that are sent a sign-in admit writes: with no identity
// provider declared, each with a sign-in host. why says why there is none.
func builtInGateways(v store.View, k view.Kinds) (names []string, why string, err error) {
	ps, err := view.Providers(v, k)
	if err != nil {
		return nil, "", err
	}
	if len(ps) > 0 {
		return []string{}, fmt.Sprintf("identity provider %s is declared, so every gateway sends people to it and is sent no admitted sign-in", ps[0].Object.Name), nil
	}
	gws, err := store.ListAll(v, k.Root, k.Gateway.Kind)
	if err != nil {
		return nil, "", err
	}
	names = []string{}
	for _, g := range gws {
		if g.State == store.Live && view.FStr(k.Gateway, g, kinds.GatewaySignInHost) != "" {
			names = append(names, g.Name)
		}
	}
	if len(names) == 0 {
		why = "no gateway has a sign-in host"
	}
	return names, why, nil
}

// EndSignIn deletes one of the person's own sign-ins: `nextgen sign-in end ID`. Another
// person's is refused by the writer rule (P0401): it ends when that person's token is removed.
func (a *Admitter) EndSignIn(ctx context.Context, p authz.Principal, id ident.ID) (Result, error) {
	if err := personOnly(p, "end a sign-in"); err != nil {
		return Result{}, err
	}
	return a.turn(ctx, p, kinds.RootTenant, a.o.Budget, true, ident.ID{}, func(ctx context.Context, v store.View) (*entry.Entry, Result, error) {
		p, err := a.resolve(v, p)
		if err != nil {
			return nil, Result{}, err
		}
		if err := mayWrite(v, p, kinds.RootTenant, authz.Read); err != nil {
			return nil, Result{}, err
		}
		root, err := v.Tenant(kinds.RootTenant)
		if err != nil {
			return nil, Result{}, err
		}
		o, err := v.ObjectByID(id)
		var kr kinds.KindRev
		if err == nil {
			kr, err = v.KindRev(o.KindRev)
		}
		if errors.Is(err, store.ErrNotFound) || (err == nil && (kr.Name != "sign_in" || o.Tenant != root.ID || o.State != store.Live)) {
			return nil, Result{}, reject(CodeNoObject, id.String(), "there is no live sign-in %s", id)
		}
		if err != nil {
			return nil, Result{}, err
		}
		pa := p
		pa.SignInAdmit = true
		ev, err := a.evaluate(v, pa, kinds.RootTenant, Changeset{Changes: []Change{{Op: "delete", Kind: "sign_in", Name: o.Name}}}, ident.ID{})
		if err != nil {
			return nil, Result{}, err
		}
		if len(ev.rej) > 0 {
			return nil, Result{}, &Rejected{ev.rej}
		}
		res := ev.result()
		if ev.entry == nil {
			return nil, res, nil
		}
		res.Changeset = ev.entry.Changeset.ID
		return ev.entry, res, nil
	})
}
