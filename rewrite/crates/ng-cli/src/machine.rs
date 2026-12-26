//! The commands that ask nobody: they run as root on the machine they are about. Tokens are
//! `ngd`'s, whose file it alone writes.

use crate::api::{Api, new_id};
use crate::args::{Args, tenant_path};
use crate::cluster::{fill, private};
use crate::credential::Trusted;
use crate::fail::Fail;
use crate::{Out, credential, show};
use ng_apitypes::{
    Applied, Changes, ChangesetRequest, Credential, Json, Kinds, NodeAdd, NodeAdded, path,
};
use ng_author::printable;
use ng_install::{Cluster, Install, Remove, Said};
use serde_json::json;
use std::path::{Path, PathBuf};
use std::process::Command;

/// Where an install puts the control plane's programs and the cluster's tokens.
const PROGRAMS: &str = "/usr/local/lib/nextgen/server";
const TOKENS: &str = "/etc/nextgen/tokens";

/// The folder that this program is in.
fn here() -> Option<PathBuf> {
    Some(std::env::current_exe().ok()?.parent()?.to_owned())
}

/// Runs `ngd token`. Gives what it prints, and shows the person what it remarks.
fn ngd(args: &Args, out: &Out, op: &str, more: &[&str]) -> Result<String, Fail> {
    let beside = here().map(|dir| dir.join("ngd")).filter(|p| p.is_file());
    let program = beside.unwrap_or_else(|| Path::new(PROGRAMS).join("ngd"));
    let file = args.get("--file").unwrap_or(TOKENS);
    let run = Command::new(&program)
        .args(["token", op, file])
        .args(more)
        .output();
    let run = run.map_err(|e| {
        Fail::usage(format!(
            "{} does not run: {e}. Tokens are made on the control plane's machine",
            program.display()
        ))
    })?;
    let remarks = String::from_utf8_lossy(&run.stderr);
    // To the person this is one command of nextgen's.
    let own = |line: &str| printable(line.strip_prefix("ngd token: ").unwrap_or(line));
    let remarks: Vec<String> = remarks.lines().map(own).collect();
    if !run.status.success() {
        return Err(Fail::usage(remarks.join("\n")));
    }
    remarks.iter().for_each(|r| out.line(r));
    String::from_utf8(run.stdout).map_err(|_| Fail::usage("ngd printed no text"))
}

/// A credential file that is made here has the server and the authority of the credential in use. So
/// a token of this machine's own is made only when that one is of this machine's cluster. Whose a
/// token file is that the person names, they say.
fn of_one_cluster(args: &Args, own: &Trusted) -> Result<(), Fail> {
    let file = args.get("--file").unwrap_or(TOKENS);
    let real = |file: &str| std::fs::canonicalize(file).ok();
    if file != TOKENS && (real(file).is_none() || real(file) != real(TOKENS)) {
        return Ok(());
    }
    let pin = ng_install::pin().map_err(|e| {
        Fail::usage(format!(
            "no token is made: whose cluster this machine's is cannot be told, {e}. Tokens are made on the control plane's machine, as root"
        ))
    })?;
    if own.authority == [pin] {
        return Ok(());
    }
    Err(Fail::usage(format!(
        "no token is made: {} is of another cluster than this machine's tokens, and the new file would be for that one's server\n\
         next: the same command with NEXTGEN_CREDENTIAL={}",
        own.file.display(),
        ng_install::CREDENTIAL
    )))
}

pub fn token_add(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let person = args.need("--person", "NAME")?;
    let role = args.need("--role", "admin or reader")?;
    let tenant = tenant_path(args.need("--tenant", "T, or root for all of the cluster")?);
    let mut words = vec![person, role, tenant.as_str()];
    match (args.get("--expires"), args.get("--agent")) {
        (Some(end), agent) => {
            words.push(end);
            words.extend(agent);
        }
        (None, None) => {}
        (None, Some(_)) => return Err(Fail::usage("an agent's token needs --expires TIME")),
    }
    let Some(to) = args.get("--out") else {
        let token = ngd(args, out, "add", &words)?;
        // Alone on the last line, for a script to take.
        out.line(token.trim());
        out.whole(json!({ "token": token.trim() }));
        return Ok(0);
    };
    // The server and its authority are those of the credential that this command would use.
    let own = credential::load()?;
    of_one_cluster(args, &own)?;
    // It may stand in for that one, and then acts where that did, as far as its token reaches.
    let below = format!("{tenant}/");
    let acts_in = own.tenant.filter(|t| t.starts_with(&below));
    let acts_in = acts_in.unwrap_or_else(|| tenant.clone());
    let file = private(to)?;
    let text = ngd(args, out, "add", &words).and_then(|token| {
        let new = Credential {
            server: own.server,
            authority: own.authority,
            token: token.trim().to_owned(),
            tenant: Some(acts_in.clone()),
        };
        serde_json::to_string_pretty(&new).map_err(Fail::usage)
    });
    fill(file, to, text)?;
    out.line(printable(&format!(
        "wrote {to}, with which {person} is {role} in {tenant}, and acts in {acts_in} where a command names no tenant. Whoever has the file is them"
    )));
    out.line(
        "next: they save it as ${XDG_CONFIG_HOME:-~/.config}/nextgen/credential, with mode 0600",
    );
    out.whole(json!({ "file": to }));
    Ok(0)
}

