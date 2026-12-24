//! The rules: one table, `inet nextgen`, filled anew in one transaction, and with it a small one of
//! the same name for ARP, which `inet` does not see.
//!
//! **What a link may send** is judged once, on the way in and before the node looks where it goes,
//! so what is refused is refused alike whether the address is an instance's, nobody's or the node's.
//! The sets are keyed by the link's name: a link that is in none of them reaches nothing.
//!
//! **A false source** is dropped before anything reads the packet, connection tracking included: a
//! gVisor process that was taken can put any packet on its own link. An address of the cluster comes
//! from no other link of the machine. In ARP too a link speaks for its own address alone: the machine
//! has one table of neighbors for all links, and false ones would fill it.
//!
//! **What belongs to an open connection** passes, whatever the sets say by now. An error that quotes
//! one does if the connection is the sender's own: the kernel looks only at whom the error goes to.
//! Every connection that was let through here has a mark. One without was opened while another program
//! had taken this table away, and it ends when the table is back.
//!
//! **Marks.** A connection's mark (`ct mark`) is the number of the execution that opened it, in its
//! low half, and of the one it was opened to, in its high half. Where two executions share an address,
//! a packet of a connection is given the number it belongs to as its own mark, which routes it, and
//! loses it once its way is chosen: other programs give such marks a meaning. What is new is given the
//! number of the one that receives, so that who receives and which ports are relayed change in one
//! moment: an older execution on IPv4 alone and a newer one on IPv6 would else each miss some.
//!
//! **Our own sockets.** The agent, which is root, opens those that the gateway, its relay and the resolver answer
//! on, so as senders these are root's. What they may do is answer: nothing is opened from their ports,
//! whichever of the machine's addresses a datagram is made to come from.
//!
//! **A port on IPv4 alone.** A new connection to one is judged as any other, and only then turned to the
//! socket of the gateway's program, which reads from the kernel whom it was for. The caller sees the
//! instance's address and port throughout. The look at a port has another source, and is never turned.
//!
//! **The table of connections** is the machine's, and one for all. Of what is open, and again of what
//! begins, an execution has its part and all of a tenant's here together have theirs: with the first
//! alone, a tenant of enough executions would leave none to the others.
//!
//! **The ports toward one destination** are shared too, and do not grow with that table: all instances
//! leave with the node's one address, which has [`PORTS`] toward one address and port. Of these a tenant
//! has a part as well. It is counted for a 64th of all addresses at a time, by their last bits: never
//! less than for one, and a tenant has 64 counters at most, so none fills the set for the others.
//!
//! **What stays when the table is filled again:** the sets `begun`, `open`, `begun_by`, `open_by`,
//! `begun_to`, `open_to` and `asks`, which count. A release that gives a set or a chain here another type gives it
//! another name as well; if one does not, the first try to load the table fails, and the second begins from none.

use crate::forwarding::Guard;
use crate::{Attached, GATEWAY, NODE_LINK, NetPlan, Out, POOL, POOL_LENGTH, Programs, RELAY, address4, link_local, run, shown, tool};
use ng_model::Id;
use ng_nodeproto::v1::{ExecId, Fault, Reach, Tool};
use rustix::io::Errno;
use rustix::net::{AddressFamily, RecvFlags, SocketFlags, SocketType, bind, netlink, recv, socket_with};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::fs::File;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::num::NonZeroU16;
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::time::Duration;

/// Where no instance ever gets, whatever it declares, beside the node's own addresses and the pool:
/// "this network", loopback, a machine's own link with the address where clouds keep its secrets,
/// multicast, and what is reserved.
const NEVER: [(Ipv4Addr, u32); 6] = [
    (Ipv4Addr::new(0, 0, 0, 0), 8),
    (Ipv4Addr::new(127, 0, 0, 0), 8),
    (Ipv4Addr::new(169, 254, 0, 0), 16),
    // Azure answers its machines here, with their secrets among other things.
    (Ipv4Addr::new(168, 63, 129, 16), 32),
    (Ipv4Addr::new(224, 0, 0, 0), 4),
    (Ipv4Addr::new(240, 0, 0, 0), 4),
];
/// What is not the internet beside those: a declared prefix may name it, `internet` does not.
const PRIVATE: [(Ipv4Addr, u32); 10] = [
    (Ipv4Addr::new(10, 0, 0, 0), 8),
    (Ipv4Addr::new(100, 64, 0, 0), 10),
    (Ipv4Addr::new(172, 16, 0, 0), 12),
    (Ipv4Addr::new(192, 0, 0, 0), 24),
    (Ipv4Addr::new(192, 0, 2, 0), 24),
    (Ipv4Addr::new(192, 88, 99, 0), 24),
    (Ipv4Addr::new(192, 168, 0, 0), 16),
    (Ipv4Addr::new(198, 18, 0, 0), 15),
    (Ipv4Addr::new(198, 51, 100, 0), 24),
    (Ipv4Addr::new(203, 0, 113, 0), 24),
];

