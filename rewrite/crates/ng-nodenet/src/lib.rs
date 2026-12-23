//! A node's network: links, addresses and rules (ADR 0023). One blocking call that is safe to
//! repeat: the whole network as it should be, its rules in place in one nftables transaction before
//! anything they are for ([`rules`] has them).
//!
//! An execution has a network namespace `ng-EXECUTION` and a link into it, `ngv` and the last 12
//! digits of its identity. `runsc` takes the addresses inside over from the kernel when it starts, so
//! what is inside is made once, before anything runs there, and never touched again: the link gets
//! its name as the last step, and one that has the name is whole. A link of that name that the rules
//! do not know can do nothing, so a tool that ends half-way leaves nothing open.
//!
//! Two executions of one instance share its IPv6 address while a change is made. Each has a number,
//! which connection tracking keeps with every connection, and by which what belongs to a connection
//! goes to the execution that has it, whichever of the two receives what is new.
#![forbid(unsafe_code)]

mod connections;
mod forwarding;
mod rules;

pub use rules::{Watch, others_that_drop};

use ng_model::Id;
use ng_nodeproto::bounded::{Detail, Prefix};
use ng_nodeproto::v1::{ExecId, Fault, Reach, Reason, Tool};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::io::Errno;
use rustix::net::{AddressFamily, SocketFlags, SocketType, bind, connect, socket_with, sockopt};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{self, ErrorKind, Write};
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV6, TcpStream};
use std::num::NonZeroU16;
use std::ops::RangeInclusive;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

/// The node's whole network. What is on the machine under our names and not here is removed.
#[derive(Clone, Debug)]
pub struct NetPlan {
    pub address: Ipv6Addr,
    /// The cluster's addresses. Everything outside is not an instance.
    pub prefix: Prefix,
    pub executions: Vec<Attached>,
    /// What each instance may call in the cluster.
    pub calls: Vec<Allowed>,
    /// What each instance may reach outside the cluster.
    pub outside: Vec<Out>,
    /// What names were looked up as, for as long as each answer still holds.
    pub opened: Vec<Opened>,
    /// The agent holds port 53 of the node's address for its resolver. If not, whatever else of the
    /// machine listens there is as closed to instances as all of the node is.
    pub resolves: bool,
    /// The platform's own programs on this node. None: the node is to run nothing, and with the last
    /// execution all of the network goes.
    pub programs: Option<Programs>,
}

/// One instance may connect to another on these ports.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Allowed {
    pub from: Id,
    pub to: Ipv6Addr,
    pub ports: Vec<NonZeroU16>,
}

/// One instance may connect to a destination outside the cluster on this port. A name is reached
/// at the addresses that are [`Opened`] for it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Out {
    pub from: Id,
    pub to: Reach,
    pub port: NonZeroU16,
}

/// An address that a name was looked up as, open to the instance that asked until `within` has passed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Opened {
    pub from: Id,
    pub to: Ipv4Addr,
    pub port: NonZeroU16,
    pub within: Duration,
}

/// The programs of ours that hold no privilege, by their users, and where each may connect to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Programs {
    pub gateway: u32,
    /// It may be the gateway's.
    pub relay: u32,
    /// The instances' ports that the gateway's routes name.
    pub routes: Vec<(Ipv6Addr, NonZeroU16)>,
    pub resolver: u32,
    pub fetchers: RangeInclusive<u32>,
    /// The machine's name servers, for the resolver and the fetchers.
    pub servers: Vec<SocketAddr>,
}

/// An execution's place in the network: a namespace and a link of its own. While a change starts
/// the next execution of an instance, two are here with the instance's one address.
#[derive(Clone, Debug)]
pub struct Attached {
    pub exec: ExecId,
    pub instance: Id,
    pub tenant: Id,
    /// No other execution here has it. It is the same for as long as the execution is, since the
    /// connections that it marks outlive the agent.
    pub number: NonZeroU16,
    pub address: Ipv6Addr,
    /// Whether a new connection to the address comes here. True for one of those that share it.
    pub receives: bool,
    /// The ports on which its application listens on IPv4 alone. A connection to one goes to the
    /// gateway's program, which relays it to the execution's IPv4 address.
    pub relayed: Vec<NonZeroU16>,
}

