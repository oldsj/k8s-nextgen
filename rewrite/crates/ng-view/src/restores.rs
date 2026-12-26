//! How the volumes of an application come back from their backups, or what a restore replaced from where it
//! was set aside (ADR 0006): what a restore would do, and how one stands. Nothing here writes. The changeset
//! that does it is made of this answer by whoever asked, and is judged as any other: it names each volume and
//! workload as it was read here.
//!
//! **What is chosen here is chosen once,** by one function (`ng_decide::backups::choose`). From then on it
//! is in the volumes: each names the run that it is made from.
//!
//! **What was replaced together comes back together.** An undo takes the newest copy of the volume's name, and
//! with it all that the same entry replaced, or nothing.

use crate::sight::{Sight, of_kind, rev};
use crate::words::{self, clean, length, size, time};
use crate::{Views, fault, whole};
use ng_apitypes::{self as api, HeldBy, Restore, RestoreAsk, Restored, SetAside, StoppedBy};
use ng_authz::{About, Of, Reads, Reply, hidden, id_text, no_write, parse_id, refusal};
use ng_control::{Inquiry, Look, Seen, time_ms};
use ng_decide::backups::{Choice, Past, Together, Workload, choose, together};
use ng_decide::times::Times;
use ng_model::Id;
use ng_nodeproto::v1::VolumePhase;
use std::collections::{BTreeMap, BTreeSet};

/// Why there is no such restore.
type No = Reply;

impl Views {
    pub async fn restore(&self, reads: &Reads, token: &str, ask: RestoreAsk) -> Reply {
        let named = [("tenant", ask.tenant.clone()), ("kind", "volume".to_owned()), ("name", ask.volume.clone())];
        let asker = match reads.ask(token, Of::Object, &named.map(|(k, v)| (k.to_owned(), v)).into()).await {
            Ok(asker) => asker,
            Err(reply) => return reply,
        };
        let About::Object { id, .. } = *asker.about() else { return hidden() };
        let made = |q: &Inquiry<'_>| {
            let sight = Sight::new(&asker, q);
            let Some(volume) = q.look().object(id)?.filter(Seen::live) else { return Ok(Err(hidden())) };
            // It shows the workloads and the runs of the tenant, to who may act on them.
            if !asker.writes(&q.look().above(volume.tenant)?) {
                return Ok(Err(no_write()));
            }
            if ask.undo && (ask.at.is_some() || ask.run.is_some() || !ask.only.is_empty()) {
                return Ok(Err(refusal(400, "A0400", "an undo puts back what was replaced together, as it was: no time, run or volumes are given with it")));
            }
            let names_none = ask.at.is_none() && ask.run.is_none();
            let stands = sight.stands(&volume)?;
            // An undo goes on with an undo. It gives up a restore from a backup that is not over.
            let goes_on = |s: &Restore| !ask.undo || s.volumes.iter().any(|v| v.copy.is_some());
            if ask.applied || names_none && stands.as_ref().is_some_and(goes_on) {
                let none = || Restore { index: sight.index(), applied: false, run: None, volumes: Vec::new(), workloads: Vec::new(), words: Vec::new() };
                return Ok(Ok(stands.unwrap_or_else(none)));
            }
            if ask.undo {
                return sight.undone(&volume);
            }
            let planned = sight.planned(&volume, &ask)?;
            // The same command again, with the time or the run that it was given.
            let is_that = |p: &Restore, s: &Restore| p.volumes.iter().map(|v| (&v.name, &v.run)).eq(s.volumes.iter().map(|v| (&v.name, &v.run)));
            Ok(match (planned, stands) {
                (Ok(p), Some(s)) if is_that(&p, &s) => Ok(s),
                (planned, _) => planned,
            })
        };
        match self.control.inquire(asker.actor(), None, made).await {
            Ok(Ok(is)) => whole(is),
            Ok(Err(no)) => no,
            Err(e) => fault(&asker, &e),
        }
    }
}