/// The part of the machine's connection table that one execution may fill with what it has open, and
/// again with what it begins at once. After that it may begin a [`KEPT`]th of it each second, since the
/// kernel keeps a connection that is over for a while.
const PART: u32 = 16;
/// The part of that table that all executions of one tenant may have open together, and of the ports
/// toward one destination. They may begin half as many at once, and as many again in [`KEPT`] seconds,
/// for which what is over is kept and not counted as open. So a tenant has twice this part at most: a
/// quarter.
const PART_OF_TENANT: u32 = 8;
/// The ports that the kernel gives a connection of an instance as it leaves the node.
const PORTS: u32 = 65_536 - 1024;
/// For how many seconds, in place of 120 for one that ended well.
const KEPT: u32 = 10;
/// The table's size where the kernel does not say, since nothing has used it yet.
const CONNECTIONS: u32 = 65_536;

/// Datagrams to the resolver, a second and at once: more than any application needs, and few enough
/// that the resolver has time for the others.
const ASKS: u32 = 100;
const ASKS_AT_ONCE: u32 = 200;

const NO_ARP: &str = "table arp nextgen\ndelete table arp nextgen\n";
pub(crate) const NONE: &str = "table inet nextgen\ndelete table inet nextgen\ntable arp nextgen\ndelete table arp nextgen\n";

/// The first address of the prefix of this length that holds the address.
fn first(address: Ipv4Addr, length: u32) -> Ipv4Addr {
    Ipv4Addr::from_bits(address.to_bits() & !u32::MAX.checked_shr(length).unwrap_or(0))
}

fn inside(address: Ipv4Addr, prefix: Ipv4Addr, length: u32) -> bool {
    first(address, length) == first(prefix, length)
}

/// Whether this is an address on the internet.
pub(crate) fn is_public(address: Ipv4Addr) -> bool {
    NEVER.iter().chain(&PRIVATE).all(|(prefix, length)| !inside(address, *prefix, *length))
}

/// Whether nothing may reach this address, whoever declares it.
pub(crate) fn is_never(address: Ipv4Addr) -> bool {
    NEVER.iter().chain(&[(POOL, POOL_LENGTH)]).any(|(prefix, length)| inside(address, *prefix, *length))
}

fn list(ranges: &[(Ipv4Addr, u32)]) -> String {
    ranges.iter().map(|(a, l)| format!("{a}/{l}")).collect::<Vec<_>>().join(", ")
}

/// A link's name as nft reads it.
fn link(exec: ExecId) -> String {
    format!("\"{}\"", crate::link(exec))
}

/// Whether another prefix of the same instance and port holds this one: a set takes no two that
/// overlap. Two that are equal count once among a set's elements.
fn is_covered(one: &Out, all: &[Out]) -> bool {
    let Reach::Ipv4 { address, length } = &one.to else { return false };
    all.iter().filter(|o| o.from == one.from && o.port == one.port).any(|o| match &o.to {
        Reach::Ipv4 { length: wide, .. } => wide.get() < length.get() && holds(&o.to, *address),
        Reach::Name(_) | Reach::Internet => false,
    })
}

/// The sets that are filled anew, each with its type and its elements.
struct Sets(BTreeMap<&'static str, (&'static str, BTreeSet<String>)>);

