//! What this node's instances may reach, as the set in force says, and what names were looked up as.
//!
//! The first is on the disk, so that an agent that starts takes nothing from what runs: it puts the
//! network in place before it has a session, and after a restart of the machine it may start what the
//! records name with no session at all. The second is in memory only, as the machine's rules are.

use crate::confined::{EDGE, RESOLVER, fetcher};
use crate::images::AT_ONCE;
use ng_model::Id;
use ng_nodenet::{Allowed, NetPlan, Out, Programs};
use ng_nodeproto::bounded::Host;
use ng_nodeproto::local::Lookups;
use ng_nodeproto::v1::{Call, Item, Outside, Reach};
use ng_sandbox::Dirs;
use rustix::time::{ClockId, clock_gettime};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{self, ErrorKind, Write as _};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV6};
use std::num::NonZeroU16;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// An address stays open for so long after its answer has run out: who asked counts from when the
/// answer came.
const AFTER: Duration = Duration::from_secs(5);
/// No answer holds longer.
const LONGEST: Duration = Duration::from_secs(3600);
/// The most addresses of one answer. The resolver sends no more.
const ADDRESSES: usize = 16;

/// One instance: where it is, and what it may reach outside the cluster.
#[derive(Clone, Serialize, Deserialize)]
struct One {
    address: Ipv6Addr,
    outside: Vec<Outside>,
    /// The set has it no longer, and it still runs.
    leaves: bool,
}

/// The network's part of a set.
#[derive(Clone, Default, Serialize, Deserialize)]
pub struct Reaches {
    /// The set has a gateway.
    gateway: bool,
    instances: BTreeMap<Id, One>,
    calls: Vec<Call>,
    /// The instances' ports that the gateways' routes name.
    routes: BTreeSet<(Ipv6Addr, NonZeroU16)>,
}

impl Reaches {
    pub fn of<'a>(set: impl Iterator<Item = &'a Item>) -> Reaches {
        let mut all = Reaches::default();
        for item in set {
            match item {
                Item::Instance(i) => {
                    all.instances.insert(i.id, One { address: i.address, outside: i.outside.clone(), leaves: false });
                }
                Item::Call(c) => all.calls.push(c.clone()),
                Item::Gateway(_) => all.gateway = true,
                Item::Route(r) => all.routes.extend(r.backends.iter().map(|b| (b.address, r.port))),
                Item::Volume(_) | Item::SecretVersion(_) | Item::Certificate(_) | Item::SignIn(_) | Item::LiveSignIn(_) => {}
            }
        }
        all
    }

    fn at(d: &Dirs) -> PathBuf {
        d.state.join("reaches")
    }

    /// What the agent before this one was told last. None that can be read: nothing.
    pub fn load(d: &Dirs) -> Reaches {
        let text = match fs::read(Reaches::at(d)) {
            Ok(text) => text,
            Err(e) if e.kind() == ErrorKind::NotFound => return Reaches::default(),
            Err(e) => {
                eprintln!("ng-agent: what the instances may reach: {e}");
                return Reaches::default();
            }
        };
        serde_json::from_slice(&text).unwrap_or_else(|e| {
            eprintln!("ng-agent: what the instances may reach cannot be read, so none reaches anything until the control plane says: {e}");
            Reaches::default()
        })
    }

    pub fn save(&self, d: &Dirs) -> io::Result<()> {
        let (at, new) = (Reaches::at(d), d.state.join("reaches.new"));
        let mut f = File::create(&new)?;
        f.write_all(&serde_json::to_vec(self)?)?;
        f.sync_all()?;
        fs::rename(&new, at)?;
        File::open(&d.state)?.sync_all()
    }

    pub fn same(&self, other: &Reaches) -> bool {
        let text = |r: &Reaches| serde_json::to_vec(r).ok();
        text(self) == text(other)
    }

    /// Keeps what these instances could reach before, where this set has them no longer: one that is
    /// being stopped may have something to finish.
    pub fn keep(&mut self, before: &Reaches, running: &BTreeSet<Id>) {
        for id in running {
            if let (false, Some(one)) = (self.instances.contains_key(id), before.instances.get(id)) {
                self.instances.insert(*id, One { leaves: true, ..one.clone() });
                self.calls.extend(before.calls.iter().filter(|c| c.caller == *id).cloned());
            }
        }
    }

    /// Drops those that were leaving and run no longer.
    pub fn sweep(&mut self, running: &BTreeSet<Id>) {
        self.instances.retain(|id, one| !one.leaves || running.contains(id));
        self.calls.retain(|c| self.instances.contains_key(&c.caller));
    }

    /// Whether there is anything that needs a network.
    pub fn serves(&self) -> bool {
        self.gateway || !self.instances.is_empty()
    }

    fn outside(&self, instance: Id) -> &[Outside] {
        self.instances.get(&instance).map_or(&[], |i| &i.outside)
    }

    /// Whether the instance may reach this name on this port.
    fn names(&self, instance: Id, name: &Host, port: NonZeroU16) -> bool {
        self.outside(instance).iter().any(|o| o.port == port && matches!(&o.to, Reach::Name(n) if n == name))
    }

    /// The text of its hosts file: the workloads it calls, by the names it calls them.
    pub fn hosts(&self, instance: Id) -> String {
        let mut text = "127.0.0.1 localhost\n::1 localhost\n".to_owned();
        for c in self.calls.iter().filter(|c| c.caller == instance) {
            for callee in &c.at {
                let _ = writeln!(text, "{} {}", callee.address, c.name);
            }
        }
        text
    }

    /// The names each instance may look up. None: there is no instance.
    pub fn lookups(&self) -> Option<Vec<Lookups>> {
        let of = |(id, one): (&Id, &One)| {
            let names: BTreeSet<&Host> = one.outside.iter().filter_map(|o| if let Reach::Name(n) = &o.to { Some(n) } else { None }).collect();
            (!names.is_empty()).then(|| Lookups { instance: *id, address: one.address, names: names.into_iter().cloned().collect() })
        };
        (!self.instances.is_empty()).then(|| self.instances.iter().filter_map(of).collect())
    }

    /// Puts what is declared into the plan.
    pub fn plan(&self, plan: &mut NetPlan, servers: &[SocketAddr]) {
        for c in &self.calls {
            plan.calls.extend(c.at.iter().map(|to| Allowed { from: c.caller, to: to.address, ports: c.ports.clone() }));
        }
        for (id, one) in &self.instances {
            plan.outside.extend(one.outside.iter().map(|o| Out { from: *id, to: o.to.clone(), port: o.port }));
        }
        plan.programs = self.serves().then(|| Programs {
            gateway: EDGE,
            // Until it has a process of its own, whose user is `confined::RELAY`.
            relay: EDGE,
            routes: self.routes.iter().copied().collect(),
            resolver: RESOLVER,
            fetchers: fetcher(0)..=fetcher(u32::try_from(AT_ONCE).unwrap_or(1) - 1),
            servers: servers.to_vec(),
        });
    }
}

