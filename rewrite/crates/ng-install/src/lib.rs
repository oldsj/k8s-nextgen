//! Install, join and remove: check everything, then change.
//!
//! The caller runs as root and shows what is said. Each of the three may be given again after it
//! stopped, and does only what is left to do. There is no journal of the steps: each looks whether
//! what it makes is there. So what is there is never made anew: a store, a root key, a volume group or
//! a file that a person changed is gone on with, or refused by name.
#![forbid(unsafe_code)]

mod bundle;
mod copy;
mod files;
mod group;
mod machine;
mod raise;
mod remove;

pub use raise::{Answer, Door, Raise, Raised, raise, raise_that_is_open};
pub use remove::remove;

use bundle::{AGENT, Bundle, DRAIN, SERVER, home, put_units};
use files::{ETC, GROUP, USER, run};
use machine::Machine;
use ng_apitypes::{Applied, Change, Changes, Credential, NodeAdded};
use ng_crypto::{Authority, RootKey};
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::thread::sleep;
use std::time::{Duration, Instant};

/// Where an install writes the first person's credential, before it asks the [`Cluster`] for anything.
pub const CREDENTIAL: &str = "/etc/nextgen/credential";

/// The way to the API of the cluster that is being made, which the command line has. It is asked once
/// [`CREDENTIAL`] is there.
pub trait Cluster {
    fn apply(&self, changes: &Changes) -> Result<Applied, String>;
    fn node_add(&self, name: &str) -> Result<NodeAdded, String>;
    /// Whether the control plane answers.
    fn ready(&self) -> bool;
}

/// A cluster on this machine, up to its first changeset: the cluster's own domain, a gateway and a
/// tenant.
#[derive(Clone, Debug)]
pub struct Install {
    /// The unpacked bundle.
    pub bundle: PathBuf,
    /// Nobody need have signed it.
    pub unsigned: bool,
    /// The cluster's name. Its own domain is below `.internal`.
    pub cluster: String,
    /// Who gets the first token, an admin of the root.
    pub person: String,
    /// Where the API and the gateway listen. None: the machine's one address.
    pub address: Option<IpAddr>,
    /// Where volumes go, in the words of `ng-agent volume-group --on`: a disk, or `file:SIZE`. None: this
    /// node keeps none.
    pub volumes: Option<String>,
}

/// What an install left.
#[derive(Clone, Debug)]
pub struct Installed {
    /// The file with the person's token, which only its owner reads.
    pub credential: PathBuf,
    /// The pin of the cluster's authority.
    pub authority: String,
    /// The first changeset. None: it was there already.
    pub applied: Option<Applied>,
}

#[derive(Clone, Debug, Default)]
pub struct Remove {
    /// The cluster's name, as the person typed it back: then the store, the keys and all that instances
    /// and volumes left go too. None: they stay, and an install goes on from them.
    pub purge: Option<String>,
}

/// What a person is told while it goes on, in order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Said {
    /// A requirement that the machine meets.
    Met(String),
    /// A step that begins.
    Begins(String),
    /// It is done, or was done before.
    Done(String),
}

/// A requirement that the machine does not meet, and what to do about it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Missing {
    pub what: String,
    pub fix: String,
}

/// Why it stopped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Stopped {
    /// Every one of them. Nothing was changed.
    Missing(Vec<Missing>),
    /// `again`: the same command goes on from there.
    Failed { step: String, why: String, again: bool },
}

/// A step, and what of it was done, in words. A step that was done before does nothing.
fn step(say: &mut dyn FnMut(Said), name: &str, work: impl FnOnce() -> Result<String, String>) -> Result<(), Stopped> {
    say(Said::Begins(name.to_owned()));
    let done = work().map_err(|why| Stopped::Failed { step: name.to_owned(), why, again: true })?;
    say(Said::Done(done));
    Ok(())
}

const THERE: &str = "there already";