impl Sets {
    fn of(want: &NetPlan) -> Sets {
        let mut all = Sets(BTreeMap::new());
        let mut set = |name, kind, elements: BTreeSet<String>| drop(all.0.insert(name, (kind, elements)));
        let each = |what: &dyn Fn(&Attached) -> String| want.executions.iter().map(what).collect();
        set("own6", "type ifname . ipv6_addr;", each(&|a| format!("{} . {}", link(a.exec), a.address)));
        set("own4", "type ifname . ipv4_addr;", each(&|a| format!("{} . {}", link(a.exec), address4(a.number))));
        set("near", "type ifname . ipv6_addr;", each(&|a| format!("{} . {}", link(a.exec), link_local(a.exec))));
        // Its number, as the one that opened a connection and as the one it was opened to.
        let halves = |a: &Attached| [u32::from(a.number.get()), u32::from(a.number.get()) << 16].map(|n| format!("{} . {n:#x}", link(a.exec)));
        set("has", "type ifname . mark;", want.executions.iter().flat_map(halves).collect());
        set("shared", "type ipv6_addr;", want.sharing().map(|a| a.address.to_string()).collect());

        let relayed = |a: &Attached| a.relayed.iter().map(|p| format!("{} . {p}", a.address)).collect::<Vec<_>>();
        set("relayed", "type ipv6_addr . inet_service;", want.executions.iter().filter(|a| a.receives).flat_map(relayed).collect());

        // What an instance may reach, each of its executions may.
        let links = |of| want.executions.iter().filter(move |a| a.instance == of).map(|a| link(a.exec));
        let (mut calls, mut prefixes, mut internet, mut names) = (BTreeSet::new(), BTreeSet::new(), BTreeSet::new(), BTreeSet::new());
        for c in &want.calls {
            for l in links(c.from) {
                calls.extend(c.ports.iter().map(|p| format!("{l} . {} . {p}", c.to)));
            }
        }
        for o in &want.outside {
            for l in links(o.from) {
                match &o.to {
                    Reach::Internet => drop(internet.insert(format!("{l} . {}", o.port))),
                    Reach::Ipv4 { address, length } if !is_covered(o, &want.outside) => {
                        let length = length.get();
                        prefixes.insert(format!("{l} . {}/{length} . {}", first(*address, length), o.port));
                    }
                    // `opened` has a name's addresses.
                    Reach::Ipv4 { .. } | Reach::Name(_) => {}
                }
            }
        }
        // Of two answers with one address, the one that holds longer.
        let mut longest: BTreeMap<String, Duration> = BTreeMap::new();
        for o in &want.opened {
            for l in links(o.from) {
                let until = longest.entry(format!("{l} . {} . {}", o.to, o.port)).or_default();
                *until = o.within.max(*until);
            }
        }
        names.extend(longest.into_iter().map(|(to, within)| timed(&to, within)));
        set("calls", "type ifname . ipv6_addr . inet_service;", calls);
        set("prefixes", "type ifname . ipv4_addr . inet_service; flags interval;", prefixes);
        set("internet", "type ifname . inet_service;", internet);
        set("names", "type ifname . ipv4_addr . inet_service; flags timeout;", names);
        all
    }
}

/// An element for a time. One whose time is 0 would stay for good.
fn timed(key: &str, within: Duration) -> String {
    format!("{key} timeout {}s", within.as_secs().max(1))
}