/// An address that a name was looked up as, for one instance.
#[derive(Clone, Serialize, Deserialize)]
struct Opened {
    instance: Id,
    name: Host,
    to: Ipv4Addr,
    port: NonZeroU16,
    /// By [`now`].
    until: Duration,
    /// Of the answer before the last.
    before: bool,
}

/// All that is open: of each name that an instance declares the last answer, and for a moment the one
/// before it, since a connection to that one may be on its way. So however often a resolver says that
/// a name has moved, what is kept does not grow.
#[derive(Default)]
pub struct Answers(Vec<Opened>);

/// What an answer changes.
pub struct Found {
    /// The addresses that the instance may be told.
    pub may: Vec<Ipv4Addr>,
    /// What is to be opened for them first, for `within`. Nothing, where all of it is open for as long
    /// already.
    pub new: Vec<(Ipv4Addr, NonZeroU16)>,
    pub within: Duration,
    /// What is then closed.
    pub gone: Vec<(Ipv4Addr, NonZeroU16)>,
}

/// The machine's clock that counts from its start.
fn now() -> Duration {
    let t = clock_gettime(ClockId::Monotonic);
    Duration::new(t.tv_sec.try_into().unwrap_or(0), t.tv_nsec.try_into().unwrap_or(0))
}

impl Answers {
    fn at(d: &Dirs) -> PathBuf {
        d.run.join("net/answers")
    }

    /// What the agent before this one had opened.
    pub fn load(d: &Dirs) -> Answers {
        let all: Vec<Opened> = fs::read(Answers::at(d)).ok().and_then(|t| serde_json::from_slice(&t).ok()).unwrap_or_default();
        // One of a clock that began anew would be open for too long.
        Answers(all.into_iter().filter(|o| o.until <= now() + LONGEST + AFTER).collect())
    }

    fn save(&self, d: &Dirs) -> io::Result<()> {
        let at = Answers::at(d);
        if self.0.is_empty() {
            return fs::remove_file(at).or_else(|e| if e.kind() == ErrorKind::NotFound { Ok(()) } else { Err(e) });
        }
        fs::create_dir_all(at.parent().unwrap_or(Path::new("/")))?;
        let new = at.with_extension("new");
        fs::write(&new, serde_json::to_vec(&self.0)?)?;
        fs::rename(new, at)
    }

    /// Drops what has run out and what is declared no longer.
    pub fn sweep(&mut self, reaches: &Reaches, d: &Dirs) -> io::Result<()> {
        let (now, before) = (now(), self.0.len());
        self.0.retain(|o| o.until > now && reaches.names(o.instance, &o.name, o.port));
        if self.0.len() == before { Ok(()) } else { self.save(d) }
    }

    /// Puts what is open into the plan, with the time each has left.
    pub fn plan(&self, plan: &mut NetPlan) {
        let now = now();
        let left = self.0.iter().filter_map(|o| Some((o, o.until.checked_sub(now)?)));
        plan.opened.extend(left.map(|(o, within)| ng_nodenet::Opened { from: o.instance, to: o.to, port: o.port, within }));
    }

