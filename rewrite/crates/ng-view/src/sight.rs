//! What one person is told of what the store has, what nodes say and what controllers answer. Each
//! rule of what a tenant may know is in here once: a workload of another tenant has no name and no
//! code, a node that nothing of theirs is on has no name, and why something failed inside the
//! control plane is for whoever reads the root.

use crate::words::{self, Declared};
use ng_apitypes as api;
use ng_apitypes::{Brief, Cause, CauseIs, DataIs, Doing, Ended, Index, InstanceNow, LastEnd, LetsIn, Memory, NodeState, Outcome, OutcomeState, Problem, Rev, Says, VolumeNow, WaitsFor};
use ng_authz::{Asker, rev_text};
use ng_control::{Answer, Clock, Decision, DecisionRow, Inquiry, LeftOut, Look, Seen, Side, Times, Until, parse_id, volume_reason};
use ng_kinds::Converges;
use ng_model::{Id, State};
use ng_nodeproto::bounded::Detail;
use ng_nodeproto::v1::{ExecState, Fault, ItemId, Phase, Readiness, VolumePhase};
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::rc::Rc;

/// How many workloads are named on the way to a cause.
const NAMED: usize = 10;
/// The facts of a diagnosis that lead to another workload. They are told together or not at all.
const CALLEE: [&str; 3] = ["callee", "callee_id", "callee_code"];
/// What stands in the place of what may not be named.
const OTHERS: &str = "a workload of another tenant";
/// The most ends of one generation that its instance counts.
const COUNTED: u64 = 20;

type Facts = BTreeMap<String, String>;

pub(crate) struct Sight<'a> {
    asker: &'a Asker,
    q: &'a Inquiry<'a>,
    /// Each tenant's path, and whether it may be read.
    tenants: RefCell<BTreeMap<Id, (Rc<str>, bool)>>,
    /// The open diagnosis of each object that was looked at.
    open: RefCell<BTreeMap<Id, Option<Rc<Seen>>>>,
    /// The name and the tenant of each workload that was looked at.
    called: RefCell<BTreeMap<Id, Option<Called>>>,
    /// The instance of each object, and the name of the node that it is on.
    on: RefCell<BTreeMap<Id, Option<On>>>,
}

/// An instance, and the name of its node.
type On = (Id, Rc<str>);

/// A workload's name, and its tenant.
type Called = (Rc<str>, Id);

pub(crate) fn state(s: State) -> api::State {
    match s {
        State::Live => api::State::Live,
        State::Retiring => api::State::Retiring,
        State::Retired => api::State::Retired,
    }
}

fn text_map(of: &api::Json) -> Facts {
    of.as_object().into_iter().flatten().filter_map(|(name, v)| Some((name.clone(), v.as_str()?.to_owned()))).collect()
}

/// The types of the records that a fact tells of, and nothing of what they hold. A type is a word in
/// capitals, which no address, host or word of ours is.
fn types(records: &str) -> String {
    let is_type = |w: &&str| w.starts_with(|c: char| c.is_ascii_uppercase()) && w.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit());
    let all: BTreeSet<&str> = records.split([' ', ',']).filter(is_type).collect();
    if all.is_empty() { "another type".to_owned() } else { all.into_iter().collect::<Vec<_>>().join(", ") }
}

pub(crate) fn rev(n: u64) -> Rev {
    Rev { generation: 1, n }
}

/// Of a kind of decision, those that stand.
pub(crate) fn of_kind<'a>(rows: &'a [Seen], kind: &str) -> impl Iterator<Item = &'a Seen> {
    rows.iter().filter(move |r| r.kind == kind)
}

fn is_open(d: &Seen) -> bool {
    d.kind == "diagnosis" && d.text("state") == "open"
}

impl<'a> Sight<'a> {
    pub fn new(asker: &'a Asker, q: &'a Inquiry<'a>) -> Sight<'a> {
        Sight { asker, q, tenants: RefCell::default(), open: RefCell::default(), called: RefCell::default(), on: RefCell::default() }
    }

    pub fn look(&self) -> &'a Look<'a> {
        self.q.look()
    }

    /// The index of what this answer shows.
    pub fn index(&self) -> Index {
        Index { generation: self.look().generation.0, n: self.look().point.0 }
    }

    pub fn times(&self) -> &'a Times {
        self.q.times()
    }

    pub fn clocks(&self) -> (i64, i64) {
        (self.q.now().wall, self.q.now().running)
    }