/// The table as it is to be, as one transaction. `fresh`: from nothing, and not in the one that is
/// there.
pub(crate) fn text(want: &NetPlan, guard: Guard, fresh: bool) -> String {
    let sets = Sets::of(want);
    let most = std::fs::read_to_string("/proc/sys/net/netfilter/nf_conntrack_max").ok();
    let most = most.and_then(|t| t.trim().parse().ok()).unwrap_or(CONNECTIONS);
    let mut all = String::from(if fresh { NONE } else { NO_ARP });
    // Every set is there before it is emptied.
    let _ = writeln!(all, "table inet nextgen {{\n    ct timeout ended {{ protocol tcp; policy = {{ close : {KEPT}s, time_wait : {KEPT}s }}; }}");
    all += "\x20   set begun { type mark; size 65535; flags dynamic,timeout; timeout 1m; }\n\
            \x20   set open { type mark; size 65535; flags dynamic; }\n\
            \x20   set begun_by { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 1m; }\n\
            \x20   set open_by { type ipv6_addr; size 65535; flags dynamic; }\n\
            \x20   set begun_to { type ipv6_addr . ipv4_addr; size 65535; flags dynamic,timeout; timeout 1m; }\n\
            \x20   set open_to { type ipv6_addr . ipv4_addr; size 65535; flags dynamic; }\n\
            \x20   set asks { type ifname; size 65535; flags dynamic,timeout; timeout 1m; }\n";
    for (name, (kind, _)) in &sets.0 {
        let _ = writeln!(all, "    set {name} {{ {kind} }}");
    }
    all += "    map number { type ifname : mark; }\n    map receiver { type ipv6_addr : mark; }\n}\n\
            flush table inet nextgen\nflush map inet nextgen number\nflush map inet nextgen receiver\n";
    for name in sets.0.keys() {
        let _ = writeln!(all, "flush set inet nextgen {name}");
    }
    all += "table inet nextgen {\n";
    if !want.executions.is_empty() {
        let numbers: Vec<_> = want.executions.iter().map(|a| format!("{} : {}", link(a.exec), a.number)).collect();
        let _ = writeln!(all, "    map number {{ type ifname : mark; elements = {{ {} }} }}", numbers.join(", "));
    }
    let receivers: Vec<_> = want.sharing().filter(|a| a.receives).map(|a| format!("{} : {}", a.address, a.number)).collect();
    if !receivers.is_empty() {
        let _ = writeln!(all, "    map receiver {{ type ipv6_addr : mark; elements = {{ {} }} }}", receivers.join(", "));
    }
    for (name, (kind, elements)) in &sets.0 {
        if !elements.is_empty() {
            let _ = writeln!(all, "    set {name} {{ {kind} elements = {{ {} }} }}", elements.iter().map(String::as_str).collect::<Vec<_>>().join(", "));
        }
    }
    all += &chains(want, guard, most);
    if let Some(p) = &want.programs {
        all += &programs(want, p);
    }
    all += "}\ntable arp nextgen {\n";
    if let Some((kind, own)) = sets.0.get("own4").filter(|(_, own)| !own.is_empty()) {
        let own = own.iter().map(String::as_str).collect::<Vec<_>>().join(", ");
        let _ = writeln!(all, "    set own4 {{ {kind} elements = {{ {own} }} }}\n    chain heard {{ type filter hook input priority 0; iifname \"ngv*\" iifname . arp saddr ip != @own4 drop; }}");
    }
    all + "}\n"
}

/// How much of a part one may begin a second, once it has begun its part at once.
fn rate(part: u32) -> u32 {
    (part / KEPT).max(1)
}

/// The limits of each tenant, beside those of its executions. The key is the tenant's identity, which
/// is as long as an address: it says the same in the next table, where what was counted goes on.
fn by_tenant(want: &NetPlan, table: u32) -> String {
    let mut links: BTreeMap<Id, Vec<String>> = BTreeMap::new();
    for a in &want.executions {
        links.entry(a.tenant).or_default().push(link(a.exec));
    }
    let (most, ports, mut all) = (table / PART_OF_TENANT, PORTS / PART_OF_TENANT, String::new());
    for (tenant, links) in links {
        let (key, links) = (Ipv6Addr::from(tenant.0), links.join(", "));
        let _ = writeln!(all, "        iifname {{ {links} }} update @begun_by {{ {key} limit rate over {}/second burst {} packets }} counter goto refuse", rate(most / 2), most / 2);
        let _ = writeln!(all, "        iifname {{ {links} }} add @open_by {{ {key} ct count over {most} }} counter goto refuse");
        // Over IPv4 an instance reaches nothing but what is outside.
        let to = format!("{key} . ip daddr & 0.0.0.63");
        let _ = writeln!(all, "        iifname {{ {links} }} update @begun_to {{ {to} limit rate over {}/second burst {} packets }} counter goto refuse", rate(ports / 2), ports / 2);
        let _ = writeln!(all, "        iifname {{ {links} }} add @open_to {{ {to} ct count over {ports} }} counter goto refuse");
    }
    all
}

