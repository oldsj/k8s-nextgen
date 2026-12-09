//go:build linux

package agent

// Outbound and names (plans/home-trial.md, C5), the agent's half that is not nft: what each
// instance may reach outside the cluster, and the resolver that adds a declared name's
// addresses to it.
//
// An instance's allow list is computed from its assignment's live `outside` list and the
// resolver's answers:
//   - prefix: the prefix, on the port.
//   - internet: the port, to public IPv4 addresses only (netns.Public).
//   - name: each address the resolver gave this instance for the name, on the port, until
//     the answer's TTL runs out (at least 30 s, at most 1 h).
// A name's answer keeps only public addresses. A declared public name whose owner points
// it at 192.168.1.1 would otherwise open the home network (DNS rebinding); the address is
// dropped from the reply and never joins the allow list. Naming a private prefix is the
// only way to reach one.
//
// The resolver listens on the pool's first address, port 53, UDP and TCP. It answers only
// A queries for names the asking instance declares, by forwarding them to the machine's own
// resolver. Other types of a declared name get an empty answer (no AAAA: IPv6 egress is not
// built); an undeclared name gets NXDOMAIN. The asker is known by its source address, which
// the prerouting rule pins to its veth. The answer goes back only after the rules hold its
// addresses, so the connection that follows passes.

import (
	"bufio"
	"errors"
	"net"
	"net/netip"
	"os"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/miekg/dns"
	"golang.org/x/sys/unix"

	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

const (
	answerMin = 30 * time.Second
	answerMax = time.Hour
)

// outAllow is one instance's permission to open TCP connections to a prefix on a port.
type outAllow struct {
	Veth   string
	Prefix netip.Prefix
	Port   int
}

// outInternet is one instance's permission to reach public IPv4 addresses on a port.
type outInternet struct {
	Veth string
	Port int
}

// answerKey is one address the resolver gave one instance for one declared name and port.
type answerKey struct {
	inst ident.ID
	name string
	addr netip.Addr
	port int
}

// outside is the resolver's state.
type outside struct {
	mu       sync.Mutex
	answers  map[answerKey]time.Time // until when
	upstream []string                // host:53, from the machine's /etc/resolv.conf
	started  bool
}

func newOutside() *outside {
	return &outside{answers: map[answerKey]time.Time{}, upstream: upstreams("/etc/resolv.conf")}
}

// upstreams reads the nameserver lines of a resolv.conf. With none: 127.0.0.53, the stub
// of systemd-resolved, which stock Ubuntu runs.
func upstreams(path string) []string {
	var out []string
	if f, err := os.Open(path); err == nil {
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			f := strings.Fields(sc.Text())
			if len(f) >= 2 && f[0] == "nameserver" {
				if a, err := netip.ParseAddr(f[1]); err == nil {
					out = append(out, netip.AddrPortFrom(a, 53).String())
				}
			}
		}
		f.Close()
	}
	if len(out) == 0 {
		out = []string{"127.0.0.53:53"}
	}
	return out
}

// outsideAllowed is every live instance's allow list, for the rules. The caller holds ag.mu.
// Expired answers, and answers for a name or port no longer declared, are dropped here.
func (ag *Agent) outsideAllowed(live func(*exe) bool) ([]outAllow, []outInternet) {
	var allow []outAllow
	var inet []outInternet
	declared := map[answerKey]bool{} // inst, name, port
	for inst, x := range ag.execs {
		if !live(x) || x.r.IPv4 == "" {
			continue
		}
		for _, o := range x.a.Outside {
			switch o.Kind {
			case "prefix":
				if p, err := netip.ParsePrefix(o.Destination); err == nil && p.Addr().Is4() {
					allow = append(allow, outAllow{x.r.Veth, p.Masked(), o.Port})
				}
			case "internet":
				inet = append(inet, outInternet{x.r.Veth, o.Port})
			case "name":
				declared[answerKey{inst: inst, name: o.Destination, port: o.Port}] = true
			}
		}
	}
	o := ag.out
	now := time.Now()
	o.mu.Lock()
	for k, until := range o.answers {
		x := ag.execs[k.inst]
		if !now.Before(until) || x == nil || !live(x) || !declared[answerKey{inst: k.inst, name: k.name, port: k.port}] {
			delete(o.answers, k)
			continue
		}
		allow = append(allow, outAllow{x.r.Veth, netip.PrefixFrom(k.addr, 32), k.port})
	}
	o.mu.Unlock()
	sort.Slice(allow, func(i, j int) bool {
		a, b := allow[i], allow[j]
		if a.Veth != b.Veth {
			return a.Veth < b.Veth
		}
		if a.Prefix != b.Prefix {
			return a.Prefix.String() < b.Prefix.String()
		}
		return a.Port < b.Port
	})
	return allow, inet
}