    /// A name was just looked up as these addresses.
    pub fn looked_up(&self, reaches: &Reaches, instance: Id, name: &Host, addresses: &[Ipv4Addr], holds: Duration) -> Found {
        let addresses = &addresses[..addresses.len().min(ADDRESSES)];
        let within = holds.min(LONGEST) + AFTER;
        let (outside, until) = (reaches.outside(instance), now() + holds.min(LONGEST));
        let declared: Vec<(&Reach, NonZeroU16)> = outside.iter().map(|o| (&o.to, o.port)).collect();
        let ports: BTreeSet<NonZeroU16> = outside.iter().map(|o| o.port).filter(|p| reaches.names(instance, name, *p)).collect();
        let may: BTreeSet<(Ipv4Addr, NonZeroU16)> =
            addresses.iter().flat_map(|a| ports.iter().map(move |p| (*a, *p))).filter(|(a, p)| ng_nodenet::may_open(*a, *p, &declared)).collect();
        let is_open = |(a, p): &(Ipv4Addr, NonZeroU16)| self.0.iter().any(|o| (o.instance, o.to, o.port) == (instance, *a, *p) && o.name == *name && o.until >= until);
        let told: BTreeSet<Ipv4Addr> = may.iter().map(|(a, _)| *a).collect();
        let new: Vec<_> = may.into_iter().filter(|m| !is_open(m)).collect();
        // Another name's may be the same address.
        let stays = |to| new.contains(&to) || self.0.iter().any(|o| o.instance == instance && (o.to, o.port) == to && !(o.before && o.name == *name));
        let gone = self.0.iter().filter(|o| o.before && o.instance == instance && o.name == *name).map(|o| (o.to, o.port)).filter(|to| !stays(*to)).collect();
        Found { may: addresses.iter().filter(|a| told.contains(a)).copied().collect(), new, within, gone }
    }

    /// Notes what is open from now on.
    pub fn opened(&mut self, instance: Id, name: &Host, found: &Found, d: &Dirs) -> io::Result<()> {
        self.note(instance, name, found);
        self.save(d)
    }

    fn note(&mut self, instance: Id, name: &Host, found: &Found) {
        let now = now();
        let its = |o: &Opened| o.instance == instance && o.name == *name;
        self.0.retain(|o| o.until > now && !(its(o) && (o.before || found.new.contains(&(o.to, o.port)))));
        for o in self.0.iter_mut().filter(|o| its(o) && !found.may.contains(&o.to)) {
            (o.before, o.until) = (true, o.until.min(now + AFTER));
        }
        self.0.extend(found.new.iter().map(|(to, port)| Opened { instance, name: name.clone(), to: *to, port: *port, until: now + found.within, before: false }));
    }
}

/// The machine's name servers, from its `/etc/resolv.conf`.
pub fn servers() -> Vec<SocketAddr> {
    let text = fs::read_to_string("/etc/resolv.conf").unwrap_or_default();
    text.lines().filter_map(|l| server(l.strip_prefix("nameserver")?.trim())).take(3).collect()
}

/// One of them, which may be on a link: `fe80::1%eth0`.
fn server(text: &str) -> Option<SocketAddr> {
    let (address, link) = text.split_once('%').unwrap_or((text, ""));
    match address.parse().ok()? {
        IpAddr::V4(a) => Some(SocketAddr::from((a, 53))),
        IpAddr::V6(a) => {
            let index = fs::read_to_string(Path::new("/sys/class/net").join(link).join("ifindex")).ok();
            let index = index.and_then(|i| i.trim().parse().ok()).or_else(|| link.parse().ok()).unwrap_or(0);
            Some(SocketAddrV6::new(a, 53, 0, index).into())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Whoever takes the resolver can say what it likes of a name that is declared.
    #[test]
    fn a_name_that_moves_without_end_keeps_two_answers() {
        let (instance, name): (Id, Host) = (Id([1; 16]), "a.test".parse().expect("a name"));
        let port = NonZeroU16::new(443).expect("a port");
        let outside = vec![Outside { to: Reach::Name(name.clone()), port }];
        let reaches = Reaches { instances: BTreeMap::from([(instance, One { address: Ipv6Addr::LOCALHOST, outside, leaves: false })]), ..Reaches::default() };
        let mut answers = Answers::default();
        let mut say = |name: &Host, last: u8| {
            let all: Vec<Ipv4Addr> = (0..40).map(|n| Ipv4Addr::new(9, 9, last, n)).collect();
            let found = answers.looked_up(&reaches, instance, name, &all, LONGEST);
            answers.note(instance, name, &found);
            (answers.0.len(), found.may.len(), found.new.len(), found.gone.first().copied())
        };
        assert_eq!(say(&name, 0), (16, 16, 16, None));
        assert_eq!(say(&name, 0), (16, 16, 0, None));
        assert_eq!(say(&name, 1), (32, 16, 16, None));
        for n in 2..9 {
            assert_eq!(say(&name, n), (32, 16, 16, Some((Ipv4Addr::new(9, 9, n - 2, 0), port))));
        }
        assert_eq!(say(&"b.test".parse().expect("a name"), 9), (32, 0, 0, None));
    }
}