/// What was put in place.
#[derive(Clone, Debug)]
pub struct NetState {
    /// Each execution's network namespace.
    pub netns: BTreeMap<ExecId, PathBuf>,
}

const NAMESPACES: &str = "/run/netns";
/// The seconds a tool has. `timeout` ends it then, also when the agent that started it is gone.
const TOOL_WITHIN: &str = "60";
/// How often [`apply`] tries, and how long it waits between.
const PASSES: u32 = 5;
const BETWEEN: std::time::Duration = std::time::Duration::from_millis(50);
const LINKS: &str = "/sys/class/net";
/// The link that holds the node's address. It is there while an instance is.
const NODE_LINK: &str = "nextgen0";
/// The node's end of every link, an instance's way out.
const GATEWAY: Ipv6Addr = Ipv6Addr::new(0xfe80, 0, 0, 0, 0, 0, 0, 1);
/// The node's own IPv4 pool, `198.18.128.0/17`: an address for each execution by its number, which
/// nobody outside the node sees. The range is set aside for measuring networks, so neither a home
/// nor the internet uses it, and it holds more than a node has user ranges.
const POOL: Ipv4Addr = Ipv4Addr::new(198, 18, 128, 0);
const POOL_LENGTH: u32 = 17;
/// Where the gateway's program takes the connections to relayed ports, at the node's cluster address.
/// It is one that nothing has by default and that no program is given by chance.
pub const RELAY: u16 = 1021;
/// The IPv4 way out of every link.
const GATEWAY4: Ipv4Addr = Ipv4Addr::new(198, 18, 255, 254);
/// The routing table of the execution with number 0, which there is not. Each has one of its own,
/// with one route, over its link. The kernel's tables have 32 bits, and people count from 1.
const TABLES: u32 = 0x6e67_0000;
/// Where our routing rules stand: before the main table's.
const RULE_AT: u32 = 7000;

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn namespace(exec: ExecId) -> String {
    format!("ng-{}", hex(&exec.0.0))
}

fn link(exec: ExecId) -> String {
    format!("ngv{}", hex(&exec.0.0[10..]))
}

/// The end of its identity, which is random.
fn own(exec: ExecId) -> [u8; 5] {
    let [.., a, b, c, d, e] = exec.0.0;
    [a, b, c, d, e]
}

fn failed(what: &str, e: &io::Error) -> Fault {
    Fault::internal(&format!("{what}: {e}"))
}

/// Gives a tool its orders on its standard input. Its output, which says nothing, is the lock.
fn run(tool: Tool, command: &mut Command, orders: &str, lock: &File) -> Result<(), Fault> {
    let go = |command: &mut Command| {
        let mut child = command.stdin(Stdio::piped()).stdout(lock.try_clone()?).stderr(Stdio::piped()).spawn()?;
        if let Some(mut to) = child.stdin.take() {
            // One that ends before it has read all says why.
            match to.write_all(orders.as_bytes()) {
                Err(e) if e.kind() != ErrorKind::BrokenPipe => return Err(e),
                Ok(()) | Err(_) => {}
            }
        }
        child.wait_with_output()
    };
    let out = go(command).map_err(|e| failed(&format!("{:?}", command.get_program()), &e))?;
    if out.status.success() {
        return Ok(());
    }
    let detail = Some(Detail::new(String::from_utf8_lossy(&out.stderr).trim()));
    Err(Fault { reason: Reason::Tool { tool, exit: out.status.code().unwrap_or(-1) }, detail })
}

/// A tool that cannot hang: one that does would hold up every change of the network.
fn tool(name: &str) -> Command {
    let mut command = Command::new("timeout");
    command.args(["-s", "KILL", TOOL_WITHIN, name]);
    command
}

