//! Which execution's output a person asks for, and of which node. The bytes come from the node
//! through whoever holds its session: nothing of them is stored, and nothing in them is changed.

use crate::{Few, PRINTING, Views, WAITING, fault, patience};
use ng_apitypes::LogsHead;
use ng_authz::{About, Of, Reads, Reply, come_again, hidden, refusal};
use ng_control::{Inquiry, Seen, parse_id};
use ng_model::Id;
use ng_nodeproto::v1::{ExecId, MAX_CONTENT, OutputFrom};
use std::collections::HashMap;
use std::time::Duration;
use tokio::time::Instant;

/// How long between two looks for more of an output that is followed.
const LOOK: Duration = Duration::from_millis(500);
/// What is sent when nobody says how much.
const USUAL: u32 = 64 << 10;

/// What a node is asked for.
#[derive(Clone, Copy, Debug)]
pub struct Wanted {
    pub node: Id,
    pub exec: ExecId,
    pub from: OutputFrom,
    pub most: u32,
}

/// What it has of that.
#[derive(Debug)]
pub struct Printed {
    /// The position of the first of the bytes, counted from the execution's first.
    pub from: u64,
    /// The execution has ended, and no more comes after these.
    pub ended: bool,
    pub bytes: Vec<u8>,
}

/// An execution of a workload.
struct Found {
    instance: String,
    node: String,
    node_id: Id,
    generation: u64,
    newest: u64,
    /// None: its node alone knows it, and is not heard.
    exec: Option<ExecId>,
}

/// The execution of a generation of a workload's instance, or of the newest that has one. What was
/// on a node that is removed went with it, and is no longer to be had from the next of its name.
fn find(q: &Inquiry<'_>, workload: Id, generation: Option<u64>) -> Result<Option<Found>, String> {
    let rows = q.look().decisions(workload)?;
    let Some(i) = rows.iter().find(|r| r.kind == "instance") else { return Ok(None) };
    let newest = u64::try_from(i.int("generation")).unwrap_or(0);
    let live = |node: Option<Id>| Ok::<_, String>(node.map(|n| q.look().is_live(n)).transpose()?.unwrap_or(false).then_some(node).flatten());
    let found = |generation, exec, node_id, node: &str| Ok(Some(Found { instance: i.name.clone(), node: node.to_owned(), node_id, generation, newest, exec }));
    let wanted = generation.unwrap_or(newest);
    if let Some(on) = live(q.look().node_of(i.id)?)? {
        let node = i.text("node");
        // One before the newest may be stopping there still.
        let said = q.executions(on, i.id)?;
        if said.is_none() && wanted == newest && i.text("state") == "placed" {
            return found(newest, None, on, node);
        }
        if let Some(e) = said.into_iter().flatten().rfind(|e| e.generation == wanted) {
            return found(wanted, Some(e.id), on, node);
        }
        if let Some((g, exec)) = q.past(on, i.id, generation) {
            return found(g, Some(exec), on, node);
        }
    }
    // What ended before the control plane started is known as far as the store has it: not of a
    // generation that another revision replaced.
    let end = |r: &Seen| {
        let end = r.value("last_end");
        let node = (parse_id(end["node_id"].as_str()?)?, end["node"].as_str()?.to_owned());
        Some((end["generation"].as_str()?.parse::<u64>().ok()?, ExecId(parse_id(end["execution"].as_str()?)?), node))
    };
    let mut ended = None;
    q.look().revisions(i.id, |r| {
        ended = end(&r).filter(|(g, ..)| generation.is_none_or(|want| *g == want));
        let before = end(&r).is_some_and(|(g, ..)| generation.is_some_and(|want| g < want));
        ended.is_none() && !before
    })?;
    let Some((g, exec, (on, node))) = ended else { return Ok(None) };
    live(Some(on))?.map_or(Ok(None), |on| found(g, Some(exec), on, &node))
}

fn number<T: std::str::FromStr>(q: &HashMap<String, String>, name: &str) -> Result<Option<T>, Reply> {
    let parse = |v: &String| v.parse().map_err(|_| refusal(400, "A0400", &format!("{name} {v:?} is not a number")));
    q.get(name).map(parse).transpose()
}

impl Views {
    /// The output of an execution of a workload, from a position on. `ask` asks its node. With
    /// `wait_ms` it comes when there is some, when the execution has ended or when that time is
    /// over, and the token is judged again at each look.
    pub async fn logs<F: Future<Output = Result<Printed, Reply>>>(&self, reads: &Reads, token: &str, q: &HashMap<String, String>, ask: impl Fn(Wanted) -> F) -> Result<(LogsHead, Vec<u8>), Reply> {
        let (generation, from) = (number::<u64>(q, "generation")?, number::<u64>(q, "from")?);
        let most = number::<u32>(q, "most")?.unwrap_or(USUAL).min(MAX_CONTENT);
        let until = Instant::now() + patience(q)?;
        let mut waits = None;
        loop {
            let (actor, found) = {
                let asker = reads.ask(token, Of::Workload, q).await?;
                let About::Object { id, .. } = *asker.about() else { return Err(hidden()) };
                let found = self.control.inquire(asker.actor(), None, |q| find(q, id, generation)).await.map_err(|e| fault(&asker, &e))?;
                (asker.actor(), found)
            };
            let Some(f) = found else { return Err(refusal(404, "H0102", "no output of it is known: nothing of it has run, or not this generation, or its node was removed, or another revision replaced it before the control plane started")) };
            let away = || refusal(503, "S0504", &format!("node {} has the output, and is not heard now", f.node));
            let (node, exec) = (f.node_id, f.exec.ok_or_else(away)?);
            let more = |few: &Few, most: usize| few.one(actor, most);
            // A follower whose other asks are at nodes looks again, and one that begins is told.
            let printed = match (more(&self.printing, PRINTING), &waits) {
                (Some(_one), _) => Some(ask(Wanted { node, exec, from: from.map_or(OutputFrom::End, OutputFrom::Byte), most }).await?),
                (None, Some(_)) => None,
                (None, None) => return Err(come_again("Q0103", &format!("you have {PRINTING} asks for output at nodes, as many as you may"), 1000)),
            };
            if let Some(p) = printed
                && (!p.bytes.is_empty() || p.ended || Instant::now() + LOOK >= until)
            {
                let missing = from.map_or(0, |from| p.from.saturating_sub(from));
                let head = LogsHead { instance: f.instance, node: f.node, generation: f.generation, newest: f.newest, execution: ng_apitypes::Id(exec.0), from: p.from, ended: p.ended, missing };
                return Ok((head, p.bytes));
            }
            if waits.is_none() {
                waits = more(&self.waiting, WAITING);
                if waits.is_none() {
                    return Err(come_again("Q0103", &format!("you have {WAITING} questions waiting, as many as you may"), 1000));
                }
            }
            tokio::time::sleep(LOOK).await;
        }
    }
}