fn chains(want: &NetPlan, guard: Guard, table: u32) -> String {
    let most = table / PART;
    let (node, never, private) = (want.address, list(&NEVER), list(&PRIVATE));
    let mut to = String::new();
    for a in &want.executions {
        let _ = writeln!(to, "        oifname {} ct mark set ct mark and 0xffff or {:#x}", link(a.exec), u32::from(a.number.get()) << 16);
    }
    // Where the agent has turned forwarding on, what is not an instance's is still not forwarded.
    let guarded = |on: bool, family: &str| if on { format!("        meta nfproto {family} iifname != \"ngv*\" oifname != \"ngv*\" drop\n") } else { String::new() };
    // Without a resolver of ours the port may be another program's, also for a question of before.
    let port = format!("        ip6 daddr {node} meta l4proto {{ tcp, udp }} th dport 53 goto");
    let (names, resolves) = if want.resolves {
        let limit = format!("        ip6 daddr {node} udp dport 53 update @asks {{ iifname limit rate over {ASKS}/second burst {ASKS_AT_ONCE} packets }} counter drop\n");
        (limit, format!("{port} admit\n"))
    } else {
        (format!("{port} refuse\n"), String::new())
    };
    let guards = guarded(guard.v4, "ipv4") + &guarded(guard.v6, "ipv6");
    format!(
        r#"
    chain refuse {{
        meta l4proto tcp counter reject with tcp reset
        counter reject with icmpx port-unreachable
    }}
    chain admit {{
        update @begun {{ ct mark limit rate over {rate}/second burst {most} packets }} counter goto refuse
        add @open {{ ct mark ct count over {most} }} counter goto refuse
{tenants}        meta l4proto tcp ct timeout set "ended"
        accept
    }}
    chain source {{
        type filter hook prerouting priority -450; policy accept;
        iifname != "ngv*" iifname != "lo" ip6 saddr {prefix} counter drop
        iifname != "ngv*" accept
        iifname . ip6 saddr @own6 accept
        iifname . ip saddr @own4 accept
        iifname . ip6 saddr @near icmpv6 type {{ nd-neighbor-solicit, nd-neighbor-advert }} accept
        counter drop
    }}
    chain judge {{
        type filter hook prerouting priority mangle; policy accept;
        iifname "ngv*" ct state new ct mark set iifname map @number
        ip6 daddr @shared ct direction reply meta mark set ct mark and 0xffff
        ip6 daddr @shared ct direction original meta mark set ct mark >> 16
        ct state new ip6 daddr . tcp dport != @relayed meta mark set ip6 daddr map @receiver
        iifname != "ngv*" iifname != "lo" ip6 daddr {node} meta l4proto {{ tcp, udp }} th dport {{ 53, {RELAY} }} counter drop
        iifname != "ngv*" accept
        ip6 daddr {{ {node}, {GATEWAY}, ff02::/16 }} icmpv6 type {{ nd-neighbor-solicit, nd-neighbor-advert }} accept
{names}        ct state established ct mark != 0 accept
        ct state related meta l4proto {{ icmp, ipv6-icmp }} iifname . ct mark and 0xffff @has accept
        ct state related meta l4proto {{ icmp, ipv6-icmp }} iifname . ct mark and 0xffff0000 @has accept
        ct state != new counter drop
        iifname . ip6 daddr . tcp dport @calls goto admit
{resolves}        meta nfproto ipv6 goto refuse
        ip daddr {{ {never}, {POOL}/{POOL_LENGTH} }} goto refuse
        fib daddr type != unicast goto refuse
        iifname . ip daddr . tcp dport @prefixes goto admit
        iifname . ip daddr . tcp dport @names goto admit
        ip daddr != {{ {private} }} iifname . tcp dport @internet goto admit
        goto refuse
    }}
    chain forward {{
        type filter hook forward priority filter; policy accept;
        ip6 daddr @shared meta mark set 0
{guards}        iifname != "ngv*" oifname != "ngv*" accept
        ip6 daddr {prefix} oifname != "ngv*" goto refuse
        iifname != "ngv*" meta nfproto ipv6 counter drop
        ct state established,related ct mark != 0 accept
        iifname "ngv*" meta nfproto ipv6 oifname "ngv*" ct state new accept
        iifname "ngv*" meta nfproto ipv4 oifname != "ngv*" accept
        iifname "ngv*" goto refuse
        counter drop
    }}
    chain output {{
        type route hook output priority mangle; policy accept;
        ip6 daddr @shared ct direction reply meta mark set ct mark and 0xffff
        ip6 daddr @shared ct direction original ct mark and 0xffff0000 != 0 meta mark set ct mark >> 16
        ct state new ip6 saddr {node} ip6 daddr . tcp dport != @relayed meta mark set ip6 daddr map @receiver
    }}
    chain sent {{
        type filter hook output priority filter; policy accept;
        oifname {NODE_LINK} ip6 daddr {prefix} goto refuse
        meta nfproto ipv6 meta skuid 0 meta l4proto {{ tcp, udp }} th sport 53 ct direction original drop
        ip6 saddr {node} tcp sport {RELAY} tcp flags & (syn | ack) == syn drop
        tcp sport {{ 80, 443 }} tcp flags & (syn | ack) == syn drop
    }}
    chain relay {{
        type nat hook prerouting priority -100; policy accept;
        iifname "ngv*" ip6 daddr . tcp dport @relayed dnat ip6 to [{node}]:{RELAY}
    }}
    chain relay_ours {{
        type nat hook output priority -100; policy accept;
        ip6 saddr {node} ip6 daddr . tcp dport @relayed dnat ip6 to [{node}]:{RELAY}
    }}
    chain number {{
        type filter hook postrouting priority mangle; policy accept;
        ip6 daddr @shared meta mark set 0
        ct state != new accept
{to}    }}
    chain translate {{
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr {POOL}/{POOL_LENGTH} oifname != "ngv*" masquerade
    }}
"#,
        prefix = want.prefix,
        rate = rate(most),
        tenants = by_tenant(want, table),
    )
}