/// The application of a volume: the volumes and the workloads of its tenant that belong together with it, as a
/// run of backups takes them.
fn application(look: &Look<'_>, volume: &Seen) -> Result<BTreeSet<String>, String> {
    let (volumes, workloads) = (look.within(volume.tenant, "volume")?, look.within(volume.tenant, "workload")?);
    let place = |all: &[Seen]| all.iter().enumerate().map(|(n, x)| (x.id, n)).collect::<BTreeMap<Id, usize>>();
    let (volume_at, workload_at) = (place(&volumes), place(&workloads));
    let refers = |w: &Seen, field: &str, at: &BTreeMap<Id, usize>| Ok::<Vec<usize>, String>(look.refs(w, field)?.to.values().filter_map(|id| at.get(id).copied()).collect());
    let links = workloads.iter().map(|w| Ok(Workload { calls: refers(w, "calls", &workload_at)?, mounts: refers(w, "mounts", &volume_at)? })).collect::<Result<Vec<_>, String>>()?;
    let Some(me) = volume_at.get(&volume.id) else { return Ok(BTreeSet::new()) };
    let Together { volumes: of, .. } = together(*me, &links);
    Ok(of.into_iter().map(|n| volumes[n].name.clone()).collect())
}

fn names<'n>(all: impl IntoIterator<Item = &'n String>) -> String {
    all.into_iter().map(|n| clean(n)).collect::<Vec<_>>().join(", ")
}

/// What a run has of each volume that it holds a good backup of: the bytes, by the volume's name.
fn good(run: &Seen) -> BTreeMap<&str, u64> {
    let members = run.value("members").as_array().into_iter().flatten();
    members.filter(|m| m["ended"] == "good").filter_map(|m| Some((m["name"].as_str()?, m["bytes"].as_u64()?))).collect()
}

/// What stops until a restore is over, and what stays held after it.
fn stopped(workloads: &[StoppedBy]) -> Vec<String> {
    let of = |is: fn(HeldBy) -> bool| workloads.iter().filter(|w| is(w.held)).map(|w| w.name.clone()).collect::<Vec<_>>();
    let said = [("stopped until every volume is made", of(|h| h != HeldBy::Other)), ("held already, and held after it too", of(|h| h == HeldBy::Other))];
    said.into_iter().filter(|(_, of)| !of.is_empty()).map(|(what, of)| format!("{what}: {}", names(&of))).collect()
}

fn kept_for(times: &Times) -> String {
    format!("the volumes of now are kept for {}; once every new one is made and {} have gone by, they go sooner if their node needs the room", length(times.aside), length(times.way_back))
}

/// What a plan is told from.
struct Plan<'a> {
    /// The one that was asked for.
    volume: &'a str,
    all: &'a BTreeSet<String>,
    wanted: &'a [&'a String],
    /// The run that all come from.
    one: Option<&'a Seen>,
    of: &'a [(&'a str, &'a Seen)],
    workloads: &'a [StoppedBy],
    need: u64,
}