// resolverStart opens the resolver on the pool's first address, once. The address need not
// exist yet: it lives on each instance's host veth, so the sockets bind with IP_FREEBIND.
func (ag *Agent) resolverStart() error {
	o := ag.out
	o.mu.Lock()
	if o.started {
		o.mu.Unlock()
		return nil
	}
	o.started = true
	o.mu.Unlock()
	addr := netip.AddrPortFrom(ag.o.IPv4Pool.Masked().Addr().Next(), 53).String()
	lc := net.ListenConfig{Control: func(_, _ string, c syscall.RawConn) error {
		var serr error
		err := c.Control(func(fd uintptr) { serr = unix.SetsockoptInt(int(fd), unix.SOL_IP, unix.IP_FREEBIND, 1) })
		if err != nil {
			return err
		}
		return serr
	}}
	pc, err := lc.ListenPacket(nil, "udp4", addr)
	if err != nil {
		o.mu.Lock()
		o.started = false
		o.mu.Unlock()
		return err
	}
	ln, err := lc.Listen(nil, "tcp4", addr)
	if err != nil {
		pc.Close()
		o.mu.Lock()
		o.started = false
		o.mu.Unlock()
		return err
	}
	h := dns.HandlerFunc(ag.resolve)
	go func() { ag.logf("resolver: udp: %v", (&dns.Server{PacketConn: pc, Handler: h}).ActivateAndServe()) }()
	go func() { ag.logf("resolver: tcp: %v", (&dns.Server{Listener: ln, Handler: h}).ActivateAndServe()) }()
	ag.logf("resolver: on %s, answering declared names only", addr)
	return nil
}

// resolve answers one query.
func (ag *Agent) resolve(w dns.ResponseWriter, q *dns.Msg) {
	m := new(dns.Msg)
	m.SetReply(q)
	m.RecursionAvailable = true
	defer w.WriteMsg(m)
	if len(q.Question) != 1 || q.Opcode != dns.OpcodeQuery {
		m.Rcode = dns.RcodeRefused
		return
	}
	qn := q.Question[0]
	name := strings.TrimSuffix(strings.ToLower(qn.Name), ".")
	src := remoteAddr(w)

	// The asker and what it declares for this name.
	ag.mu.Lock()
	var inst ident.ID
	var ports []int
	found := false
	for id, x := range ag.execs {
		if x.r == nil || x.ended || x.r.IPv4 != src.String() {
			continue
		}
		inst, found = id, true
		for _, o := range x.a.Outside {
			if o.Kind == "name" && o.Destination == name {
				ports = append(ports, o.Port)
			}
		}
	}
	ag.mu.Unlock()
	if !found {
		m.Rcode = dns.RcodeRefused
		return
	}
	if len(ports) == 0 {
		m.Rcode = dns.RcodeNameError
		return
	}
	if qn.Qtype != dns.TypeA || qn.Qclass != dns.ClassINET {
		return // NOERROR, no answer
	}

	r, err := ag.out.ask(qn.Name)
	if err != nil {
		ag.logf("resolver: %s for instance %s: %v", name, inst, err)
		m.Rcode = dns.RcodeServerFailure
		return
	}
	m.Rcode = r.Rcode
	own := netns.OwnIPv4()
	var addrs []netip.Addr
	ttl := answerMax
	for _, rr := range r.Answer {
		switch rr := rr.(type) {
		case *dns.A:
			a, ok := netip.AddrFromSlice(rr.A.To4())
			if !ok || !netns.Public(a, own) {
				ag.logf("resolver: %s for instance %s: dropped %s, not a public address", name, inst, rr.A)
				continue
			}
			addrs = append(addrs, a)
		case *dns.CNAME:
		default:
			continue
		}
		if t := time.Duration(rr.Header().Ttl) * time.Second; t < ttl {
			ttl = t
		}
		m.Answer = append(m.Answer, rr)
	}
	if ttl < answerMin {
		ttl = answerMin
	}
	if len(addrs) == 0 {
		return
	}
	until := time.Now().Add(ttl)
	o := ag.out
	o.mu.Lock()
	for _, a := range addrs {
		for _, p := range ports {
			k := answerKey{inst: inst, name: name, addr: a, port: p}
			if until.After(o.answers[k]) {
				o.answers[k] = until
			}
		}
	}
	o.mu.Unlock()
	time.AfterFunc(ttl+time.Second, ag.rulesLater)
	// The answer leaves once the rules hold its addresses.
	if err := ag.rulesNow(); err != nil {
		ag.logf("resolver: rules: %v", err)
		m.Answer, m.Rcode = nil, dns.RcodeServerFailure
	}
}

// ask forwards an A query to the machine's resolvers, over TCP when the UDP answer is
// truncated.
func (o *outside) ask(fqdn string) (*dns.Msg, error) {
	q := new(dns.Msg)
	q.SetQuestion(dns.Fqdn(fqdn), dns.TypeA)
	q.RecursionDesired = true
	var last error = errors.New("no resolver")
	for _, up := range o.upstream {
		c := &dns.Client{Net: "udp", Timeout: 3 * time.Second}
		r, _, err := c.Exchange(q, up)
		if err == nil && r.Truncated {
			c.Net = "tcp"
			r, _, err = c.Exchange(q, up)
		}
		if err == nil {
			return r, nil
		}
		last = err
	}
	return nil, last
}

func remoteAddr(w dns.ResponseWriter) netip.Addr {
	var a netip.Addr
	switch ra := w.RemoteAddr().(type) {
	case *net.UDPAddr:
		a, _ = netip.AddrFromSlice(ra.IP)
	case *net.TCPAddr:
		a, _ = netip.AddrFromSlice(ra.IP)
	}
	return a.Unmap()
}
