//go:build linux

package agent

// The agent's side of the built-in gateway (plans/home-trial.md, slice 7). The agent keeps the
// assignment's gateways, leaves out any whose address this node does not hold, marks each
// backend ready or not from its own executions, and writes the result to the gateway's socket
// (package gateway), with the assignment's certificates and keys (protocol version 6), which
// it holds in memory only and never logs. It sends nothing until the first assignment after it starts, so a
// restarted agent never hands the gateway an empty table. The nft output rule for the
// gateway's user comes from the same routes (rules.go).
//
// Sign-in (plans/c4-sign-in.md, protocol version 9). A route is written by what it asks:
// who public among the gateway's routes, who signed-in among its signed-in routes with its
// identity, a signed-in route with groups (protocol version 13) among its group routes with its
// identity and groups, and anything else is left out. Each gateway's sign-in settings are passed on with
// the addresses of the provider's token endpoint, which the agent resolves at each assignment
// and every 30 s, keeping the last addresses when a lookup fails; the output rule lets the
// gateway's user reach those addresses on that one port. The settings hold the client secret
// and the gateway's keys: in memory only, never logged. A certificate whose key does not fit
// it is not fed to the gateway: it is logged, and the last good one for its domain is kept.
//
// Built-in sign-in (plans/first-fifteen-minutes.md, slice 6, protocol version 14). A gateway's
// entry with built_in is passed on with its keys and its live sign-ins and no provider; a route
// with who members goes among the gateway's members routes with its identity and members.

import (
	"context"
	"crypto/tls"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/user"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/gateway"
	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

type gwState struct {
	feed    *gateway.Feed
	uid     int
	known   bool // an assignment has arrived since this agent started
	gws     []nodeproto.Gateway
	domains map[string]bool // the domains Assign.Certificates holds
	certs   []gateway.Cert  // Assign.Certificates, with their keys: in memory only, never logged
	test    []gateway.Cert  // the test hook's pair, served for routes with no certificate yet
	refused string          // the last "not held" note, logged once per change

	good      map[string]gateway.Cert // by domain: the last pair that loaded, kept when a later one does not
	badCerts  string                  // the last note of pairs that did not load, logged once per change
	signIns   []nodeproto.SignIn      // Assign.SignIns, with the client secret and keys: in memory only, never logged
	token     map[string][]netip.Addr // a token endpoint's host, then its addresses as last resolved
	whoNote   string                  // the last note of routes left out for their who, logged once per change
	tokenNote map[string]string       // by host: the last note of addresses the gateway's user is not let out to
}

// tokenResolveEvery is how often the agent looks the token endpoints' hosts up again.
const tokenResolveEvery = 30 * time.Second

// gatewayStart opens the socket for the gateway's user. With no user named, gateways are
// ignored, as before slice 7.
func (ag *Agent) gatewayStart() error {
	if ag.o.GatewayUser == "" {
		return nil
	}
	u, err := user.Lookup(ag.o.GatewayUser)
	if err != nil {
		return fmt.Errorf("gateway user: %w", err)
	}
	uid, _ := strconv.Atoi(u.Uid)
	gid, _ := strconv.Atoi(u.Gid)
	g := &gwState{uid: uid, good: map[string]gateway.Cert{}, token: map[string][]netip.Addr{}, tokenNote: map[string]string{}}
	if ag.o.GatewayTestCert != "" {
		c, err := os.ReadFile(ag.o.GatewayTestCert)
		if err != nil {
			return err
		}
		k, err := os.ReadFile(ag.o.GatewayTestKey)
		if err != nil {
			return err
		}
		g.test = []gateway.Cert{{CertPEM: string(c), KeyPEM: string(k)}} // names: the certificate's own
	}
	if g.feed, err = gateway.Listen(gateway.Socket, uid, gid, ag.logf); err != nil {
		return fmt.Errorf("gateway socket: %w", err)
	}
	ag.gw = g
	go func() {
		for range time.Tick(500 * time.Millisecond) { // readiness changes reach the gateway within 0.5 s
			ag.gatewayPush()
		}
	}()
	go func() {
		for range time.Tick(tokenResolveEvery) {
			if ag.gatewayResolve(false) {
				ag.gatewayPush()
			}
		}
	}()
	return nil
}

// gatewaySet takes an assignment's gateways and certificates (protocol version 6). The set
// of certificates is replaced on every assignment.
func (ag *Agent) gatewaySet(m *nodeproto.Assign) {
	if ag.gw == nil {
		var rs []nodeproto.GatewayReport
		for _, g := range m.Gateways {
			rs = append(rs, nodeproto.GatewayReport{Name: g.Name, State: "refused",
				Error: "this node runs no gateway: its agent was started with no gateway user"})
		}
		ag.mu.Lock()
		ag.gwReports = rs
		ag.mu.Unlock()
		return
	}
	domains := map[string]bool{}
	var certs []gateway.Cert
	var bad []string
	ag.mu.Lock()
	good := ag.gw.good
	ag.mu.Unlock()
	kept := map[string]gateway.Cert{}
	for _, c := range m.Certificates {
		pair := gateway.Cert{Names: c.Names, CertPEM: c.ChainPEM, KeyPEM: c.KeyPEM}
		// The pair is checked here, before the gateway sees it: the socket is one-way, so only
		// the agent can say a pair was bad. The error names no key material.
		if _, err := tls.X509KeyPair([]byte(c.ChainPEM), []byte(c.KeyPEM)); err != nil {
			was, ok := good[c.Domain]
			if !ok {
				bad = append(bad, fmt.Sprintf("certificate of domain %s: %v; not given to the gateway, and none is held from before", c.Domain, err))
				continue
			}
			bad = append(bad, fmt.Sprintf("certificate of domain %s: %v; not given to the gateway, which keeps the one from before", c.Domain, err))
			pair = was
		}
		kept[c.Domain] = pair
		domains[c.Domain] = true
		certs = append(certs, pair)
	}
	sort.Strings(bad)
	note := strings.Join(bad, "\n")
	ag.mu.Lock()
	changed := note != ag.gw.badCerts
	ag.gw.badCerts, ag.gw.good = note, kept
	ag.gw.gws, ag.gw.domains, ag.gw.certs, ag.gw.signIns, ag.gw.known = m.Gateways, domains, certs, m.SignIns, true
	ag.mu.Unlock()
	if changed {
		for _, l := range bad {
			ag.logf("%s", l)
		}
	}
	ag.gatewayResolve(true)
	ag.gatewayPush()
}

// tokenHostPort is the host and port of a sign-in entry's token endpoint; ok is false for an
// endpoint that is not an https URL with a host, which the gateway refuses as well.
func tokenHostPort(endpoint string) (host string, port uint16, ok bool) {
	u, err := url.Parse(endpoint)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" {
		return "", 0, false
	}
	port = 443
	if p := u.Port(); p != "" {
		n, err := strconv.ParseUint(p, 10, 16)
		if err != nil || n == 0 {
			return "", 0, false
		}
		port = uint16(n)
	}
	return strings.ToLower(u.Hostname()), port, true
}

