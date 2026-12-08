package runtime

// Round 3: a network namespace per container, a veth pair, an IPv6 address
// from the cluster's ULA /48 and a node-local IPv4 address with SNAT.
// gVisor's netstack scrapes the namespace's eth0 (addresses, routes, MTU) at
// sandbox start and moves its addresses inside, so the namespace is set up
// before `runsc run` and torn down after the sandbox ends.

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
)

// ULA48 is the cluster's unique local /48, picked at random once for this
// spike (RFC 4193: fd + 40 random bits). Instances get /128s inside
// <ULA48>:1::/64; the low 64 bits come from the instance ID, so an instance
// keeps its address across generations (and would on any node).
var ULA48 = "fd54:9f6f:1b55"

// V4CIDR is the node-local IPv4 network; .1 is the gateway on every host veth.
var V4CIDR = netip.MustParsePrefix("10.88.0.0/24")
var V4Gateway = netip.MustParseAddr("10.88.0.1")

// NodeAddr6 is the node's own address in the cluster prefix, on a dummy
// interface tb0. Routes to instances use it as the source, so the node's
// probes come from inside the /48 the instance routes back to.
func NodeAddr6() string { return ULA48 + "::1" }

// LinkLocalGW is the host side of every veth, the instance's IPv6 next hop.
const LinkLocalGW = "fe80::1"

func NetNSName(id string) string { return id } // container IDs start with tb-
func NetNSPath(id string) string { return "/var/run/netns/" + NetNSName(id) }

func vethName(id string) string {
	h := sha256.Sum256([]byte(id))
	return "tbh" + hex.EncodeToString(h[:])[:11] // 14 chars, under IFNAMSIZ
}

// Address6 derives the instance's IPv6 address from its instance ID.
func Address6(instanceID string) netip.Addr {
	h := sha256.Sum256([]byte(instanceID))
	p := netip.MustParsePrefix(ULA48 + ":1::/64").Addr().As16()
	copy(p[8:], h[:8])
	if binary.BigEndian.Uint64(p[8:]) < 16 { // keep clear of ::1 style addresses
		p[8] |= 0x80
	}
	return netip.AddrFrom16(p)
}

// PickV4 returns a node-local IPv4 for the instance: a hash of its ID within
// the /24, moved past addresses in use.
func PickV4(instanceID string, used map[string]bool) netip.Addr {
	h := sha256.Sum256([]byte(instanceID))
	n := int(h[0])
	for i := 0; i < 256; i++ {
		host := (n+i)%253 + 2 // .2 to .254
		a := V4CIDR.Addr().As4()
		a[3] = byte(host)
		ad := netip.AddrFrom4(a)
		if !used[ad.String()] {
			return ad
		}
	}
	return netip.Addr{}
}

var nodeOnce sync.Once
var nodeErr error

// NodeNetSetup is done once per agent start: forwarding, SNAT for the
// node-local IPv4 network, the parent cgroup.
func NodeNetSetup() error {
	nodeOnce.Do(func() {
		var errs []string
		for _, kv := range [][2]string{
			{"/proc/sys/net/ipv4/ip_forward", "1"},
			// instance to instance over IPv6 is routed between veths
			{"/proc/sys/net/ipv6/conf/all/forwarding", "1"},
		} {
			if err := os.WriteFile(kv[0], []byte(kv[1]), 0o644); err != nil {
				errs = append(errs, err.Error())
			}
		}
		exec.Command("nft", "delete", "table", "ip", "tb_nat").Run()
		rules := fmt.Sprintf(`table ip tb_nat {
  chain post {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr %s oifname != "tbh*" masquerade
  }
}
`, V4CIDR)
		cmd := exec.Command("nft", "-f", "-")
		cmd.Stdin = strings.NewReader(rules)
		if out, err := cmd.CombinedOutput(); err != nil {
			errs = append(errs, "nft: "+strings.TrimSpace(string(out)))
		}
		exec.Command("ip", "link", "add", "tb0", "type", "dummy").Run()
		exec.Command("ip", "link", "set", "tb0", "up").Run()
		if out, err := exec.Command("ip", "addr", "replace", NodeAddr6()+"/128", "dev", "tb0", "nodad").CombinedOutput(); err != nil {
			errs = append(errs, "tb0: "+strings.TrimSpace(string(out)))
		}
		if err := CgroupParent(); err != nil {
			errs = append(errs, err.Error())
		}
		if len(errs) > 0 {
			nodeErr = fmt.Errorf("node network setup: %s", strings.Join(errs, "; "))
		}
	})
	return nodeErr
}

