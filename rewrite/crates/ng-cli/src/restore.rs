//! The command that brings the volumes of an application back from their backups, and the one that puts back
//! what that, or another change, replaced: `--undo`. The control plane works
//! out what that is, and writes nothing. This makes the changeset of its answer: each volume replaced by one
//! of the same name, and each workload that mounts one held. Once every volume is made it lifts, by a
//! second changeset, the holds that the restore set.
//!
//! It may end at any point. The same command again finds what was applied, and goes on with it.

use crate::api::{Answer, Api};
use crate::args::Args;
use crate::fail::{Fail, UNDECIDED};
use crate::show::field;
use crate::{Out, write};
use ng_apitypes::{Change, HeldBy, Json, Map, Object, Restore, RestoreAsk, Restored, StoppedBy, path};
use ng_author::printable;
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

/// How often it looks how far the volumes are.
const AGAIN: Duration = Duration::from_secs(1);
/// How long the control plane may be away meanwhile, as while it is raised.
const AWAY: Duration = Duration::from_secs(300);

fn line(out: &Out, text: &str) {
    out.line(printable(text));
}

/// The same command again, which goes on with a restore, or with an undo.
fn again(tenant: &str, volume: &str, undo: bool) -> String {
    let undo = if undo { " --undo" } else { "" };
    format!("nextgen volume restore {volume}{undo} --tenant {tenant}")
}

pub fn restore(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [volume] = args.exactly("VOLUME")?;
    if args.has("--at") && args.has("--run") {
        return Err(Fail::usage(
            "a run has one instant: give --at or --run, and not both",
        ));
    }
    let undo = args.has("--undo");
    if undo && ["--at", "--run", "--only"].iter().any(|f| args.has(f)) {
        return Err(Fail::usage(
            "--undo puts back all that was replaced together, as it was: it takes no --at, --run or --only",
        ));
    }
    let limit = args.duration("--timeout", Duration::MAX)?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let only = args.get("--only").unwrap_or_default();
    let ask = RestoreAsk {
        tenant: tenant.clone(),
        volume: volume.to_owned(),
        at: args.get("--at").map(str::to_owned),
        run: args.get("--run").map(str::to_owned),
        only: only
            .split(',')
            .filter(|n| !n.is_empty())
            .map(str::to_owned)
            .collect(),
        undo,
        applied: false,
    };
    let Answer { value: is, json } = api.ask::<Restore>(args.command().route, &ask)?;
    out.part("restore", json);
    is.words.iter().for_each(|words| line(out, words));
    for v in &is.volumes {
        line(out, &format!("  {}: {}", v.name, v.words));
    }
    let undoes = is.volumes.iter().any(|v| v.copy.is_some());
    let next = again(&tenant, volume, undoes);
    if is.applied {
        if args.has("--plan") {
            line(
                out,
                &format!("next: {next} waits for it, and lifts its holds"),
            );
            return Ok(0);
        }
    } else {
        let changes = replaced(&api, &is)?;
        let question = format!(
            "This stops what mounts {volume}, and puts other volumes in the place of these."
        );
        write::restore(args, changes, &question, &next, out)?;
        if args.has("--plan") {
            return Ok(0);
        }
    }
    if args.has("--no-wait") {
        line(
            out,
            &format!(
                "next: {next}, which waits until every volume is made, and lifts the holds that this set"
            ),
        );
        return Ok(0);
    }
    match made(&api, args.command().route, &tenant, volume, limit, out)? {
        // Once that is written an undo is over, and the same command would undo it.
        Some(stopped) if undoes => {
            let next = format!("{} --plan", again(&tenant, volume, false));
            lift(args, &api, &stopped, &next, out)
        }
        Some(stopped) => lift(args, &api, &stopped, &next, out),
        None => {
            line(
                out,
                &format!(
                    "not made after {} s: it goes on without this command\nnext: {next}",
                    limit.as_secs()
                ),
            );
            Ok(UNDECIDED)
        }
    }
}

/// The object as it is now, with this changed, for the revision that it was read at.
fn put(api: &Api, o: &Object, hold: &str) -> Result<Change, Fail> {
    let mut fields = write::authored(api, o)?;
    fields.insert("hold".to_owned(), Json::from(hold));
    Ok(Change::Put {
        kind: o.kind.clone(),
        name: o.name.clone(),
        fields,
        made_from: Some(o.into()),
    })
}

fn read(api: &Api, id: &ng_apitypes::Id) -> Result<Object, Fail> {
    Ok(api
        .get::<Object>(path::OBJECT, &[("id", &id.to_string())])?
        .value)
}

