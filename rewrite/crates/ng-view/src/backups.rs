//! What there is of the backups of a tenant's volumes, and a person's ask for one now (ADR 0006). All
//! of it is read from the rows that the runs write, and no second list is made.

use crate::sight::Sight;
use crate::{Query, Views, fault, whole, words};
use ng_apitypes::{BackedUp, BackupAsked, BackupNow, BackupRun, Backups, Id as Name, InRun, NotInRun};
use ng_authz::{About, Asker, Of, Reads, Reply, come_again, hidden, no_write, refusal};
use ng_control::{Inquiry, NotHeld, Seen, id_text, no_backup, parse_id};
use ng_model::Id;
use serde_json::Value as Json;

/// The most runs of one answer.
const RUNS: usize = 100;

/// What is known of an ask at one point of the store.
enum Ask {
    /// It is answered: by the run that came of it, or by why there will be none.
    Answered(Reply),
    /// It is to be held, for the volume's tenant, and then this is the answer.
    Holds { tenant: Id, answer: Reply },
}

impl Views {
    /// The volumes of a tenant with what there is of their backups, and the newest of its runs.
    pub async fn backups(&self, reads: &Reads, token: &str, q: &Query) -> Reply {
        let asker = match reads.ask(token, Of::Tenant, q).await {
            Ok(asker) => asker,
            Err(reply) => return reply,
        };
        let About::Tenant { id: tenant, .. } = *asker.about() else { return hidden() };
        let only = q.get("volume");
        let made = |q: &Inquiry<'_>| {
            let (sight, look) = (Sight::new(&asker, q), q.look());
            let volumes = match only {
                Some(name) => look.named_in(tenant, "volume", name)?.into_iter().collect(),
                None => look.within(tenant, "volume")?,
            };
            let names = |r: &Seen| only.is_none_or(|name| lines(r, "members").any(|m| m["name"].as_str() == Some(name)));
            let mut runs = look.within(tenant, "backup_run")?;
            runs.retain(names);
            runs.sort_unstable_by_key(|r| std::cmp::Reverse(r.int("ordered_at")));
            let older = runs.len().saturating_sub(RUNS) as u64;
            runs.truncate(RUNS);
            if only.is_some() && volumes.is_empty() && runs.is_empty() {
                return Ok(None);
            }
            let volumes = volumes.iter().map(|v| sight.backed_up(v)).collect::<Result<_, _>>()?;
            Ok(Some(Backups { index: sight.index(), volumes, runs: runs.iter().map(run).collect(), older }))
        };
        self.control.inquire(asker.actor(), None, made).await.map_or_else(|e| fault(&asker, &e), |found| found.map_or_else(hidden, whole))
    }

    /// Takes a person's ask for a backup, or takes it again, and says what has come of it. It changes no
    /// declared object: the runtime holds it, and the controller that orders the runs reads it there.
    pub async fn backup_now(&self, reads: &Reads, token: &str, ask: BackupNow) -> Reply {
        let named = [("tenant", ask.tenant), ("kind", "volume".to_owned()), ("name", ask.volume)];
        let asker = match reads.ask(token, Of::Object, &named.map(|(k, v)| (k.to_owned(), v)).into()).await {
            Ok(asker) => asker,
            Err(reply) => return reply,
        };
        let About::Object { id, .. } = *asker.about() else { return hidden() };
        let made = |q: &Inquiry<'_>| judged(&asker, q, id, ask.ask.0);
        let (tenant, answer) = match self.control.inquire(asker.actor(), None, made).await {
            Ok(Ask::Holds { tenant, answer }) => (tenant, answer),
            Ok(Ask::Answered(reply)) => return reply,
            Err(e) => return fault(&asker, &e),
        };
        match self.control.ask_backup(ask.ask.0, (tenant, id), (asker.person(), asker.name().to_owned())) {
            Ok(()) => answer,
            Err(NotHeld::TooMany(why)) => come_again("Q0103", why, 1000),
            Err(NotHeld::Taken) => refusal(400, "A0400", "this ask was made for another volume, or by another person: each has an identity of its own"),
        }
    }
}

fn judged(asker: &Asker, q: &Inquiry<'_>, id: Id, ask: Id) -> Result<Ask, String> {
    let (sight, look) = (Sight::new(asker, q), q.look());
    let Some(volume) = look.object(id)?.filter(Seen::live) else { return Ok(Ask::Answered(hidden())) };
    if !asker.writes(&look.above(volume.tenant)?) {
        return Ok(Ask::Answered(no_write()));
    }
    let row = look.named_in(volume.tenant, "volume_backup", &volume.name)?.filter(|r| r.target == Some(id));
    let going = row.as_ref().map(|r| r.text("run")).filter(|name| !name.is_empty());
    let mine = |r: &Seen| r.text("ask") == id_text(ask);
    let mut found = None;
    for name in going.into_iter().chain(row.as_ref().map(|r| r.text("last")).filter(|name| !name.is_empty())) {
        found = found.or(look.named_in(volume.tenant, "backup_run", name)?.filter(mine));
    }
    // It may have been met longer ago than that, by a run that whoever asks has not heard of. All that
    // are kept are not read again each second while one goes on that it waits for.
    if found.is_none() && (going.is_none() || !q.holds_ask(ask)) {
        found = look.decisions(id)?.into_iter().find(|r| r.kind == "backup_run" && mine(r));
    }
    let answer = |run, words| whole(BackupAsked { index: sight.index(), run, words });
    if let Some(r) = found {
        let run = run(&r);
        let words = run.words.clone();
        return Ok(Ask::Answered(answer(Some(run), words)));
    }
    if let Some(why) = no_backup(look, &volume)? {
        let why = words::no_backup(why);
        return Ok(Ask::Answered(refusal(422, "P0526", &format!("volume {} is not backed up now: {why}", volume.name))));
    }
    let words = match going {
        Some(run) => format!("the run {run} was ordered before this was asked, and goes on; the next is for this"),
        None => sight.its_node_waits(&volume)?.unwrap_or_else(|| "its run is not ordered yet".to_owned()),
    };
    Ok(Ask::Holds { tenant: volume.tenant, answer: answer(None, words) })
}