/// What our own programs without privilege may connect to. Each is a user of its own. It is judged by
/// the address it asked for, so before a connection is turned to the relay.
fn programs(want: &NetPlan, p: &Programs) -> String {
    let (gateway, relay, resolver, first, last) = (p.gateway, p.relay, p.resolver, p.fetchers.start(), p.fetchers.end());
    let edges = BTreeSet::from([gateway, relay, resolver]).iter().map(u32::to_string).collect::<Vec<_>>().join(", ");
    let set = |of: Vec<String>, before: &str, after: &str| if of.is_empty() { String::new() } else { format!("        {before} {{ {} }} {after}\n", of.join(", ")) };
    let servers = |who: &str| {
        let four = p.servers.iter().filter_map(|s| if let IpAddr::V4(a) = s.ip() { Some(format!("{a} . {}", s.port())) } else { None }).collect();
        let six = p.servers.iter().filter_map(|s| if let IpAddr::V6(a) = s.ip() { Some(format!("{a} . {}", s.port())) } else { None }).collect();
        set(four, &format!("{who} meta l4proto {{ tcp, udp }} ip daddr . th dport"), "accept") + &set(six, &format!("{who} meta l4proto {{ tcp, udp }} ip6 daddr . th dport"), "accept")
    };
    let routes = set(p.routes.iter().map(|(a, port)| format!("{a} . {port}")).collect(), &format!("meta skuid {gateway} ip6 daddr . tcp dport"), "accept");
    // What the relay closes is forgotten as soon as what its caller closes.
    let relayed = want.executions.iter().flat_map(|a| a.relayed.iter().map(|port| format!("{} . {port}", address4(a.number)))).collect();
    let relayed = set(relayed, &format!("meta skuid {relay} ip daddr . tcp dport"), "ct timeout set \"ended\" accept");
    format!(
        r#"    chain ours {{
        ct state established,related accept
{routes}{relayed}{of_all}        meta skuid {{ {edges} }} goto refuse
        fib daddr type local goto refuse
        ip6 daddr {{ {prefix}, fe80::/10 }} goto refuse
        ip daddr {{ {never}, {POOL}/{POOL_LENGTH} }} goto refuse
    }}
    chain users {{
        type filter hook output priority -110; policy accept;
        meta skuid {{ {edges}, {first}-{last} }} goto ours
    }}
"#,
        of_all = servers(&format!("meta skuid {{ {resolver}, {first}-{last} }}")),
        prefix = want.prefix,
        never = list(&NEVER),
    )
}

/// Hears of every change of the machine's rules. A firewall that is loaded again, as an administrator
/// does it, often empties all of them first, ours too, and instances then reach whatever the machine
/// forwards to.
pub struct Watch(OwnedFd);

impl Watch {
    pub fn new() -> io::Result<Watch> {
        let heard = socket_with(AddressFamily::NETLINK, SocketType::RAW, SocketFlags::CLOEXEC | SocketFlags::NONBLOCK, Some(netlink::NETFILTER))?;
        // `NFNLGRP_NFTABLES` is 7, and the groups are bits.
        bind(&heard, &netlink::SocketAddrNetlink::new(0, 1 << 6))?;
        Ok(Watch(heard))
    }

