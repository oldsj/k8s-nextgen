//! The words of what people read: a diagnosis's sentence from what its kind declares, times,
//! sizes, and the closed lists. They are made here and nowhere else. What a later release adds to
//! a list is said as it is.

use ng_apitypes::{BackedUp, CauseIs, DataIs, Doing, Ended, Json, LetsIn, Memory, NodeState, Says, WaitsFor};
use std::collections::BTreeMap;
use std::fmt::Write;

/// A diagnosis as its kind declares it.
pub(crate) struct Declared<'a>(pub &'a Json);

/// What it comes to with its facts in their places.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Told {
    pub title: String,
    pub words: String,
    pub help: Option<String>,
}

impl Declared<'_> {
    pub fn code(&self) -> &str {
        self.0["code"].as_str().unwrap_or_default()
    }

    /// A line that names a fact there is none of is left out. The first is not: it has a `?` there.
    pub fn told(&self, facts: &BTreeMap<String, String>) -> Told {
        let text = |name: &str| self.0[name].as_str().unwrap_or_default();
        let lines = text("message").lines().enumerate().filter_map(|(n, line)| {
            let (line, whole) = self.filled(line, facts);
            (n == 0 || whole).then_some(line)
        });
        let help = self.filled(text("help"), facts);
        Told { title: text("title").to_owned(), words: lines.collect::<Vec<_>>().join("\n"), help: Some(help).filter(|(h, whole)| *whole && !h.is_empty()).map(|(h, _)| h) }
    }

    /// Puts each fact in place of its name in braces. False: one of them is not known. Braces
    /// around anything but a name are part of the text.
    fn filled(&self, text: &str, facts: &BTreeMap<String, String>) -> (String, bool) {
        let (mut out, mut whole, mut rest) = (String::new(), true, text);
        while let Some((before, after)) = rest.split_once('{') {
            out.push_str(before);
            let name = after.split_once('}').map(|(name, _)| name).filter(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_lowercase() || b == b'_'));
            let Some(name) = name else {
                out.push('{');
                rest = after;
                continue;
            };
            match facts.get(name).filter(|v| !v.is_empty() && *v != "[]") {
                Some(v) => out.push_str(&self.value(name, v)),
                None => {
                    whole = false;
                    out.push('?');
                }
            }
            rest = &after[name.len() + 1..];
        }
        (out + rest, whole)
    }

    /// A fact by its name and its declared type.
    fn value(&self, name: &str, v: &str) -> String {
        let of = self.0["facts"].as_array().into_iter().flatten().find(|f| f["name"] == name).map(|f| &f["type"]);
        let is = |part: &str| of.and_then(|t| t[part].as_str()).unwrap_or_default();
        let number = v.parse::<i64>().ok();
        match (is("base"), is("unit"), number) {
            ("quantity", "duration", Some(ms)) => length(ms),
            ("quantity", "bytes", Some(n)) => size(u64::try_from(n).unwrap_or(0)),
            ("list", ..) => match serde_json::from_str::<Vec<String>>(v) {
                Ok(all) => all.iter().map(|x| ability(x)).collect::<Vec<_>>().join(", "),
                Err(_) => clean(v),
            },
            _ => match (name, number) {
                ("why", _) if self.code() == "R0307" => backup_why(v),
                ("left_out", _) if self.code() == "R0307" => no_backup(v),
                ("code", Some(code)) => exit_code(code),
                ("since" | "at", Some(ms)) => time(ms),
                ("reason", _) => reason(v),
                ("part", _) => part(v),
                _ => clean(v),
            },
        }
    }
}

/// Text that a tenant, a node or a registry made: nothing in it moves a cursor, ends a line or
/// turns its direction.
pub(crate) fn clean(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c.is_control() || matches!(c, '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2028}' | '\u{2029}' | '\u{2066}'..='\u{2069}') {
            let _ = write!(out, "\\u{{{:x}}}", u32::from(c));
        } else {
            out.push(c);
        }
    }
    out
}