/// The entries of a list in a row.
fn lines<'r>(r: &'r Seen, field: &str) -> impl Iterator<Item = &'r Json> {
    r.value(field).as_array().into_iter().flatten()
}

fn text(m: &Json, name: &str) -> String {
    m[name].as_str().unwrap_or_default().to_owned()
}

fn given(s: &str) -> Option<String> {
    Some(s.to_owned()).filter(|s| !s.is_empty())
}

/// A run as its record has it.
fn run(r: &Seen) -> BackupRun {
    let volumes: Vec<InRun> = lines(r, "members")
        .map(|m| {
            let (ended, why, read) = (text(m, "ended"), m["why"].as_str().map(str::to_owned), m["read"].as_str().map(str::to_owned));
            let (bytes, sent) = (m["bytes"].as_u64(), m["sent"].as_u64());
            let words = words::in_run(&ended, why.as_deref(), bytes.zip(sent), read.as_deref());
            InRun { name: text(m, "name"), id: Name(m["volume"].as_str().and_then(parse_id).unwrap_or(Id([0; 16]))), ended, why, backup: m["backup"].as_str().map(str::to_owned), bytes, sent, read, words }
        })
        .collect();
    let left_out = lines(r, "left_out").map(|m| NotInRun { name: text(m, "name"), why: text(m, "why"), words: words::no_backup(&text(m, "why")) }).collect();
    let good = volumes.iter().filter(|v| v.ended == "good").count();
    let (state, asked_by) = (r.text("state").to_owned(), given(r.text("asked_by")));
    let (instant, frozen_ms) = (Some(r.int("instant")).filter(|at| *at > 0 && good > 0), u64::try_from(r.int("frozen_ms")).unwrap_or(0));
    let words = words::run(&words::Run { state: &state, node: r.text("node_name"), ordered_at: r.int("ordered_at"), instant: r.int("instant"), frozen_ms: r.int("frozen_ms"), volumes: volumes.len(), good, asked_by: asked_by.as_deref() });
    BackupRun { name: r.name.clone(), id: Name(r.id), node: r.text("node_name").to_owned(), state, asked_by, ordered_at: r.int("ordered_at"), instant, frozen_ms, volumes, left_out, words }
}

impl Sight<'_> {
    /// What there is of a volume's backups.
    pub fn backed_up(&self, volume: &Seen) -> Result<BackedUp, String> {
        let look = self.look();
        let row = look.named_in(volume.tenant, "volume_backup", &volume.name)?.filter(|r| r.target == Some(volume.id));
        let text = |name: &str| row.as_ref().and_then(|r| given(r.text(name)));
        let int = |name: &str| row.as_ref().map_or(0, |r| r.int(name));
        let failures = u64::try_from(int("failures")).unwrap_or(0);
        let last = text("last").filter(|_| failures > 0).map(|last| look.named_in(volume.tenant, "backup_run", &last)).transpose()?.flatten();
        let why = last.as_ref().and_then(|r| lines(r, "members").find(|m| m["volume"].as_str() == Some(&id_text(volume.id)))?["why"].as_str().map(str::to_owned));
        let said = last.as_ref().and_then(|r| self.said_of_run(r, volume.id));
        let (on, target) = (volume.text("backup") == "on", look.named("backup_target", "default")?.is_some());
        let mut of = BackedUp { name: volume.name.clone(), id: Name(volume.id), on, newest: text("newest"), newest_at: Some(int("newest_at")).filter(|at| *at > 0), read: text("read_part"), failures, why, said, run: text("run"), words: String::new() };
        of.words = words::backed_up(&of, target, self.clocks().0);
        Ok(of)
    }

    /// That the node of a volume is not heard, if it is not.
    fn its_node_waits(&self, volume: &Seen) -> Result<Option<String>, String> {
        let Some(at) = self.look().referring(volume.id, "volume_node", "volume")?.pop() else { return Ok(None) };
        let state = self.node_state(self.look().node_of(at.id)?)?;
        Ok(if matches!(state, ng_apitypes::NodeState::Heard { .. }) { None } else { Some(words::node_state(at.text("node"), state)) })
    }
}