pub fn install(ask: &Install, api: &dyn Cluster, say: &mut dyn FnMut(Said)) -> Result<Installed, Stopped> {
    let (bundle, Machine { node, address }) = machine::for_cluster(ask, say).map_err(Stopped::Missing)?;
    let (cluster, person) = (&ask.cluster, &ask.person);
    let server = SocketAddr::new(address, machine::API).to_string();
    let mut authority = String::new();

    step(say, "the programs", || programs(&bundle, true))?;
    step(say, "the control plane's user", || {
        files::folder(ETC)?;
        // First of all, so that whatever is here later says whose it is, the account too.
        let of = format!("# Written by `nextgen install`. nextgen-server starts with these.\nNEXTGEN_CLUSTER={cluster}\nNEXTGEN_NODE={node}\nNEXTGEN_ADDRESS={address}\nNEXTGEN_LISTEN={server}\n");
        unless_there(files::CLUSTER, 0o644, None, || Ok(of.into_bytes()))?;
        // The group first, and by itself: a `useradd` that is killed can leave its user with none.
        if !files::has_group() {
            run("groupadd", &["--system", USER])?;
        }
        if files::user().is_some() {
            return Ok(THERE.to_owned());
        }
        run("useradd", &["--system", "--gid", USER, "--no-create-home", "--home-dir", "/nonexistent", "--shell", "/usr/sbin/nologin", USER])?;
        Ok(format!("the user {USER}"))
    })?;
    step(say, "the cluster's root key", || {
        let owner = files::user().ok_or("the user is gone again")?;
        let made = unless_there(files::ROOT_KEY, 0o400, Some(owner), || Ok(hex(&ng_crypto::random::<32>().map_err(|e| e.to_string())?).into_bytes()))?;
        unless_there(files::TOKENS, 0o600, Some(owner), || Ok(Vec::new()))?;
        authority = pin()?;
        Ok(if made { format!("{}: a copy of it kept elsewhere is what opens a backup", files::ROOT_KEY) } else { THERE.to_owned() })
    })?;
    step(say, "the first token", || {
        // A run that was cut off here left a token that nobody has: only its hash is on the disk.
        let made = unless_there(CREDENTIAL, 0o600, None, || {
            let ngd = Path::new(files::OF_SERVER).join("ngd").display().to_string();
            let token = run(&ngd, &["token", "add", files::TOKENS, person, "admin", "root", "90d"])?;
            let credential = Credential { server: server.clone(), authority: vec![authority.clone()], token, tenant: Some(format!("root/{cluster}")) };
            serde_json::to_vec(&credential).map_err(|e| e.to_string())
        })?;
        Ok(if made { format!("{person} is an admin of the root for 90 days, by {CREDENTIAL}") } else { THERE.to_owned() })
    })?;
    step(say, "the control plane", || {
        let kept = units(bundle.is.bundle, &[SERVER, DRAIN, AGENT])?;
        run("systemctl", &["enable", "--now", SERVER])?;
        within(SERVER, || api.ready()).map_err(|why| format!("{why}\nOr the token of {CREDENTIAL} is over: without that file the next install makes another"))?;
        Ok(format!("it answers at {server}{kept}"))
    })?;
    if let Some(on) = &ask.volumes {
        step(say, "the volume group", || {
            let agent = Path::new(files::OF_NODE).join("ng-agent").display().to_string();
            let new = machine::group().is_none();
            if new {
                // Before the group: a run that is cut off after it leaves none that a purge is not told of.
                run("systemctl", &["stop", AGENT])?;
                files::put(files::AGENT, agent_settings(true).as_bytes(), 0o644, None)?;
            }
            let made = run(&agent, &["volume-group", "--state", files::NODE, "--group", GROUP, "--on", on]);
            if made.is_err() && new && group::look(GROUP).is_ok_and(|all| all.is_empty()) {
                files::put(files::AGENT, agent_settings(false).as_bytes(), 0o644, None)?;
                if machine::joined().is_some_and(|j| j.is_node()) {
                    // Why there is no group is what is told, and not this.
                    let _ = run("systemctl", &["start", AGENT]);
                }
            }
            let said = made?;
            Ok(said.trim_start_matches("ng-agent: ").replace(", which --read-whole does", ""))
        })?;
    }
    step(say, "this machine's node", || {
        be_node(|| Ok(api.node_add(&node)?.join.into_bytes()))?;
        Ok(format!("{node} has joined"))
    })?;
    let mut applied = None;
    step(say, "the first changeset", || {
        let made = unless_there(files::FIRST, 0o644, None, || {
            let changes = first(cluster, &node, address);
            let done = api.apply(&changes)?;
            let text = serde_json::to_vec_pretty(&serde_json::json!({"changeset": done.changeset, "index": done.index, "changes": changes.changes})).map_err(|e| e.to_string())?;
            applied = Some(done);
            Ok(text)
        })?;
        Ok(if made { format!("the domain {cluster}.internal, a gateway at {address} and the tenant {cluster}") } else { THERE.to_owned() })
    })?;
    Ok(Installed { credential: CREDENTIAL.into(), authority, applied })
}

/// Makes this machine the node that the join file is for. The bundle is where this program is.
/// `unsigned`: nobody need have signed it.
pub fn join(file: &Path, unsigned: bool, say: &mut dyn FnMut(Said)) -> Result<(), Stopped> {
    let folder = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_owned));
    let (bundle, join) = machine::for_node(folder, file, unsigned, say).map_err(Stopped::Missing)?;
    step(say, "the programs", || programs(&bundle, false))?;
    step(say, "this machine's node", || {
        files::folder(ETC)?;
        let kept = units(bundle.is.bundle, &[DRAIN, AGENT])?;
        be_node(|| Ok(join))?;
        let node = machine::joined().map(|j| j.node).unwrap_or_default();
        Ok(format!("{node} has joined{kept}"))
    })
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Makes a file with what `make` gives, unless it is there. Whether it was made.
fn unless_there(path: &str, mode: u32, owner: Option<(u32, u32)>, make: impl FnOnce() -> Result<Vec<u8>, String>) -> Result<bool, String> {
    if Path::new(path).exists() {
        return Ok(false);
    }
    files::put(path, &make()?, mode, owner).map(|()| true)
}

