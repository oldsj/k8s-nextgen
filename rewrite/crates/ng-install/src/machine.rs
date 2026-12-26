//! What a machine must have before anything is changed on it. Everything is asked, and every answer
//! that is no is given at once.

use crate::bundle::{self, Bundle};
use crate::files::{self, AGENT, CLUSTER, COMMAND, FIRST, GROUP, IDENTITY, NODE, OF_NODE, OF_SERVER, PROGRAMS, RAISE, ROOT_KEY, STATE, STORE, USER, VALUES, run, setting};
use crate::{CREDENTIAL, Install, Missing, Said, group};
use ng_apitypes::Credential;
use ng_nodeproto::v1::Join;
use serde_json::Value as Json;
use std::fs;
use std::io::ErrorKind;
use std::net::{IpAddr, TcpListener, TcpStream, ToSocketAddrs, UdpSocket};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// The API and the nodes; the gateway, and its redirect.
pub const API: u16 = 7643;
const GATEWAY: [u16; 2] = [443, 80];
/// What must be free on the disk of our folders: the programs, a store and the first images.
const ROOM: u64 = 2 << 30;
/// 1 December 2026. No machine that has this release is older.
const RELEASED: Duration = Duration::from_secs(1_796_083_200);
/// The programs of the system that ours start, each with the package it is in on Ubuntu.
const TOOLS: [(&str, &str); 3] = [("nft", "nftables"), ("vgcreate", "lvm2"), ("mkfs.ext4", "e2fsprogs")];

struct Look<'a> {
    missing: Vec<Missing>,
    say: &'a mut dyn FnMut(Said),
}

impl Look<'_> {
    /// `has` is what the machine has, or what it has not and what to do about it.
    fn at(&mut self, has: Result<String, (String, String)>) {
        match has {
            Ok(what) => (self.say)(Said::Met(what)),
            Err((what, fix)) => self.missing.push(Missing { what, fix }),
        }
    }
}

type Met = Result<String, (String, String)>;

fn no(what: impl Into<String>, fix: impl Into<String>) -> Met {
    Err((what.into(), fix.into()))
}

/// The name of an object of the store, which a cluster, a person and a node have too.
fn is_name(s: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-';
    (1..=63).contains(&s.len()) && s.bytes().all(plain) && !s.starts_with('-') && !s.ends_with('-')
}

/// What the machine already is to a cluster, by its node's own file.
pub struct Joined {
    pub node: String,
    /// The node was removed, and its volumes may be here still.
    pub removed: bool,
    authority: Json,
    /// Its network, which is on each of its volumes. None: no control plane has taken it yet.
    pub network: Option<String>,
}

impl Joined {
    /// The control plane has taken it, and this machine has not heard that it was removed.
    pub fn is_node(&self) -> bool {
        !self.removed && self.network.is_some()
    }

    /// A join file was read here, and no control plane has taken it yet: the next one replaces it.
    fn waits(&self) -> bool {
        !self.removed && self.network.is_none()
    }
}

pub fn joined() -> Option<Joined> {
    let file: Json = serde_json::from_slice(&fs::read(files::IDENTITY).ok()?).ok()?;
    let network = file["network"]["prefix"].as_str().map(str::to_owned).filter(|_| file["token"].is_null());
    Some(Joined { node: file["node"].as_str()?.to_owned(), removed: file["key"].is_null(), authority: file["authority"].clone(), network })
}

/// Whether the agent that runs now has a session: the control plane has this machine as its node, and
/// not only had it once. The file of an agent that was killed names a process that is gone.
pub fn in_session() -> bool {
    let Ok(agent) = fs::canonicalize(Path::new(OF_NODE).join("ng-agent")) else { return false };
    fs::read_to_string(files::SESSION).is_ok_and(|pid| fs::read_link(format!("/proc/{}/exe", pid.trim())).is_ok_and(|exe| exe == agent))
}

/// Whether nothing is there, or a folder with nothing in it.
pub fn is_empty(path: &str) -> bool {
    fs::read_dir(path).map_or_else(|_| !Path::new(path).exists(), |mut f| f.next().is_none())
}

fn system() -> Met {
    let release = Path::new("/etc/os-release");
    let of = |name: &str| setting("/etc/os-release", name).unwrap_or_default().trim_matches('"').to_owned();
    if !release.exists() || of("ID") != "ubuntu" || of("VERSION_ID") != "24.04" {
        return no(format!("the system is {}, and this release runs on Ubuntu 24.04", of("PRETTY_NAME")), "use a machine with Ubuntu 24.04");
    }
    if !Path::new("/run/systemd/system").exists() {
        return no("systemd does not run this machine", "use a machine, or a virtual one, and no container");
    }
    Ok(of("PRETTY_NAME"))
}

