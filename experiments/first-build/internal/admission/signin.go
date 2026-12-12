package admission

import (
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Sign-in at the gateway, at plan time (plans/c4-sign-in.md, D1 and D2). Each rule is one
// function here:
//   - checkProvider: an identity provider's own fields, that it is the cluster's only one,
//     and what plan prints under it;
//   - checkGatewaySignIn: a gateway's sign-in host;
//   - checkRouteSignIn: a route at a sign-in host, and what a signed-in route needs.
//
// The client secret's reference is checked with the other secret references, in secrets.go.

var secretField = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_.-]{0,62}$`)

// refuseOn adds one of kr's declared diagnoses as a refusal of an object of that kind.
func (e *edge) refuseOn(kr kinds.KindRev, object, field, code string, facts map[string]string) {
	d, _ := kr.Diagnosis(code)
	r := diag.Render(d, facts)
	msg := r.First
	for _, m := range r.More {
		msg += "\n  " + m
	}
	e.reject(kinds.Rejection{Code: code, Object: object, Field: field, Message: msg, Help: r.Help, Facts: facts})
}

// rootObjects lists the root tenant's live objects of kr after the changeset, by name.
func (e *edge) rootObjects(kr kinds.KindRev) ([]store.Object, error) {
	live, err := store.ListAll(e.v, e.root.ID, kr.Kind)
	if err != nil {
		return nil, err
	}
	inRoot := e.t.ID == e.root.ID
	var out []store.Object
	for _, o := range live {
		if o.State != store.Live || (inRoot && (e.byName[[2]string{kr.Name, o.Name}] != nil || e.gone[[2]string{kr.Name, o.Name}] != nil)) {
			continue
		}
		out = append(out, o)
	}
	if inRoot {
		for k, pd := range e.byName {
			if k[0] == kr.Name {
				out = append(out, pd.object())
			}
		}
	}
	slices.SortFunc(out, func(a, b store.Object) int { return strings.Compare(a.Name, b.Name) })
	return out, nil
}

// signInHosts maps each gateway's sign-in host to the gateway, after the changeset.
func (e *edge) signInHosts() (map[string]string, error) {
	gws, err := e.rootObjects(e.gw)
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, g := range gws {
		if h := view.FStr(e.gw, g, kinds.GatewaySignInHost); h != "" {
			out[h] = g.Name
		}
	}
	return out, nil
}

// checkProvider checks an identity provider put: its issuer, its extra root, its client ID,
// that the cluster has no other, and that key_rotations only rises. It says in the plan what
// declaring it does.
func (e *edge) checkProvider(pd *pending) error {
	o, name, kr := pd.object(), pd.row.Name, pd.kr
	p := view.ReadProvider(kr, o)
	bad := func(field, format string, a ...any) {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: field, Message: fmt.Sprintf(format, a...)})
	}
	if why := derive.ValidIssuer(p.Issuer); why != "" {
		bad("issuer", "%q is not an issuer: %s", p.Issuer, why)
	}
	certs := 0
	if p.CA != "" {
		rest := []byte(p.CA)
		for len(strings.TrimSpace(string(rest))) > 0 {
			var blk *pem.Block
			if blk, rest = pem.Decode(rest); blk == nil {
				certs = -1
				break
			}
			if _, err := x509.ParseCertificate(blk.Bytes); err != nil || blk.Type != "CERTIFICATE" {
				certs = -1
				break
			}
			certs++
		}
		if certs <= 0 {
			bad("ca", "ca is not PEM certificates: give the root that signed the provider's certificate, as PEM, or leave it empty for a provider whose certificate is public")
		}
	}
	if p.ClientID == "" || strings.ContainsFunc(p.ClientID, func(r rune) bool { return r < 0x21 || r > 0x7e }) {
		bad("client_id", "a client ID is 1 to 255 visible ASCII characters, as the provider shows it")
	}
	if !secretField.MatchString(p.SecretField) {
		bad("client_secret_field", "%q is not a secret's field name", p.SecretField)
	}
	others, err := e.rootObjects(e.idp)
	if err != nil {
		return err
	}
	for _, other := range others {
		if other.Name != name {
			e.refuseOn(e.idp, name, "", "R0605", map[string]string{"other": other.Name})
			break
		}
	}
	was := view.Provider{}
	if pd.row.Op == entry.Update {
		cur, err := e.v.ObjectByID(pd.row.ID)
		if err != nil {
			return err
		}
		ckr, err := e.v.KindRev(cur.KindRev)
		if err != nil {
			return err
		}
		was = view.ReadProvider(ckr, cur)
		if p.KeyRotations < was.KeyRotations {
			bad("key_rotations", "key_rotations counts rotations of the sign-in key and only rises; it is %d", was.KeyRotations)
		}
	}
	// One rotation a change: each rotation is one new version of the sign-in key, so the count
	// starts at 0 and rises by one. A larger step would have the controller write a key every
	// pass, and would end every sign-in at once with nothing in the plan a person would read as that.
	if p.KeyRotations > was.KeyRotations+1 {
		bad("key_rotations", "key_rotations is %d and rises by one a change, to %d: each rotation makes one new sign-in key", was.KeyRotations, was.KeyRotations+1)
	}

	// What plan says declaring it does.
	trusted := "the system's roots"
	if certs > 0 {
		trusted = fmt.Sprintf("the system's roots and the %d in ca", certs)
	}
	lines := []string{
		fmt.Sprintf("checked: the control plane reads %s/.well-known/openid-configuration and the provider's signing keys once this is applied, then every 10 min, trusting %s",
			strings.TrimSuffix(p.Issuer, "/"), trusted),
		"  a provider it cannot read, or that lacks what sign-in needs, is a diagnosis on this object; signed-in routes answer 503 until a first check passes",
	}
	hosts, err := e.signInHosts()
	if err != nil {
		return err
	}
	if len(hosts) == 0 {
		lines = append(lines, "redirect URI: none yet; no gateway has a sign_in_host, which a signed-in route needs")
	}
	for _, h := range slices.Sorted(mapKeys(hosts)) {
		lines = append(lines, fmt.Sprintf("redirect URI to register at the provider, once: %s (gateway %s)", derive.SignInCallback(h), hosts[h]))
	}
	lines = append(lines,
		"the client secret reaches: the node of each gateway that serves a signed-in route, held in memory there; no other node, and no workload",
		fmt.Sprintf("the sign-in key: secret %s in the root tenant, made by the control plane and shown to nobody; each gateway is sent keys derived from it, never the key", derive.SignInKeySecret),
		fmt.Sprintf("a sign-in lasts %s, and cannot be ended earlier; every account the provider lets use this client reaches every signed-in route", derive.Lifetime(p.SignedInForMs)))
	if pd.row.Op == entry.Update {
		if was.Issuer != p.Issuer || was.ClientID != p.ClientID {
			lines = append(lines, "every sign-in ends: a sign-in is bound to the issuer and the client ID, and this changes one")
		}
		switch n := p.KeyRotations - was.KeyRotations; {
		case n == 1:
			lines = append(lines, fmt.Sprintf("the sign-in key is rotated once: sign-ins made before it keep working, since the previous key is sent for %s more; a second rotation within that time ends them",
				derive.Lifetime(p.SignedInForMs)))
		}
		// The lifetime is sealed into each cookie when it is made, so a change reaches new
		// sign-ins only. The previous key is sent for one lifetime as it is now declared.
		if was.SignedInForMs != p.SignedInForMs && was.SignedInForMs != 0 {
			lines = append(lines, fmt.Sprintf("signed_in_for changes from %s to %s for sign-ins made from now on; a sign-in already made keeps its %s",
				derive.Lifetime(was.SignedInForMs), derive.Lifetime(p.SignedInForMs), derive.Lifetime(was.SignedInForMs)))
			if p.SignedInForMs < was.SignedInForMs {
				lines = append(lines, fmt.Sprintf("  after a rotation of the sign-in key the previous key is sent for %s, the new lifetime, so a rotation ends older sign-ins up to %s early; to end every sign-in now, rotate twice",
					derive.Lifetime(p.SignedInForMs), derive.Lifetime(was.SignedInForMs-p.SignedInForMs)))
			}
		}
	}
	e.lines["identity_provider/"+name] = lines
	return nil
}

// checkGatewaySignIn checks a gateway's sign-in host: a host one label below a declared
// domain that obtains certificates, which no route and no other gateway has.
func (e *edge) checkGatewaySignIn(pd *pending) error {
	o, name := pd.object(), pd.row.Name
	host := view.FStr(pd.kr, o, kinds.GatewaySignInHost)
	was := ""
	if pd.row.Op == entry.Update {
		if cur, err := e.v.ObjectByID(pd.row.ID); err == nil {
			if ckr, err := e.v.KindRev(cur.KindRev); err == nil {
				was = view.FStr(ckr, cur, kinds.GatewaySignInHost)
			}
		}
	}
	if host == "" {
		if was != "" {
			e.lines["gateway/"+name] = []string{fmt.Sprintf("sign-in stops on this gateway: %s is no longer served, and each signed-in route on the gateway answers 503 until it has a sign-in host again", was)}
		}
		return nil
	}
	if !derive.ValidHost(host) {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "sign_in_host",
			Message: fmt.Sprintf("%q is not a host: lower-case DNS labels, two or more", host)})
		return nil
	}
	doms, err := e.domains()
	if err != nil {
		return err
	}
	names := make([]string, 0, len(doms))
	for _, d := range doms {
		names = append(names, view.FStr(e.dom, d, kinds.DomainName))
	}
	// A domain obtains certificates by DNS challenge, or from the cluster's own authority
	// (plans/first-fifteen-minutes.md, decision 1: the first-run gateway's sign-in host is under
	// the cluster's own domain).
	issues := func(d store.Object) bool {
		c := view.FStr(e.dom, d, kinds.DomainCertificates)
		return c == "dns-challenge" || c == "cluster"
	}
	domain, covered := derive.CertificateFor(host, names)
	ok := covered && host != domain && issues(doms[slices.Index(names, domain)])
	if !ok {
		// Suggest a host under the domain that holds this one, else under any declared domain.
		instead := ""
		for i, d := range doms {
			if issues(d) && (names[i] == domain || instead == "") {
				instead = derive.SignInHostFor(names[i])
			}
		}
		if instead == "" {
			instead = "sign-in.<a domain declared in the root tenant, with certificates: dns-challenge or cluster>"
		}
		e.refuseOn(e.gw, name, "sign_in_host", "R0701", map[string]string{"host": host, "instead": instead})
	}
	if other, err := e.routedBy(host, nil); err != nil {
		return err
	} else if other != "" {
		e.refuseOn(e.gw, name, "sign_in_host", "R0702", map[string]string{"host": host, "other": other})
	}
	hosts, err := e.rootObjects(e.gw)
	if err != nil {
		return err
	}
	for _, g := range hosts {
		if g.Name != name && view.FStr(e.gw, g, kinds.GatewaySignInHost) == host {
			e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "sign_in_host",
				Message: fmt.Sprintf("%s is already gateway %s's sign-in host; each gateway has its own", host, g.Name)})
		}
	}
	if ok {
		lines := []string{
			fmt.Sprintf("sign-in host: https://%s serves only the provider's callback, with the certificate of domain %s; no route may take this host", host, domain),
			fmt.Sprintf("  register %s at the identity provider, once; every signed-in route on this gateway uses it", derive.SignInCallback(host)),
			fmt.Sprintf("  with no identity provider declared, it serves the page that shows a browser a code of %d characters instead, for `nextgen sign-in admit`", derive.SignInCodeLen),
		}
		if was != "" && was != host {
			lines = append(lines, fmt.Sprintf("  the sign-in host changes from %s: until the provider is given the new redirect URI, every new sign-in fails; sign-ins already made keep working", was))
		}
		e.lines["gateway/"+name] = lines
	}
	return nil
}

// checkRouteSignIn checks a route against sign-in: its host is no gateway's sign-in host
// (R0209), and with who signed-in or members its gateway has a sign-in host (R0211). A
// signed-in route that names groups needs an identity provider (R0210): the built-in sign-in
// knows no groups. It returns what plan prints under a route that needs sign-in.
func (e *edge) checkRouteSignIn(pd *pending, host, gwName string, gw store.Object, gwFound bool, domain string) ([]string, error) {
	name, o := pd.row.Name, pd.object()
	hosts, err := e.signInHosts()
	if err != nil {
		return nil, err
	}
	if g, taken := hosts[host]; taken {
		e.refuse(name, "host", "R0209", map[string]string{"host": host, "gateway": g})
	}
	groups := e.checkRouteGroups(pd) // P0524 on a route that is not signed-in (groups.go)
	who := view.FStr(pd.kr, o, kinds.RouteWho)
	if who != "signed-in" && who != "members" {
		return nil, nil
	}
	ps, err := e.rootObjects(e.idp)
	if err != nil {
		return nil, err
	}
	if len(ps) == 0 && len(groups) > 0 {
		e.refuse(name, "groups", "R0210", map[string]string{"tenant": e.t.Path})
	}
	signInHost := ""
	if gwFound {
		if signInHost = view.FStr(e.gw, gw, kinds.GatewaySignInHost); signInHost == "" {
			under := domain
			if under == "" {
				under = parentDomain(host)
			}
			e.refuse(name, "who", "R0211", map[string]string{"gateway": gwName, "instead": derive.SignInHostFor(under),
				"callback": derive.SignInCallback(derive.SignInHostFor(under))})
		}
	}
	if signInHost == "" {
		return nil, nil
	}
	// The built-in sign-in, and members (plans/first-fifteen-minutes.md, decisions 4 and 5).
	if who == "members" || len(ps) == 0 {
		b := derive.BuiltInSignIn{Gateway: gwName, Host: signInHost, Who: who, Tenant: e.t.Path}
		if len(ps) > 0 {
			b.Provider = ps[0].Name
		}
		if who != "members" {
			return derive.RouteBuiltInLines(b), nil
		}
		return e.membersLines(b)
	}
	pkr, err := e.v.KindRev(ps[0].KindRev)
	if err != nil {
		pkr = e.idp // a provider put in this changeset: the tenant's current kind revision
	}
	p := view.ReadProvider(pkr, ps[0])
	to := view.FStr(pd.kr, o, kinds.RouteTo)
	callers, err := e.callers(to)
	if err != nil {
		return nil, err
	}
	// Whether the gateway asks the provider for the scope groups: it does when the provider's
	// recorded description lists it. Not known for a provider whose description is not read.
	noScope := false
	if len(groups) > 0 {
		m, ok, err := view.ProviderMetadata(e.v, e.k, ps[0].ID)
		if err != nil {
			return nil, err
		}
		noScope = ok && m.Read() && !slices.Contains(m.Scopes, "groups")
	}
	return derive.RouteSignInLines(derive.SignIn{Provider: p.Object.Name, Issuer: p.Issuer, Gateway: gwName, Host: signInHost,
		NameClaim: p.NameClaim, SignedInForMs: p.SignedInForMs, Workload: to, Callers: callers,
		Groups: groups, NoGroupsScope: noScope}), nil
}

// membersLines are plan's lines under a members route (plans/first-fifteen-minutes.md,
// decision 5). A token that reads the root is told every member by name. A token whose line
// holds below the root is told by name only the members with a grant that makes them one
// (on the route's tenant or above it) at or below its line, which it may read; the members
// whose every such grant is above its line are counted, with no names ("Build log: sign1",
// F2). The count is every member either way.
func (e *edge) membersLines(b derive.BuiltInSignIn) ([]string, error) {
	ms, err := view.Members(e.v, e.t)
	if err != nil {
		return nil, err
	}
	line := authz.RootPath
	if e.rr != nil {
		line = e.rr.linePath()
	}
	above := 0
	for _, m := range ms {
		if line == authz.RootPath || e.memberAtOrBelow(m, line) {
			b.Members = append(b.Members, m.Name)
		} else {
			above++
		}
	}
	lines := derive.RouteBuiltInLines(b)
	i := strings.LastIndex(lines[0], "; today ")
	if above == 0 || i < 0 {
		return lines, nil
	}
	names := ""
	if len(b.Members) > 0 {
		shown := b.Members[:min(len(b.Members), derive.MembersShown)]
		names = strings.Join(shown, ", ")
		if n := len(b.Members) - len(shown); n > 0 {
			names += fmt.Sprintf(" and %d more", n)
		}
		names += " and "
	}
	people, where := "people", "this tenant"
	if above == 1 {
		people = "person"
	}
	if line != e.t.Path {
		where = "tenant " + line
	}
	lines[0] = fmt.Sprintf("%s; today %d: %s%d %s with a grant above %s", lines[0][:i], len(ms), names, above, people, where)
	return lines, nil
}

// memberAtOrBelow says whether one of the grants that makes m a member of the route's tenant
// is on a tenant at or below line: the tenant itself, or one above it that line reaches.
func (e *edge) memberAtOrBelow(m view.Person, line string) bool {
	for _, id := range m.Tenants {
		t, err := e.v.TenantByID(id)
		if err == nil && authz.Within(e.t.Path, t.Path) && authz.Within(t.Path, line) {
			return true
		}
	}
	return false
}

// callers names the workloads in the route's tenant that declare a call to workload, after
// the changeset: each can reach the app without passing the gateway.
func (e *edge) callers(workload string) ([]string, error) {
	var out []string
	calls := func(kr kinds.KindRev, o store.Object) {
		var cs []string
		view.FJSON(kr, o, kinds.WorkloadCalls, &cs)
		if slices.Contains(cs, workload) {
			out = append(out, o.Name)
		}
	}
	for k, pd := range e.byName {
		if k[0] == "workload" {
			calls(pd.kr, pd.object())
		}
	}
	var after store.Position
	for {
		ws, nextPos, err := e.v.List(e.t.ID, e.k.Workload.Kind, after, 0)
		if err != nil {
			return nil, err
		}
		for _, w := range ws {
			if w.State != store.Live || e.byName[[2]string{"workload", w.Name}] != nil || e.retiring[w.Name] {
				continue
			}
			kr, err := e.v.KindRev(w.KindRev)
			if err != nil {
				return nil, err
			}
			calls(kr, w)
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}
	slices.Sort(out)
	return out, nil
}

func mapKeys(m map[string]string) func(yield func(string) bool) {
	return func(yield func(string) bool) {
		for k := range m {
			if !yield(k) {
				return
			}
		}
	}
}
