//go:build linux

package netns

// The L4 rules (plans/stage4.md, "The L4 rules"): one nft table, inet nextgen, rebuilt whole and
// atomically with `nft -f`. Checked against nftables 1.0.9.

import (
	"bytes"
	"fmt"
	"net/netip"
	"os/exec"
	"sort"
	"strings"
)

// Table is the agent's nft table.
const Table = "nextgen"

// Instance is one execution's network as the rules see it.
type Instance struct {
	Veth string
	Addr netip.Addr // IPv6
	IPv4 netip.Addr // invalid: none
}

// Flow is one permitted connection: from a caller's veth and address to a callee's address
// and port. CalleeVeth is empty when the callee is not on this node; such a flow is then
// refused, because the callee's own check cannot be made here.
type Flow struct {
	CallerVeth string
	CallerAddr netip.Addr
	CalleeVeth string
	CalleeAddr netip.Addr
	Port       int
}

// GatewayOut limits the gateway's user: it may open connections only to these instance
// addresses and ports. Replies on connections made to it pass. Nil: no gateway on the node.
type GatewayOut struct {
	UID int
	To  []netip.AddrPort // IPv6
	// Provider is sign-in's one outside destination (plans/c4-sign-in.md, D8): the identity
	// provider's token endpoint, as the agent resolved it. Nothing wider: one port, on those
	// addresses.
	Provider []netip.AddrPort
}

// Outbound is what instances may reach outside the cluster over IPv4 (plans/home-trial.md,
// C5). Nil: nothing, and no IPv4 is forwarded or translated.
type Outbound struct {
	Pool     netip.Prefix // the instances' IPv4 pool: masqueraded on the way out
	Resolver netip.Addr   // the agent's resolver, on the pool's first address
	Allow    []AllowOut   // a veth may open TCP to a prefix on a port
	Internet []InternetOut
	DNS      []string     // veths that may ask the resolver: those that declare a name
	Own      []netip.Addr // the node's own IPv4 addresses, never reached
	// Guard: the agent turned IPv4 forwarding on, so the machine forwarded nothing before.
	// Every forwarded IPv4 packet that is not to or from an instance is then dropped.
	Guard bool
}

// AllowOut is one veth's permission to open TCP to a prefix on a port.
type AllowOut struct {
	Veth   string
	Prefix netip.Prefix
	Port   int
}

// InternetOut is one veth's permission to open TCP to public IPv4 addresses on a port.
type InternetOut struct {
	Veth string
	Port int
}