fn kernel() -> Met {
    let version = fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
    let mut parts = version.trim().split(['.', '-']).map(|p| p.parse::<u32>().unwrap_or(0));
    if (parts.next(), parts.next()) < (Some(6), Some(8)) {
        return no(format!("the kernel is {}, and 6.8 is the oldest that will do", version.trim()), "apt-get install linux-generic, and restart the machine");
    }
    let controllers = fs::read_to_string("/sys/fs/cgroup/cgroup.controllers").unwrap_or_default();
    if let Some(gone) = ["cpu", "memory", "pids"].iter().find(|c| !controllers.split_whitespace().any(|has| has == **c)) {
        return no(format!("the kernel gives no limits on {gone} by cgroup v2"), "start the kernel with none of its cgroup options changed");
    }
    Ok(format!("kernel {}", version.trim()))
}

fn packages() -> Met {
    let there = |tool: &str| ["/usr/sbin", "/usr/bin", "/sbin", "/bin"].iter().any(|f| Path::new(f).join(tool).exists());
    let (has, gone): (Vec<_>, Vec<_>) = TOOLS.iter().partition(|(tool, _)| there(tool));
    let names = |of: &[&(&str, &str)]| of.iter().map(|(_, package)| *package).collect::<Vec<_>>().join(" ");
    if gone.is_empty() { Ok(format!("packages: {}", names(&has))) } else { no(format!("packages: {}", names(&gone)), format!("apt-get install --yes {}", names(&gone))) }
}

/// The disk that a folder is on, or will be, and how much of it is free.
fn disk(folder: &Path) -> (&Path, u64) {
    let there = folder.ancestors().find(|f| f.exists()).unwrap_or(Path::new("/"));
    (there, rustix::fs::statvfs(there).map_or(0, |s| s.f_bavail * s.f_frsize))
}

pub fn free(folder: &Path) -> u64 {
    disk(folder).1
}

fn room() -> Met {
    for folder in [STATE, PROGRAMS] {
        let (there, free) = disk(Path::new(folder));
        // The programs are there, and so is some of the rest.
        if free < ROOM && is_empty(PROGRAMS) {
            return no(format!("{folder} would have {} MiB free, and {} are needed", free >> 20, ROOM >> 20), format!("free room on the disk of {}", there.display()));
        }
    }
    Ok("room on the disk".to_owned())
}

fn clock() -> Met {
    if SystemTime::UNIX_EPOCH.elapsed().unwrap_or_default() < RELEASED {
        return no("the clock is before this release was made: certificates and join files would not hold", "timedatectl set-ntp true, or timedatectl set-time 'YYYY-MM-DD HH:MM:SS'");
    }
    Ok("the clock".to_owned())
}

/// The program that holds a port at our address, or at all of the machine's, unless it is ours.
fn port(address: IpAddr, port: u16) -> Met {
    // Whoever is not root may not try some, and is told of that once.
    if !TcpListener::bind((address, port)).is_err_and(|e| e.kind() == ErrorKind::AddrInUse) {
        return Ok(format!("port {port}"));
    }
    let all = run("ss", &["-Hltnp", &format!("sport = :{port}")]).unwrap_or_default();
    let who = at(&all, address);
    let pids = who.split("pid=").skip(1).filter_map(|p| p.split([',', ')']).next());
    if pids.filter_map(|p| fs::read_link(format!("/proc/{p}/exe")).ok()).any(|exe| exe.starts_with(PROGRAMS)) {
        return Ok(format!("port {port}, which is ours already"));
    }
    let who = who.split("((").nth(1).and_then(|w| w.split('"').nth(1)).unwrap_or("another program");
    no(format!("port {port} of {address} is taken by {who}"), format!("stop it, or have it listen on another port or address (`ss -ltnp 'sport = :{port}'` shows it)"))
}

/// Of the lines of `ss` about one port, those of whoever listens at this address or at all of them:
/// another program may have the port at an address that is not ours.
fn at(lines: &str, address: IpAddr) -> String {
    let ours = |line: &&str| {
        let local = line.split_whitespace().nth(3).and_then(|l| l.rsplit_once(':')).map_or("", |(host, _)| host);
        let host = local.split('%').next().unwrap_or_default().trim_matches(['[', ']']);
        let all = |a: IpAddr| a.is_unspecified() && a.is_ipv4() == address.is_ipv4();
        // One that listens at all addresses of both families is `*`.
        host == "*" || host.parse::<IpAddr>().is_ok_and(|a| a.to_canonical() == address || all(a))
    };
    lines.lines().filter(ours).collect::<Vec<_>>().join("\n")
}

