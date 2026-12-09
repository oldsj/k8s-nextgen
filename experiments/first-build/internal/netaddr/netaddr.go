// Package netaddr chooses the cluster's IPv6 addresses (plans/stage4.md, "Also assumed"). The
// control plane owns them; a node is told its own and each instance's.
//   - The cluster's /48 is a unique local prefix (fd00::/8) whose 40-bit global ID is taken
//     from the root tenant's identity, so nothing new is stored.
//   - A node's address is in subnet 0, its interface ID taken from its actor's identity.
//   - An instance's address is in subnet 1, its interface ID taken from its identity. It is
//     written on the instance and kept across generations.
//
// Interface IDs are 64 bits of a SHA-256. Two instances meet on one with odds of about n²/2⁶⁵;
// the instances controller checks the live instances and tries the next attempt if one does.
package netaddr

import (
	"crypto/sha256"
	"encoding/binary"
	"net/netip"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// Prefix is the cluster's /48, from the root tenant's identity.
func Prefix(root ident.ID) netip.Prefix {
	h := sha256.Sum256(append([]byte("nextgen cluster prefix "), root[:]...))
	var a [16]byte
	a[0] = 0xfd
	copy(a[1:6], h[:5])
	return netip.PrefixFrom(netip.AddrFrom16(a), 48)
}

// Node is a node's address: subnet 0, from its actor's identity.
func Node(p netip.Prefix, actor ident.ID) netip.Addr {
	return in(p, 0, sha256.Sum256(append([]byte("nextgen node "), actor[:]...)))
}

// Instance is an instance's address at an attempt, from 0: subnet 1, from its identity.
func Instance(p netip.Prefix, instance ident.ID, attempt int) netip.Addr {
	b := append([]byte("nextgen instance "), instance[:]...)
	b = binary.BigEndian.AppendUint32(b, uint32(attempt))
	return in(p, 1, sha256.Sum256(b))
}

func in(p netip.Prefix, subnet uint16, h [32]byte) netip.Addr {
	a := p.Addr().As16()
	binary.BigEndian.PutUint16(a[6:8], subnet)
	copy(a[8:], h[:8])
	if binary.BigEndian.Uint64(a[8:]) == 0 {
		a[15] = 1 // never the subnet's anycast address
	}
	return netip.AddrFrom16(a)
}