/// A time by the wall clock, given in milliseconds since 1970.
pub(crate) fn time(ms: i64) -> String {
    let s = ms.div_euclid(1000);
    let (days, s) = (s.div_euclid(86_400), s.rem_euclid(86_400));
    // The day in years that begin in March, so that a leap day is the last of its year.
    let days = days + 719_468;
    let (era, day) = (days.div_euclid(146_097), days.rem_euclid(146_097));
    let year = (day - day / 1_460 + day / 36_524 - day / 146_096) / 365;
    let day = day - (365 * year + year / 4 - year / 100);
    let month = (5 * day + 2) / 153;
    let (day, month) = (day - (153 * month + 2) / 5 + 1, if month < 10 { month + 3 } else { month - 9 });
    let year = year + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02} UTC", s / 3600, s / 60 % 60, s % 60)
}

/// A length of time: to a tenth of a second below a minute, and in its two largest units above.
pub(crate) fn length(ms: i64) -> String {
    let tenths = ms.max(0).saturating_add(50) / 100;
    if tenths < 600 {
        return if tenths % 10 == 0 { format!("{} s", tenths / 10) } else { format!("{}.{} s", tenths / 10, tenths % 10) };
    }
    let s = tenths / 10;
    let two = |a: i64, of: &str, b: i64, and: &str| if b == 0 { format!("{a} {of}") } else { format!("{a} {of} {b} {and}") };
    match s {
        ..3_600 => two(s / 60, "min", s % 60, "s"),
        3_600..86_400 => two(s / 3_600, "h", s / 60 % 60, "min"),
        86_400.. => two(s / 86_400, "d", s / 3_600 % 24, "h"),
    }
}

/// Whom a route lets in.
pub(crate) fn lets_in(is: &LetsIn) -> String {
    match (is.who.as_str(), is.groups.as_slice(), is.members.as_slice(), is.more) {
        ("public", ..) => "it lets in anyone who reaches its gateway, with no sign-in".to_owned(),
        ("signed-in", [], ..) => "it lets in every person who is signed in".to_owned(),
        ("signed-in", groups, ..) => {
            let groups: Vec<String> = groups.iter().map(|g| format!("{g:?}")).collect();
            format!("it lets in whoever the identity provider says is in {}, as it said when they signed in, and nobody by a code", groups.join(" or "))
        }
        ("members", _, [], 0) => "it lets in the persons with a role on its tenant or above it, and there is none".to_owned(),
        ("members", _, [], more) => format!("it lets in the persons with a role on its tenant or above it: {more} that you may not read"),
        ("members", _, named, 0) => format!("it lets in the persons with a role on its tenant or above it: {}", named.join(", ")),
        ("members", _, named, more) => format!("it lets in the persons with a role on its tenant or above it: {}, and {more} that you may not read", named.join(", ")),
        (other, ..) => format!("it lets in {other}, which this release does not know"),
    }
}

