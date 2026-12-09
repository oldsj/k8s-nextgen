//go:build linux

package netns

// Outbound (plans/home-trial.md, C5): which IPv4 destinations "internet" never reaches.

import (
	"net/netip"
	"os/exec"
	"strings"
)

// NotPublic are the IPv4 ranges that are not the public internet: "this network", private,
// shared (carrier-grade NAT), loopback, link-local, the IETF protocol block, the three
// documentation ranges, the old 6to4 relay, benchmarking, multicast and the reserved block
// with broadcast. "internet" reaches none of them; a declared prefix may name a private one.
var NotPublic = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("10.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("169.254.0.0/16"),
	netip.MustParsePrefix("172.16.0.0/12"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"),
	netip.MustParsePrefix("192.168.0.0/16"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("224.0.0.0/4"),
	netip.MustParsePrefix("240.0.0.0/4"),
}

// Public reports whether a is a public IPv4 address: in none of NotPublic and not one of own.
func Public(a netip.Addr, own []netip.Addr) bool {
	if !a.Is4() {
		return false
	}
	for _, p := range NotPublic {
		if p.Contains(a) {
			return false
		}
	}
	for _, o := range own {
		if o == a {
			return false
		}
	}
	return true
}

// OwnIPv4 lists the machine's IPv4 addresses on every interface, from `ip -4 -o addr`. A
// cloud machine's public address is among them: "internet" must not reach the node itself.
func OwnIPv4() []netip.Addr {
	out, err := exec.Command("ip", "-4", "-o", "addr", "show").Output()
	if err != nil {
		return nil
	}
	var own []netip.Addr
	for _, line := range strings.Split(string(out), "\n") {
		f := strings.Fields(line)
		for i := 0; i+1 < len(f); i++ {
			if f[i] == "inet" {
				if p, err := netip.ParsePrefix(f[i+1]); err == nil {
					own = append(own, p.Addr())
				}
			}
		}
	}
	return own
}