/// One of the same name in the place of a volume, without what that was made from: from a run or of a copy,
/// whose size it has then, or empty.
fn anew(api: &Api, o: &Object, from: Option<&Restored>) -> Result<Change, Fail> {
    let mut fields: Map<String, Json> = write::authored(api, o)?;
    fields.remove("from_backup");
    fields.remove("from_copy");
    if let Some(from) = from {
        if let Some(copy) = &from.copy {
            fields.insert("from_copy".to_owned(), Json::from(copy.volume.to_string()));
            fields.insert("size".to_owned(), Json::from(copy.size));
        } else {
            fields.insert("from_backup".to_owned(), Json::from(from.run.as_str()));
        }
    }
    Ok(Change::Replace {
        kind: o.kind.clone(),
        name: o.name.clone(),
        fields,
        made_from: o.into(),
    })
}

/// The changeset of a restore. Each object is written for the revision that the answer was made of: what
/// was changed since is refused, and not taken along.
fn replaced(api: &Api, is: &Restore) -> Result<Vec<Change>, Fail> {
    let same = |o: &Object, rev: ng_apitypes::Rev| {
        if o.rev == rev {
            return Ok(());
        }
        Err(Fail::usage(format!(
            "{} {} was changed just now: look at it, and give the command again",
            o.kind, o.name
        )))
    };
    let mut changes = Vec::new();
    for v in &is.volumes {
        let now = read(api, &v.id)?;
        same(&now, v.rev)?;
        changes.push(anew(api, &now, Some(v))?);
    }
    for w in &is.workloads {
        let now = read(api, &w.id)?;
        same(&now, w.rev)?;
        changes.push(put(api, &now, "recovering")?);
    }
    Ok(changes)
}

/// Waits until every volume of the restore is made: the workloads that it stopped. None: the time is up.
fn made(
    api: &Api,
    route: &str,
    tenant: &str,
    volume: &str,
    limit: Duration,
    out: &mut Out,
) -> Result<Option<Vec<StoppedBy>>, Fail> {
    let ask = RestoreAsk {
        tenant: tenant.to_owned(),
        volume: volume.to_owned(),
        applied: true,
        ..RestoreAsk::default()
    };
    let start = Instant::now();
    let (mut heard, mut said) = (Instant::now(), BTreeMap::new());
    loop {
        let mut tell = |of: &str, words: &str| {
            if said.get(of).is_none_or(|was| was != words) {
                line(out, &format!("  {of}: {words}"));
                said.insert(of.to_owned(), words.to_owned());
            }
        };
        match api.ask::<Restore>(route, &ask) {
            Ok(Answer { value, json }) => {
                heard = Instant::now();
                for v in &value.volumes {
                    tell(&v.name, &v.words);
                }
                if value.volumes.iter().all(|v| v.made) {
                    out.part("restore", json);
                    let ours = |w: &StoppedBy| w.held == HeldBy::Restore;
                    return Ok(Some(value.workloads.into_iter().filter(ours).collect()));
                }
            }
            Err(fail) if heard.elapsed() < AWAY && fail.is_for_now() => {
                tell(
                    "the control plane",
                    "it does not answer now, and is asked again",
                );
            }
            Err(fail) => return Err(fail),
        }
        if start.elapsed() >= limit {
            return Ok(None);
        }
        std::thread::sleep(AGAIN.min(limit.saturating_sub(start.elapsed())));
    }
}

/// Lifts the holds that the restore set. A workload that somebody else held stays so.
fn lift(
    args: &Args,
    api: &Api,
    stopped: &[StoppedBy],
    next: &str,
    out: &mut Out,
) -> Result<u8, Fail> {
    if stopped.is_empty() {
        line(
            out,
            "every volume is made, and no workload is held by the restore",
        );
        return Ok(0);
    }
    line(
        out,
        "every volume is made: what the restore stopped starts again",
    );
    let changes = stopped
        .iter()
        .map(|w| put(api, &read(api, &w.id)?, "none"))
        .collect::<Result<Vec<_>, Fail>>()?;
    out.gather("replaced");
    write::several(args, changes, next, out)
}

/// The changeset that gives up what a volume is being restored from, and has it begin empty. What mounts it
/// stays held. None: it is not being restored.
pub fn given_up(api: &Api, tenant: &str, o: &Object) -> Result<Option<Vec<Change>>, Fail> {
    if field(o, "from_node").as_str().is_none_or(str::is_empty) {
        return Ok(None);
    }
    let ask = RestoreAsk {
        tenant: tenant.to_owned(),
        volume: o.name.clone(),
        applied: true,
        ..RestoreAsk::default()
    };
    let is = api.ask::<Restore>(path::RESTORE, &ask)?.value;
    if !is.volumes.iter().any(|v| v.name == o.name && !v.made) {
        return Ok(None);
    }
    let mut changes = vec![anew(api, o, None)?];
    for w in &is.workloads {
        let now = read(api, &w.id)?;
        let mounts = field(&now, "mounts")
            .as_array()
            .is_some_and(|all| all.iter().any(|m| m["volume"] == o.name.as_str()));
        if mounts {
            changes.push(put(api, &now, "recovering")?);
        }
    }
    Ok(Some(changes))
}