/// The address that the machine's own traffic leaves by.
fn own_address() -> Option<IpAddr> {
    let from = |any: &str, far: &str| UdpSocket::bind(any).and_then(|s| s.connect(far).and_then(|()| s.local_addr())).ok();
    // Of networks for examples: nothing is sent.
    let found = from("0.0.0.0:0", "192.0.2.1:9").or_else(|| from("[::]:0", "[2001:db8::1]:9"))?;
    Some(found.ip()).filter(|a| !a.is_loopback() && !a.is_unspecified())
}

fn address(asked: Option<IpAddr>, kept: Option<IpAddr>) -> Result<IpAddr, (String, String)> {
    match (asked, kept) {
        (Some(a), Some(k)) if a != k => Err((format!("this machine's cluster listens on {k}, and {a} was given"), format!("leave the address out, or give {k}"))),
        (Some(a), _) | (None, Some(a)) => {
            let can = !a.is_loopback() && !a.is_unspecified() && !a.is_multicast() && UdpSocket::bind((a, 0)).is_ok();
            let fix = if kept.is_some() { "give the machine that address again: its cluster was made with it" } else { "give one that `ip address` shows" };
            if can { Ok(a) } else { Err((format!("{a} is no address of this machine that others reach"), fix.to_owned())) }
        }
        (None, None) => own_address().ok_or_else(|| ("the machine has no address: there is no route out of it".to_owned(), "connect it to its network, or give the address that others reach it by".to_owned())),
    }
}

/// The unpacked bundle, whole, and signed where it must be. None: nothing of it is to be started.
fn bundle(look: &mut Look<'_>, folder: &Path, unsigned: bool) -> Option<Bundle> {
    let bundle = Bundle::open(folder).and_then(|b| b.taken(unsigned).map(|how| (b, how))).map_err(|wrong| look.missing.extend(wrong)).ok();
    bundle.map(|(bundle, how)| {
        look.at(Ok(how));
        bundle
    })
}

/// Whether what is here of a bundle can be gone on with.
fn installed(new: &Bundle) -> Met {
    let is = new.is.bundle;
    if Path::new(RAISE).exists() {
        return no("a raise of this machine is open", "`nextgen raise --go-on` ends it, and `nextgen raise --back` leads back while that can be");
    }
    if let Some(there) = [OF_SERVER, OF_NODE].into_iter().filter_map(bundle::of).map(|b| b.bundle).find(|there| *there != is) {
        return no(format!("bundle {there} is installed here, and this is {is}"), "`nextgen raise FOLDER` takes a machine to a newer bundle");
    }
    if new.has_another_here() {
        return no(format!("another bundle with the number {is} is installed here"), "give a bundle that you build the next number, and `nextgen raise FOLDER` takes this machine to it");
    }
    // A purge that was cut off has left the program itself there, in place of the link.
    if fs::symlink_metadata(COMMAND).is_ok_and(|m| !m.is_symlink()) && !new.has(COMMAND) {
        return no(format!("{COMMAND} is there, and no install of this release put it there"), "move it away");
    }
    Ok("no other bundle".to_owned())
}

/// What every machine must have, a node of a cluster that is elsewhere too.
fn every(look: &mut Look<'_>, bundle: Option<&Bundle>) {
    let root = rustix::process::geteuid().is_root();
    look.at(if root { Ok("root".to_owned()) } else { no("this was not started by root", "run it again with sudo") });
    for has in [system(), kernel(), packages(), room(), clock()] {
        look.at(has);
    }
    if group::is_clearing() {
        look.at(no("a purge was cut off here after it began to remove the volumes", "`nextgen remove --purge NAME` goes on from there"));
    }
    if let Some(bundle) = bundle {
        look.at(installed(bundle));
    }
}

/// What an install goes on with.
pub struct Machine {
    pub node: String,
    pub address: IpAddr,
}