    /// A time on the running clock, by the wall clock.
    fn wall(&self, running: i64) -> i64 {
        self.q.now().wall.saturating_sub(self.q.now().running.saturating_sub(running))
    }

    /// A tenant's path, and whether they may read it.
    pub fn tenant(&self, id: Id) -> Result<(Rc<str>, bool), String> {
        if let Some((path, sees)) = self.tenants.borrow().get(&id) {
            return Ok((Rc::clone(path), *sees));
        }
        let at: (Rc<str>, bool) = (self.look().path(id)?.into(), self.asker.sees(&self.look().above(id)?));
        self.tenants.borrow_mut().insert(id, at.clone());
        Ok(at)
    }

    pub fn brief(&self, o: &Seen) -> Result<Brief, String> {
        Ok(Brief { kind: o.kind.clone(), name: o.name.clone(), id: api::Id(o.id), tenant: self.tenant(o.tenant)?.0.to_string(), state: state(o.state) })
    }

    /// Whom a route lets in, by the one function that a gateway is sent them by. The members whose
    /// role is on a tenant that the asker may not read are counted.
    pub fn lets_in(&self, o: &Seen) -> Result<Option<LetsIn>, String> {
        if o.kind != "route" || !o.live() {
            return Ok(None);
        }
        let mut is = LetsIn { who: o.text("who").to_owned(), ..LetsIn::default() };
        is.groups = o.value("groups").as_array().into_iter().flatten().filter_map(|g| g.as_str().map(str::to_owned)).collect();
        if is.who == "members" {
            let (members, line) = (self.look().members()?, self.look().above(o.tenant)?);
            let mut seen = BTreeSet::new();
            for t in &line {
                if self.tenant(*t)?.1 {
                    seen.extend(members.on(*t));
                }
            }
            is.more = (members.of(line).len() - seen.len()) as u64;
            for id in seen {
                is.members.extend(self.look().object(id)?.map(|a| a.name));
            }
            is.members.sort();
        }
        is.words = words::lets_in(&is);
        Ok(Some(is))
    }

    // ---- What is wrong. ----

    /// These are the diagnoses and the instances of what they are about, so neither is looked for.
    /// Gives the open ones.
    pub fn knows(&self, mut all: Vec<Seen>) -> Vec<Rc<Seen>> {
        {
            let mut on = self.on.borrow_mut();
            on.extend(all.iter().filter(|r| r.kind == "diagnosis").filter_map(|d| Some((d.target?, None))));
            on.extend(all.iter().filter(|r| r.kind == "instance").filter_map(|i| Some((i.target?, Some((i.id, Rc::from(i.text("node"))))))));
        }
        all.retain(is_open);
        let all: Vec<Rc<Seen>> = all.into_iter().map(Rc::new).collect();
        self.open.borrow_mut().extend(all.iter().filter_map(|d| Some((d.target?, Some(Rc::clone(d))))));
        all
    }

    fn open(&self, about: Id) -> Result<Option<Rc<Seen>>, String> {
        if let Some(d) = self.open.borrow().get(&about) {
            return Ok(d.clone());
        }
        let d = self.look().decisions(about)?.into_iter().find(is_open).map(Rc::new);
        self.open.borrow_mut().insert(about, d.clone());
        Ok(d)
    }

    /// What an object's node leaves unknown: it has said nothing since the control plane started.
    fn not_known(&self, of: Id) -> Result<Option<String>, String> {
        let known = self.on.borrow().get(&of).cloned();
        let on = match known {
            Some(on) => on,
            None => of_kind(&self.look().decisions(of)?, "instance").next().map(|i| (i.id, Rc::from(i.text("node")))),
        };
        self.on.borrow_mut().insert(of, on.clone());
        let Some((instance, node)) = on else { return Ok(None) };
        Ok(match self.node_state(self.look().node_of(instance)?)? {
            NodeState::NotYet => Some(words::not_known(&node)),
            NodeState::Heard { .. } | NodeState::Silent { .. } | NodeState::Gone => None,
        })
    }

    fn called(&self, id: Id) -> Result<Option<Called>, String> {
        if let Some(w) = self.called.borrow().get(&id) {
            return Ok(w.clone());
        }
        let w = self.look().object(id)?.map(|w| (Rc::from(w.name), w.tenant));
        self.called.borrow_mut().insert(id, w.clone());
        Ok(w)
    }

    /// The workload that a diagnosis leads to, by its facts.
    fn leads_to(facts: &Facts) -> Option<Id> {
        parse_id(facts.get("callee_id")?)
    }

