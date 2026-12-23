//! The cluster's IPv6 addresses, from identities alone (ADR 0023). A unique local /48 whose global
//! part comes from the root tenant's identity; in it, nodes are subnet 0 and instances subnet 1.
//! Two instances meet on one of the 2^64 addresses with odds of about n²/2^65.

use ng_model::Id;
use ng_nodeproto::bounded::Prefix;
use sha2::{Digest, Sha256};
use std::net::Ipv6Addr;

fn hash(what: &str, id: Id) -> [u8; 32] {
    Sha256::digest([what.as_bytes(), &id.0].concat()).into()
}

pub fn prefix(root: Id) -> Prefix {
    let h = hash("nextgen cluster prefix ", root);
    let mut a = [0; 16];
    a[0] = 0xfd;
    a[1..6].copy_from_slice(&h[..5]);
    Prefix::new(Ipv6Addr::from(a), 48).expect("48 bits, and no other is set")
}

fn within(root: Id, subnet: u16, h: [u8; 32]) -> Ipv6Addr {
    let mut a = prefix(root).address().octets();
    a[6..8].copy_from_slice(&subnet.to_be_bytes());
    a[8..].copy_from_slice(&h[..8]);
    // Never the subnet's anycast address.
    a[15] |= u8::from(a[8..] == [0; 8]);
    Ipv6Addr::from(a)
}

pub fn of_node(root: Id, node: Id) -> Ipv6Addr {
    within(root, 0, hash("nextgen node ", node))
}

/// An instance's, which it keeps over its generations.
pub fn of_instance(root: Id, instance: Id) -> Ipv6Addr {
    within(root, 1, hash("nextgen instance ", instance))
}
