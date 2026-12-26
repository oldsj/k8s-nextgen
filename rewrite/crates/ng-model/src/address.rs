//! What an address is, for a program of ours that connects where somebody else's word leads: a
//! registry that a tenant names, an identity provider, a server that a redirect or a DNS answer
//! gives. It is said here once, and whoever connects judges by it what a name was looked up to.
//!
//! Never this machine itself, nor a link-local address, where clouds keep a machine's own secrets.
//! An IPv6 address that a translator or a tunnel reads an IPv4 address from is judged by that one.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

/// What may be connected to. `Private` is the lower.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Zone {
    /// Of a home's or a provider's own network.
    Private,
    Public,
}

/// Where a cloud answers its own machines, at an address that is public by its number.
const PLATFORM: Ipv4Addr = Ipv4Addr::new(168, 63, 129, 16);
/// Where Amazon's and Google's clouds do, at addresses that are private by their numbers.
const PLATFORMS: [Ipv6Addr; 2] = [
    Ipv6Addr::new(0xfd00, 0xec2, 0, 0, 0, 0, 0, 0x254),
    Ipv6Addr::new(0xfd20, 0xce, 0, 0, 0, 0, 0, 0x254),
];

/// Whether no machine can have this address: "this network", multicast, and what is reserved.
fn nobody(ip: Ipv4Addr) -> bool {
    let [a, ..] = ip.octets();
    a == 0 || a >= 224
}

/// The network that a machine of ours stands in, by one of its own IPv6 addresses. Its machines have
/// addresses that are public by their numbers, and [`zone`] cannot know them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Home(Ipv6Addr);

/// How much of an address is its network's: what a provider gives a home, most often. Where it gives
/// less, some of its other customers are taken for the home's.
const HOME: u32 = 56;

impl Home {
    pub fn around(address: Ipv6Addr) -> Home {
        Home(Ipv6Addr::from_bits(address.to_bits() & !(u128::MAX >> HOME)))
    }

    /// Its first address, which is how it is handed on.
    pub fn first(self) -> Ipv6Addr {
        self.0
    }

    fn has(self, ip: IpAddr) -> bool {
        matches!(ip, IpAddr::V6(ip) if Home::around(ip) == self)
    }
}

/// [`zone`] for a machine in these networks: what is in one of them is private.
pub fn zone_from(homes: &[Home], ip: IpAddr) -> Option<Zone> {
    let theirs = homes.iter().any(|home| home.has(ip));
    zone(ip).map(|zone| if theirs { Zone::Private } else { zone })
}