    /// The facts as they may be told, and as they go into words.
    fn told_facts(&self, code: &str, mut facts: Facts) -> Result<(Facts, Facts), String> {
        match code {
            _ if self.asker.root() => {}
            // The node is one that serves the gateway, and need have nothing of the asker's on it.
            "R0212" => facts.retain(|name, _| name != "node" && name != "gateway"),
            // What a zone holds may be in no public answer, such as an address behind a proxy, and whoever
            // makes routes can ask for any name of it.
            "R0213" => facts.iter_mut().filter(|(name, _)| *name == "holds" || *name == "want").for_each(|(_, records)| *records = types(records)),
            _ => {}
        }
        let hidden = match Self::leads_to(&facts) {
            Some(id) => self.called(id)?.map(|(_, tenant)| self.tenant(tenant)).transpose()?.is_none_or(|(_, sees)| !sees),
            None => facts.contains_key("callee_id"),
        };
        if !hidden {
            return Ok((facts.clone(), facts));
        }
        facts.retain(|name, _| !CALLEE.contains(&name.as_str()));
        let mut said = facts.clone();
        said.insert("callee".into(), OTHERS.into());
        Ok((facts, said))
    }

    /// The problem that a code and its facts come to. `since` is by the wall clock.
    pub fn problem(&self, of: &Seen, code: &str, facts: Facts, since: i64) -> Result<Problem, String> {
        let (facts, said) = self.told_facts(code, facts)?;
        let def = self.look().defined(of.id)?.ok_or("an object with a diagnosis is not there")?;
        let told = def.diagnoses.iter().map(Declared).find(|d| d.code() == code).map(|d| d.told(&said)).unwrap_or_default();
        let brief = self.brief(of)?;
        let next = self.next(&brief, code, &facts);
        let words = if told.words.is_empty() { code.to_owned() } else { told.words };
        Ok(Problem { tenant: brief.tenant, kind: brief.kind, name: brief.name, id: brief.id, code: code.to_owned(), title: told.title, since, facts, words, help: told.help, not_known: None, cause: None, next })
    }

    /// A stored one, without what it comes from.
    fn stored(&self, d: &Seen) -> Result<Problem, String> {
        let about = d.target.ok_or("a diagnosis is about no object")?;
        let of = self.look().object(about)?.ok_or("the object of a diagnosis is not there")?;
        let since = self.look().written(d.index)?.map_or(0, |w| w.wall);
        let mut facts = text_map(d.value("facts"));
        // No run writes these there, or each would write one row more.
        if d.text("code") == "R0307" {
            let its = self.backed_up(&of)?;
            facts.extend(its.newest_at.map(|at| ("age".to_owned(), (self.clocks().0 - at).max(0).to_string())));
            facts.extend((its.failures > 0).then(|| ("failures".to_owned(), its.failures.to_string())));
        }
        if d.text("code") == "R0113" && self.look().held_by_restore(&of)?.is_some() {
            let volumes = self.look().refs(&of, "mounts")?.to.into_values().map(|id| self.look().object(id)).collect::<Result<Vec<_>, _>>()?;
            let its = volumes.into_iter().flatten().find(|v| !v.text("from_node").is_empty());
            facts.extend(its.map(|v| ("restore".to_owned(), v.name)));
        }
        let mut p = Problem { not_known: self.not_known(about)?, ..self.problem(&of, d.text("code"), facts, since)? };
        // It stands until the workload is ready or has another, also while a newer revision starts.
        if of.kind == "workload" && d.text("target_rev") != rev_text(of.rev) {
            p.words += &words::of_earlier(d.text("target_rev"), &rev_text(of.rev));
        }
        Ok(p)
    }

    /// A stored one, with the deepest that is known of what it comes from.
    pub fn known(&self, d: &Rc<Seen>) -> Result<Problem, String> {
        Ok(Problem { cause: self.cause(d)?, ..self.stored(d)? })
    }

