//! The connection for contents and output, beside a node's session: declared files go out on it,
//! and what executions wrote comes in. A session has one of them, the newest that proved it, and it
//! ends with the session.

use crate::set::hash_of;
use crate::{ANSWERS_WITHIN, Sessions, Wire, message, next, send, write};
use ng_control::{Control, content_bytes};
use ng_crypto::{Exporter, hmac_sha384_holds, sha256};
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::UpTo;
use ng_nodeproto::frame::{Decoder, MAX_FRAME};
use ng_nodeproto::v1::{BulkAnswer, BulkAsk, BulkOpen, Content, ExecId, MAX_CONTENT, OutputFrom, ToNode};
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use tokio::io::AsyncReadExt;
use tokio::sync::{Semaphore, mpsc, oneshot, watch};

/// How many asks for output a session answers at once. Its node takes them one after another.
const AT_ONCE: usize = 8;

/// A part of what an execution wrote.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Output {
    /// The position of the first byte here, counted from the execution's first.
    pub from: u64,
    pub bytes: Vec<u8>,
    /// The execution has ended, and nothing comes after these. Of one that the node has not, or
    /// has no more, it is all there is.
    pub ended: bool,
}

/// Why there is no output to give.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoOutput {
    /// The node has no session.
    NodeAway,
    /// Its session has as many asks as it answers at once.
    Busy,
    /// It has a session, and sent nothing in time.
    NoAnswer,
}

/// Who waits for output, and how much it takes at most.
struct Waits {
    most: u32,
    to: oneshot::Sender<Output>,
}

/// What a session has going beside its set: the output that is asked of its node, and which of its
/// bulk connections is the newest.
pub(crate) struct Beside {
    asks: mpsc::Sender<ToNode>,
    places: Semaphore,
    /// By the number of the ask, with the last number that was given.
    open: Mutex<(BTreeMap<u64, Waits>, u64)>,
    /// The number of the newest bulk connection. None: the session is over.
    newest: watch::Sender<Option<u64>>,
}

impl Beside {
    /// With what the session has to send to its node.
    pub fn new() -> (Arc<Beside>, mpsc::Receiver<ToNode>) {
        let (asks, asked) = mpsc::channel(AT_ONCE);
        (Arc::new(Beside { asks, places: Semaphore::new(AT_ONCE), open: Mutex::default(), newest: watch::Sender::new(Some(0)) }), asked)
    }

    fn open(&self) -> MutexGuard<'_, (BTreeMap<u64, Waits>, u64)> {
        self.open.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The session is over: its bulk connection ends, and nothing that was asked comes any more.
    pub fn over(&self) {
        self.newest.send_replace(None);
        self.open().0.clear();
    }

    async fn output(&self, exec: ExecId, from: OutputFrom, most: u32) -> Result<Output, NoOutput> {
        let _place = self.places.try_acquire().map_err(|_| NoOutput::Busy)?;
        let most = most.min(MAX_CONTENT);
        let (to, comes) = oneshot::channel();
        let ask = {
            let mut open = self.open();
            // One that began as the session ended waits for nobody.
            if self.newest.borrow().is_none() {
                return Err(NoOutput::NodeAway);
            }
            open.1 += 1;
            let ask = open.1;
            open.0.insert(ask, Waits { most, to });
            ask
        };
        let _forgets = Forgets(self, ask);
        let wanted = ToNode::OutputWanted { ask, exec, from, most: UpTo::new(most).ok_or(NoOutput::NoAnswer)? };
        self.asks.send(wanted).await.map_err(|_| NoOutput::NodeAway)?;
        match tokio::time::timeout(ANSWERS_WITHIN, comes).await {
            Ok(Ok(out)) => Ok(out),
            Ok(Err(_)) => Err(NoOutput::NodeAway),
            Err(_) => Err(NoOutput::NoAnswer),
        }
    }
}

/// Whoever asked may leave before the answer. It is not waited for then.
struct Forgets<'a>(&'a Beside, u64);

impl Drop for Forgets<'_> {
    fn drop(&mut self) {
        self.0.open().0.remove(&self.1);
    }
}

/// A bulk connection that has proved its session.
pub struct Bulk<S> {
    stream: S,
    control: Control,
    node: Id,
    beside: Arc<Beside>,
    number: u64,
}