/// None: nothing of ours connects there.
pub fn zone(ip: IpAddr) -> Option<Zone> {
    let v4 = |ip: Ipv4Addr| {
        let [a, b, c, _] = ip.octets();
        match ip {
            _ if ip.is_loopback() || ip.is_link_local() || nobody(ip) || ip == PLATFORM => None,
            // The second is what a provider puts between itself and its customers.
            _ if ip.is_private() || (a == 100 && b & 0xc0 == 64) => Some(Zone::Private),
            // Set aside for measuring devices, where a node of ours has its instances, and for
            // protocols between a home and its provider.
            _ if (a == 198 && b & 0xfe == 18) || (a, b, c) == (192, 0, 0) => Some(Zone::Private),
            _ => Some(Zone::Public),
        }
    };
    match ip {
        IpAddr::V4(ip) => v4(ip),
        IpAddr::V6(ip) => {
            let bytes = ip.octets();
            let inside = |at: [usize; 4]| Ipv4Addr::from(at.map(|n| bytes[n]));
            match ip.segments() {
                // An IPv4 address, mapped, or behind the translators' common prefix (RFC 6052).
                [0, 0, 0, 0, 0, 0xffff, ..] | [0x64, 0xff9b, 0, 0, 0, 0, ..] => {
                    v4(inside([12, 13, 14, 15]))
                }
                // Through a tunnel, 6to4 (RFC 3056).
                [0x2002, ..] => v4(inside([2, 3, 4, 5])),
                // A network's own translator (RFC 8215). That network chose the prefix's length, of
                // 48, 56, 64 or 96 bits, and with it the place of the IPv4 address. We do not know
                // which, so of all that could be a machine's the strictest answer holds.
                [0x64, 0xff9b, 1, ..] => [
                    [6, 7, 9, 10],
                    [7, 9, 10, 11],
                    [9, 10, 11, 12],
                    [12, 13, 14, 15],
                ]
                .map(inside)
                .into_iter()
                .filter(|ip| !nobody(*ip))
                .map(v4)
                .min()
                .flatten(),
                [0, 0, 0, 0, 0, 0, ..] => None,
                _ if ip.is_unicast_link_local() || ip.is_multicast() || PLATFORMS.contains(&ip) => {
                    None
                }
                // The second is what came before unique local addresses.
                _ if ip.is_unique_local() || ip.segments()[0] & 0xffc0 == 0xfec0 => {
                    Some(Zone::Private)
                }
                _ => Some(Zone::Public),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_way_to_this_machine_or_its_link() {
        for ip in [
            "127.0.0.1",
            "127.9.9.9",
            "0.0.0.0",
            "169.254.169.254",
            "224.0.0.1",
            "255.255.255.255",
            "168.63.129.16",
            "::ffff:168.63.129.16",
            "::1",
            "::",
            "fe80::1",
            "ff02::1",
            "fd00:ec2::254",
            "fd20:ce::254",
            "::ffff:127.0.0.1",
            "::ffff:169.254.169.254",
            "64:ff9b::7f00:1",
            "::7f00:1",
            "2002:7f00:1::1",
            "2002:a9fe:a9fe::1",
            // 169.254.169.254 at each place a network's own translator may read it from.
            "64:ff9b:1:a9fe:a9:fe00::",
            "64:ff9b:1:a9:fe:a9fe::",
            "64:ff9b:1:0:a9:fea9:fe00:0",
            "64:ff9b:1::a9fe:a9fe",
            // What such a translator should set to zero and may not look at.
            "64:ff9b:1:a9fe:a9:fe00:808:808",
            "64:ff9b:1::",
        ] {
            assert_eq!(zone(ip.parse().unwrap()), None, "{ip}");
        }
    }

    #[test]
    fn what_is_set_aside_is_no_public_address() {
        for (ip, want) in [
            ("198.17.255.255", Zone::Public),
            ("198.18.0.0", Zone::Private),
            ("198.19.255.255", Zone::Private),
            ("198.20.0.0", Zone::Public),
            ("::ffff:198.18.0.1", Zone::Private),
            ("192.0.0.0", Zone::Private),
            ("192.0.0.255", Zone::Private),
            ("192.0.1.0", Zone::Public),
        ] {
            assert_eq!(zone(ip.parse().unwrap()), Some(want), "{ip}");
        }
    }

    #[test]
    fn a_home_has_public_addresses_of_its_own() {
        let homes = [Home::around("2001:db8:1:2203::7".parse().unwrap())];
        for (ip, want) in [
            ("2001:db8:1:2203::1", Some(Zone::Private)),
            ("2001:db8:1:22ff::1", Some(Zone::Private)),
            ("2001:db8:1:2300::1", Some(Zone::Public)),
            ("2001:db8:2:2203::1", Some(Zone::Public)),
            ("8.8.8.8", Some(Zone::Public)),
            ("fe80::1", None),
        ] {
            assert_eq!(zone_from(&homes, ip.parse().unwrap()), want, "{ip}");
        }
    }

    #[test]
    fn an_address_inside_another() {
        for (ip, want) in [
            ("2002:808:808::1", Zone::Public),
            ("2002:a00:1::1", Zone::Private),
            ("2002:c0a8:101::1", Zone::Private),
            ("64:ff9b::808:808", Zone::Public),
            // 8.8.8.8 behind prefixes of 48, 56, 64 and 96 bits, and one more of 96.
            ("64:ff9b:1:808:8:800::", Zone::Public),
            ("64:ff9b:1:8:8:808::", Zone::Public),
            ("64:ff9b:1:0:8:808:800:0", Zone::Public),
            ("64:ff9b:1::808:808", Zone::Public),
            ("64:ff9b:1:fffe::808:808", Zone::Public),
            // 10.0.0.1, the same.
            ("64:ff9b:1:a00:0:100::", Zone::Private),
            ("64:ff9b:1:a:0:1::", Zone::Private),
            ("64:ff9b:1:0:a:0:100:0", Zone::Private),
            ("64:ff9b:1::a00:1", Zone::Private),
        ] {
            assert_eq!(zone(ip.parse().unwrap()), Some(want), "{ip}");
        }
    }
}
