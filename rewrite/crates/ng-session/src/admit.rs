//! From a hello to a session: who the node is, whether it may have one, and the decision that
//! opens it.

use crate::{EXPIRES, Open, PING, Seat, Sessions, message};
use ng_control::{Decision, DecisionRow, STALE, Seen, address, id_text};
use ng_crypto::{Exporter, node_signed, random, sha256};
use ng_model::{Gen, Id, Index, Read};
use ng_nodeproto::bounded::Name;
use ng_nodeproto::hello_protocol;
use ng_nodeproto::v1::{Arch, BulkKey, Facts, Hello, HelloBody, Isolation, PROTOCOL, Refusal, SessionNo, Welcome, transcript};
use serde_json::{Map, Value as Json, json};
use std::num::NonZeroU32;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::Notify;

/// The oldest release of a node this control plane takes.
const OLDEST: u32 = 1;
/// When the store cannot be read or written, a node tries again after this long.
const AGAIN: Refusal = Refusal::NotReady { retry_ms: 1000 };

/// A node's own rows, as they were when it was judged.
struct Known {
    root: Id,
    at: Index,
    cluster_version: u32,
    node: Seen,
    session: Option<Seen>,
    facts: Option<Seen>,
}

/// A node that may have its session. It has its seat from here on.
pub(crate) struct Admitted {
    pub seat: Seat,
    pub name: Name,
    pub welcome: Welcome,
    pub over: Arc<Notify>,
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn millis(d: Duration) -> NonZeroU32 {
    u32::try_from(d.as_millis()).ok().and_then(NonZeroU32::new).unwrap_or(NonZeroU32::MIN)
}

impl Sessions {
    pub(crate) async fn admit(&self, payload: &[u8], exporter: &Exporter) -> Result<Admitted, Refusal> {
        match hello_protocol(payload) {
            Ok(PROTOCOL) => {}
            Ok(_) => return Err(Refusal::Protocol { spoken: vec![PROTOCOL] }),
            Err(_) => return Err(Refusal::NotAdmitted),
        }
        let Hello { body, proof } = message(payload).map_err(|_| Refusal::NotAdmitted)?;
        let signed = transcript(exporter, &body).map_err(|_| Refusal::NotAdmitted)?;
        if !node_signed(body.key.as_slice(), &signed, proof.as_slice()) {
            return Err(Refusal::NotAdmitted);
        }
        // The peer holds the key it names. Whether that key is the node's is next.
        let _one = self.0.opening.lock().await;
        let known = self.known(&body).await?;
        self.may_join(&known, &body)?;
        if body.release < OLDEST {
            return Err(Refusal::Release { oldest: OLDEST });
        }
        if let Some(open) = self.open_ones().get(&known.node.id)
            && open.run != body.run
        {
            let left = EXPIRES.saturating_sub(open.heard.elapsed());
            return Err(Refusal::Held { for_ms: millis(left).get() });
        }
        let number = self.write(&known, &body).await?;
        let bulk_key: [u8; 32] = random().map_err(|_| AGAIN)?;
        let over = Arc::new(Notify::new());
        let open = Open { session: number, run: body.run, heard: Instant::now(), bulk_key, over: Arc::clone(&over) };
        if let Some(older) = self.open_ones().insert(known.node.id, open) {
            older.over.notify_one();
        }
        let seat = Seat { sessions: self.clone(), node: known.node.id, number };
        let welcome = Welcome {
            session: number,
            cluster_version: known.cluster_version,
            address: address::of_node(known.root, known.node.id),
            prefix: address::prefix(known.root),
            ping_ms: millis(PING),
            expires_ms: millis(EXPIRES),
            bulk_key: BulkKey::new(bulk_key.to_vec()).ok_or(AGAIN)?,
        };
        Ok(Admitted { seat, name: body.node, welcome, over })
    }