    fn cause(&self, d: &Rc<Seen>) -> Result<Option<Cause>, String> {
        let (mut at, mut on_the_way) = (Rc::clone(d), BTreeSet::new());
        on_the_way.extend(d.target);
        let (mut through, mut steps): (Vec<String>, u64) = (Vec::new(), 0);
        let is = loop {
            let Some(id) = Self::leads_to(&text_map(at.value("facts"))) else { break CauseIs::Problem };
            let Some((name, tenant)) = self.called(id)? else { break CauseIs::NotKnown };
            if !self.tenant(tenant)?.1 {
                break CauseIs::OtherTenant;
            }
            steps += 1;
            if through.len() < NAMED {
                through.push(name.to_string());
            }
            if !on_the_way.insert(id) {
                break CauseIs::Cycle;
            }
            match self.open(id)? {
                Some(next) => at = next,
                None => break CauseIs::NotKnown,
            }
        };
        if is == CauseIs::Problem && steps == 0 {
            return Ok(None);
        }
        let problem = if is == CauseIs::Problem { Some(Box::new(self.stored(&at)?)) } else { None };
        let first = problem.as_ref().and_then(|p| Some((p.code.as_str(), p.words.lines().next()?)));
        let words = words::cause(is, &through, steps, first);
        Ok(Some(Cause { is, words, through, steps, problem }))
    }

    /// Commands that show more, the most telling first. Each runs as it stands, so there is none
    /// for an object that the asker may not read.
    fn next(&self, o: &Brief, code: &str, facts: &Facts) -> Vec<String> {
        if !self.asker.sees_kind(&o.kind) {
            return Vec::new();
        }
        let of = |verb: &str, kind: &str, name: &str, tenant: &str| format!("nextgen {verb} {kind} {name} --tenant {tenant}");
        let node = facts.get("node").filter(|_| self.asker.root() && !facts.contains_key("removed")).map(|n| of("explain", "node", n, "root"));
        let volume = facts.get("volume").map(|v| of("explain", "volume", v, &o.tenant));
        let first = match code {
            // Why it ended, or does not listen, is in what it printed.
            "R0102" | "R0103" | "R0104" | "R0105" | "R0121" => Some(of("logs", &o.kind, &o.name, &o.tenant)),
            // What is declared is what to change.
            "R0106" | "R0108" | "R0110" => None,
            "R0113" if facts.contains_key("restore") => facts.get("restore").map(|v| format!("nextgen volume restore {v} --tenant {}", o.tenant)),
            "R0113" | "R0119" => Some(of("history", &o.kind, &o.name, &o.tenant)),
            "R0107" => facts.get("callee").map(|callee| of("explain", "workload", callee, &o.tenant)),
            "R0111" => node.or(volume),
            "R0112" => volume,
            "R0117" => node,
            "R0120" if self.asker.root() => Some("nextgen list node --tenant root".to_owned()),
            "R0501" => Some(format!("nextgen secret show {} --tenant {}", o.name, o.tenant)),
            "R0307" | "R0308" => Some(format!("nextgen backup list --volume {} --tenant {}", o.name, o.tenant)),
            // Its node, or an outside system, is what says why.
            _ => Some(of("explain", &o.kind, &o.name, &o.tenant)),
        };
        first.into_iter().chain([of("get", &o.kind, &o.name, &o.tenant)]).collect()
    }

    // ---- What became of a revision. ----

    /// The outcome of an object's revision, given as the revision has it.
    pub fn outcome(&self, o: &Seen) -> Result<Outcome, String> {
        let of = |state, why: String, diagnosis| Outcome { kind: o.kind.clone(), name: o.name.clone(), id: api::Id(o.id), rev: rev(o.rev), state, why, diagnosis, not_known: None };
        let def = self.look().defined(o.id)?.ok_or("an object that was written is not there")?;
        if def.converges == Converges::Commit {
            return Ok(of(OutcomeState::Converged, "it is so since its changeset was committed".into(), None));
        }
        let rows = self.look().decisions(o.id)?;
        let its = |r: &Seen| r.kind == "outcome" && r.text("target_rev") == rev_text(o.rev);
        // An object keeps its newest outcomes, and those before are in the store's history.
        let row = match rows.iter().find(|r| its(r)) {
            Some(r) => Some(r.clone()),
            None => self.look().past_decisions(o.id)?.into_iter().find(its),
        };
        let evidence = row.as_ref().map(|r| text_map(r.value("evidence"))).unwrap_or_default();
        let is = row.as_ref().map(|r| (r.text("state"), r.text("reason"), r.text("superseded_by")));
        let (state, why, diagnosis) = match is {
            None | Some(("progressing", ..)) => self.progress(o, &rows)?,
            Some((state, reason, by)) => self.decided(o, state, reason, by, &evidence)?,
        };
        let not_known = match state {
            OutcomeState::Converged | OutcomeState::Failed => self.not_known(o.id)?,
            // What replaced it is known, and what is waited for says itself what is not.
            OutcomeState::Superseded | OutcomeState::Progressing => None,
        };
        Ok(Outcome { not_known, ..of(state, why, diagnosis) })
    }

