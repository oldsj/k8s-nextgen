package nodepath

// The path's nft table, inet nextgen-path, rebuilt whole and atomically with `nft -f`. It is
// apart from the agent's table (inet nextgen): a packet must pass every table's chains on a hook,
// so neither loosens the other. Checked against nftables 1.0.9.

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"sort"
	"strings"
)

// Counters are the table's named counters, one for each drop, in the order show prints them.
var Counters = []string{"drop_out", "drop_in", "drop_node_out", "drop_node_in", "drop_leak"}

// CounterMeaning says who dropped what, for show.
var CounterMeaning = map[string]string{
	"drop_out":      "the caller's node: from an instance to the device, not a declared call",
	"drop_in":       "the callee's node: from the device to an instance, not a declared caller",
	"drop_node_out": "from the node itself to the device, not a node call",
	"drop_node_in":  "from the device to the node itself, not a reply to a node call",
	"drop_leak":     "a cluster address sent out of the node other than through the device",
}

// Ruleset is the table's text for nft -f: it replaces the table in one transaction.
//
// The checks are made on every packet, not only a connection's first, as the agent's own rules
// do (internal/agent/netns, rules.go): a call taken out of the description stops a connection
// that is open. ct direction tells a reply from a new connection the other way, so a callee
// cannot open a connection back to its caller.
func Ruleset(d *Description) string {
	var calls, callers, nodeCalls []string
	for _, in := range d.Instances {
		for _, t := range in.Calls {
			// this instance's veth . its address . the callee's address . the callee's port
			calls = append(calls, fmt.Sprintf("%q . %s . %s . %d", in.Interface, in.Address, t.Address, t.Port))
		}
		for _, t := range in.Callers {
			// the caller's address . this instance's veth . its address . its port
			callers = append(callers, fmt.Sprintf("%s . %q . %s . %d", t.Address, in.Interface, in.Address, t.Port))
		}
	}
	for _, t := range d.NodeCalls {
		nodeCalls = append(nodeCalls, fmt.Sprintf("%s . %d", t.Address, t.Port))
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
	for _, c := range Counters {
		fmt.Fprintf(&b, "  counter %s { }\n", c)
	}
	b.WriteString(set("calls", "ifname . ipv6_addr . ipv6_addr . inet_service", calls))
	b.WriteString(set("callers", "ipv6_addr . ifname . ipv6_addr . inet_service", callers))
	b.WriteString(set("nodecalls", "ipv6_addr . inet_service", nodeCalls))
	r := strings.NewReplacer("DEV", fmt.Sprintf("%q", Device), "PREFIX", d.Prefix.String(),
		"NODE", d.Node.String(), "MSS", fmt.Sprint(d.MSS()))
	b.WriteString(r.Replace(`  chain forward { type filter hook forward priority filter; policy accept;
    ip6 daddr PREFIX oifname != DEV oifname != "ngh*" counter name "drop_leak" drop
    iifname != DEV oifname != DEV accept
    oifname DEV tcp flags syn tcp option maxseg size set MSS
    iifname DEV tcp flags syn tcp option maxseg size set MSS
    ct state related meta l4proto ipv6-icmp accept
    oifname DEV ct direction original iifname . ip6 saddr . ip6 daddr . tcp dport @calls accept
    oifname DEV ct direction reply ip6 daddr . iifname . ip6 saddr . tcp sport @callers accept
    oifname DEV counter name "drop_out" drop
    iifname DEV ct direction original ip6 saddr . oifname . ip6 daddr . tcp dport @callers accept
    iifname DEV ct direction reply oifname . ip6 daddr . ip6 saddr . tcp sport @calls accept
    iifname DEV counter name "drop_in" drop
  }
  chain input { type filter hook input priority filter; policy accept;
    iifname != DEV accept
    ct state related meta l4proto ipv6-icmp accept
    ct direction reply ip6 daddr NODE ip6 saddr . tcp sport @nodecalls accept
    counter name "drop_node_in" drop
  }
  chain output { type filter hook output priority filter; policy accept;
    ip6 daddr PREFIX oifname != DEV oifname != "ngh*" oifname != "lo" counter name "drop_leak" drop
    oifname != DEV accept
    tcp flags syn tcp option maxseg size set MSS
    ct state related meta l4proto ipv6-icmp accept
    ct direction original ip6 saddr NODE ip6 daddr . tcp dport @nodecalls accept
    counter name "drop_node_out" drop
  }
}
`))
	return b.String()
}

// RulesetHash names a ruleset, so that apply can tell an unchanged one.
func RulesetHash(rs string) string {
	h := sha256.Sum256([]byte(rs))
	return "sha256:" + hex.EncodeToString(h[:])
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
