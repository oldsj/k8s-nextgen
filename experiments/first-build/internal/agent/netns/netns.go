//go:build linux

// Package netns makes an execution's network namespace, its veth pair and
// its addresses with plain `ip` commands (plans/stage4.md, "Addresses and the
// network namespace"). runsc --network=sandbox copies the namespace's eth0
// into gVisor's netstack when the sandbox is created, so everything here is
// in place before the supervisor starts. The L4 rules (rules.go) come in a
// later slice. Checked against iproute2 6.1.0.
package netns

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Dummy is the interface that holds the node's address.
const Dummy = "nextgen0"

// Gateway6 is the host side of every veth: the instance's IPv6 next hop.
const Gateway6 = "fe80::1"

// Names are an execution's namespace and host veth: ng-<12 hex> and
// ngh<12 hex>, from a hash of the execution ID.
func Names(execID string) (ns, veth string) {
	h := sha256.Sum256([]byte(execID))
	x := hex.EncodeToString(h[:])[:12]
	return "ng-" + x, "ngh" + x
}

// Path is the namespace's bind mount, for the spec.
func Path(ns string) string { return filepath.Join("/run/netns", ns) }

// Addr derives an address in subnet n of a /48 from a key: the low 64 bits
// are a hash of the key. The control plane does this in a later slice.
func Addr(prefix netip.Prefix, subnet uint16, key string) netip.Addr {
	a := prefix.Masked().Addr().As16()
	a[6], a[7] = byte(subnet>>8), byte(subnet)
	h := sha256.Sum256([]byte(key))
	copy(a[8:], h[:8])
	a[8] |= 0x02 // keep clear of ::0 to ::ffff
	return netip.AddrFrom16(a)
}

// NodeSetup puts the node's address on the dummy interface. It changes
// nothing else on the machine: forwarding and the nft table come with the
// rules.
func NodeSetup(node netip.Addr) error {
	if _, err := os.Stat("/sys/class/net/" + Dummy); err != nil {
		if err := ip("link", "add", Dummy, "type", "dummy"); err != nil {
			return err
		}
	}
	if err := ip("link", "set", Dummy, "up"); err != nil {
		return err
	}
	if err := ip("addr", "replace", node.String()+"/128", "dev", Dummy, "nodad"); err != nil {
		return err
	}
	// An earlier node on this machine, from another cluster or installation, had another
	// address here. Remove those, after the new one is in place, so the device holds one.
	out, err := exec.Command("ip", "-6", "-o", "addr", "show", "dev", Dummy, "scope", "global").Output()
	if err != nil {
		return fmt.Errorf("ip addr show dev %s: %v", Dummy, err)
	}
	for _, line := range strings.Split(string(out), "\n") {
		f := strings.Fields(line)
		for i := 0; i+1 < len(f); i++ {
			if f[i] != "inet6" {
				continue
			}
			if p, err := netip.ParsePrefix(f[i+1]); err == nil && p.Addr() != node {
				if err := ip("addr", "del", f[i+1], "dev", Dummy); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

// Config is one execution's network.
type Config struct {
	NS, Veth string
	Prefix   netip.Prefix // the cluster /48, the only IPv6 route inside
	Node     netip.Addr   // the node's address, the source of its probes
	Addr     netip.Addr   // the instance's /128
	IPv4     netip.Addr   // the instance's node-local /32; invalid: none
	Gateway4 netip.Addr   // the pool's first address
}

// Setup makes the namespace, the veth pair and the addresses. An existing
// namespace of the same name is removed first.
func Setup(c Config) error {
	Teardown(c.NS, c.Veth)
	steps := [][]string{
		{"netns", "add", c.NS},
		{"link", "add", c.Veth, "type", "veth", "peer", "name", "eth0", "netns", c.NS},
		{"link", "set", c.Veth, "up"},
		{"-n", c.NS, "link", "set", "lo", "up"},
		{"-n", c.NS, "link", "set", "eth0", "up"},
		{"-n", c.NS, "addr", "add", c.Addr.String() + "/128", "dev", "eth0", "nodad"},
		{"-n", c.NS, "-6", "route", "add", Gateway6, "dev", "eth0"},
		// Only the cluster prefix: no IPv6 default route.
		{"-n", c.NS, "-6", "route", "add", c.Prefix.Masked().String(), "via", Gateway6, "dev", "eth0"},
		{"addr", "add", Gateway6 + "/64", "dev", c.Veth, "nodad"},
		// src: without it the node answers from an address the instance
		// has no route back to.
		{"-6", "route", "replace", c.Addr.String() + "/128", "dev", c.Veth, "src", c.Node.String()},
	}
	if c.IPv4.IsValid() {
		steps = append(steps,
			[]string{"-n", c.NS, "addr", "add", c.IPv4.String() + "/32", "dev", "eth0"},
			// The pool's first address is the next hop and the resolver. The default route lets
			// the instance try anything; the node's rules pass only what it declared (outside).
			[]string{"-n", c.NS, "route", "add", c.Gateway4.String(), "dev", "eth0", "scope", "link"},
			[]string{"-n", c.NS, "route", "add", "default", "via", c.Gateway4.String(), "dev", "eth0"},
			[]string{"addr", "add", c.Gateway4.String() + "/32", "dev", c.Veth},
			[]string{"route", "replace", c.IPv4.String() + "/32", "dev", c.Veth, "src", c.Gateway4.String()},
		)
	}
	for _, s := range steps {
		if err := ip(s...); err != nil {
			Teardown(c.NS, c.Veth)
			return err
		}
	}
	return nil
}

// Teardown removes the namespace and the veth; the routes go with the veth.
func Teardown(ns, veth string) {
	exec.Command("ip", "link", "del", veth).Run()
	exec.Command("ip", "netns", "del", ns).Run()
}

// Exists reports whether the namespace is there.
func Exists(ns string) bool {
	_, err := os.Stat(Path(ns))
	return err == nil
}

// Ours lists the namespaces and host veths on the machine with this stage's
// names, for orphan removal.
func Ours() (nss, veths []string) {
	if ents, err := os.ReadDir("/run/netns"); err == nil {
		for _, e := range ents {
			if strings.HasPrefix(e.Name(), "ng-") {
				nss = append(nss, e.Name())
			}
		}
	}
	if ents, err := os.ReadDir("/sys/class/net"); err == nil {
		for _, e := range ents {
			if strings.HasPrefix(e.Name(), "ngh") {
				veths = append(veths, e.Name())
			}
		}
	}
	return nss, veths
}

func ip(args ...string) error {
	var out bytes.Buffer
	cmd := exec.Command("ip", args...)
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("ip %s: %v: %s", strings.Join(args, " "), err, strings.TrimSpace(out.String()))
	}
	return nil
}