    /// What a decided outcome says, by its fields.
    pub fn decided(&self, o: &Seen, state: &str, reason: &str, by: &str, evidence: &Facts) -> Result<(OutcomeState, String, Option<String>), String> {
        let fact = |name: &str| evidence.get(name).map(String::as_str);
        Ok(match (state, reason) {
            ("converged", _) => (OutcomeState::Converged, words::converged(evidence), None),
            ("superseded", _) => (OutcomeState::Superseded, format!("changeset {by} replaced it first"), None),
            ("failed", "diagnosed") => {
                let facts = fact("facts").and_then(|f| serde_json::from_str(f).ok()).map(|f| text_map(&f)).unwrap_or_default();
                let code = fact("code").unwrap_or_default();
                let p = self.problem(o, code, facts, 0)?;
                (OutcomeState::Failed, p.words.lines().next().unwrap_or_default().to_owned(), Some(code.to_owned()))
            }
            // A state that a later release added has not converged as far as this one knows.
            (_, reason) => (OutcomeState::Failed, words::failed(if reason.is_empty() { state } else { reason }, fact("node")), None),
        })
    }

    /// What a revision that is not decided waits for.
    fn progress(&self, o: &Seen, rows: &[Seen]) -> Result<(OutcomeState, String, Option<String>), String> {
        let is = OutcomeState::Progressing;
        if let Some(d) = rows.iter().find(|r| is_open(r) && r.text("target_rev") == rev_text(o.rev)) {
            let p = self.stored(d)?;
            return Ok((is, p.words.lines().next().unwrap_or_default().to_owned(), Some(p.code)));
        }
        let why = match of_kind(rows, "instance").next() {
            Some(i) => {
                // Whoever waits is told what changes, and not a figure that is another at each look.
                let i = self.instance_with(i, rows, false)?;
                // Its node starts nothing of it before it has each of its volumes for it.
                let waits = matches!((i.doing, i.node_state), (None, NodeState::Heard { .. }));
                let volumes = if waits { self.volumes(o, rows)? } else { Vec::new() };
                [i.words].into_iter().chain(volumes.into_iter().filter(|x| x.data != Some(DataIs::Made)).map(|x| x.words)).collect::<Vec<_>>().join("; ")
            }
            None if o.live() => "it is on no node yet".to_owned(),
            None => "it is deleted, and its controllers have not come to it yet".to_owned(),
        };
        Ok((is, why, None))
    }

    // ---- What runs. ----

    pub fn node_state(&self, node: Option<Id>) -> Result<NodeState, String> {
        Ok(match node.map(|n| self.q.state(n)).transpose()? {
            None | Some(ng_control::NodeState::Gone) => NodeState::Gone,
            Some(ng_control::NodeState::NotYet) => NodeState::NotYet,
            Some(ng_control::NodeState::Heard { since }) => NodeState::Heard { since: self.wall(since) },
            Some(ng_control::NodeState::Silent { since }) => NodeState::Silent { since: self.wall(since) },
        })
    }

    /// An instance as the store has it, beside what its node says of it now. `rows` are the
    /// decisions about its workload.
    pub fn instance(&self, i: &Seen, rows: &[Seen]) -> Result<InstanceNow, String> {
        self.instance_with(i, rows, true)
    }

