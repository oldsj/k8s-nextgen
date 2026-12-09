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
// identity, and anything else is left out. Each gateway's sign-in settings are passed on with
// the addresses of the provider's token endpoint, which the agent resolves at each assignment
// and every 30 s, keeping the last addresses when a lookup fails; the output rule lets the
// gateway's user reach those addresses on that one port. The settings hold the client secret
// and the gateway's keys: in memory only, never logged. A certificate whose key does not fit
// it is not fed to the gateway: it is logged, and the last good one for its domain is kept.

import (
	"context"
	"crypto/tls"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/user"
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

	good     map[string]gateway.Cert // by domain: the last pair that loaded, kept when a later one does not
	badCerts string                  // the last note of pairs that did not load, logged once per change
	signIns  []nodeproto.SignIn      // Assign.SignIns, with the client secret and keys: in memory only, never logged
	token    map[string][]netip.Addr // a token endpoint's host, then its addresses as last resolved
	whoNote  string                  // the last note of routes left out for their who, logged once per change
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
	g := &gwState{uid: uid, good: map[string]gateway.Cert{}, token: map[string][]netip.Addr{}}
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
			addrs = []netip.Addr{a.Unmap()}
		} else {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			got, err := net.DefaultResolver.LookupNetIP(ctx, "ip", h)
			cancel()
			if err != nil || len(got) == 0 {
				ag.logf("sign-in: the token endpoint's host %s does not resolve (%v); the addresses held are kept", h, err)
				continue
			}
			for _, a := range got {
				addrs = append(addrs, a.Unmap().WithZone(""))
			}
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
			ag.logf("sign-in: the token endpoint's host %s is at %v; the gateway's user may reach it there, on its one port", h, addrs)
		}
	}
	return changed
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
			switch r.Who {
			case "public":
				sg.Routes = append(sg.Routes, sr)
			case "signed-in":
				sr.ID = r.ID.String()
				sg.SignedInRoutes = append(sg.SignedInRoutes, sr)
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