// gatewayResolve looks up the address of every token endpoint's host and reports whether any
// changed. A lookup that fails keeps the addresses held: people signed in stay in, and the
// gateway keeps reaching the provider where it last was. With onlyNew, hosts that already
// have addresses are left for the next round, so an assignment never waits on a slow lookup
// it does not need. A host that is an address is used as it is.
func (ag *Agent) gatewayResolve(onlyNew bool) bool {
	ag.mu.Lock()
	hosts := map[string]bool{}
	for _, s := range ag.gw.signIns {
		if h, _, ok := tokenHostPort(s.TokenEndpoint); ok && !(onlyNew && len(ag.gw.token[h]) > 0) {
			hosts[h] = true
		}
	}
	ag.mu.Unlock()
	changed := false
	for h := range hosts {
		var addrs []netip.Addr
		if a, err := netip.ParseAddr(h); err == nil {
			addrs = ag.tokenAddrs(h, []netip.Addr{a.Unmap()})
		} else {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			got, err := net.DefaultResolver.LookupNetIP(ctx, "ip", h)
			cancel()
			if err != nil || len(got) == 0 {
				ag.logf("sign-in: the token endpoint's host %s does not resolve (%v); the addresses held are kept", h, err)
				continue
			}
			// From here the lookup answered. Addresses it names that the gateway's user may
			// never reach are dropped; if none is left, the host has none, and new sign-ins fail.
			for _, a := range got {
				addrs = append(addrs, a.Unmap().WithZone(""))
			}
			addrs = ag.tokenAddrs(h, addrs)
			sort.Slice(addrs, func(i, j int) bool { return addrs[i].Less(addrs[j]) })
			if len(addrs) > 16 {
				addrs = addrs[:16]
			}
		}
		ag.mu.Lock()
		same := fmt.Sprint(ag.gw.token[h]) == fmt.Sprint(addrs)
		ag.gw.token[h] = addrs
		ag.mu.Unlock()
		if !same {
			changed = true
			if len(addrs) == 0 {
				ag.logf("sign-in: the token endpoint's host %s has no address the gateway's user may reach; new sign-ins fail until it has one", h)
				continue
			}
			ag.logf("sign-in: the token endpoint's host %s is at %v; the gateway's user may reach it there, on its one port", h, addrs)
		}
	}
	return changed
}