    /// `figures`: whether its words have how long it has been ready and the memory it uses.
    fn instance_with(&self, i: &Seen, rows: &[Seen], figures: bool) -> Result<InstanceNow, String> {
        let (node, generation) = (i.text("node"), u64::try_from(i.int("generation")).unwrap_or(0));
        let id = self.look().node_of(i.id)?;
        let node_state = self.node_state(id)?;
        let said = id.map(|id| self.q.executions(id, i.id)).transpose()?.flatten();
        let last = said.iter().flatten().rfind(|e| e.generation == generation);
        let given = |p: &Seen, name: &str| u64::try_from(p.int(name)).unwrap_or(0);
        let (mut doing, mut ready_for_ms, mut memory, mut said_of_it) = (None, None, None, None);
        if let Some(e) = last {
            doing = Some(match &e.phase {
                Phase::Fetching => Doing::Fetching,
                Phase::Starting => Doing::Starting,
                Phase::Running { readiness, memory: m } => {
                    memory = of_kind(rows, "placement").next().map(|p| Memory { declared: given(p, "memory"), limit: given(p, "limit"), used: m.used, peak: m.peak });
                    match readiness {
                        Readiness::Ready { for_ms } => {
                            ready_for_ms = Some(*for_ms);
                            Doing::Ready
                        }
                        Readiness::NotReady { .. } => Doing::NotReady,
                    }
                }
                Phase::Stopping => Doing::Stopping,
                Phase::Ended => Doing::Ended,
                Phase::Failed(fault) => {
                    said_of_it = self.node_said(fault);
                    Doing::Failed
                }
            });
        }
        let last_end = last_end(i, generation);
        let now = match node_state {
            NodeState::Heard { .. } => words::doing(node, generation, doing, ready_for_ms.filter(|_| figures)),
            NodeState::NotYet | NodeState::Silent { .. } | NodeState::Gone => words::node_state(node, node_state),
        };
        // The one before runs on until the next can start.
        let before = said.iter().flatten().rfind(|e| e.generation < generation && matches!(e.phase, Phase::Running { .. }));
        let before = before.filter(|_| matches!(node_state, NodeState::Heard { .. })).map(|e| words::before(e.generation, matches!(e.phase, Phase::Running { readiness: Readiness::Ready { .. }, .. })));
        // How one ended is told until a later one has been ready for as long as counts.
        let settled = ready_for_ms.is_some_and(|ms| i64::try_from(ms).is_ok_and(|ms| ms >= self.q.times().settle)).then_some(generation);
        let worked = settled.or(u64::try_from(i.int("ready_generation")).ok()).unwrap_or(0);
        let ended = last_end.as_ref().filter(|e| e.generation >= worked).map(|e| e.words.clone());
        let other = match (id, last) {
            (Some(node), Some(ExecState { runtime: Some(on), phase: Phase::Running { .. }, .. })) => {
                let on: String = on.0.iter().map(|b| format!("{b:02x}")).collect();
                self.look().referring(node, "node_facts", "node")?.iter().any(|f| f.text("runtime_id") != on).then(words::other_runtime)
            }
            _ => None,
        };
        let of = [words::instance_state(i.text("state")), Some(now), other, before, said_of_it, memory.filter(|_| figures).map(words::memory), ended];
        let words = of.into_iter().flatten().collect::<Vec<_>>().join("; ");
        Ok(InstanceNow { name: i.name.clone(), id: api::Id(i.id), node: node.to_owned(), generation, state: i.text("state").to_owned(), node_state, doing, ready_for_ms, memory, last_end, words })
    }

    /// What a node or its tool said beside a fault. It may name what is the node's own, so whoever
    /// does not read the root is told what of it is in the diagnosis.
    pub fn node_said(&self, fault: &Fault) -> Option<String> {
        self.said_beside(fault.detail.as_ref())
    }

    /// The same of a run of backups and one volume in it.
    pub fn said_of_run(&self, run: &Seen, volume: Id) -> Option<String> {
        self.said_beside(self.q.beside(parse_id(run.text("node_id"))?, run.id, volume))
    }

    fn said_beside(&self, detail: Option<&Detail>) -> Option<String> {
        detail.filter(|_| self.asker.root()).map(|d| words::node_said(&d.to_string()))
    }

    /// Where the data is of a volume, or of those that a workload mounts, beside what their nodes say
    /// of them now. `rows` are the decisions about it.
    pub fn volumes(&self, o: &Seen, rows: &[Seen]) -> Result<Vec<VolumeNow>, String> {
        match o.kind.as_str() {
            "volume" => of_kind(rows, "volume_node").map(|on| self.volume(o, on)).collect(),
            "workload" => {
                let mut out = Vec::new();
                for id in self.look().refers_to(o.id, Some("mounts"))? {
                    let volume = self.look().object(id)?.ok_or("a volume that is mounted is not there")?;
                    for on in of_kind(&self.look().decisions(id)?, "volume_node") {
                        out.push(self.volume(&volume, on)?);
                    }
                }
                Ok(out)
            }
            _ => Ok(Vec::new()),
        }
    }

