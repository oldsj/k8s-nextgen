//! From a hello to a session: who the node is, whether it may have one, and its number. What the
//! store says of the node is written when it changed and not for each session.

use crate::bulk::Beside;
use crate::{EXPIRES, Open, PING, Seat, Sessions, message};
use ng_control::{Decision, DecisionRow, STALE, Seen, address, id_text};
use ng_crypto::{Exporter, node_signed, random, sha256};
use ng_model::{Gen, Id, Index, Read};
use ng_nodeproto::bounded::Name;
use ng_nodeproto::hello_protocol;
use ng_nodeproto::v1::{Arch, BulkKey, Facts, Hello, HelloBody, Isolation, PROTOCOL, Refusal, SessionNo, ToNode, Welcome, transcript};
use serde_json::{Map, Value as Json, json};
use std::num::NonZeroU32;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{Notify, mpsc};

/// The oldest release of a node this control plane takes.
const OLDEST: u32 = 1;
/// When the store cannot be read or written, a node tries again after this long.
const AGAIN: Refusal = Refusal::NotReady { retry_ms: 1000 };

/// A node's own rows, as they were when it was judged.
struct Known {
    root: Id,
    at: Index,
    generation: Gen,
    /// The term this control plane led in before this was read, and after.
    term: u64,
    cluster_version: u32,
    node: Seen,
    session: Option<Seen>,
    facts: Option<Seen>,
}

/// A node that may have its session. It has its seat from here on.
pub(crate) struct Admitted {
    pub seat: Seat,
    pub name: Name,
    /// What its hello said of itself.
    pub facts: Facts,
    pub welcome: Welcome,
    pub over: Arc<Notify>,
    pub asked: mpsc::Receiver<ToNode>,
}

/// A node that has no session now: what it is told, and what the log is.
pub(crate) struct No {
    pub told: Refusal,
    pub why: &'static str,
}

impl From<Refusal> for No {
    fn from(told: Refusal) -> No {
        let why = match told {
            Refusal::Protocol { .. } => "it speaks another version of the link",
            Refusal::Release { .. } => "its release is older than this cluster takes",
            Refusal::NotAdmitted => "it has not proved that it is that node",
            Refusal::EnrollmentEnded => "the time of its join file is over",
            Refusal::EnrollmentUsed => "its join file was used already, with another key",
            Refusal::Held { .. } => "another process, on this machine or on a copy of it, has that node's session",
            Refusal::NotReady { .. } => "the control plane cannot read or write its store now",
            Refusal::Replaced => "another machine joined as that node",
            Refusal::Removed => "that node was removed",
        };
        No { told, why }
    }
}