// tokenAddrPrivate are the ranges of netns.NotPublic a token endpoint may still be in: a home
// provider often sits on the LAN, or is reached over a private overlay.
var tokenAddrPrivate = []netip.Prefix{
	netip.MustParsePrefix("10.0.0.0/8"), netip.MustParsePrefix("172.16.0.0/12"),
	netip.MustParsePrefix("192.168.0.0/16"), netip.MustParsePrefix("100.64.0.0/10"),
}

// tokenAddrRefused says why the gateway's user is never let out to a, whatever DNS says, or
// "". The answer of a lookup decides where a rule lets a process go, so it is not taken as
// it comes. Allowed: public addresses, and private ones (IPv4 private and shared ranges,
// IPv6 unique local). Never: unspecified, loopback, link-local, multicast, the reserved and
// documentation ranges, anything in IPv6 outside global unicast and unique local, and this
// node's own addresses, with one exception: the address of a gateway this node serves, which
// is how a provider that runs behind this node's own gateway is reached by everyone.
// Loopback is let through only under NEXTGEN_TEST_HOOKS=1, for scripts/home-sign-in.sh, whose
// test provider listens on the node's loopback.
func tokenAddrRefused(a netip.Addr, own, served map[netip.Addr]bool, hooks bool) string {
	switch {
	case !a.IsValid() || a.IsUnspecified():
		return "unspecified"
	case a.IsLoopback():
		if hooks {
			return ""
		}
		return "loopback"
	case a.IsLinkLocalUnicast() || a.IsLinkLocalMulticast() || a.IsInterfaceLocalMulticast():
		return "link-local"
	case a.IsMulticast():
		return "multicast"
	}
	if own[a] {
		if served[a] {
			return ""
		}
		return "this node's own address, and not one its gateway serves"
	}
	if a.Is4() {
		for _, p := range tokenAddrPrivate {
			if p.Contains(a) {
				return ""
			}
		}
		for _, p := range netns.NotPublic {
			if p.Contains(a) {
				return "a reserved range (" + p.String() + ")"
			}
		}
		return ""
	}
	if netip.MustParsePrefix("2001:db8::/32").Contains(a) {
		return "a reserved range (2001:db8::/32)"
	}
	if netip.MustParsePrefix("2000::/3").Contains(a) || netip.MustParsePrefix("fc00::/7").Contains(a) {
		return ""
	}
	return "a reserved range (outside 2000::/3 and fc00::/7)"
}

// tokenAddrs is the addresses of a token endpoint's host the gateway's user may be let out
// to. Each one left out is logged, once per change.
func (ag *Agent) tokenAddrs(host string, got []netip.Addr) []netip.Addr {
	own, served := map[netip.Addr]bool{}, map[netip.Addr]bool{}
	if as, err := net.InterfaceAddrs(); err == nil {
		for _, a := range as {
			if p, err := netip.ParsePrefix(a.String()); err == nil {
				own[p.Addr().Unmap()] = true
			}
		}
	}
	ag.mu.Lock()
	for _, g := range ag.gw.gws {
		if a, err := netip.ParseAddr(g.Address); err == nil && own[a.Unmap()] {
			served[a.Unmap()] = true
		}
	}
	ag.mu.Unlock()
	hooks := os.Getenv("NEXTGEN_TEST_HOOKS") == "1"
	var out []netip.Addr
	var notes []string
	for _, a := range got {
		a = a.Unmap().WithZone("")
		if why := tokenAddrRefused(a, own, served, hooks); why != "" {
			notes = append(notes, fmt.Sprintf("sign-in: the token endpoint's host %s resolves to %s: %s; the gateway's user is not let out to it", host, a, why))
			continue
		}
		out = append(out, a)
	}
	sort.Strings(notes)
	n := strings.Join(notes, "\n")
	ag.mu.Lock()
	changed := ag.gw.tokenNote[host] != n
	ag.gw.tokenNote[host] = n
	ag.mu.Unlock()
	if changed {
		for _, l := range notes {
			ag.logf("%s", l)
		}
	}
	return out
}