// never4 are the ranges no instance reaches over IPv4, whatever it declares.
var never4 = []string{"0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "224.0.0.0/4", "240.0.0.0/4"}

// outbound is the outbound block: its sets, and the lines for the forward, input and
// postrouting chains.
func outbound(o *Outbound, set func(name, typ string, els []string) string) (sets, fwd, in, nat string) {
	if o == nil {
		return "", "", "", ""
	}
	// An interval set refuses overlapping elements: drop a prefix that another one for the
	// same veth and port contains.
	var allow []string
	for i, a := range o.Allow {
		covered := false
		for j, b := range o.Allow {
			if i != j && a.Veth == b.Veth && a.Port == b.Port && b.Prefix.Bits() <= a.Prefix.Bits() && b.Prefix.Contains(a.Prefix.Addr()) &&
				(b.Prefix.Bits() < a.Prefix.Bits() || j < i) {
				covered = true
				break
			}
		}
		if !covered {
			allow = append(allow, fmt.Sprintf("%q . %s . %d", a.Veth, a.Prefix, a.Port))
		}
	}
	var inet, dns []string
	for _, i := range o.Internet {
		inet = append(inet, fmt.Sprintf("%q . %d", i.Veth, i.Port))
	}
	for _, v := range o.DNS {
		dns = append(dns, fmt.Sprintf("%q", v))
	}
	nev := append([]string{o.Pool.Masked().String()}, never4...)
	notPublic := append([]string{}, nev...)
	for _, p := range NotPublic {
		notPublic = append(notPublic, p.String())
	}
	for _, a := range o.Own {
		if a.Is4() {
			nev = append(nev, a.String())
			notPublic = append(notPublic, a.String())
		}
	}
	interval := func(name, typ string, els []string) string {
		sort.Strings(els)
		els = dedup(els)
		if len(els) == 0 {
			return fmt.Sprintf("  set %s { type %s; flags interval; }\n", name, typ)
		}
		return fmt.Sprintf("  set %s { type %s; flags interval; elements = { %s } }\n", name, typ, strings.Join(els, ", "))
	}
	merged := func(name string, els []string) string {
		sort.Strings(els)
		return fmt.Sprintf("  set %s { type ipv4_addr; flags interval; auto-merge; elements = { %s } }\n", name, strings.Join(dedup(els), ", "))
	}
	sets = interval("out4", "ifname . ipv4_addr . inet_service", allow) +
		set("inet4", "ifname . inet_service", inet) +
		set("dns4", "ifname", dns) +
		merged("never4", nev) +
		merged("notpublic4", notPublic)
	if o.Guard {
		fwd = "    meta nfproto ipv4 iifname != \"ngh*\" oifname != \"ngh*\" drop\n"
	}
	fwd += `    meta nfproto ipv4 iifname "ngh*" ct state established,related accept
    meta nfproto ipv4 oifname "ngh*" ct state established,related accept
    meta nfproto ipv4 iifname "ngh*" oifname != "ngh*" ct state new ip daddr != @never4 iifname . ip daddr . tcp dport @out4 accept
    meta nfproto ipv4 iifname "ngh*" oifname != "ngh*" ct state new ip daddr != @notpublic4 iifname . tcp dport @inet4 accept
`
	in = fmt.Sprintf("    iifname @dns4 ip daddr %s udp dport 53 accept\n    iifname @dns4 ip daddr %s tcp dport 53 accept\n", o.Resolver, o.Resolver)
	nat = fmt.Sprintf(`  chain postrouting { type nat hook postrouting priority srcnat; policy accept;
    ip saddr %s oifname != "ngh*" masquerade
  }
`, o.Pool.Masked())
	return sets, fwd, in, nat
}

// Ruleset is the table's text for nft -f: it replaces the table in one transaction.
//
// guard6: the agent turned IPv6 forwarding on, so the machine forwarded nothing before. Every
// forwarded IPv6 packet that is not to or from an instance is then dropped.
//
// path: the device of the path between nodes, or "" when the node has none (pathLines).
func Ruleset(insts []Instance, flows []Flow, gw *GatewayOut, out *Outbound, guard6 bool, path string) string {
	var src6, src4, calls, accepts []string
	for _, i := range insts {
		if i.Veth == "" {
			continue
		}
		if i.Addr.IsValid() {
			src6 = append(src6, fmt.Sprintf("%q . %s", i.Veth, i.Addr))
		}
		if i.IPv4.IsValid() {
			src4 = append(src4, fmt.Sprintf("%q . %s", i.Veth, i.IPv4))
		}
	}
	for _, f := range flows {
		calls = append(calls, fmt.Sprintf("%q . %s . %d", f.CallerVeth, f.CalleeAddr, f.Port))
		if f.CalleeVeth != "" {
			accepts = append(accepts, fmt.Sprintf("%q . %s . %d", f.CalleeVeth, f.CallerAddr, f.Port))
		}
	}
	set := func(name, typ string, els []string) string {
		sort.Strings(els)
		els = dedup(els)
		if len(els) == 0 {
			return fmt.Sprintf("  set %s { type %s; }\n", name, typ)
		}
		return fmt.Sprintf("  set %s { type %s; elements = { %s } }\n", name, typ, strings.Join(els, ", "))
	}
	var b strings.Builder
	fmt.Fprintf(&b, "table inet %s {}\ndelete table inet %s\ntable inet %s {\n", Table, Table, Table)
	b.WriteString(set("src6", "ifname . ipv6_addr", src6))
	b.WriteString(set("src4", "ifname . ipv4_addr", src4))
	b.WriteString(set("calls", "ifname . ipv6_addr . inet_service", calls))
	b.WriteString(set("accepts", "ifname . ipv6_addr . inet_service", accepts))
	outSets, outFwd, outIn, outNat := outbound(out, set)
	b.WriteString(outSets)
	if gw != nil {
		var to []string
		for _, ap := range gw.To {
			if ap.Addr().Is6() {
				to = append(to, fmt.Sprintf("%s . %d", ap.Addr(), ap.Port()))
			}
		}
		b.WriteString(set("gateway", "ipv6_addr . inet_service", to))
		// Sign-in's block: the gateway's user may also open a connection to the identity
		// provider's token endpoint, by address and port. It is kept apart from every other
		// outbound rule.
		var p4, p6 []string
		for _, ap := range gw.Provider {
			a := ap.Addr().Unmap()
			if a.Is4() {
				p4 = append(p4, fmt.Sprintf("%s . %d", a, ap.Port()))
			} else if a.Is6() {
				p6 = append(p6, fmt.Sprintf("%s . %d", a.WithZone(""), ap.Port()))
			}
		}
		b.WriteString(set("provider4", "ipv4_addr . inet_service", p4))
		b.WriteString(set("provider6", "ipv6_addr . inet_service", p6))
		fmt.Fprintf(&b, `  chain output { type filter hook output priority filter; policy accept;
    meta skuid %d ct state established,related accept
    meta skuid %d ct state new ip6 daddr . tcp dport @gateway accept
    meta skuid %d ct state new ip daddr . tcp dport @provider4 accept
    meta skuid %d ct state new ip6 daddr . tcp dport @provider6 accept
    meta skuid %d counter drop
  }
`, gw.UID, gw.UID, gw.UID, gw.UID, gw.UID)
	}
	b.WriteString(`  chain prerouting { type filter hook prerouting priority raw; policy accept;
    iifname "ngh*" ip6 saddr fe80::/10 accept
    iifname "ngh*" iifname . ip6 saddr != @src6 drop
    iifname "ngh*" iifname . ip saddr != @src4 drop
  }
  chain forward { type filter hook forward priority filter; policy accept;
` + outFwd + guard6Line(guard6) + `    iifname != "ngh*" oifname != "ngh*" accept
    ct state related meta l4proto icmpv6 accept
    ct direction original iifname . ip6 daddr . tcp dport @calls oifname . ip6 saddr . tcp dport @accepts accept
    ct direction reply oifname . ip6 saddr . tcp sport @calls iifname . ip6 daddr . tcp sport @accepts accept
` + pathLines(path) + `    iifname "ngh*" drop
    oifname "ngh*" drop
  }
  chain input { type filter hook input priority filter; policy accept;
    iifname "ngh*" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit } accept
    iifname "ngh*" ct state established,related accept
` + outIn + `    iifname "ngh*" drop
  }
` + outNat + `}
`)
	return b.String()
}

// pathLines let IPv6 between an instance's interface and the path's device through, and leave
// what may cross to the path's own table, inet nextgen-path (internal/agent/nodepath), whose
// drop is final too. They are there only while the node has a path: a node that never had a
// peer has the table it had before release 12.
func pathLines(dev string) string {
	if dev == "" {
		return ""
	}
	return fmt.Sprintf("    meta nfproto ipv6 iifname \"ngh*\" oifname %q accept\n    meta nfproto ipv6 iifname %q oifname \"ngh*\" accept\n", dev, dev)
}

func guard6Line(on bool) string {
	if !on {
		return ""
	}
	return "    meta nfproto ipv6 iifname != \"ngh*\" oifname != \"ngh*\" drop\n"
}

func dedup(s []string) []string {
	out := s[:0]
	for i, x := range s {
		if i == 0 || x != s[i-1] {
			out = append(out, x)
		}
	}
	return out
}

// Apply loads a ruleset with nft -f.
func Apply(ruleset string) error {
	cmd := exec.Command("nft", "-f", "-")
	cmd.Stdin = strings.NewReader(ruleset)
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("nft -f: %v: %s", err, strings.TrimSpace(out.String()))
	}
	return nil
}

// RemoveTable deletes the table; it reports whether there was one.
func RemoveTable() bool {
	if exec.Command("nft", "list", "table", "inet", Table).Run() != nil {
		return false
	}
	return exec.Command("nft", "delete", "table", "inet", Table).Run() == nil
}