/// Whether what is here of a store and its keys can be gone on with.
fn kept(cluster: &str) -> Met {
    let has = |path: &str| Path::new(path).exists();
    let store = !is_empty(STORE) || !is_empty(VALUES);
    if let Some(name) = setting(CLUSTER, "NEXTGEN_CLUSTER") {
        if name != cluster {
            return no(format!("this machine has the cluster {name}, and {cluster} was given"), format!("give {name}, or take it off with `nextgen remove --purge`, which deletes all it holds"));
        }
        if store && !has(ROOT_KEY) {
            return no(format!("{STORE} holds the store of {name}, and its root key, {ROOT_KEY}, is gone"), "put the key back: without it no secret of that store can be read");
        }
        if has(FIRST) && is_empty(STORE) {
            let fix = format!("mount that disk. If the store is lost, `nextgen remove --purge {name}` takes off what is left of the cluster");
            return no(format!("{name} has had its first changeset, by {FIRST}, and {STORE} is empty: the disk of the store is not mounted"), fix);
        }
    } else if let Some(left) = [(store, STORE), (has(ROOT_KEY), ROOT_KEY), (has(CREDENTIAL), CREDENTIAL)].into_iter().find_map(|(is, what)| is.then_some(what)) {
        return no(format!("{left} is there, and {CLUSTER}, which says whose it is, is gone"), format!("put {CLUSTER} back, or move {left} away if nobody needs it"));
    } else if let Some(j) = joined() {
        return no(format!("this machine is {}, a node of another cluster", j.node), "take it off with `nextgen remove --purge`, or use another machine");
    } else if files::user().map_or_else(files::has_group, |(uid, _)| uid < 1000) {
        // A person's, with a number of 1000 or more, is refused by itself, file or no file.
        let fix = format!("give it another name (`usermod --login NAME {USER}`, `groupmod --new-name NAME {USER}`), or `userdel {USER}` if nobody needs it");
        return no(format!("there is an account {USER}, and {CLUSTER}, which an install writes before it makes its own, is not there"), fix);
    }
    if rustix::process::geteuid().is_root() {
        // None: this cluster has no key yet, and so no credential and no node.
        let pin = match has(ROOT_KEY).then(crate::pin).transpose() {
            Ok(pin) => pin,
            Err(e) => return no(format!("{e}: it is no root key"), "put back the one that this cluster was made with"),
        };
        let pin = Vec::from_iter(pin);
        // The first changeset and the node go to the cluster that this file names.
        let ours = |text: Vec<u8>| serde_json::from_slice::<Credential>(&text).is_ok_and(|c| c.authority == pin);
        if has(CREDENTIAL) && !fs::read(CREDENTIAL).is_ok_and(ours) {
            return no(format!("{CREDENTIAL} is not of the cluster {cluster}"), "move it away: an install without it makes another");
        }
        if let Some(j) = joined().filter(|j| !j.waits() && j.authority != serde_json::json!(pin)) {
            return no(format!("{IDENTITY} is that of {}, a node of another cluster", j.node), "put this cluster's own back, or move it away if nobody needs it, and the volumes of that cluster with it");
        }
    }
    Ok(if store { format!("the store of {cluster}, which stays as it is") } else { "no store of another cluster".to_owned() })
}

/// The disk for volumes, in the words of `ng-agent volume-group`, which changes nothing here.
fn volumes(on: &str, agent: &Path) -> Met {
    let agent = agent.display().to_string();
    let said = run(&agent, &["volume-group", "--state", NODE, "--group", GROUP, "--on", on, "--look"]);
    // Its own words, without how it was called. An install has no flag that reads a disk whole.
    let whole = format!("`{agent} volume-group --state {NODE} --group {GROUP} --on {on} --look --read-whole`");
    let words = |s: &str| s.rsplit("ng-agent: ").next().and_then(|s| s.split("\nusage: ").next()).unwrap_or_default().replace("--read-whole", &whole);
    said.map_or_else(|why| no(format!("volumes: {}", words(&why)), "name an empty disk, or `file:SIZE` for a file on this one"), |s| Ok(format!("volumes: {}", words(&s))))
}

pub fn for_cluster(ask: &Install, say: &mut dyn FnMut(Said)) -> Result<(Bundle, Machine), Vec<Missing>> {
    let mut look = Look { missing: Vec::new(), say };
    let bundle = bundle(&mut look, &ask.bundle, ask.unsigned);
    every(&mut look, bundle.as_ref());
    for (what, name) in [("cluster", &ask.cluster), ("person", &ask.person)] {
        if !is_name(name) {
            look.at(no(format!("{name:?} is no name for a {what}"), "a name is 1 to 63 lowercase letters, digits and hyphens, with no hyphen at either end"));
        }
    }
    if files::user().is_some_and(|(uid, _)| uid >= 1000) {
        look.at(no(format!("the user {USER} is a person's account, and the control plane runs as a user of that name"), "rename that account"));
    }
    look.at(kept(&ask.cluster));
    let host = fs::read_to_string("/proc/sys/kernel/hostname").unwrap_or_default();
    let host = host.split('.').next().unwrap_or_default().trim().to_lowercase();
    let node = setting(CLUSTER, "NEXTGEN_NODE").unwrap_or(host);
    if !is_name(&node) {
        look.at(no(format!("the machine's name, {node:?}, is no name for a node"), "hostnamectl set-hostname NAME, with lowercase letters, digits and hyphens"));
    }
    let at = address(ask.address, setting(CLUSTER, "NEXTGEN_ADDRESS").and_then(|a| a.parse().ok()));
    look.at(at.clone().map(|a| format!("address {a}")));
    if let Ok(a) = &at {
        for p in [API].into_iter().chain(GATEWAY) {
            look.at(port(*a, p));
        }
    }
    // Nothing of a bundle that is not whole, or not known, is started.
    if let (Some(on), true) = (&ask.volumes, bundle.is_some()) {
        look.at(volumes(on, &ask.bundle.join("ng-agent")));
    }
    match (bundle, at) {
        (Some(bundle), Ok(address)) if look.missing.is_empty() => Ok((bundle, Machine { node, address })),
        _ => Err(look.missing),
    }
}

