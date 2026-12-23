//! Where `pull` may connect. An image's reference is written by a tenant, and the registry it names
//! answers with addresses of its own choosing, from a program that stands inside the home's network.
//!
//! - Only `https`, for every request. A registry with no certificate cannot be used.
//! - Never this machine itself, nor a link-local address, where clouds keep a machine's own secrets.
//!   An IPv6 address that a translator or a tunnel reads an IPv4 address from is judged by that one.
//! - A private address only for an image whose registry the root lists. With any other image no
//!   connection is made to one, and [`Nowhere`] is all that is said, as of a name that does not
//!   exist: whoever writes a workload learns nothing of the home's network by what it names.
//! - Also a listed registry, while it is on a public address, may not send us on to a private one.
//!   One on a private address may send us anywhere else.
//! - At most [`limits::REDIRECTS`] redirects. The login and the token go to the registry's own
//!   scheme, name and port and are left out from the first step away from it, for good.

use crate::limits;
use reqwest::Url;
use reqwest::dns::{Addrs, Name, Resolve, Resolving};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, OnceLock};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Zone {
    Private,
    Public,
}

/// Where a cloud answers its own machines, at an address that is public by its number.
const PLATFORM: Ipv4Addr = Ipv4Addr::new(168, 63, 129, 16);

/// Whether no machine can have this address: "this network", multicast, and what is reserved.
fn nobody(ip: Ipv4Addr) -> bool {
    let [a, ..] = ip.octets();
    a == 0 || a >= 224
}

/// `None` is where nothing may be fetched from.
fn zone(ip: IpAddr) -> Option<Zone> {
    let v4 = |ip: Ipv4Addr| {
        let [a, b, ..] = ip.octets();
        match ip {
            _ if ip.is_loopback() || ip.is_link_local() || nobody(ip) || ip == PLATFORM => None,
            // The second is what a provider puts between itself and its customers.
            _ if ip.is_private() || (a == 100 && b & 0xc0 == 64) => Some(Zone::Private),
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
                _ if ip.is_unicast_link_local() || ip.is_multicast() => None,
                // The second is what came before unique local addresses.
                _ if ip.is_unique_local() || ip.segments()[0] & 0xffc0 == 0xfec0 => {
                    Some(Zone::Private)
                }
                _ => Some(Zone::Public),
            }
        }
    }
}

/// The rule on addresses, for one pull: the lowest zone that may be asked. For a registry that the
/// root lists, the first name looked up is the registry's, and sets it.
#[derive(Clone)]
pub struct Reach {
    floor: Arc<OnceLock<Zone>>,
    listed: bool,
}

/// The whole of what is said when an image of a registry that the root does not list leads to no
/// public address: whether there is no such name, or one that is private, or this machine's own.
#[derive(Debug)]
pub struct Nowhere;

impl std::fmt::Display for Nowhere {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("this name has no public address, and the root lists no registry of this name")
    }
}

impl std::error::Error for Nowhere {}

impl Reach {
    /// `listed`: the root lists the image's registry.
    pub fn new(listed: bool) -> Reach {
        let floor = if listed { OnceLock::new() } else { OnceLock::from(Zone::Public) };
        Reach { floor: Arc::new(floor), listed }
    }

    /// Why nothing is fetched from an address that is not allowed.
    pub fn why(&self) -> String {
        if self.listed { "nothing may be fetched from there".to_owned() } else { Nowhere.to_string() }
    }

    fn allowed(&self, found: impl Iterator<Item = IpAddr>) -> Vec<SocketAddr> {
        let found: Vec<(Zone, IpAddr)> = found.filter_map(|ip| Some((zone(ip)?, ip))).collect();
        let Some(lowest) = found.iter().map(|(zone, _)| *zone).min() else {
            return Vec::new();
        };
        let floor = *self.floor.get_or_init(|| lowest);
        // The client puts the port in.
        found
            .into_iter()
            .filter(|(zone, _)| *zone >= floor)
            .map(|(_, ip)| SocketAddr::new(ip, 0))
            .collect()
    }

    /// Whether a request may be sent there. A name is checked when it is looked up; an address
    /// written in place of one is not looked up, so it is checked here.
    pub fn allows(&self, url: &Url) -> bool {
        let host = url.host_str().unwrap_or_default();
        let literal: Option<IpAddr> = host.trim_matches(['[', ']']).parse().ok();
        url.scheme() == "https"
            && literal.is_none_or(|ip| !self.allowed([ip].into_iter()).is_empty())
    }
}