    pub fn volume(&self, volume: &Seen, on: &Seen) -> Result<VolumeNow, String> {
        let (node, state) = (on.text("node"), on.text("state"));
        let id = self.look().node_of(on.id)?;
        let node_state = self.node_state(id)?;
        let phase = id.map(|id| self.q.data(id, volume.id)).transpose()?.flatten();
        let (mut reason, mut said) = ("", None);
        let data = phase.map(|p| match p {
            VolumePhase::NotReady => DataIs::NotReady,
            VolumePhase::Making { .. } => {
                said = self.making(p);
                DataIs::NotReady
            }
            VolumePhase::Made => DataIs::Made,
            VolumePhase::Mounted => DataIs::Mounted,
            VolumePhase::Aside => DataIs::Aside,
            VolumePhase::Gone => DataIs::Gone,
            VolumePhase::Failed(fault) => {
                (reason, said) = (volume_reason(&fault.reason), self.node_said(fault));
                DataIs::Failed
            }
        });
        let until = (state == "aside").then(|| self.wall(on.int("due_ms")));
        let words = words::data(&words::Data { volume: &volume.name, node, state, node_state, is: data, reason, until: until.map(|at| (at, at - self.q.now().wall)) });
        let words = [Some(words), said].into_iter().flatten().collect::<Vec<_>>().join("; ");
        Ok(VolumeNow { name: volume.name.clone(), id: api::Id(volume.id), node: node.to_owned(), state: state.to_owned(), node_state, data, until, words })
    }

    // ---- What controllers say. ----

    /// The nodes that an object's own rows refer to: where its instance is, and its volumes.
    pub fn its_nodes(&self, o: &Seen, rows: &[Seen]) -> Result<BTreeSet<Id>, String> {
        let mut on: Vec<Id> = rows.iter().chain([o]).filter(|r| r.fields().contains_key("node")).map(|r| r.id).collect();
        if o.kind == "workload" {
            for volume in self.look().refers_to(o.id, Some("mounts"))? {
                on.extend(of_kind(&self.look().decisions(volume)?, "volume_node").map(|r| r.id));
            }
        }
        let ids = on.into_iter().map(|row| self.look().node_of(row)).collect::<Result<Vec<_>, _>>()?;
        Ok(ids.into_iter().flatten().collect())
    }

    fn waits_for(&self, its: &BTreeSet<Id>, until: &[Until]) -> Result<Vec<WaitsFor>, String> {
        let mut out = Vec::new();
        for u in until {
            let w = match u {
                Until::Time { at, clock } => WaitsFor::Time { at: *at, clock: if *clock == Clock::Wall { api::Clock::Wall } else { api::Clock::Running } },
                Until::Node(node) | Until::Applied { node, .. } => {
                    let may = self.asker.root() || its.contains(node);
                    WaitsFor::Node { name: if may { self.look().object(*node)?.map(|n| n.name) } else { None } }
                }
                Until::Row(id) => match self.look().object(*id)? {
                    // Such a wait is for the turn of a copy that is set aside, and is there only while
                    // its volume group has little free. What a node has free is the root's to know.
                    Some(o) if o.kind == "volume_node" && !self.asker.root() => continue,
                    Some(o) if self.tenant(o.tenant)?.1 && self.asker.sees_kind(&o.kind) => WaitsFor::Row { kind: Some(o.kind), name: Some(o.name) },
                    // Its kind may be that tenant's own, and is not told either.
                    Some(_) | None => WaitsFor::Row { kind: None, name: None },
                },
                Until::Room { memory, volumes } => WaitsFor::Room { memory: *memory, volumes: *volumes },
            };
            // Nodes with no name are told as one, however many there are.
            if !out.contains(&w) {
                out.push(w);
            }
        }
        Ok(out)
    }

    /// Why something is decided. The node of a placement that is not stored yet, a first one or one
    /// in the place of a removed node, is the cluster's own affair.
    fn reason(&self, d: &Decision) -> String {
        let first = d.rows.iter().any(|r| matches!(r, DecisionRow::Insert { kind, .. } if kind == "instance"));
        let moves = d.rows.iter().any(|r| matches!(r, DecisionRow::Update { fields, .. } if fields.contains_key("node")));
        match (first, moves) {
            _ if self.asker.root() => d.reason.clone(),
            (true, _) => "its first placement".to_owned(),
            (_, true) => "its placement on another node, since its own was removed".to_owned(),
            (_, _) => d.reason.clone(),
        }
    }