// NetSetup creates the namespace and veth pair and gives the instance its
// addresses. Idempotent: an existing namespace of the same name is replaced.
func NetSetup(id string, v6, v4 netip.Addr, mtu int) error {
	NetTeardown(id)
	ns, veth := NetNSName(id), vethName(id)
	steps := [][]string{
		{"netns", "add", ns},
		{"link", "add", veth, "mtu", fmt.Sprint(mtu), "type", "veth", "peer", "name", "eth0", "mtu", fmt.Sprint(mtu), "netns", ns},
		{"link", "set", veth, "up"},
		{"-n", ns, "link", "set", "lo", "up"},
		{"-n", ns, "link", "set", "eth0", "up"},
		{"-n", ns, "addr", "add", v6.String() + "/128", "dev", "eth0", "nodad"},
		{"-n", ns, "-6", "route", "add", LinkLocalGW, "dev", "eth0"},
		// Only the cluster's /48, not ::/0: there is no IPv6 to the internet
		// from a ULA, and a default route made AAAA lookups hang instead of
		// failing at once and falling back to IPv4.
		{"-n", ns, "-6", "route", "add", ULA48 + "::/48", "via", LinkLocalGW, "dev", "eth0"},
		{"addr", "add", LinkLocalGW + "/64", "dev", veth, "nodad"},
		// src: without it the node answers from its own ULA on eth0, which
		// the instance has no route back to (probes timed out).
		{"-6", "route", "replace", v6.String() + "/128", "dev", veth, "src", NodeAddr6()},
	}
	if v4.IsValid() {
		steps = append(steps,
			[]string{"-n", ns, "addr", "add", v4.String() + "/32", "dev", "eth0"},
			[]string{"-n", ns, "route", "add", V4Gateway.String(), "dev", "eth0", "scope", "link"},
			[]string{"-n", ns, "route", "add", "default", "via", V4Gateway.String(), "dev", "eth0"},
			[]string{"addr", "add", V4Gateway.String() + "/32", "dev", veth},
			[]string{"route", "replace", v4.String() + "/32", "dev", veth},
		)
	}
	for _, s := range steps {
		if err := run("ip", s...); err != nil {
			NetTeardown(id)
			return err
		}
	}
	return nil
}

// NetTeardown deletes the namespace (which deletes the veth pair and the host routes).
func NetTeardown(id string) {
	exec.Command("ip", "link", "del", vethName(id)).Run()
	exec.Command("ip", "netns", "del", NetNSName(id)).Run()
}

// NetExists reports whether the container's namespace is still there.
func NetExists(id string) bool {
	_, err := os.Stat(NetNSPath(id))
	return err == nil
}

// Resolvers returns the node's nameservers that a sandbox can reach (not loopback).
func Resolvers() []string {
	b, _ := os.ReadFile("/etc/resolv.conf")
	var ns []string
	for _, l := range strings.Split(string(b), "\n") {
		f := strings.Fields(l)
		if len(f) == 2 && f[0] == "nameserver" {
			if ip := net.ParseIP(f[1]); ip != nil && !ip.IsLoopback() {
				ns = append(ns, f[1])
			}
		}
	}
	if len(ns) == 0 { // systemd-resolved stub only: use its upstreams
		b, _ = os.ReadFile("/run/systemd/resolve/resolv.conf")
		for _, l := range strings.Split(string(b), "\n") {
			f := strings.Fields(l)
			if len(f) == 2 && f[0] == "nameserver" {
				ns = append(ns, f[1])
			}
		}
	}
	return ns
}