/// Whoever is not admitted is told that and no more. The log says which it was.
fn not_admitted(why: &'static str) -> No {
    No { told: Refusal::NotAdmitted, why }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn millis(d: Duration) -> NonZeroU32 {
    u32::try_from(d.as_millis()).ok().and_then(NonZeroU32::new).unwrap_or(NonZeroU32::MIN)
}

impl Sessions {
    pub(crate) async fn admit(&self, payload: &[u8], exporter: &Exporter) -> Result<Admitted, No> {
        let unread = || not_admitted("its first message cannot be read");
        match hello_protocol(payload) {
            Ok(PROTOCOL) => {}
            Ok(_) => return Err(Refusal::Protocol { spoken: vec![PROTOCOL] }.into()),
            Err(_) => return Err(unread()),
        }
        let Hello { body, proof } = message(payload).map_err(|_| unread())?;
        let signed = transcript(exporter, &body).map_err(|_| unread())?;
        if !node_signed(body.key.as_slice(), &signed, proof.as_slice()) {
            return Err(not_admitted("it has not signed with the key that it shows"));
        }
        // The peer holds the key it names. Whether that key is the node's is next.
        let mut opened = self.0.opening.lock().await;
        let known = self.known(&body).await?;
        self.may_join(&known, &body)?;
        if body.release < OLDEST {
            return Err(Refusal::Release { oldest: OLDEST }.into());
        }
        if let Some(open) = self.open_ones().get(&known.node.id)
            && open.run != body.run
        {
            let left = EXPIRES.saturating_sub(open.heard.elapsed());
            return Err(Refusal::Held { for_ms: millis(left).get() }.into());
        }
        let number = SessionNo { generation: known.generation, term: known.term, count: *opened + 1 };
        *opened = number.count;
        self.write(&known, &body, number).await?;
        let bulk_key: [u8; 32] = random().map_err(|_| AGAIN)?;
        let over = Arc::new(Notify::new());
        let (beside, asked) = Beside::new();
        let open = Open { session: number, run: body.run, heard: Instant::now(), bulk_key, over: Arc::clone(&over), beside: Arc::clone(&beside) };
        if let Some(older) = self.open_ones().insert(known.node.id, open) {
            older.over.notify_one();
        }
        let seat = Seat { sessions: self.clone(), node: known.node.id, number, beside };
        let welcome = Welcome {
            session: number,
            cluster_version: known.cluster_version,
            address: address::of_node(known.root, known.node.id),
            prefix: address::prefix(known.root),
            ping_ms: millis(PING),
            expires_ms: millis(EXPIRES),
            bulk_key: BulkKey::new(bulk_key.to_vec()).ok_or(AGAIN)?,
        };
        Ok(Admitted { seat, name: body.node, facts: body.facts, welcome, over, asked })
    }

    async fn known(&self, body: &HelloBody) -> Result<Known, No> {
        let name = body.node.as_str();
        let control = &self.0.control;
        let fault = |e: String| {
            eprintln!("ngd: node {name}: {e}");
            AGAIN
        };
        let term = control.term().map_err(fault)?;
        let key = hex(&sha256(body.key.as_slice()));
        let known = control.read(|look| {
            // By the node's identity: what a removed node of this name left is not its.
            let of = |node: Id, kind| look.referring(node, kind, "node").map(|mut rows| rows.pop());
            let node = look.named("node", name)?;
            let session = node.as_ref().map(|n| of(n.id, "node_session")).transpose()?.flatten();
            // A key is one node's for good, so one that was removed is told so by its key, whether
            // its name is another's by now or no one's.
            if session.as_ref().is_none_or(|s| s.text("key") != key) && look.within(look.root, "node_session")?.iter().any(|s| s.text("state") == "removed" && s.text("key") == key) {
                return Ok(Err(Refusal::Removed.into()));
            }
            let Some(node) = node else { return Ok(Err(not_admitted("there is no node of that name"))) };
            Ok(Ok(Known {
                root: look.root,
                at: look.point,
                generation: look.generation,
                term,
                cluster_version: look.cluster_version,
                facts: of(node.id, "node_facts")?,
                node,
                session,
            }))
        });
        let known = known.await.map_err(fault)?;
        // Another term began while this was read, so another member may have opened a session that
        // is not in it.
        if control.term().map_err(fault)? != term {
            return Err(AGAIN.into());
        }
        known
    }

    /// Whether the key is the one bound to this node, or a join file binds it now.
    fn may_join(&self, known: &Known, body: &HelloBody) -> Result<(), No> {
        let key = hex(&sha256(body.key.as_slice()));
        let bound = known.session.as_ref();
        if bound.is_some_and(|s| s.text("key") == key) {
            return Ok(());
        }
        let until = body.enroll.as_ref().and_then(|t| self.0.join.until(known.node.id.0, t.expose()));
        match until {
            None => Err(not_admitted("its key is not that node's, and it has no join file that this cluster made for the node")),
            Some(_) if bound.is_some() => Err(Refusal::EnrollmentUsed.into()),
            Some(until) if until < self.0.control.wall() => Err(Refusal::EnrollmentEnded.into()),
            Some(_) => Ok(()),
        }
    }

    /// Writes what the store does not say of the node yet: who it is, in which boot and at which
    /// release, with the first session that said so; and what it can do and has. Mostly nothing,
    /// so a network that fails under many nodes costs the store no write.
    async fn write(&self, known: &Known, body: &HelloBody, number: SessionNo) -> Result<(), Refusal> {
        let control = &self.0.control;
        let name = body.node.as_str();
        let fault = |e: String| {
            eprintln!("ngd: node {name}: {e}");
            AGAIN
        };
        let mut rows = Vec::new();
        let mut reads = vec![Read { id: known.node.id, rev: known.node.rev }];
        // The row of a removed node's session stays, so each node's has a name of its own.
        let id = id_text(known.node.id);
        let session_name = format!("{name}/{}", id.get(id.len() - 8..).unwrap_or(&id));
        let mut row = |kind: &str, called: &str, cur: Option<&Seen>, mut fields: Map<String, Json>| -> Result<(), Refusal> {
            rows.push(match cur {
                Some(s) => {
                    reads.push(Read { id: s.id, rev: s.rev });
                    DecisionRow::Update { id: s.id, prev: s.rev, fields }
                }
                None => {
                    fields.retain(|_, v| !v.is_null());
                    fields.insert("node".into(), name.into());
                    DecisionRow::Insert { id: control.fresh().map_err(fault)?, kind: kind.to_owned(), name: called.to_owned(), about: None, fields }
                }
            });
            Ok(())
        };
        let mut session = Map::new();
        session.insert("incarnation".into(), id_text(body.incarnation).into());
        session.insert("agent".into(), format!("release {}", body.release).into());
        session.insert("boot".into(), id_text(body.boot).into());
        session.insert("key".into(), hex(&sha256(body.key.as_slice())).into());
        if known.session.as_ref().is_none_or(|s| session.iter().any(|(name, now)| s.value(name) != now)) {
            session.insert("since_session".into(), number.to_string().into());
            row("node_session", &session_name, known.session.as_ref(), session)?;
        }
        let facts = facts(&body.facts);
        if known.facts.as_ref().is_none_or(|f| differ(f, &facts)) {
            row("node_facts", name, known.facts.as_ref(), facts)?;
        }
        if rows.is_empty() {
            return Ok(());
        }
        let d = Decision { reason: format!("{name} opens session {number}"), reads, rows, own: Vec::new() };
        match control.decide("sessions", known.at, d).await {
            Ok(_) => Ok(()),
            Err(e) if e.code == STALE => Err(AGAIN),
            Err(e) => Err(fault(format!("{} {}", e.code, e.message))),
        }
    }
}

impl Sessions {
    /// Writes what a node said of itself since its hello, when that is another thing than the store
    /// has. An error is worth another try.
    pub(crate) async fn changed(&self, node: Id, now: &Facts) -> Result<(), String> {
        let control = &self.0.control;
        let read = control.read(|look| Ok((look.point, look.referring(node, "node_facts", "node")?.pop())));
        let (at, Some(stored)) = read.await? else { return Err("the store has no facts of it".to_owned()) };
        let now = facts(now);
        if !differ(&stored, &now) {
            return Ok(());
        }
        let row = DecisionRow::Update { id: stored.id, prev: stored.rev, fields: now };
        let d = Decision { reason: format!("{} has other facts", stored.name), reads: vec![Read { id: stored.id, rev: stored.rev }], rows: vec![row], own: Vec::new() };
        control.decide("sessions", at, d).await.map(|_| ()).map_err(|e| format!("{} {}", e.code, e.message))
    }
}

/// The facts as the row `node_facts` has them.
fn facts(f: &Facts) -> Map<String, Json> {
    let arch = match f.arch {
        Arch::Amd64 => "amd64",
        Arch::Arm64 => "arm64",
    };
    let class = |c: &Isolation| match c {
        Isolation::Sandbox => "sandbox",
    };
    let short = |s: &str| s.chars().take(128).collect::<String>();
    let all = json!({
        "arch": arch,
        "kernel": short(&f.kernel),
        "bundle": f.bundle,
        "runtime": short(&f.runtime.version),
        "runtime_id": hex(&f.runtime.id.0),
        "classes": f.classes.iter().map(class).collect::<Vec<_>>(),
        "delivers": f.delivers.iter().map(|d| d.word()).collect::<Vec<_>>(),
        "cpus": f.cpus,
        "memory": {"offered": f.memory.offered, "kept": f.memory.kept},
        "group": f.group.as_ref().map(|g| json!({"used": g.used, "free": g.free})),
        "disk": {"used": f.disk.used, "free": f.disk.free},
    });
    match all {
        Json::Object(m) => m,
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) | Json::Array(_) => Map::new(),
    }
}

/// Whether the facts are other ones in kind, or in size by more than a twentieth of the whole: a
/// disk that fills a little is no news.
fn differ(stored: &Seen, now: &Map<String, Json>) -> bool {
    now.iter().any(|(name, new)| {
        let old = stored.value(name);
        let (Json::Object(o), Json::Object(n)) = (old, new) else { return old != new };
        let whole: u64 = o.values().filter_map(Json::as_u64).sum();
        n.iter().any(|(part, v)| match (o.get(part).and_then(Json::as_u64), v.as_u64()) {
            (Some(a), Some(b)) => a.abs_diff(b) > whole / 20,
            (_, _) => true,
        })
    })
}