pub fn token_remove(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let hash = args.need("--hash", "START, as nextgen token list has it")?;
    ngd(args, out, "remove", &["--hash", hash])?;
    out.line(
        "removed: the API refuses it from its next request on. If it was the last of its person's own, \
         their browsers are signed out within about a second",
    );
    Ok(0)
}

pub fn token_list(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let all = ngd(args, out, "list", &[])?;
    let all: Json = serde_json::from_str(&all)
        .map_err(|e| Fail::usage(format!("ngd's list cannot be read: {e}")))?;
    for t in all.as_array().into_iter().flatten() {
        let text = |name: &str| t[name].as_str().unwrap_or_default();
        let agent = match text("agent") {
            "" => String::new(),
            agent => format!(", by agent {agent}"),
        };
        let ends = match t["ends"].as_i64() {
            Some(ms) => format!("ends {}", show::time(ms)),
            None => "never ends".to_owned(),
        };
        out.line(printable(&format!(
            "{}  {}{agent}  {} in {}  {ends}",
            text("hash"),
            text("person"),
            text("role"),
            text("tenant")
        )));
    }
    out.whole(all);
    Ok(0)
}

/// The API of the cluster that an install makes, by the credential it leaves and by no other: the
/// person's own may be of another cluster, which would get the changeset and the node.
struct Way<'a>(&'a Args);

impl Way<'_> {
    fn api(&self) -> Result<Api, String> {
        let left = credential::read(ng_install::CREDENTIAL.into());
        left.and_then(|left| Api::by(self.0, left))
            .map_err(|e| e.to_string())
    }
}

impl Cluster for Way<'_> {
    fn apply(&self, changes: &Changes) -> Result<Applied, String> {
        let ask = ChangesetRequest {
            tenant: "root".to_owned(),
            request_id: new_id().map_err(|e| e.to_string())?,
            changeset: changes.clone(),
        };
        let applied = self.api()?.ask(path::APPLY, &ask);
        applied.map(|a| a.value).map_err(|e| e.to_string())
    }

    fn node_add(&self, name: &str) -> Result<NodeAdded, String> {
        let ask = NodeAdd {
            name: name.to_owned(),
            request_id: new_id().map_err(|e| e.to_string())?,
        };
        let added = self.api()?.ask(path::NODE_ADD, &ask);
        added.map(|a| a.value).map_err(|e| e.to_string())
    }

    fn ready(&self) -> bool {
        let asked = |api: Api| api.get::<Kinds>(path::KINDS, &[("tenant", "root")]).is_ok();
        self.api().is_ok_and(asked)
    }
}

pub fn say(out: &Out, said: Said) {
    out.line(printable(&match said {
        Said::Met(what) => format!("met: {what}"),
        Said::Begins(what) => format!("{what} ..."),
        Said::Done(what) => format!("done: {what}"),
    }));
}

pub fn install(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let address = args.get("--address").map(|a| {
        a.parse()
            .map_err(|_| Fail::usage("--address takes an IP address of this machine"))
    });
    let bundle = args.get("--bundle").map(PathBuf::from).or_else(here);
    let ask = Install {
        bundle: bundle.ok_or_else(|| Fail::usage("install needs --bundle DIR"))?,
        unsigned: args.has("--unsigned"),
        cluster: args.need("--cluster", "NAME")?.to_owned(),
        person: args
            .need("--person", "NAME, who gets the first token")?
            .to_owned(),
        address: address.transpose()?,
        volumes: args.get("--volumes").map(str::to_owned),
    };
    let done =
        ng_install::install(&ask, &Way(args), &mut |s| say(out, s)).map_err(Fail::Stopped)?;
    out.line(printable(&format!(
        "cluster {} runs here. {}'s credential is {}, which root alone reads",
        ask.cluster,
        ask.person,
        done.credential.display()
    )));
    // Whoever has another one in use must name this one.
    let name = match credential::path() {
        Ok(used) if used == done.credential => String::new(),
        Ok(_) | Err(_) => format!("NEXTGEN_CREDENTIAL={} ", done.credential.display()),
    };
    out.line(format!("next: sudo {name}nextgen node list"));
    out.line(format!(
        "or without sudo, with a copy of your own, which replaces the one you may have:\n  {}",
        credential::COPY
    ));
    out.whole(json!({
        "credential": done.credential,
        "authority": done.authority,
        "applied": done.applied,
    }));
    Ok(0)
}

pub fn join(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [file] = args.exactly("FILE, which nextgen node add wrote")?;
    ng_install::join(Path::new(file), args.has("--unsigned"), &mut |s| {
        say(out, s)
    }).map_err(Fail::Stopped)?;
    out.line("this machine is a node now");
    Ok(0)
}

pub fn remove(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let ask = Remove {
        purge: args.get("--purge").map(str::to_owned),
    };
    ng_install::remove(&ask, &mut |s| say(out, s)).map_err(Fail::Stopped)?;
    out.line("removed");
    Ok(0)
}