impl Sight<'_> {
    /// The workloads that mount any of these volumes, and who holds each.
    fn stops(&self, volumes: &[Id]) -> Result<Vec<StoppedBy>, String> {
        let mut out: BTreeMap<String, StoppedBy> = BTreeMap::new();
        for id in volumes {
            for w in self.look().referring(*id, "workload", "mounts")? {
                let held = match (w.text("hold") == "recovering", self.look().held_by_restore(&w)?) {
                    (false, _) => HeldBy::Nobody,
                    (true, Some(_)) => HeldBy::Restore,
                    (true, None) => HeldBy::Other,
                };
                out.insert(w.name.clone(), StoppedBy { name: w.name.clone(), id: api::Id(w.id), rev: rev(w.rev), held });
            }
        }
        Ok(out.into_values().collect())
    }

    /// The restore that a volume is of, if it is not over: all that one entry made from backups or of copies.
    fn stands(&self, volume: &Seen) -> Result<Option<Restore>, String> {
        let look = self.look();
        if volume.text("from_node").is_empty() {
            return Ok(None);
        }
        let mut entry = volume.index;
        look.revisions(volume.id, |r| {
            entry = r.index;
            true
        })?;
        let mut of = Vec::new();
        for v in look.wrote(entry)?.into_iter().filter(|v| v.kind == "volume" && v.rev == 1 && v.tenant == volume.tenant && !v.text("from_node").is_empty()) {
            of.extend(look.object(v.id)?.filter(Seen::live));
        }
        of.sort_unstable_by(|a, b| a.name.cmp(&b.name));
        let volumes = of.iter().map(|v| self.restored(v)).collect::<Result<Vec<_>, String>>()?;
        let workloads = self.stops(&of.iter().map(|v| v.id).collect::<Vec<_>>())?;
        if volumes.iter().all(|v| v.made) && workloads.iter().all(|w| w.held != HeldBy::Restore) {
            return Ok(None);
        }
        let runs: BTreeSet<&String> = volumes.iter().map(|v| &v.run).collect();
        let run = runs.first().filter(|r| runs.len() == 1 && !r.is_empty()).map(|r| (*r).clone());
        let at = look.written(entry)?.map(|w| format!(", applied at {} by {}", time(w.wall), clean(&w.by))).unwrap_or_default();
        let what = if volumes.iter().any(|v| v.copy.is_some()) { "what a restore replaced is being put back" } else { "a restore goes on" };
        let words = vec![format!("{what}, of {}{at}", names(volumes.iter().map(|v| &v.name)))];
        Ok(Some(Restore { index: self.index(), applied: true, run, volumes, workloads, words }))
    }

    /// A volume that is made from a backup or of a copy, as it stands.
    fn restored(&self, v: &Seen) -> Result<Restored, String> {
        let look = self.look();
        let at = look.decisions(v.id)?;
        let at = of_kind(&at, "volume_node").next();
        let made = at.is_some_and(|at| at.text("contents") == "existing");
        let was = parse_id(v.text("from_copy")).map(|id| look.object(id)).transpose()?.flatten();
        let instant = match &was {
            Some(was) => self.ended(was)?,
            None => look.named_in(v.tenant, "backup_run", v.text("from_backup"))?.map_or(0, |r| r.int("instant")),
        };
        let words = match at {
            _ if made && was.is_some() => "back in its place".to_owned(),
            _ if made => "made, and read back against its backup".to_owned(),
            Some(at) => self.volume(v, at)?.words,
            None => "to be made".to_owned(),
        };
        let copy = was.map(|was| SetAside { volume: api::Id(was.id), size: was.int("size") });
        Ok(Restored { name: v.name.clone(), id: api::Id(v.id), rev: rev(v.rev), run: v.text("from_backup").to_owned(), instant, copy, made, words })
    }

    /// When a volume was deleted or replaced, by the wall clock.
    fn ended(&self, was: &Seen) -> Result<i64, String> {
        Ok(self.look().written(was.index)?.map_or(0, |w| w.wall))
    }

    /// The copy of a volume's name that was set aside last, if one is there: what was deleted or replaced
    /// under that name, and holds something. One that is back in its place is none any more.
    fn newest_copy(&self, volume: &Seen) -> Result<Option<Seen>, String> {
        let look = self.look();
        let mut newest: Option<Seen> = None;
        for row in look.within(volume.tenant, "volume_node")?.into_iter().filter(|row| row.text("volume") == volume.name) {
            let Some(was) = row.target.map(|id| look.object(id)).transpose()?.flatten().filter(|was| !was.live()) else { continue };
            let is_half = !was.text("from_backup").is_empty() && row.text("contents") != "existing";
            if !is_half && volume.text("from_copy") != id_text(was.id) && newest.as_ref().is_none_or(|n| n.index < was.index) {
                newest = Some(was);
            }
        }
        Ok(newest)
    }

    /// What it would be to put back what was set aside when a volume was replaced last.
    fn undone(&self, volume: &Seen) -> Result<Result<Restore, No>, String> {
        let no = |why: String| Ok(Err(refusal(422, "P0104", &why)));
        let (look, times) = (self.look(), self.times());
        let Some(newest) = self.newest_copy(volume)? else {
            return no(format!("nothing is set aside of a volume {}: what is deleted or replaced is kept for {} at most, and what was only half restored is not", volume.name, length(times.aside)));
        };
        let mut of = look.replaced(newest.index, volume.tenant)?;
        if of.iter().all(|was| was.id != newest.id) {
            of = vec![newest.clone()];
        }
        of.sort_unstable_by(|a, b| a.name.cmp(&b.name));
        let at = self.ended(&newest)?;
        let (mut volumes, mut half, mut lacks) = (Vec::new(), Vec::new(), Vec::new());
        for was in &of {
            let rows = look.decisions(was.id)?;
            let state = of_kind(&rows, "volume_node").next().map(|row| row.text("state"));
            let now = look.named_in(volume.tenant, "volume", &was.name)?;
            let why = match (state, &now) {
                (_, None) => "no volume of that name is declared now",
                (_, Some(now)) if now.text("from_copy") == id_text(was.id) => "it is back in its place already",
                (None, _) => "nothing is kept of it, or it was only half restored then",
                (Some("removing"), _) => "its time is over, and its node was told to remove it",
                (Some("aside"), Some(now)) => {
                    if !now.text("from_backup").is_empty() && !look.is_whole(now.id)? {
                        half.push(now.name.clone());
                    }
                    let size_of = was.int("size");
                    let words = format!("as it was until {}, {}: it is put in place, and nothing is copied", time(at), size(u64::try_from(size_of).unwrap_or(0)));
                    let copy = Some(SetAside { volume: api::Id(was.id), size: size_of });
                    volumes.push(Restored { name: now.name.clone(), id: api::Id(now.id), rev: rev(now.rev), run: String::new(), instant: at, copy, made: false, words });
                    continue;
                }
                (Some(_), _) => "its node has not said yet that it has set it aside: ask again in a moment",
            };
            lacks.push(format!("{} ({why})", clean(&was.name)));
        }
        if !lacks.is_empty() {
            return no(format!("what was replaced at {} was {}, and it goes back together or not at all. There is no way back for {}", time(at), names(of.iter().map(|v| &v.name)), lacks.join(", ")));
        }
        let workloads = self.stops(&volumes.iter().map(|v| v.id.0).collect::<Vec<_>>())?;
        let by = look.written(newest.index)?.map(|w| clean(&w.by)).unwrap_or_default();
        let ago = length(self.clocks().0 - at);
        let mut words = vec![format!("back to what was there until {}, which is {ago} ago, when {by} replaced it: {}", time(at), names(of.iter().map(|v| &v.name)))];
        let put_back = |name: &String| of.iter().any(|was| was.name == *name);
        let left: Vec<String> = application(look, volume)?.into_iter().filter(|name| !put_back(name)).collect();
        if !left.is_empty() {
            words.push(format!("NOT one instant with the rest of the application: {} stays as it is now", names(&left)));
        }
        words.push(format!("not brought back: what was written in the last {ago}. It stays in the volumes of now, which are set aside in their turn: the same command puts those back"));
        if !half.is_empty() {
            words.push(format!("only half restored, and given up: {}. What there is of it is only what its backup has", names(&half)));
        }
        words.push("what is declared stays as it is now: images, calls, secrets. A password that a database keeps in its data comes back as it was then".into());
        words.extend(stopped(&workloads));
        words.push(kept_for(times));
        Ok(Ok(Restore { index: self.index(), applied: false, run: None, volumes, workloads, words }))
    }

    /// What a restore would do now.
    fn planned(&self, volume: &Seen, ask: &RestoreAsk) -> Result<Result<Restore, No>, String> {
        let no = |code: &str, why: String| Ok(Err(refusal(422, code, &why)));
        let look = self.look();
        let at = match &ask.at {
            None => i64::MAX,
            // As a run's instant is printed, and to the end of that second.
            Some(text) => match time_ms(&text.replace(" UTC", "Z").replacen(' ', "T", 1)) {
                Some(ms) => ms + 999,
                None => return Ok(Err(refusal(400, "A0400", "a time is in UTC, such as 2026-12-26T08:00:00Z"))),
            },
        };
        let all = application(look, volume)?;
        let only: BTreeSet<String> = ask.only.iter().cloned().collect();
        if let Some(other) = only.iter().find(|name| !all.contains(*name)) {
            return no("P0104", format!("{} belongs to no application with {}: what is restored together is {}", clean(other), volume.name, names(&all)));
        }
        // Of one that is declared with no backup there is none, by choice. The plan says that it stays as it is.
        let off: BTreeSet<String> = look.within(volume.tenant, "volume")?.into_iter().filter(|v| v.text("backup") != "on").map(|v| v.name).collect();
        let wanted: Vec<&String> = if only.is_empty() { all.difference(&off).collect() } else { only.iter().collect() };
        if off.contains(&volume.name) {
            return no("P0525", format!("{} is not backed up: it is declared with backup: off", volume.name));
        }
        if !wanted.contains(&&volume.name) {
            return no("P0104", format!("{} is not among the volumes that are named", volume.name));
        }
        let Some(target) = look.named("backup_target", "default")? else { return no("R0904", "the cluster has no backup target, where the backups are".into()) };
        let mut runs = look.within(volume.tenant, "backup_run")?;
        runs.retain(|r| r.int("target_no") == target.int("replacements") && ask.run.as_ref().is_none_or(|name| *name == r.name));
        if let (Some(name), true) = (&ask.run, runs.is_empty()) {
            return no("P0104", format!("there is no run {} at the backup target that the cluster has now: nextgen backup list prints them", clean(name)));
        }
        let past: Vec<Past<'_>> = runs.iter().map(|r| Past { instant: r.int("instant"), good: good(r).into_keys().collect() }).collect();
        let named: Vec<&str> = wanted.iter().map(|n| n.as_str()).collect();
        let (each, one) = match choose(&named, &past, at) {
            Choice::One(run) => (vec![Some(run); named.len()], true),
            Choice::Each(each) => (each, false),
        };
        let lacks: BTreeSet<String> = named.iter().zip(&each).filter(|(_, run)| run.is_none()).map(|(name, _)| (*name).to_owned()).collect();
        if !lacks.is_empty() {
            let of = ask.run.as_ref().map_or_else(|| "at or before that time".to_owned(), |run| format!("in the run {}", clean(run)));
            let others: Vec<String> = named.iter().filter(|n| !lacks.contains(**n)).map(|n| clean(n)).collect();
            let way = if others.is_empty() { "nextgen backup list prints what there is".to_owned() } else { format!("to restore the others alone, name them: --only {}", others.join(",")) };
            return no("P0104", format!("there is no good backup of {} {of}, and nothing is restored in part unasked; {way}", names(&lacks)));
        }
        let of: Vec<(&str, &Seen)> = named.iter().zip(&each).filter_map(|(name, run)| Some((*name, &runs[(*run)?]))).collect();

        let (mut volumes, mut need) = (Vec::new(), 0_u64);
        for (name, run) in &of {
            let v = look.named_in(volume.tenant, "volume", name)?.ok_or("a volume of the application is not there")?;
            let bytes = u64::try_from(v.int("size")).unwrap_or(0);
            need = need.saturating_add(bytes);
            let words = format!("{} as of {}, from the run {}, in a new volume of {}", size(good(run).get(name).copied().unwrap_or(0)), time(run.int("instant")), run.name, size(bytes));
            volumes.push(Restored { name: v.name.clone(), id: api::Id(v.id), rev: rev(v.rev), run: run.name.clone(), instant: run.int("instant"), copy: None, made: false, words });
        }
        let workloads = self.stops(&volumes.iter().map(|v| v.id.0).collect::<Vec<_>>())?;
        let plan = Plan { volume: &volume.name, all: &all, wanted: &wanted, one: one.then(|| of[0].1), of: &of, workloads: &workloads, need };
        let words = self.beforehand(&plan);
        let run = plan.one.map(|r| r.name.clone());
        Ok(Ok(Restore { index: self.index(), applied: false, run, volumes, workloads, words }))
    }

    /// What a person has to know before: the instant, what will not be there, and the way back.
    fn beforehand(&self, p: &Plan<'_>) -> Vec<String> {
        let (now, times) = (self.clocks().0, self.times());
        let mut out = Vec::new();
        let instants: Vec<i64> = p.of.iter().map(|(_, run)| run.int("instant")).collect();
        let (first, last) = (instants.iter().min().copied().unwrap_or(0), instants.iter().max().copied().unwrap_or(0));
        let left: BTreeSet<&String> = p.all.iter().filter(|name| !p.wanted.contains(name)).collect();
        out.push(match p.one {
            Some(_) if p.of.len() == 1 => format!("back to {}, which is {} ago", time(first), length(now - first)),
            Some(run) => format!("all of it is of one instant, {}, which is {} ago: the run {}", time(first), length(now - first), run.name),
            None => format!("NOT one instant: no run has a good backup of them all, so each comes from its own newest, and those are {} apart, from {} to {}", length(last - first), time(first), time(last)),
        });
        if !left.is_empty() {
            out.push(format!("NOT one instant with the rest of the application: {} stays as it is now", names(left)));
        }
        out.push(format!("not brought back: what was written in the last {}. It stays in the volumes of now, which are set aside and not removed", length(now - first)));
        let restored = |name: &str| p.wanted.iter().any(|w| *w == name);
        let mut besides: BTreeSet<String> = BTreeSet::new();
        for run in p.of.iter().map(|(_, run)| run) {
            besides.extend(good(run).into_keys().filter(|name| !restored(name) && !p.all.contains(*name)).map(str::to_owned));
        }
        if !besides.is_empty() {
            out.push(format!("not brought back: {}, which the run has too, and which is deleted or of no application with these now", names(&besides)));
        }
        out.push("what is declared stays as it is now: images, calls, secrets, sizes. A password that a database keeps in its data comes back as it was then".into());
        out.extend(stopped(p.workloads));
        out.push(format!("room for {} is needed beside the volumes of now", size(p.need)));
        out.push(format!("the way back: nextgen volume restore {} --undo puts the volumes of now in their places again", p.volume));
        out.push(kept_for(times));
        out
    }

    /// How far a volume is that is being made from a backup.
    pub fn making(&self, phase: &VolumePhase) -> Option<String> {
        let VolumePhase::Making { done, of, why } = phase else { return None };
        let why = why.as_ref().map(|fault| (ng_control::backup_why(&fault.reason), self.node_said(fault)));
        Some(words::making(*done, *of, why))
    }
}
