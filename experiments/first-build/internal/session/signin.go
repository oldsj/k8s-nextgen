package session

import (
	"encoding/base64"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Sign-in at the gateway, in the session (plans/c4-sign-in.md, "B: the control plane", step
// 6). This file is the one place a client secret or a sign-in key is read for a node:
//   - only for a node whose gateway serves a signed-in route (view.SignIns lists nothing else);
//   - only for a node whose agent says it enforces sign-in (withhold);
//   - the sign-in key itself is never sent: each gateway gets keys derived from it for that
//     gateway alone (derive.GatewayKey).
//
// Nothing here is logged but names, versions and errors that hold no value.

// withhold removes from gws every route the node's agent would serve to more people than the
// route admits, and returns one line per route removed:
//   - every route that is not public, when the agent does not say it enforces a route's who
//     (Hello.capability below nodeproto.CapabilitySignIn): it would serve the route to everyone;
//   - every route that has groups, when the session's protocol is below nodeproto.GroupsSince:
//     its agent does not know the field and would admit every signed-in person;
//   - every route whose who is members, when the session's protocol is below
//     nodeproto.BuiltInSince: its agent does not know a route's members.
//
// A line names the route and its host, and never its groups.
func (r *Registry) withhold(n *node, gws []nodeproto.Gateway, protocol int) []string {
	r.mu.Lock()
	capability := n.hello.capability
	r.mu.Unlock()
	if capability >= nodeproto.CapabilitySignIn && protocol >= nodeproto.BuiltInSince {
		return nil
	}
	var out []string
	for gi := range gws {
		kept := []nodeproto.Route{}
		for _, rt := range gws[gi].Routes {
			switch {
			case rt.Who != "public" && capability < nodeproto.CapabilitySignIn:
				out = append(out, fmt.Sprintf("route %s (%s, who %s) on gateway %s is not sent to node %s and not served there: its agent does not support sign-in yet (capability %d, needs %d)",
					rt.Name, rt.Host, rt.Who, gws[gi].Name, n.name, capability, nodeproto.CapabilitySignIn))
			case len(rt.Groups) > 0 && protocol < nodeproto.GroupsSince:
				out = append(out, fmt.Sprintf("route %s (%s, who %s, narrowed to %d groups) on gateway %s is not sent to node %s and not served there: its agent speaks protocol version %d, below %d, and would admit every signed-in person; the route is served once the agent is upgraded",
					rt.Name, rt.Host, rt.Who, len(rt.Groups), gws[gi].Name, n.name, protocol, nodeproto.GroupsSince))
			case rt.Who == "members" && protocol < nodeproto.BuiltInSince: // plans/first-fifteen-minutes.md, slice 7
				out = append(out, fmt.Sprintf("route %s (%s, who members) on gateway %s is not sent to node %s and not served there: its agent speaks protocol version %d, below %d, and does not know a route's members; the route is served once the agent is upgraded",
					rt.Name, rt.Host, gws[gi].Name, n.name, protocol, nodeproto.BuiltInSince))
			default:
				kept = append(kept, rt)
			}
		}
		gws[gi].Routes = kept
	}
	return out
}

// signIns fills each gateway's sign-in with its client secret and its gateway keys. An entry
// whose client secret or key cannot be read is left out, and the reason is logged without a
// value: the node then answers 503 on that gateway's signed-in routes.
//
// The keys: one derived from the sign-in key's latest version, and one from the version
// before it while that version's sign-ins can still be alive, which is for one sign-in
// lifetime after the latest version was written. Past that, the previous key is not sent, so
// a key that has leaked stops opening anything.
func (r *Registry) signIns(n *node, sis []view.SignInRef, key view.SignInKey, withheld []string, protocol int) []nodeproto.SignIn {
	out := []nodeproto.SignIn{}
	var notes []string
	for _, ref := range sis {
		si := ref.SignIn
		// The built-in sign-in (plans/first-fifteen-minutes.md, slice 7) has no client secret,
		// and an agent below protocol 14 would ignore it: it is sent no entry.
		if si.BuiltIn != nil && protocol < nodeproto.BuiltInSince {
			notes = append(notes, fmt.Sprintf("sign-in for gateway %s not sent: it is the built-in sign-in, and the node's agent speaks protocol version %d, below %d", si.Gateway, protocol, nodeproto.BuiltInSince))
			continue
		}
		var fields map[string][]byte
		var err error
		if si.BuiltIn == nil {
			fields, err = r.o.Keys.ReadFields(r.ctx, "root", ref.Secret, ref.Version)
		}
		if err == nil && si.BuiltIn == nil {
			secret, ok := fields[ref.Field]
			if !ok || len(secret) == 0 {
				err = fmt.Errorf("it has no field %s", ref.Field)
			}
			si.ClientSecret = string(secret)
			for _, b := range fields {
				clear(b)
			}
		}
		if err != nil {
			notes = append(notes, fmt.Sprintf("sign-in for gateway %s not sent: its client secret, secret %s version %d: %v", si.Gateway, ref.Secret, ref.Version, err))
			continue
		}
		if !key.Usable() {
			why := "does not exist yet"
			if key.Exists && key.Foreign {
				why = "was not made by the control plane (its writer is " + key.Writer + "), and a key someone else chose is never used"
			}
			notes = append(notes, fmt.Sprintf("sign-in for gateway %s not sent: the sign-in key, secret %s, %s", si.Gateway, derive.SignInKeySecret, why))
			continue
		}
		versions := []int64{key.Latest}
		if at, err := time.Parse(time.RFC3339, key.LatestAt); err == nil && key.Previous &&
			time.Since(at) < time.Duration(si.SignedInForMs)*time.Millisecond {
			versions = append(versions, key.Latest-1)
		}
		for i, ver := range versions {
			raw, err := r.o.Keys.ReadVersion(r.ctx, "root", derive.SignInKeySecret, ver)
			var gk []byte
			if err == nil {
				gk, err = derive.GatewayKey(raw, ref.GatewayID.String())
				clear(raw)
			}
			if err != nil {
				if i == 0 {
					notes = append(notes, fmt.Sprintf("sign-in for gateway %s not sent: the sign-in key, secret %s version %d: %v", si.Gateway, derive.SignInKeySecret, ver, err))
					si.Keys = nil
					break
				}
				notes = append(notes, fmt.Sprintf("gateway %s: the previous sign-in key, version %d, is not sent: %v", si.Gateway, ver, err))
				continue
			}
			si.Keys = append(si.Keys, nodeproto.SignInKey{ID: strconv.FormatInt(ver, 10), Key: base64.StdEncoding.EncodeToString(gk)})
			clear(gk)
		}
		if len(si.Keys) == 0 {
			continue
		}
		out = append(out, si)
	}
	// One log line per change, not one per keepalive.
	note := strings.Join(append(append([]string{}, withheld...), notes...), "\n")
	r.mu.Lock()
	changed := note != n.signInNote
	n.signInNote, n.withheld = note, withheld
	r.mu.Unlock()
	if changed && note != "" {
		for _, l := range strings.Split(note, "\n") {
			r.o.Logf("node %s: %s", n.name, l)
		}
	}
	return out
}

// ownSecrets notes, for each secret the deliveries name in tenant t, the controller it belongs
// to, if it is one of the control plane's own (view/ownsecrets.go). A secret that cannot be
// read is left out: the read of its value fails by itself.
func (r *Registry) ownSecrets(v store.View, t store.Tenant, ds []nodeproto.SecretDelivery, own map[string]string) {
	kr, err := v.Kind(t.ID, "secret")
	if err != nil {
		return
	}
	for _, d := range ds {
		var obj *store.Object
		if o, err := v.Object(t.ID, kr.Kind, d.Secret); err == nil {
			obj = &o
		}
		if owner := view.Own(v, t.ID == t.Parent, d.Secret, obj); owner != "" {
			own[t.Path+"/"+d.Secret] = owner
		}
	}
}