/// What a tool lists.
fn shown(name: &str, args: &[&str]) -> Result<String, Fault> {
    let out = tool(name).args(args).output().map_err(|e| failed(name, &e))?;
    if !out.status.success() {
        return Err(Fault::internal(&format!("{name}: {}: {}", out.status, String::from_utf8_lossy(&out.stderr))));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// `ip`'s orders, one a line, here or inside a namespace.
fn ip(inside: Option<&str>, orders: &str, lock: &File) -> Result<(), Fault> {
    if orders.is_empty() {
        return Ok(());
    }
    let mut command = tool("ip");
    if let Some(namespace) = inside {
        command.args(["-n", namespace]);
    }
    run(Tool::Ip, command.args(["-batch", "-"]), orders, lock)
}

/// Has the marks of these numbers lead to the table of each, and no other mark.
fn route_by_mark(numbers: &BTreeSet<u16>, lock: &File) -> Result<(), Fault> {
    let text = shown("ip", &["-6", "rule", "show"])?;
    // `7000: from all fwmark 0x5 lookup 1852243973`: only ours name such a table.
    let ours = |line: &str| {
        let table: u32 = line.split_once(" lookup ")?.1.split_whitespace().next()?.parse().ok()?;
        u16::try_from(table.checked_sub(TABLES)?).ok()
    };
    let there: BTreeSet<u16> = text.lines().filter_map(ours).collect();
    let mut orders = String::new();
    for (what, number) in there.difference(numbers).map(|n| ("del", *n)).chain(numbers.difference(&there).map(|n| ("add", *n))) {
        orders += &format!("rule {what} fwmark {number} lookup {} priority {RULE_AT}\n", TABLES + u32::from(number));
    }
    if orders.is_empty() {
        return Ok(());
    }
    run(Tool::Ip, tool("ip").args(["-6", "-batch", "-"]), &orders, lock)
}

/// The names in a folder that begin with `prefix`. A folder that is not there holds none.
fn names(folder: &str, prefix: &str) -> Result<BTreeSet<String>, Fault> {
    let all = match fs::read_dir(folder) {
        Ok(all) => all,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(BTreeSet::new()),
        Err(e) => return Err(failed(folder, &e)),
    };
    let mut out = BTreeSet::new();
    for entry in all {
        let name = entry.map_err(|e| failed(folder, &e))?.file_name().to_string_lossy().into_owned();
        if name.starts_with(prefix) {
            out.insert(name);
        }
    }
    Ok(out)
}

/// An execution's address in the node's own pool.
pub fn address4(number: NonZeroU16) -> Ipv4Addr {
    Ipv4Addr::from_bits(POOL.to_bits() + u32::from(number.get()))
}

/// The address that gVisor makes for its link by itself, from the link's hardware address, which
/// [`make`] makes from the execution's identity.
fn link_local(exec: ExecId) -> Ipv6Addr {
    let [a, b, c, d, e] = own(exec);
    Ipv6Addr::from([0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, a, b, 0xff, 0xfe, c, d, e])
}

impl NetPlan {
    /// The executions that share their address with another now.
    fn sharing(&self) -> impl Iterator<Item = &Attached> {
        self.executions.iter().filter(|a| self.executions.iter().any(|b| b.exec != a.exec && b.address == a.address))
    }
}

/// Makes one execution's namespace and its link, which has its name when all of it is whole.
fn make(a: &Attached, prefix: Prefix, lock: &File) -> Result<(), Fault> {
    let (ns, link) = (namespace(a.exec), link(a.exec));
    let part = format!("ngp{}", &link[3..]);
    let [b, c, d, e, f] = own(a.exec);
    let hardware = format!("02:{b:02x}:{c:02x}:{d:02x}:{e:02x}:{f:02x}");
    connections::forget(a.number).map_err(|e| failed("the connections of the one before", &e))?;
    ip(None, &format!("netns add {ns}\nlink add {part} type veth peer name eth0 address {hardware} netns {ns}\n"), lock)?;
    // The IPv4 way out is there whether anything is declared or not: what is declared may change
    // while it runs, and the rules judge it.
    let inside = format!(
        "link set lo up\n\
         link set eth0 up\n\
         addr add {address}/128 dev eth0 nodad\n\
         route add {GATEWAY}/128 dev eth0\n\
         route add {prefix} via {GATEWAY} dev eth0\n\
         addr add {address4}/32 dev eth0\n\
         route add {GATEWAY4}/32 dev eth0 scope link\n\
         route add default via {GATEWAY4} dev eth0\n",
        address = a.address,
        address4 = address4(a.number),
    );
    ip(Some(&ns), &inside, lock)?;
    // The node tells an instance no address of its own but this link's.
    fs::write(format!("/proc/sys/net/ipv4/conf/{part}/arp_ignore"), "1").map_err(|e| failed("a link's setting", &e))?;
    ip(None, &format!("addr add {GATEWAY}/64 dev {part} nodad\naddr add {GATEWAY4}/32 dev {part}\nlink set {part} name {link}\n"), lock)
}

/// Makes the node's network what is wanted. `keep`: a folder that is gone after a restart of the
/// machine. `lock` is the agent's, which every tool holds as long as it runs: an agent that starts
/// waits for it, so no tool of one before puts an older plan in place after this one, or takes away
/// the rules.
pub fn apply(want: &NetPlan, keep: &Path, lock: &File) -> Result<NetState, Fault> {
    // What a pass has listed can go beneath it: the kernel takes away the link of a namespace some
    // time after the namespace, and a tool may run that holds no lock. Each pass begins with what
    // is there, so it looks again.
    for n in 1..PASSES {
        match pass(want, n > 1, keep, lock) {
            Err(Fault { reason: Reason::Tool { .. }, .. }) => std::thread::sleep(BETWEEN),
            done => return done,
        }
    }
    pass(want, true, keep, lock)
}

/// `fresh`: the table is made from nothing.
fn pass(want: &NetPlan, fresh: bool, keep: &Path, lock: &File) -> Result<NetState, Fault> {
    let links = names(LINKS, "ngv")?;
    let spaces = names(NAMESPACES, "ng-")?;
    let forwarding = |e| failed("the machine's forwarding", &e);
    // Whole ones that are wanted stay as they are.
    let stays = |a: &&Attached| links.contains(&link(a.exec)) && spaces.contains(&namespace(a.exec));
    let kept: BTreeSet<ExecId> = want.executions.iter().filter(stays).map(|a| a.exec).collect();
    let mut orders = String::new();
    for l in links.iter().chain(&names(LINKS, "ngp")?) {
        if !kept.iter().any(|e| link(*e) == *l) {
            orders += &format!("link del {l}\n");
        }
    }
    for s in &spaces {
        if !kept.iter().any(|e| namespace(*e) == *s) {
            orders += &format!("netns del {s}\n");
        }
    }
    let has_address = Path::new(LINKS).join(NODE_LINK).exists();
    if want.executions.is_empty() && want.programs.is_none() {
        if has_address {
            orders += &format!("link del {NODE_LINK}\n");
        }
        ip(None, &orders, lock)?;
        route_by_mark(&BTreeSet::new(), lock)?;
        forwarding::undo(keep).map_err(forwarding)?;
        rules::load(rules::NONE, lock)?;
        return Ok(NetState { netns: BTreeMap::new() });
    }

    // The rules before the first link they are for, and before the machine forwards.
    let guard = forwarding::begin(want, keep).map_err(forwarding)?;
    rules::load(&rules::text(want, guard, fresh), lock)?;
    forwarding::turn_on(guard, keep).map_err(forwarding)?;
    if !has_address {
        orders += &format!("link add {NODE_LINK} type dummy\n");
    }
    // What is sent to an address of the cluster that no link here has comes to this link, where the
    // rules refuse it, and does not leave by the machine's own.
    orders += &format!(
        "link set {NODE_LINK} up\naddr replace {}/128 dev {NODE_LINK} nodad\nroute replace {} dev {NODE_LINK} metric 4096\n",
        want.address, want.prefix
    );
    ip(None, &orders, lock)?;
    let mut orders = String::new();
    for a in &want.executions {
        if !kept.contains(&a.exec) {
            make(a, want.prefix, lock)?;
        }
        let (link, table) = (link(a.exec), TABLES + u32::from(a.number.get()));
        // From the node's address: the instance has no way back to another.
        let (to, from) = (format!("{}/128 dev {link}", a.address), format!("src {}", want.address));
        orders += &format!("link set {link} up\nroute replace {}/32 dev {link} src {GATEWAY4}\n", address4(a.number));
        // For what is bound to this link, and for what is marked as belonging to this execution.
        orders += &format!("route replace {to} {from} metric {}\nroute replace {to} {from} table {table}\n", 2000 + u32::from(a.number.get()));
        if a.receives {
            orders += &format!("route replace {to} {from}\n");
        }
    }
    ip(None, &orders, lock)?;
    route_by_mark(&want.sharing().map(|a| a.number.get()).collect(), lock)?;
    let netns = want.executions.iter().map(|a| (a.exec, Path::new(NAMESPACES).join(namespace(a.exec)))).collect();
    Ok(NetState { netns })
}

/// Lets an instance's executions connect to an address that a name it declares was just looked up as,
/// takes from them what was opened for an older answer, and moves no other rule. What was opened
/// belongs in the next [`NetPlan`], with the time it has left.
pub fn open(executions: &[ExecId], to: &[(Ipv4Addr, NonZeroU16)], within: Duration, gone: &[(Ipv4Addr, NonZeroU16)], lock: &File) -> Result<(), Fault> {
    rules::open(executions, to, within, gone, lock)
}

/// Whether an instance may be told that a name is at this address: one on the internet, or one that it
/// declares by its prefix on the same port. Whoever answers for a name could otherwise send an instance
/// to any machine of the home.
pub fn may_open(address: Ipv4Addr, port: NonZeroU16, declared: &[(&Reach, NonZeroU16)]) -> bool {
    rules::is_public(address) || (!rules::is_never(address) && declared.iter().any(|(to, p)| *p == port && rules::holds(to, address)))
}

/// Whether an execution accepts a connection at this address, its instance's. It is asked over its own
/// link, so that of two that share the address each is asked by itself, whichever receives.
pub fn answers(exec: ExecId, address: Ipv6Addr, port: NonZeroU16, within: Duration) -> bool {
    let connects = || {
        let index = fs::read_to_string(Path::new(LINKS).join(link(exec)).join("ifindex"))?;
        let index = index.trim().parse().map_err(io::Error::other)?;
        let socket = socket_with(AddressFamily::INET6, SocketType::STREAM, SocketFlags::CLOEXEC | SocketFlags::NONBLOCK, None)?;
        // An address of the link itself binds it to the link.
        bind(&socket, &SocketAddrV6::new(GATEWAY, 0, 0, index))?;
        match connect(&socket, &SocketAddrV6::new(address, port.get(), 0, 0)) {
            Ok(()) => return Ok(()),
            Err(Errno::INPROGRESS) => {}
            Err(e) => return Err(e.into()),
        }
        let within = Timespec { tv_sec: within.as_secs().cast_signed(), tv_nsec: within.subsec_nanos().into() };
        if poll(&mut [PollFd::new(&socket, PollFlags::OUT)], Some(&within))? == 0 {
            return Err(ErrorKind::TimedOut.into());
        }
        sockopt::socket_error(&socket)?.map_err(io::Error::from)
    };
    connects().is_ok()
}

/// Whether an execution accepts a connection at its address in the node's IPv4 pool.
pub fn answers_ipv4(number: NonZeroU16, port: NonZeroU16, within: Duration) -> bool {
    TcpStream::connect_timeout(&SocketAddr::from((address4(number), port.get())), within).is_ok()
}