/// The bundle and the join file's own bytes.
pub fn for_node(folder: Option<PathBuf>, file: &Path, unsigned: bool, say: &mut dyn FnMut(Said)) -> Result<(Bundle, Vec<u8>), Vec<Missing>> {
    let mut look = Look { missing: Vec::new(), say };
    let bundle = bundle(&mut look, &folder.unwrap_or_default(), unsigned);
    every(&mut look, bundle.as_ref());
    let bytes = fs::read(file).map_err(|e| e.to_string());
    let join = bytes.and_then(|b| serde_json::from_slice::<Join>(b.trim_ascii()).map_err(|_| "it is no join file".to_owned()).map(|j| (j, b)));
    let read = match join {
        Err(why) => {
            look.at(no(format!("{}: {why}", file.display()), "`nextgen node add NAME` on the cluster writes one"));
            None
        }
        Ok((join, bytes)) => {
            let here = setting(CLUSTER, "NEXTGEN_CLUSTER").map(|name| format!("this machine has the control plane of {name}"));
            let ours = |j: &Joined| Some(&j.authority) == serde_json::to_value(&join.authority).ok().as_ref();
            let node = joined().filter(|j| !j.waits()).and_then(|j| match j.removed {
                false if !ours(&j) || j.node != join.node.as_str() => Some(format!("this machine is a node already, {}", j.node)),
                true if !ours(&j) => Some(format!("this machine was {}, a node of another cluster, whose volumes may be here still", j.node)),
                _ => None,
            });
            if let Some(what) = here.or(node) {
                look.at(no(what, "take it off with `nextgen remove --purge`, or use another machine"));
            }
            let reached = join.server.to_socket_addrs().ok().into_iter().flatten().any(|a| TcpStream::connect_timeout(&a, Duration::from_secs(5)).is_ok());
            let away = || no(format!("nothing answers at {}, the control plane", join.server), "see that it runs, and that this machine may reach it there");
            look.at(if reached { Ok(format!("the control plane at {}", join.server)) } else { away() });
            Some(bytes)
        }
    };
    match (bundle, read) {
        (Some(bundle), Some(bytes)) if look.missing.is_empty() => Ok((bundle, bytes)),
        _ => Err(look.missing),
    }
}

/// The volume group that this node was told to keep volumes in.
pub fn group() -> Option<String> {
    let words = setting(AGENT, "NEXTGEN_VOLUMES")?;
    words.strip_prefix("--group ").map(|name| name.trim().to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_port_is_held_by_whoever_listens_at_our_address() {
        let ss = "LISTEN 0 5 127.0.0.2:443 0.0.0.0:* users:((\"theirs\",pid=1,fd=3))\n\
                  LISTEN 0 5 127.0.0.53%lo:443 0.0.0.0:* users:((\"theirs\",pid=2,fd=3))\n\
                  LISTEN 0 5 [::]:443 [::]:* users:((\"theirs\",pid=3,fd=3))\n\
                  LISTEN 0 5 192.0.2.1:443 0.0.0.0:* users:((\"one\",pid=4,fd=3))\n\
                  LISTEN 0 5 0.0.0.0:443 0.0.0.0:* users:((\"two\",pid=5,fd=3))\n\
                  LISTEN 0 5 *:443 *:* users:((\"three\",pid=6,fd=3))";
        let named = |address: &str| at(ss, address.parse().expect("an address")).lines().filter_map(|l| l.split('"').nth(1).map(str::to_owned)).collect::<Vec<_>>();
        assert_eq!(named("192.0.2.1"), ["one", "two", "three"]);
        assert_eq!(named("2001:db8::1"), ["theirs", "three"]);
    }
}