impl Resolve for Reach {
    fn resolve(&self, name: Name) -> Resolving {
        let reach = self.clone();
        Box::pin(async move {
            let found = tokio::net::lookup_host((name.as_str(), 0)).await;
            if !reach.listed {
                // One end for every reason, a lookup's own failure among them.
                let allowed = found.map(|f| reach.allowed(f.map(|a| a.ip()))).unwrap_or_default();
                return if allowed.is_empty() { Err(Nowhere.into()) } else { Ok(Box::new(allowed.into_iter()) as Addrs) };
            }
            let allowed = reach.allowed(found?.map(|a| a.ip()));
            if allowed.is_empty() {
                return Err("its address is one that nothing may be fetched from here".into());
            }
            Ok(Box::new(allowed.into_iter()) as Addrs)
        })
    }
}

/// Where a redirect leads, or why it is not followed.
pub fn next(reach: &Reach, from: &Url, to: Option<&str>, step: usize) -> Result<Url, String> {
    let host = from.host_str().unwrap_or_default();
    let to = to
        .and_then(|to| from.join(to).ok())
        .ok_or_else(|| format!("{host} redirects to nowhere"))?;
    if step > limits::REDIRECTS {
        return Err(format!(
            "{host} redirects once more, after {}",
            limits::REDIRECTS
        ));
    }
    if !reach.allows(&to) {
        // Its path and query may hold a key to what is there, so only the host is said.
        let there = to.host_str().unwrap_or_default();
        return Err(format!(
            "{host} redirects to {}://{there}, where nothing may be fetched from",
            to.scheme()
        ));
    }
    Ok(to)
}

/// Whether two URLs are one place, which may be sent the same login.
pub fn same_place(a: &Url, b: &Url) -> bool {
    (a.scheme(), a.host_str(), a.port_or_known_default())
        == (b.scheme(), b.host_str(), b.port_or_known_default())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ips(all: &[&str]) -> Vec<IpAddr> {
        all.iter().map(|ip| ip.parse().unwrap()).collect()
    }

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

    #[test]
    fn a_public_registry_does_not_lead_inside() {
        let listed = Reach::new(true);
        assert_eq!(listed.allowed(ips(&["1.1.1.1"]).into_iter()).len(), 1);
        does_not_lead_inside(&listed);
    }

    /// Whatever is looked up first.
    #[test]
    fn a_registry_that_is_not_listed_is_never_inside() {
        does_not_lead_inside(&Reach::new(false));
    }

    #[tokio::test]
    async fn no_such_name_and_this_machine_are_one_answer() {
        for name in ["localhost", "there-is-none.invalid"] {
            let answer = Reach::new(false).resolve(name.parse().unwrap()).await;
            assert!(answer.err().unwrap().is::<Nowhere>(), "{name}");
        }
    }

    fn does_not_lead_inside(reach: &Reach) {
        for ip in [
            "10.0.0.1",
            "172.31.1.1",
            "172.16.0.1",
            "100.64.0.1",
            "fd00::1",
            "::ffff:10.0.0.1",
            "2002:a00:1::1",
            "64:ff9b:1::a00:1",
            "127.0.0.1",
        ] {
            assert!(reach.allowed(ips(&[ip]).into_iter()).is_empty(), "{ip}");
        }
        // A name with both keeps the public one.
        assert_eq!(
            reach
                .allowed(ips(&["10.0.0.1", "8.8.8.8"]).into_iter())
                .len(),
            1
        );
        for (url, may) in [
            ("https://10.0.0.1/x", false),
            ("https://[::1]/x", false),
            ("https://8.8.8.8/x", true),
            ("http://8.8.8.8/x", false),
            ("https://a.name/x", true),
        ] {
            assert_eq!(reach.allows(&Url::parse(url).unwrap()), may, "{url}");
        }
    }

    #[test]
    fn a_listed_private_registry_may_lead_out() {
        let reach = Reach::new(true);
        for ip in ["172.31.1.1", "10.0.0.1", "8.8.8.8"] {
            assert_eq!(reach.allowed(ips(&[ip]).into_iter()).len(), 1, "{ip}");
        }
        assert!(reach.allowed(ips(&["127.0.0.1"]).into_iter()).is_empty());
    }

    #[test]
    fn redirects_end() {
        let (reach, from) = (
            Reach::new(false),
            Url::parse("https://registry.test/v2/").unwrap(),
        );
        assert!(next(&reach, &from, Some("/elsewhere"), limits::REDIRECTS).is_ok());
        assert!(next(&reach, &from, Some("/elsewhere"), limits::REDIRECTS + 1).is_err());
        assert!(next(&reach, &from, Some("http://registry.test/"), 1).is_err());
        assert!(next(&reach, &from, None, 1).is_err());
        let said = next(&reach, &from, Some("https://127.0.0.1/x?key=secret"), 1).unwrap_err();
        assert!(!said.contains("secret"), "{said}");
    }
}