    /// After it was heard: whether our table is gone.
    pub fn is_gone(&self) -> Result<bool, Fault> {
        // What was said does not matter, nor that some of it was lost.
        while !matches!(recv(&self.0, &mut [0_u8; 64], RecvFlags::empty()), Err(Errno::WOULDBLOCK)) {}
        Ok(!shown("nft", &["list", "tables"])?.lines().any(|l| l == "table inet nextgen"))
    }
}

impl AsFd for Watch {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.0.as_fd()
    }
}

/// The chains of other programs that drop what is forwarded, or what comes to the node, unless a
/// rule of theirs lets it through, each as `TABLE CHAIN`. One of them wins over what is accepted
/// here, and it is not ours to change. A chain is found by its policy or by its last rule.
pub fn others_that_drop() -> Result<Vec<String>, Fault> {
    let mut found = Vec::new();
    let (mut table, mut chain) = (Vec::new(), String::new());
    for line in shown("nft", &["list", "chains"])?.lines() {
        let words: Vec<&str> = line.split_whitespace().collect();
        match words[..] {
            ["table", family, name, "{"] => table = vec![family.to_owned(), name.to_owned()],
            ["chain", name, "{"] => name.clone_into(&mut chain),
            ["type", "filter", "hook", "forward" | "input", ..] if table != ["inet", "nextgen"] => {
                let last = || {
                    let all = shown("nft", &["list", "chain", &table[0], &table[1], &chain])?;
                    let last = all.lines().rev().map(str::trim).find(|l| !matches!(*l, "" | "}")).unwrap_or_default().to_owned();
                    // With no condition before it.
                    let words: Vec<&str> = last.split_whitespace().collect();
                    let does = if words.first() == Some(&"counter") { words.get(5) } else { words.first() };
                    Ok::<_, Fault>(matches!(does, Some(&("drop" | "reject"))))
                };
                if line.contains("policy drop") || last()? {
                    found.push(format!("{} {chain}", table.join(" ")));
                }
            }
            _ => {}
        }
    }
    Ok(found)
}

/// See [`crate::open`]. One that is open already is so for the new time.
pub(crate) fn open(executions: &[ExecId], to: &[(Ipv4Addr, NonZeroU16)], within: Duration, gone: &[(Ipv4Addr, NonZeroU16)], lock: &File) -> Result<(), Fault> {
    let mut orders = String::new();
    for exec in executions {
        for (address, port) in to {
            let key = format!("{} . {address} . {port}", link(*exec));
            for (what, element) in [("add", key.clone()), ("delete", key.clone()), ("add", timed(&key, within))] {
                let _ = writeln!(orders, "{what} element inet nextgen names {{ {element} }}");
            }
        }
        for (address, port) in gone {
            // One that is not there cannot be deleted.
            for what in ["add", "delete"] {
                let _ = writeln!(orders, "{what} element inet nextgen names {{ {} . {address} . {port} }}", link(*exec));
            }
        }
    }
    load(&orders, lock)
}

/// Whether this destination is a prefix that holds the address.
pub(crate) fn holds(to: &Reach, address: Ipv4Addr) -> bool {
    match to {
        Reach::Ipv4 { address: prefix, length } => inside(address, *prefix, length.get()),
        Reach::Name(_) | Reach::Internet => false,
    }
}

pub(crate) fn load(orders: &str, lock: &File) -> Result<(), Fault> {
    run(Tool::Nft, tool("nft").args(["-f", "-"]), orders, lock)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::GATEWAY4;

    #[test]
    fn what_is_public() {
        for a in ["1.1.1.1", "9.255.255.255", "11.0.0.0", "100.128.0.0", "172.32.0.1", "198.20.0.1", "223.255.255.255"] {
            assert!(is_public(a.parse().expect("an address")), "{a}");
        }
        for a in ["10.0.0.1", "100.64.0.1", "100.127.255.255", "127.0.0.1", "169.254.169.254", "172.31.0.1", "192.168.1.1", "198.18.128.1", "198.19.255.255", "168.63.129.16", "224.0.0.1", "255.255.255.255", "0.0.0.0"] {
            assert!(!is_public(a.parse().expect("an address")), "{a}");
        }
        assert!(is_never(GATEWAY4) && is_never(POOL) && is_never(Ipv4Addr::new(168, 63, 129, 16)) && !is_never(Ipv4Addr::new(198, 18, 1, 1)));
    }
}
