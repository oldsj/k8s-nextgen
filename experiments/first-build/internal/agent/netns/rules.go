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

// Ruleset is the table's text for nft -f: it replaces the table in one transaction.
func Ruleset(insts []Instance, flows []Flow, gw *GatewayOut) string {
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
    iifname != "ngh*" oifname != "ngh*" accept
    ct state related meta l4proto icmpv6 accept
    ct direction original iifname . ip6 daddr . tcp dport @calls oifname . ip6 saddr . tcp dport @accepts accept
    ct direction reply oifname . ip6 saddr . tcp sport @calls iifname . ip6 daddr . tcp sport @accepts accept
    iifname "ngh*" drop
    oifname "ngh*" drop
  }
  chain input { type filter hook input priority filter; policy accept;
    iifname "ngh*" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit } accept
    iifname "ngh*" ct state established,related accept
    iifname "ngh*" drop
  }
}
`)
	return b.String()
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