    /// What a controller answered. `its` are the nodes that may be named beside the reader's own
    /// right.
    pub fn says(&self, its: &BTreeSet<Id>, s: &ng_control::Says) -> Result<Says, String> {
        Ok(match s {
            ng_control::Says::Answer(Answer::Nothing { why }) => Says::Nothing { why: why.clone() },
            ng_control::Says::Answer(Answer::Wait { until, why }) => Says::Waits { why: why.clone(), until: self.waits_for(its, until)? },
            ng_control::Says::Answer(Answer::Step { system, why, .. }) => Says::Steps { system: (*system).to_owned(), why: why.clone() },
            ng_control::Says::Answer(Answer::Write(d)) => Says::Decides { reason: self.reason(d) },
            ng_control::Says::Held { until, budget, refill_ms, decision } => Says::Held { until: self.wall(*until), budget: *budget, refill_ms: *refill_ms, reason: self.reason(decision) },
            ng_control::Says::Failed(why) if self.asker.root() => Says::Failed { why: why.clone() },
            ng_control::Says::Failed(_) => Says::Failed { why: "the control plane came to a fault, which its log and whoever reads the root can see".into() },
            ng_control::Says::NotBuilt => Says::NotBuilt,
        })
    }

    pub fn controllers(&self, o: &Seen, rows: &[Seen]) -> Result<Vec<api::Asked>, String> {
        let (its, mut last) = (self.its_nodes(o, rows)?, self.q.last(o.id)?);
        let mut out = Vec::new();
        for a in self.q.asked(o.id, Side::Now)? {
            let now = self.says(&its, &a.says)?;
            let words = format!("{} {}", a.controller, words::says(&now, self.clocks()));
            let last = last.remove(&a.controller).map(|l| api::Last { index: Index { generation: self.index().generation, n: l.index.0 }, at: l.at, reason: l.reason });
            out.push(api::Asked { controller: a.controller, last, now, words });
        }
        Ok(out)
    }

    /// What of an object could not be sent to a node.
    pub fn left_out(&self, o: &Seen, rows: &[Seen]) -> Result<Vec<api::LeftOut>, String> {
        let its = self.its_nodes(o, rows)?;
        let mut out = Vec::new();
        for (node, LeftOut { item, why, .. }) in self.q.left_out(o.id) {
            let root = self.asker.root();
            let name = if root || its.contains(&node) { self.look().object(node)?.map(|n| n.name) } else { None };
            let why = if root { words::clean(why) } else { "it, or a part of it, could not be made for its node".to_owned() };
            out.push(api::LeftOut { node: name, item: item_name(*item).to_owned(), why });
        }
        Ok(out)
    }
}

fn item_name(item: ItemId) -> &'static str {
    match item {
        ItemId::Instance(_) => "instance",
        ItemId::Volume(_) => "volume",
        ItemId::SecretVersion { .. } => "secret version",
        ItemId::Gateway(_) => "gateway",
        ItemId::Route(_) => "route",
        ItemId::Certificate(_) => "certificate",
        ItemId::SignIn(_) | ItemId::LiveSignIn(_) => "sign-in",
        ItemId::Call { .. } => "call",
        ItemId::Backup(_) => "backup",
    }
}

/// How an instance ended last, as its row has it.
fn last_end(i: &Seen, generation: u64) -> Option<LastEnd> {
    let end = text_map(i.value("last_end"));
    let number = |name: &str| end.get(name).and_then(|v| v.parse::<u64>().ok());
    let is = |name: &str| end.get(name).is_some_and(|v| v == "true");
    let short = |name: &str| number(name).and_then(|n| u8::try_from(n).ok());
    let how = short("code").map(Ended::Code).or(short("signal").map(Ended::Signal)).unwrap_or(Ended::Lost);
    let (of, ends) = (number("generation")?, end.get("ends").map_or(0, |e| e.split_whitespace().count() as u64));
    // An end that no new generation followed is one after which its node started it again.
    let again = if of == generation && i.text("state") == "placed" { ends } else { ends.saturating_sub(1) };
    let e = words::End {
        how,
        generation: of,
        node: end.get("node").map_or("", String::as_str),
        at: end.get("ended_at_ms").and_then(|v| v.parse().ok()).unwrap_or(0),
        ran_ms: number("ran_ms").unwrap_or(0),
        was_ready: is("was_ready"),
        out_of_memory: is("out_of_memory"),
        process_limit: is("process_limit"),
        again: (again > 0).then_some((again, ends < COUNTED)),
    };
    let words = words::end(&e);
    Some(LastEnd { generation: of, how, at: e.at, ran_ms: e.ran_ms, was_ready: e.was_ready, out_of_memory: e.out_of_memory, process_limit: e.process_limit, ends, words })
}