    async fn known(&self, body: &HelloBody) -> Result<Known, Refusal> {
        let name = body.node.as_str();
        let known = self.0.control.read(|look| {
            let Some(node) = look.named("node", name)? else { return Ok(None) };
            Ok(Some(Known {
                root: look.root,
                at: look.point,
                cluster_version: look.cluster_version,
                node,
                session: look.named("node_session", name)?,
                facts: look.named("node_facts", name)?,
            }))
        });
        match known.await {
            Ok(Some(k)) => Ok(k),
            Ok(None) => Err(Refusal::NotAdmitted),
            Err(e) => {
                eprintln!("ngd: node {name}: {e}");
                Err(AGAIN)
            }
        }
    }

    /// Whether the key is the one bound to this node, or a join file binds it now.
    fn may_join(&self, known: &Known, body: &HelloBody) -> Result<(), Refusal> {
        let key = hex(&sha256(body.key.as_slice()));
        let bound = known.session.as_ref();
        if let Some(s) = bound.filter(|s| s.text("key") == key) {
            return if s.text("state") == "removed" { Err(Refusal::Removed) } else { Ok(()) };
        }
        let until = body.enroll.as_ref().and_then(|t| self.0.join.until(known.node.id.0, t.expose()));
        match until {
            None => Err(Refusal::NotAdmitted),
            Some(_) if bound.is_some() => Err(Refusal::EnrollmentUsed),
            Some(until) if until < self.0.control.wall() => Err(Refusal::EnrollmentEnded),
            Some(_) => Ok(()),
        }
    }

    /// Writes the decision that opens the session. Its index is the session's number.
    async fn write(&self, known: &Known, body: &HelloBody) -> Result<SessionNo, Refusal> {
        let control = &self.0.control;
        let name = body.node.as_str();
        let fault = |e: String| {
            eprintln!("ngd: node {name}: {e}");
            AGAIN
        };
        let mut rows = Vec::new();
        let mut reads = vec![Read { id: known.node.id, rev: known.node.rev }];
        let mut row = |kind: &str, cur: Option<&Seen>, mut fields: Map<String, Json>| -> Result<(), Refusal> {
            rows.push(match cur {
                Some(s) => {
                    reads.push(Read { id: s.id, rev: s.rev });
                    DecisionRow::Update { id: s.id, prev: s.rev, fields }
                }
                None => {
                    fields.insert("node".into(), name.into());
                    DecisionRow::Insert { id: control.fresh().map_err(fault)?, kind: kind.to_owned(), name: name.to_owned(), fields }
                }
            });
            Ok(())
        };
        let mut session = Map::new();
        session.insert("incarnation".into(), id_text(body.incarnation).into());
        session.insert("agent".into(), format!("release {}", body.release).into());
        session.insert("boot".into(), id_text(body.boot).into());
        session.insert("key".into(), hex(&sha256(body.key.as_slice())).into());
        // The session before this one, so that each one is a change of the row.
        session.insert("since_session".into(), known.session.as_ref().map_or(String::new(), |s| format!("1.{}", s.index.0)).into());
        row("node_session", known.session.as_ref(), session)?;
        let facts = facts(&body.facts);
        if known.facts.as_ref().is_none_or(|f| differ(f, &facts)) {
            row("node_facts", known.facts.as_ref(), facts)?;
        }
        let d = Decision { reason: format!("{name} opens a session"), reads, rows };
        match control.decide("sessions", known.at, d).await {
            Ok(opened) => Ok(SessionNo { generation: Gen(1), opened }),
            Err(e) if e.code == STALE => Err(AGAIN),
            Err(e) => Err(fault(format!("{} {}", e.code, e.message))),
        }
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
        "runtime": short(&f.runtime),
        "classes": f.classes.iter().map(class).collect::<Vec<_>>(),
        "cpus": f.cpus,
        "memory": {"offered": f.memory.offered, "kept": f.memory.kept},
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