// gatewaySignIns is the sign-in entries of the gateways this node serves, each with its token
// endpoint's addresses and port. The entries hold secrets: the caller logs none of them.
func (ag *Agent) gatewaySignIns(served []nodeproto.Gateway) ([]gateway.SignIn, []netip.AddrPort) {
	on := map[string]bool{}
	for _, g := range served {
		on[g.Name] = true
	}
	ag.mu.Lock()
	defer ag.mu.Unlock()
	var out []gateway.SignIn
	var to []netip.AddrPort
	for _, s := range ag.gw.signIns {
		if !on[s.Gateway] {
			continue
		}
		if s.BuiltIn != nil { // protocol 14: the gateway signs people in itself; no provider, no token endpoint
			e := gateway.SignIn{Gateway: s.Gateway, Host: s.Host, BuiltIn: &gateway.BuiltIn{Live: []gateway.LiveSignIn{}}}
			for _, k := range s.Keys {
				e.Keys = append(e.Keys, gateway.SignInKey{ID: k.ID, Key: k.Key})
			}
			for _, l := range s.BuiltIn.Live {
				e.BuiltIn.Live = append(e.BuiltIn.Live, gateway.LiveSignIn{ID: l.ID.String(), Person: l.Person.String(),
					PersonName: l.PersonName, Ends: l.Ends,
					// TODO(first7): when LiveSignIn.Code is on main, uncomment the next line. Until
					// then no code reaches the gateway, so a browser's code is never admitted on a
					// real node; the test hook carries it (scripts/first-gateway.sh).
					// Code: l.Code,
				})
			}
			out = append(out, e)
			continue
		}
		e := gateway.SignIn{Gateway: s.Gateway, Host: s.Host, Provider: s.Provider, Issuer: s.Issuer,
			ClientID: s.ClientID, ClientSecret: s.ClientSecret, TokenAuth: s.TokenAuth,
			AuthorizationEndpoint: s.AuthorizationEndpoint, TokenEndpoint: s.TokenEndpoint,
			EndSessionEndpoint: s.EndSessionEndpoint, Scopes: s.Scopes, Algs: s.Algs, JWKS: s.JWKS, CAPEM: s.CAPEM,
			NameClaim: s.NameClaim, SignedInForMs: s.SignedInForMs}
		for _, k := range s.Keys {
			e.Keys = append(e.Keys, gateway.SignInKey{ID: k.ID, Key: k.Key})
		}
		if h, port, ok := tokenHostPort(s.TokenEndpoint); ok {
			for _, a := range ag.gw.token[h] {
				e.TokenAddrs = append(e.TokenAddrs, a.String())
				to = append(to, netip.AddrPortFrom(a, port))
			}
		}
		out = append(out, e)
	}
	return out, to
}

// gatewayCerts is every certificate the gateway holds: the assignment's, then the test hook's.
func (ag *Agent) gatewayCerts() []gateway.Cert {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	return append(append([]gateway.Cert{}, ag.gw.certs...), ag.gw.test...)
}

// gatewayRouted says whether a route is served: its certificate has come (Route.Domain names
// one), or the test hook supplies one. Until then the host is not served at all, never over
// plain HTTP.
func (ag *Agent) gatewayRouted(r nodeproto.Route) bool {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	return (r.Domain != "" && ag.gw.domains[r.Domain]) || len(ag.gw.test) > 0
}

// gatewayServed is the assigned gateways whose address this node holds.
func (ag *Agent) gatewayServed() []nodeproto.Gateway {
	ag.mu.Lock()
	gws := ag.gw.gws
	ag.mu.Unlock()
	held := map[netip.Addr]bool{}
	if as, err := net.InterfaceAddrs(); err == nil {
		for _, a := range as {
			if p, err := netip.ParsePrefix(a.String()); err == nil {
				held[p.Addr().Unmap()] = true
			}
		}
	}
	var out []nodeproto.Gateway
	var notes []string
	var rs []nodeproto.GatewayReport
	for _, g := range gws {
		a, err := netip.ParseAddr(g.Address)
		if err != nil || !held[a.Unmap()] {
			notes = append(notes, fmt.Sprintf("gateway %s: address %s is not held by this node; not served", g.Name, g.Address))
			rs = append(rs, nodeproto.GatewayReport{Name: g.Name, State: "refused", Error: fmt.Sprintf("address %s is not held by this node; not served", g.Address)})
			continue
		}
		out = append(out, g)
		rs = append(rs, nodeproto.GatewayReport{Name: g.Name, State: "served"})
	}
	sort.Slice(rs, func(i, j int) bool { return rs[i].Name < rs[j].Name })
	sort.Strings(notes)
	n := strings.Join(notes, "\n")
	ag.mu.Lock()
	changed := n != ag.gw.refused
	ag.gw.refused = n
	ag.gwReports = rs
	ag.mu.Unlock()
	if changed && n != "" {
		for _, l := range notes {
			ag.logf("%s", l)
		}
	}
	return out
}