impl Sessions {
    /// At most this many bytes of what an execution on this node wrote, from there on, asked of the
    /// node.
    pub async fn output(&self, node: Id, exec: ExecId, from: OutputFrom, most: u32) -> Result<Output, NoOutput> {
        let beside = self.open_ones().get(&node).map(|o| Arc::clone(&o.beside)).ok_or(NoOutput::NodeAway)?;
        beside.output(exec, from, most).await
    }

    /// Takes a new bulk connection to its session, in place of the one it had. None: it proves none
    /// that is open.
    pub async fn open_bulk<S: Wire>(&self, mut stream: S, exporter: &Exporter) -> Option<Bulk<S>> {
        let first: BulkOpen = message(&Self::first(&mut stream).await.ok()?).ok()?;
        let (node, key, beside) = self.open_ones().iter().find(|(_, o)| o.session == first.session).map(|(node, o)| (*node, o.bulk_key, Arc::clone(&o.beside)))?;
        if !hmac_sha384_holds(&key, exporter, first.mac.as_slice()) {
            return None;
        }
        let mut number = None;
        beside.newest.send_if_modified(|newest| {
            *newest = newest.map(|n| n + 1);
            number = *newest;
            number.is_some()
        });
        Some(Bulk { stream, control: self.0.control.clone(), node, beside, number: number? })
    }
}

impl<S: Wire> Bulk<S> {
    /// Answers the node until the connection closes, the session is over or it has a newer one.
    pub async fn run(mut self) {
        let mut newest = self.beside.newest.subscribe();
        let number = self.number;
        tokio::select! {
            _ = newest.wait_for(|n| *n != Some(number)) => {}
            done = self.answers() => {
                if let Err(e) = done {
                    eprintln!("ngd: the contents of node {}: {e}", ng_control::id_text(self.node));
                }
            }
        }
    }

    async fn answers(&mut self) -> Result<(), String> {
        let mut decoder = Decoder::new(MAX_FRAME);
        while let Some(payload) = next(&mut self.stream, &mut decoder).await? {
            match message(&payload)? {
                BulkAsk::File { sha256 } => match content(&self.control, self.node, sha256).await? {
                    None => send(&mut self.stream, &BulkAnswer::NotYours).await?,
                    Some(all) => {
                        let bytes = u32::try_from(all.len()).ok().and_then(UpTo::new).ok_or("a declared file is longer than may be sent at once")?;
                        send(&mut self.stream, &BulkAnswer::Content(Content { bytes, sha256 })).await?;
                        write(&mut self.stream, &all).await?;
                    }
                },
                BulkAsk::Output { ask, from, ended, content } => {
                    let mut bytes = vec![0; content.bytes.get() as usize];
                    let read = tokio::time::timeout(ANSWERS_WITHIN, self.stream.read_exact(&mut bytes));
                    read.await.map_err(|_| "it does not send what it began to".to_owned())?.map_err(|e| e.to_string())?;
                    if Hash(sha256(&bytes)) != content.sha256 {
                        return Err("other bytes came than it said".to_owned());
                    }
                    // Whoever asked may have left.
                    if let Some(w) = self.beside.open().0.remove(&ask).filter(|w| content.bytes.get() <= w.most) {
                        let _ = w.to.send(Output { from, bytes, ended });
                    }
                }
            }
        }
        Ok(())
    }
}

/// A declared file's content, for a node with a live placement that names it. It is taken by the
/// reference of that placement's workload, and is what its hash says or nothing. None: no placement
/// there names it, or its workload does not any more and gets a new generation for that.
async fn content(control: &Control, node: Id, wanted: Hash) -> Result<Option<Vec<u8>>, String> {
    control
        .read(|look| {
            for p in look.placed_on(node)? {
                let named = p.value("files").as_array().into_iter().flatten().filter_map(|f| f["content"].as_str()).find(|name| hash_of(name) == Some(wanted));
                let (Some(name), Some(workload)) = (named, p.target) else { continue };
                let Some(workload) = look.object(workload)? else { continue };
                let Some(of) = look.refs(&workload, "files")?.to.get(name).copied() else { continue };
                let Some(file) = look.object(of)?.filter(|o| o.live() && o.tenant == workload.tenant) else { continue };
                let bytes = content_bytes(file.text("text"), file.text("base64")).filter(|b| Hash(sha256(b)) == wanted);
                return bytes.map(Some).ok_or_else(|| format!("the content {name} is not what its name says"));
            }
            Ok(None)
        })
        .await
}