/// A number of bytes, in the largest unit that it is a whole number of, as people declare them. A
/// figure that was measured is one of none, and is said to a tenth.
pub(crate) fn size(n: u64) -> String {
    const UNITS: [(&str, u64); 4] = [("TiB", 1 << 40), ("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)];
    if let Some((unit, of)) = UNITS.iter().find(|(_, of)| n >= *of && n.is_multiple_of(*of) && n / of < 10_000) {
        return format!("{} {unit}", n / of);
    }
    match UNITS.iter().find(|(_, of)| n >= *of) {
        Some((unit, of)) => {
            let tenths = (u128::from(n) * 10 + u128::from(of / 2)) / u128::from(*of);
            format!("{}.{} {unit}", tenths / 10, tenths % 10)
        }
        None => format!("{n} bytes"),
    }
}

/// How a process ended, by its code. One that a signal ended has no code of its own, and is
/// given 128 and the signal; a process may end with such a code by itself.
fn exit_code(code: i64) -> String {
    match code {
        129..=192 => format!("{code} (128 and signal {})", code - 128),
        _ => code.to_string(),
    }
}

/// Why an instance could not be started, or its image, a file or a volume of it be had.
fn reason(is: &str) -> String {
    match is {
        "not-found" => "its registry has no such image",
        "not-allowed" => "its registry does not give it to this cluster",
        "unreachable" => "its registry could not be reached",
        "other-digest" => "what was received is not what is declared",
        "other-form" => "it is not in a form that this release runs",
        "no-room-in-memory" => "its node has not enough memory left",
        "no-room-on-disk" => "its node has not enough room left on its disk",
        "user-past-range" => "it runs as a user whose number is higher than an instance may have",
        "user-not-in-image" => "its image does not have the user that it runs as",
        "missing" => "the node does not have its data",
        "foreign" => "what the node has in its place is not this volume",
        "no-room" => "the node has not that much room left for volumes",
        "held" => "an instance that is over may still write it",
        "failed" => "the node has it, and its file system has an error, is not the one that was made for it, or cannot be mounted",
        "secret-missing" => "its node does not have a secret that it uses",
        "no-path-to-a-node" => "its node has no path to another that it needs",
        "tool-failed" => "a tool on its node failed",
        "internal" => "its node came to a fault",
        other => return clean(other),
    }
    .to_owned()
}

/// The part of an image that is not in a form this release runs.
fn part(is: &str) -> String {
    match is {
        "manifest" => "its manifest",
        "config" => "its configuration",
        "layer" => "a layer",
        "platform" => "no build of it for the node's processor",
        "size" => "its size, which is over the limit",
        other => return clean(other),
    }
    .to_owned()
}

/// Why a run of backups failed, or a volume in it, by the word that its record has.
fn backup_why(is: &str) -> String {
    match is {
        "target-unreachable" => "the backup target could not be reached",
        "target-refused" => "the backup target refused it",
        "history-gone" => "the backups before it are not at the target, so nothing was written there",
        "no-room" => "its node has no room left for a snapshot of it",
        "snapshot-full" => "more was written to it meanwhile than its snapshot has room for",
        "not-frozen" => "the volumes could not be held still at one instant",
        "cut" => "the run was cut off on its node",
        "unreadable" => "a file in it could not be read",
        "check-failed" => "what the target has of its backups is not whole, or does not read back as it was sent. Every run of this volume fails until its repository there is mended by whoever runs the cluster",
        "time" => "the run took longer than one may",
        "node-failed" => "its node could not carry it out. To whoever runs the cluster, explain says what the node said",
        other => return clean(other),
    }
    .to_owned()
}

/// How far the restore of a volume is, and what the last try came to: in a word, and as its node said.
pub(crate) fn making(done: u64, of: u64, why: Option<(&str, Option<String>)>) -> String {
    let is = if of == 0 { "it is being made from its backup".to_owned() } else { format!("it is being made from its backup: {} of {} are there", size(done), size(of)) };
    let Some((why, said)) = why else { return is };
    let why = match why {
        "history-gone" => "its backup is not at the target, or this cluster's key does not open it there".to_owned(),
        "check-failed" => "what the target has of its backup is not whole, or does not read back as it was sent".to_owned(),
        "no-room" => "its node's volume group has no room for it".to_owned(),
        "cut" => "it was cut off on its node".to_owned(),
        why => backup_why(why),
    };
    let said = said.map(|said| format!(" ({said})")).unwrap_or_default();
    format!("it is to be made from its backup, and is tried again and again; the last try failed: {why}{said}")
}

/// Why no run takes a volume now, by the word that a record has or an ask is refused with.
pub(crate) fn no_backup(is: &str) -> String {
    match is {
        "off" => "it declares backup: off",
        "held" => "every workload that mounts it is held",
        "unmounted" => "no workload mounts it",
        "not-made" => "its node has not made it yet",
        "lost" => "its data is lost",
        "other-node" => "it is on another node",
        "too-many" => "one run holds no more volumes, and the others have waited longer",
        "no-target" => "the cluster has no backup target",
        "not-delivered" => "the release of its node makes no backups",
        other => return clean(other),
    }
    .to_owned()
}

/// What was read back at the target. Nothing here says more than that: of the other parts, only that
/// they are there and as long as they should be.
fn read_back(part: Option<&str>) -> String {
    match part.and_then(|p| p.split_once('/')) {
        Some(("1", "1")) => "all of it was read back".to_owned(),
        Some((n, of)) => format!("part {} of {} was read back", clean(n), clean(of)),
        None => "none of it was read back".to_owned(),
    }
}

/// What became of a volume in a run. `sizes` are what it held, and what of that was sent.
pub(crate) fn in_run(ended: &str, why: Option<&str>, sizes: Option<(u64, u64)>, read: Option<&str>) -> String {
    match (ended, sizes) {
        ("good", Some((bytes, sent))) => format!("good: {}, of which {} were sent; at the target {}", size(bytes), size(sent), read_back(read)),
        ("good", None) => format!("good; at the target {}", read_back(read)),
        ("waiting", _) => "not ended".to_owned(),
        (other, _) => why.map_or_else(|| clean(other), |why| format!("{}: {}", clean(other), backup_why(why))),
    }
}

pub(crate) struct Run<'a> {
    pub state: &'a str,
    pub node: &'a str,
    pub ordered_at: i64,
    pub instant: i64,
    pub frozen_ms: i64,
    pub volumes: usize,
    pub good: usize,
    pub asked_by: Option<&'a str>,
}

pub(crate) fn run(r: &Run<'_>) -> String {
    let of = if r.volumes == 1 { "1 volume".to_owned() } else { format!("{} volumes", r.volumes) };
    let at = format!("as of {}, and nothing was written for {}", time(r.instant), length(r.frozen_ms));
    let is = match r.state {
        "ordered" => format!("goes on, on node {}: {of}", clean(r.node)),
        "good" => format!("good: {of} {at}"),
        "partial" => format!("partial: {} of {of} {at}", r.good),
        "failed" => format!("failed: none of {of}"),
        "withdrawn" => format!("withdrawn, since what it was ordered for was deleted, replaced or held: {of}"),
        other => format!("{}: {of}", clean(other)),
    };
    let by = r.asked_by.map_or(String::new(), |by| format!("; {} asked for it", clean(by)));
    format!("{is}; ordered at {}{by}", time(r.ordered_at))
}

/// What there is of a volume's backups. `target`: whether the cluster has one.
pub(crate) fn backed_up(b: &BackedUp, target: bool, now: i64) -> String {
    let newest = b.newest_at.map(|at| format!("its newest good backup is as of {} ({} ago)", time(at), length(now - at)));
    let mut all = vec![match (newest, b.on, target) {
        (Some(newest), true, true) => newest,
        (Some(newest), false, _) => format!("it declares backup: off; {newest}"),
        (Some(newest), true, false) => format!("nothing backs it up: the cluster has no backup target; {newest}"),
        (None, false, _) => "it declares backup: off".to_owned(),
        (None, true, false) => "nothing backs it up: the cluster has no backup target".to_owned(),
        (None, true, true) => "it has no good backup yet".to_owned(),
    }];
    all.extend(b.read.as_deref().map(|read| format!("of what the target has, {} last", read_back(Some(read)))));
    let why = b.why.as_deref().map_or(String::new(), |why| format!(": {}", backup_why(why)));
    match b.failures {
        0 => {}
        1 => all.push(format!("the last run failed{why}")),
        n => all.push(format!("the last {n} runs failed, the last of them{why}")),
    }
    all.extend(b.said.clone());
    all.extend(b.run.as_deref().map(|run| format!("the run {} goes on", clean(run))));
    all.join("; ")
}

/// What a workload asks of a node, by the name the node gives it, or a class of isolation.
fn ability(is: &str) -> String {
    match is {
        "scratch" => "scratch directories",
        "outside" => "destinations outside the cluster",
        "ipv4-relay" => "ports on IPv4 alone",
        "sandbox" => "the sandbox",
        other => return clean(other),
    }
    .to_owned()
}

/// Why a revision has not converged, by the word its outcome has.
pub(crate) fn failed(why: &str, node: Option<&str>) -> String {
    let node = node.map_or("its node".to_owned(), |n| format!("node {}", clean(n)));
    match why {
        "node-silent" => format!("{node} was not heard"),
        "not-stopped" => format!("something of it was still on {node}"),
        "not-placed" => "it was on no node".to_owned(),
        "not-started" => format!("{node} still ran an earlier revision"),
        "ended" => "it had ended, and its next generation waited".to_owned(),
        "not-ready" => "it was not ready".to_owned(),
        other => clean(other),
    }
}

/// Why a revision has converged, by its outcome's evidence.
pub(crate) fn converged(evidence: &BTreeMap<String, String>) -> String {
    let fact = |name: &str| evidence.get(name).map(|v| clean(v));
    match (fact("hold"), fact("generation"), fact("exit"), evidence.get("ready_ms").and_then(|ms| ms.parse().ok())) {
        (Some(_), ..) => "it is held, and nothing of it runs".to_owned(),
        (_, Some(g), Some(code), _) => format!("generation {g} did its work and ended with code {code}"),
        (_, Some(g), _, Some(ms)) => format!("generation {g} had been ready for {}", length(ms)),
        _ => "it is deleted, and nothing of it is left".to_owned(),
    }
}

/// Where a problem comes from. `through` are the first of `steps` workloads on the way, and
/// `first` is the code and the first line of the deepest problem.
pub(crate) fn cause(is: CauseIs, through: &[String], steps: u64, first: Option<(&str, &str)>) -> String {
    let more = steps.saturating_sub(through.len() as u64);
    let more = if more == 0 { String::new() } else { format!(", and {more} more after it") };
    let way = format!("{}{more}", through.iter().map(|n| clean(n)).collect::<Vec<_>>().join(", which calls "));
    match (is, first) {
        (CauseIs::Problem, Some((code, line))) => format!("it calls {way}; there {code}: {line}"),
        (CauseIs::Problem, None) => format!("it calls {way}"),
        (CauseIs::Cycle, _) => format!("it calls {way}: these call each other in a circle, and each waits for the next"),
        (CauseIs::OtherTenant, _) if through.is_empty() => "it calls a workload of another tenant".to_owned(),
        (CauseIs::OtherTenant, _) => format!("it calls {way}, which calls a workload of another tenant"),
        (CauseIs::NotKnown, _) if through.is_empty() => "what it calls is not there any more".to_owned(),
        (CauseIs::NotKnown, _) => format!("it calls {way}, where no problem is known yet"),
    }
}

/// What an execution has in use of its memory.
pub(crate) fn memory(m: Memory) -> String {
    format!("with its sandbox it uses {} of memory, and {} at its peak, of the {} that they may take; {} are declared", size(m.used), size(m.peak), size(m.limit), size(m.declared))
}

/// Whether a node is heard, and what that says of what runs there.
pub(crate) fn node_state(name: &str, is: NodeState) -> String {
    let name = clean(name);
    match is {
        NodeState::NotYet => format!("node {name} has not been heard since the control plane started, so what runs there is not known yet"),
        NodeState::Heard { .. } => format!("node {name} is heard"),
        NodeState::Silent { since } => format!("node {name} is silent since {}, and what ran there may run still", time(since)),
        NodeState::Gone => format!("node {name} was removed from the cluster"),
    }
}

/// What is to be said beside a thing decided before the control plane started, of a node that has
/// said nothing since.
pub(crate) fn not_known(node: &str) -> String {
    format!("this was decided before the control plane started, and node {} has not been heard since: whether it is still so is not known yet", clean(node))
}

/// What a node does with one generation.
pub(crate) fn doing(node: &str, generation: u64, is: Option<Doing>, ready_for_ms: Option<u64>) -> String {
    let (node, g) = (clean(node), format!("generation {generation}"));
    let ready = ready_for_ms.map_or(String::new(), |ms| format!(" for {}", length(i64::try_from(ms).unwrap_or(i64::MAX))));
    match is {
        None => format!("node {node} does not run {g}"),
        Some(Doing::Fetching) => format!("node {node} fetches the image of {g}"),
        Some(Doing::Starting) => format!("node {node} starts {g}"),
        Some(Doing::NotReady) => format!("{g} runs on node {node}, and is not ready"),
        Some(Doing::Ready) => format!("{g} on node {node} has been ready{ready}"),
        Some(Doing::Stopping) => format!("node {node} stops {g}"),
        Some(Doing::Ended) => format!("{g} on node {node} has ended"),
        Some(Doing::Failed) => format!("node {node} could not start {g}, and tries again"),
    }
}

/// Of the generation before the one that is placed, which its node has not stopped.
pub(crate) fn before(generation: u64, ready: bool) -> String {
    format!("generation {generation} still runs, and is {}", if ready { "ready" } else { "not ready" })
}

/// Beside a problem that was seen while an earlier revision ran.
pub(crate) fn of_earlier(seen: &str, declared: &str) -> String {
    format!("\nthis was seen at revision {seen}, and revision {declared} is declared since")
}

/// Beside an outcome that says how its instance was once.
pub(crate) const NOTHING_RUNS: &str = "; nothing of it runs now";

/// Where a volume's data is: what the store has, and what its node says of it.
pub(crate) struct Data<'a> {
    pub volume: &'a str,
    pub node: &'a str,
    pub state: &'a str,
    pub node_state: NodeState,
    pub is: Option<DataIs>,
    /// Why its node cannot give it.
    pub reason: &'a str,
    /// When a copy that is set aside goes at the latest, by the wall clock, and in how long.
    pub until: Option<(i64, i64)>,
}