/// The bundle in its folders, and the links that say that it is the one that runs. `server`: the control
/// plane's too.
fn programs(bundle: &Bundle, server: bool) -> Result<String, String> {
    let new = bundle.put()?;
    let to = format!("b/{}", bundle.is.bundle);
    if server {
        files::link(files::OF_SERVER, &to)?;
    }
    files::link(files::OF_NODE, &to)?;
    files::folder("/usr/local/bin")?;
    files::link(files::COMMAND, &format!("{}/nextgen", files::OF_NODE))?;
    Ok(if new == 0 { THERE.to_owned() } else { format!("bundle {}: {new} files in {} and {}", bundle.is.bundle, home(bundle.is.bundle).display(), bundle.runtime().display()) })
}

/// The units and what the agent starts with. The answer names what a person changed, which stays.
fn units(bundle: u32, names: &[&str]) -> Result<String, String> {
    unless_there(files::AGENT, 0o644, None, || Ok(agent_settings(false).into_bytes()))?;
    let kept = put_units(names, bundle, None)?;
    run("systemctl", &["daemon-reload"])?;
    Ok(if kept.is_empty() { String::new() } else { format!("; {} is not as the bundle has it, and stays", kept.join(", ")) })
}

fn agent_settings(volumes: bool) -> String {
    let group = if volumes { format!("--group {GROUP}") } else { String::new() };
    format!("# Written by `nextgen install`. nextgen-agent and nextgen-drain start with this.\nNEXTGEN_VOLUMES={group}\n")
}

/// Where this machine's control plane listens, `ADDRESS:PORT`.
pub fn listens() -> Option<String> {
    files::setting(files::CLUSTER, "NEXTGEN_LISTEN")
}

/// The pin of the authority that comes of this machine's root key.
pub fn pin() -> Result<String, String> {
    let text = std::fs::read_to_string(files::ROOT_KEY).map_err(files::named(Path::new(files::ROOT_KEY)))?;
    let authority = RootKey::parse(&text).and_then(|key| Authority::new(&key));
    authority.map(|a| a.pin().to_string()).map_err(|e| format!("{}: {e}", files::ROOT_KEY))
}

/// Makes this machine the node of a join file, whose bytes `file` gives, unless it is a node, and waits
/// until the control plane has it in a session.
fn be_node(file: impl FnOnce() -> Result<Vec<u8>, String>) -> Result<(), String> {
    let is_node = || machine::joined().is_some_and(|j| j.is_node());
    let start = || run("systemctl", &["enable", "--now", AGENT]);
    if is_node() {
        start()?;
        // One that was removed while it was away is told so now, and is a node no longer.
        within(AGENT, || machine::in_session() || !is_node())?;
    }
    if !is_node() {
        // An agent reads the file when it starts. One that runs has the file before, which was not taken.
        run("systemctl", &["stop", AGENT])?;
        let mut not = String::new();
        if !is_node() {
            match file() {
                Ok(join) => files::put(files::JOIN, &join, 0o600, None)?,
                Err(why) if machine::joined().is_none_or(|j| j.removed) => return Err(why),
                // The control plane may have taken this machine's key, and the agent was cut off before it
                // wrote that down: then it is welcome with what it has.
                Err(why) => not = why + "\n",
            }
        }
        start()?;
        within(AGENT, machine::in_session).map_err(|why| not + &why)?;
    }
    // It is used up.
    match std::fs::remove_file(files::JOIN) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(files::named(Path::new(files::JOIN))(e)),
        Ok(()) | Err(_) => Ok(()),
    }
}

/// Waits for what a unit is to bring about. The error has the last that it said.
fn within(unit: &str, done: impl Fn() -> bool) -> Result<(), String> {
    let until = Instant::now() + Duration::from_secs(60);
    while !done() {
        if Instant::now() > until {
            return Err(format!("after a minute it is not there; `journalctl -u {unit}` says why. It ends:\n{}", last_said(unit)));
        }
        sleep(Duration::from_millis(100));
    }
    Ok(())
}

/// The last words of a unit's program, without systemd's about it.
fn last_said(unit: &str) -> String {
    let program = if unit == SERVER { "ngd" } else { "ng-agent" };
    run("journalctl", &["-u", unit, "-t", program, "-n", "3", "-o", "cat", "--no-pager"]).unwrap_or_default()
}

/// The cluster's own domain, a gateway on this machine, and the tenant whose routes go through it.
fn first(cluster: &str, node: &str, address: IpAddr) -> Changes {
    let put = |kind: &str, fields: serde_json::Value| Change::Put {
        kind: kind.to_owned(),
        name: cluster.to_owned(),
        fields: fields.as_object().cloned().unwrap_or_default(),
        made_from: None,
    };
    Changes {
        changes: vec![
            put("domain", serde_json::json!({"domain": format!("{cluster}.internal"), "certificates": "cluster"})),
            put("gateway", serde_json::json!({"node": node, "address": address, "sign_in_host": format!("sign-in.{cluster}.internal")})),
            put("tenant", serde_json::json!({"description": "The cluster's first tenant. Its routes go through the gateway that install declared.", "gateway": cluster})),
        ],
    }
}
