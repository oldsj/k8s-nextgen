//! A node's network: links, addresses and rules (ADR 0023). One blocking call that is safe to
//! repeat: the whole network as it should be, put in place in one nftables transaction.
//!
//! An execution has a network namespace `ng-EXECUTION` and a link into it, `ngv` and the last 12
//! digits of its identity. `runsc` takes the address inside over from the kernel when it starts, so
//! what is inside is made once, before anything runs there, and never touched again: the link gets
//! its name as the last step, and one that has the name is whole.
//!
//! B1's rules, the same for every instance: the node reaches it, and it reaches nothing, neither the
//! node nor another instance nor what is outside. Calls and destinations are B6's.
#![forbid(unsafe_code)]

use ng_model::Id;
use ng_nodeproto::bounded::{Detail, Prefix};
use ng_nodeproto::v1::{ExecId, Fault, Reach, Reason, Tool};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{self, ErrorKind, Write};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::num::NonZeroU16;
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
    /// What each instance may call in the cluster. Declared, and no rule is made of it yet.
    pub calls: Vec<Allowed>,
    /// What each instance may reach outside the cluster. As `calls`.
    pub outside: Vec<Out>,
}

/// One instance may connect to another on these ports.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Allowed {
    pub from: Id,
    pub to: Ipv6Addr,
    pub ports: Vec<NonZeroU16>,
}

/// One instance may connect to a destination outside the cluster on this port.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Out {
    pub from: Id,
    pub to: Reach,
    pub port: NonZeroU16,
}

/// Lets an instance connect to the addresses that a name it declares was just looked up as, until
/// `within` has passed. No other rule moves. Declared, not built.
pub fn open(_from: Id, _to: &[Ipv4Addr], _port: NonZeroU16, _within: Duration) -> Result<(), Fault> {
    Err(Fault::not_built())
}

/// An execution's place in the network: a namespace and a link of its own. While a change starts
/// the next execution of an instance, two are here with the instance's one address.
#[derive(Clone, Debug)]
pub struct Attached {
    pub exec: ExecId,
    pub instance: Id,
    pub address: Ipv6Addr,
    /// Whether what is sent to the address comes here. True for one of those that share it. That
    /// holds for answers too: one that does not receive can reach nothing itself, so once instances
    /// may call (B6), an answer has to go back over the link its question came from.
    pub receives: bool,
}

/// Where the node reaches one execution and no other of its instance, whether it receives or not:
/// the address on its own link, and that link's number. gVisor makes that address from the link's
/// hardware address, which [`apply`] makes from the execution's identity. An application that
/// listens on one address of its own does not answer there.
pub fn apart(exec: ExecId) -> io::Result<(Ipv6Addr, u32)> {
    let index = fs::read_to_string(Path::new(LINKS).join(link(exec)).join("ifindex"))?;
    let index = index.trim().parse().map_err(io::Error::other)?;
    let [a, b, c, d, e] = own(exec);
    Ok((Ipv6Addr::from([0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, a, b, 0xff, 0xfe, c, d, e]), index))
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
const GATEWAY: &str = "fe80::1";

const RULES: &str = r#"
table inet nextgen
delete table inet nextgen
table inet nextgen {
    chain input {
        type filter hook input priority filter; policy accept;
        iifname "ngv*" ct state established,related accept
        iifname "ngv*" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
        iifname "ngv*" drop
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "ngv*" drop
        oifname "ngv*" drop
    }
}
"#;
const NO_RULES: &str = "table inet nextgen\ndelete table inet nextgen\n";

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

/// Makes one execution's namespace and its link, which has its name when all of it is whole.
fn make(a: &Attached, prefix: Prefix, lock: &File) -> Result<(), Fault> {
    let (ns, link) = (namespace(a.exec), link(a.exec));
    let part = format!("ngp{}", &link[3..]);
    let [b, c, d, e, f] = own(a.exec);
    let hardware = format!("02:{b:02x}:{c:02x}:{d:02x}:{e:02x}:{f:02x}");
    ip(None, &format!("netns add {ns}\nlink add {part} type veth peer name eth0 address {hardware} netns {ns}\n"), lock)?;
    let inside = format!(
        "link set lo up\n\
         link set eth0 up\n\
         addr add {address}/128 dev eth0 nodad\n\
         route add {GATEWAY}/128 dev eth0\n\
         route add {prefix} via {GATEWAY} dev eth0\n",
        address = a.address,
    );
    ip(Some(&ns), &inside, lock)?;
    ip(None, &format!("addr add {GATEWAY}/64 dev {part} nodad\nlink set {part} name {link}\n"), lock)
}

/// Makes the node's network what is wanted. `lock` is the agent's, which every tool holds as long as
/// it runs: an agent that starts waits for it, so no tool of one before puts an older plan in place
/// after this one, or takes away the rules.
pub fn apply(want: &NetPlan, lock: &File) -> Result<NetState, Fault> {
    // What a pass has listed can go beneath it: the kernel takes away the link of a namespace some
    // time after the namespace, and a tool may run that holds no lock. Each pass begins with what
    // is there, so it looks again.
    for _ in 1..PASSES {
        match pass(want, lock) {
            Err(Fault { reason: Reason::Tool { .. }, .. }) => std::thread::sleep(BETWEEN),
            done => return done,
        }
    }
    pass(want, lock)
}

fn pass(want: &NetPlan, lock: &File) -> Result<NetState, Fault> {
    let links = names(LINKS, "ngv")?;
    let spaces = names(NAMESPACES, "ng-")?;
    // Whole ones that are wanted stay as they are.
    let stays = |a: &&Attached| links.contains(&link(a.exec)) && spaces.contains(&namespace(a.exec));
    let keep: BTreeSet<ExecId> = want.executions.iter().filter(stays).map(|a| a.exec).collect();
    let mut orders = String::new();
    for l in links.iter().chain(&names(LINKS, "ngp")?) {
        if !keep.iter().any(|e| link(*e) == *l) {
            orders += &format!("link del {l}\n");
        }
    }
    for s in &spaces {
        if !keep.iter().any(|e| namespace(*e) == *s) {
            orders += &format!("netns del {s}\n");
        }
    }
    let has_address = Path::new(LINKS).join(NODE_LINK).exists();
    if want.executions.is_empty() {
        if has_address {
            orders += &format!("link del {NODE_LINK}\n");
        }
        ip(None, &orders, lock)?;
        run(Tool::Nft, tool("nft").args(["-f", "-"]), NO_RULES, lock)?;
        return Ok(NetState { netns: BTreeMap::new() });
    }

    // The rules before the first link they are for.
    run(Tool::Nft, tool("nft").args(["-f", "-"]), RULES, lock)?;
    if !has_address {
        orders += &format!("link add {NODE_LINK} type dummy\n");
    }
    orders += &format!("link set {NODE_LINK} up\naddr replace {}/128 dev {NODE_LINK} nodad\n", want.address);
    ip(None, &orders, lock)?;
    let mut orders = String::new();
    for a in &want.executions {
        if !keep.contains(&a.exec) {
            make(a, want.prefix, lock)?;
        }
        let link = link(a.exec);
        orders += &format!("link set {link} up\n");
        if a.receives {
            // From the node's address: the instance has no way back to another.
            orders += &format!("route replace {}/128 dev {link} src {}\n", a.address, want.address);
        }
    }
    ip(None, &orders, lock)?;
    let netns = want.executions.iter().map(|a| (a.exec, Path::new(NAMESPACES).join(namespace(a.exec)))).collect();
    Ok(NetState { netns })
}