pub(crate) fn data(d: &Data<'_>) -> String {
    let (volume, node) = (clean(d.volume), clean(d.node));
    let stored = match (d.state, d.until) {
        ("fixed", _) => None,
        ("lost", _) => Some(format!("its data was on node {node} and is not any more, and no empty volume is made in its place unasked")),
        ("aside", Some((at, left))) => Some(format!("it is deleted, and its data is kept until {} (in {}), or until its node needs the room", time(at), length(left))),
        ("removing", _) => Some("it is deleted, and its node is asked to remove its data".to_owned()),
        (other, _) => Some(clean(other)),
    };
    let now = match (d.node_state, d.is) {
        (NodeState::NotYet | NodeState::Silent { .. } | NodeState::Gone, _) => node_state(d.node, d.node_state),
        (NodeState::Heard { .. }, None) => format!("node {node} says nothing of it"),
        (NodeState::Heard { .. }, Some(is)) => match is {
            DataIs::NotReady => format!("node {node} has it not ready yet"),
            DataIs::Made => format!("its data is on node {node}, and is not in use"),
            DataIs::Mounted => format!("its data is on node {node}, and is in use"),
            DataIs::Aside => format!("node {node} has set its data aside"),
            DataIs::Gone => format!("node {node} has nothing of it"),
            DataIs::Failed => format!("node {node} cannot give it to an instance: {}", reason(d.reason)),
        },
    };
    let all: Vec<String> = stored.into_iter().chain([now]).collect();
    format!("volume {volume}: {}", all.join("; "))
}