// gatewayPush writes the snapshot; the feed sends it only if it changed.
func (ag *Agent) gatewayPush() {
	ag.mu.Lock()
	known := ag.gw.known
	ag.mu.Unlock()
	if !known {
		return
	}
	ready := map[ident.ID]bool{}
	for _, e := range ag.inventory() {
		ready[e.Instance] = e.Ready
	}
	s := &gateway.Snapshot{Certs: ag.gatewayCerts()}
	served := ag.gatewayServed()
	var notes []string
	for _, g := range served {
		sg := gateway.Gateway{Name: g.Name, Address: g.Address}
		for _, r := range g.Routes {
			if !ag.gatewayRouted(r) {
				continue
			}
			sr := gateway.Route{Name: r.Name, Host: r.Host, Who: r.Who}
			for _, b := range r.Backends {
				a, err := netip.ParseAddr(b.Address)
				if err != nil {
					continue
				}
				sr.Backends = append(sr.Backends, gateway.Backend{Addr: netip.AddrPortFrom(a, uint16(r.Port)).String(), Ready: ready[b.Instance]})
			}
			// A route is served only as what it asks for. One that asks for anything this
			// agent does not enforce is left out: never served to anyone as if it were public.
			// A route with groups goes under its own name (plans/home-cluster.md, 1.3).
			switch {
			case len(r.Groups) > 0 && r.Who != "signed-in":
				notes = append(notes, fmt.Sprintf("gateway %s: route %s has groups and asks for who %q; groups narrow only a signed-in route; not served", g.Name, r.Name, r.Who))
			case r.Who == "public":
				sg.Routes = append(sg.Routes, sr)
			case r.Who == "signed-in" && len(r.Groups) > 0:
				sr.ID, sr.Groups = r.ID.String(), slices.Clone(r.Groups)
				sg.GroupRoutes = append(sg.GroupRoutes, sr)
			case r.Who == "signed-in":
				sr.ID = r.ID.String()
				sg.SignedInRoutes = append(sg.SignedInRoutes, sr)
			case r.Who == "members": // protocol 14 (plans/first-fifteen-minutes.md, decision 5)
				sr.ID, sr.Members = r.ID.String(), []string{}
				for _, m := range r.Members {
					sr.Members = append(sr.Members, m.String())
				}
				sg.MemberRoutes = append(sg.MemberRoutes, sr)
			default:
				notes = append(notes, fmt.Sprintf("gateway %s: route %s asks for who %q, which this agent does not enforce; not served", g.Name, r.Name, r.Who))
			}
		}
		s.Gateways = append(s.Gateways, sg)
	}
	s.SignIns, _ = ag.gatewaySignIns(served)
	sort.Strings(notes)
	n := strings.Join(notes, "\n")
	ag.mu.Lock()
	changed := n != ag.gw.whoNote
	ag.gw.whoNote = n
	ag.mu.Unlock()
	if changed {
		for _, l := range notes {
			ag.logf("%s", l)
		}
	}
	ag.gw.feed.Set(s)
	ag.rulesLater()
}

// gatewayOut is the output rule's input: every instance address and port a served route names.
func (ag *Agent) gatewayOut() *netns.GatewayOut {
	if ag.gw == nil {
		return nil
	}
	out := &netns.GatewayOut{UID: ag.gw.uid}
	served := ag.gatewayServed()
	_, out.Provider = ag.gatewaySignIns(served)
	for _, g := range served {
		for _, r := range g.Routes {
			if !ag.gatewayRouted(r) {
				continue
			}
			for _, b := range r.Backends {
				if a, err := netip.ParseAddr(b.Address); err == nil {
					out.To = append(out.To, netip.AddrPortFrom(a, uint16(r.Port)))
				}
			}
		}
	}
	return out
}

// gatewayReports is Report.gateways: each gateway of the last Assign, served or refused.
func (ag *Agent) gatewayReports() []nodeproto.GatewayReport {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	return append([]nodeproto.GatewayReport(nil), ag.gwReports...)
}