/// Of an instance that was started before its node was raised to another bundle.
pub(crate) fn other_runtime() -> String {
    "it runs on another gVisor than its node starts instances with now".to_owned()
}

/// What a node or its tool said beside a fault, for the root.
pub(crate) fn node_said(detail: &str) -> String {
    format!("the node said: {}", clean(detail))
}

/// The state of an instance as the store has it, where that says more than its node does.
pub(crate) fn instance_state(state: &str) -> Option<String> {
    Some(match state {
        "placed" => return None,
        "backoff" => "it ended, and its next generation waits".to_owned(),
        "done" => "it did its work".to_owned(),
        "stopped" => "it is stopped".to_owned(),
        "held" => "it is held, and nothing of it runs".to_owned(),
        "waiting" => "it waits for a node that it can run on".to_owned(),
        other => clean(other),
    })
}

pub(crate) struct End<'a> {
    pub how: Ended,
    pub generation: u64,
    pub node: &'a str,
    pub at: i64,
    pub ran_ms: u64,
    pub was_ready: bool,
    pub out_of_memory: bool,
    pub process_limit: bool,
    /// How often its node started this generation again by itself, and whether that is all.
    pub again: Option<(u64, bool)>,
}

/// How an execution ended last. The node's own restarts are said for what they are: it starts an
/// execution again by itself while it does not hear the control plane, which makes no generation.
pub(crate) fn end(e: &End<'_>) -> String {
    let how = match e.how {
        Ended::Lost => "ended with its node's machine, which says nothing against it".to_owned(),
        Ended::Code(_) | Ended::Signal(_) if e.out_of_memory => "was ended at its limit of memory".to_owned(),
        Ended::Code(code) => format!("ended with code {}", exit_code(i64::from(code))),
        Ended::Signal(signal) => format!("was ended by signal {signal}"),
    };
    let limit = if e.process_limit { ", with as many processes as it may have" } else { "" };
    let ready = if e.was_ready { "after it was ready" } else { "before it was ready" };
    let mut out = format!("generation {} {how}{limit}, at {}, after {}, {ready}", e.generation, time(e.at), length(i64::try_from(e.ran_ms).unwrap_or(i64::MAX)));
    if let Some((times, all)) = e.again {
        let times = match (times, all) {
            (1, true) => "once".to_owned(),
            (n, true) => format!("{n} times"),
            (n, false) => format!("{n} times or more"),
        };
        let _ = write!(out, "; node {} has started this generation again by itself {times}, as a node does while it does not hear the control plane", clean(e.node));
    }
    out
}

/// What is waited for. `now` is the wall clock and the running clock.
fn waited(w: &WaitsFor, now: (i64, i64)) -> String {
    match w {
        WaitsFor::Time { at, clock } => {
            let left = at - match clock { ng_apitypes::Clock::Wall => now.0, ng_apitypes::Clock::Running => now.1 };
            format!("{} (in {})", time(now.0 + left), length(left))
        }
        WaitsFor::Node { name: Some(name) } => format!("news of node {}", clean(name)),
        WaitsFor::Node { name: None } => "news of a node".to_owned(),
        WaitsFor::Row { kind: Some(kind), name: Some(name) } => format!("a change of the {} {}", clean(kind), clean(name)),
        WaitsFor::Row { .. } => "a change of something that is not this tenant's".to_owned(),
        WaitsFor::Room { memory, volumes } => {
            let volumes = if *volumes == 0 { String::new() } else { format!(" and {} for volumes", size(*volumes)) };
            format!("a node with {} of memory{volumes} to give", size(*memory))
        }
    }
}

/// What a controller says of an object.
pub(crate) fn says(s: &Says, now: (i64, i64)) -> String {
    match s {
        Says::Nothing { why } => format!("nothing to do: {}", clean(why)),
        Says::Waits { why, until } => {
            let all: Vec<String> = until.iter().map(|w| waited(w, now)).collect();
            format!("waits for {}: {}", all.join(", or "), clean(why))
        }
        Says::Decides { reason } => format!("decides now: {}", clean(reason)),
        Says::Held { until, budget, refill_ms, reason } => {
            format!("waits until {}, and then decides: {}. It has made {budget} decisions about this object lately, and past that makes one each {} at most", time(*until), clean(reason), length(*refill_ms))
        }
        Says::Steps { system, why } => format!("works at {}: {}", clean(system), clean(why)),
        Says::Failed { why } => format!("could not be asked: {}", clean(why)),
        Says::NotBuilt => "is not in this release, and decides nothing".to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_kinds::seed;

    fn facts(of: &[(&str, &str)]) -> BTreeMap<String, String> {
        of.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect()
    }

    fn told(code: &str, of: &[(&str, &str)]) -> Told {
        let seed = seed().expect("the seed");
        let all = seed.kinds.iter().flat_map(|k| &k.def.diagnoses).find(|d| d["code"] == code).expect("the code").clone();
        Declared(&all).told(&facts(of))
    }

    #[test]
    fn a_sentence_has_the_figures_of_its_facts() {
        let t = told("R0105", &[("workload", "web"), ("ran", "12340"), ("ready_within", "10000"), ("ports", "[\"80\",\"81\"]")]);
        assert_eq!(t.words, "web has run 12.3 s (ready_within 10 s); port 80, 81 does not accept connections");
        assert!(t.help.expect("help").contains("port 80, 81"));
        // The line to add stands as it is typed, with its own braces.
        let t = told("R0110", &[("workload", "web"), ("ran", "12340"), ("ready_within", "10000"), ("port", "8080")]);
        assert!(t.help.expect("help").contains("{ port: 8080, ipv4: true }"));
        // What a tenant wrote moves no cursor, and a line without its fact is left out.
        let t = told("R0101", &[("workload", "web"), ("image", "a\u{1b}[2J"), ("reason", "of-later")]);
        assert_eq!(t.words, "web: image a\\u{1b}[2J cannot be pulled: of-later");
        let t = told("R0120", &[("workload", "web"), ("need", "301989888"), ("memory", "226492416"), ("volumes", "1073741824")]);
        assert_eq!(t.words.lines().skip(1).collect::<Vec<_>>(), ["it needs 288 MiB of memory: 216 MiB declared, the rest for its sandbox, supervisor and secrets", "it needs 1 GiB for volumes that are not made yet"]);
        assert!(told("R0102", &[("workload", "web"), ("ran", "1"), ("code", "137")]).words.contains("code 137 (128 and signal 9)"));
        for code in ["missing", "foreign", "no-room", "held", "failed"] {
            let t = told("R0112", &[("workload", "web"), ("volume", "data"), ("node", "a"), ("reason", code), ("size", "1073741824")]);
            assert_ne!(t.words.lines().nth(1), Some(format!("why: {code}").as_str()));
        }
    }

    /// Every fact that a declared text names is one that its code has, and the first line names
    /// only facts that are always there.
    #[test]
    fn no_declared_text_names_an_unknown_fact() {
        for k in &seed().expect("the seed").kinds {
            for d in &k.def.diagnoses {
                let all = |required: bool| -> BTreeMap<String, String> {
                    d["facts"].as_array().into_iter().flatten().filter(|f| !required || f["required"] == true).filter_map(|f| Some((f["name"].as_str()?.to_owned(), "1".to_owned()))).collect()
                };
                let (d, text) = (Declared(d), |name: &str| d[name].as_str().unwrap_or_default().to_owned());
                for line in text("message").lines().chain([text("help").as_str()]) {
                    assert!(d.filled(line, &all(false)).1, "{}: {line}", d.code());
                }
                if k.name == "workload" {
                    let first = text("message").lines().next().unwrap_or_default().to_owned();
                    let mut known = all(true);
                    // The first line of these is made with a reason, which the code always gives.
                    known.insert("reason".into(), "1".into());
                    assert!(d.filled(&first, &known).1, "{}: {first}", d.code());
                }
            }
        }
    }

    #[test]
    fn times_and_sizes() {
        assert_eq!(time(0), "1970-01-01 00:00:00 UTC");
        assert_eq!(time(951_827_696_000), "2000-02-29 12:34:56 UTC");
        assert_eq!(time(1_798_761_599_999), "2026-12-31 23:59:59 UTC");
        assert_eq!([0, 49, 1_250, 59_949, 60_000, 250_000, 3_600_000, 90_061_000].map(length), ["0 s", "0 s", "1.3 s", "59.9 s", "1 min", "4 min 10 s", "1 h", "1 d 1 h"]);
        assert_eq!([0, 1023, 1 << 25, 3 << 29, 126_238_720, 5 << 40].map(size), ["0 bytes", "1023 bytes", "32 MiB", "1536 MiB", "120.4 MiB", "5 TiB"]);
    }
}
