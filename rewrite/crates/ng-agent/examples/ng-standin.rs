//! A control plane of one node, for the scripts under `scripts/node` that ask of the agent what
//! `ngd` cannot ask for yet, or would not: secrets, declared files, a gateway, output, a lost
//! session. It takes any hello, sends the set it is told, and prints what the node says. It is no
//! part of any release.
//!
//! ```text
//! ng-standin ADDRESS:PORT JOIN FILES
//! ```
//!
//! It writes the join file JOIN, and its key beside it: one that finds a key there is the same
//! control plane, to which a node may come back. It listens, and serves each file in FILES to the agent under its
//! name, a SHA-256, whatever the bytes are. Its standard input has one [`Order`] a line and its
//! output one [`Said`]. It ends with its input.
#![forbid(unsafe_code)]

use ng_crypto::{Authority, RootKey, ServerTls, random, sha256};
use ng_model::{Gen, Hash};
use ng_nodeproto::bounded::Secret;
use ng_nodeproto::frame::{Decoder, Frame, MAX_FRAME, decode, encode};
use ng_nodeproto::v1::{
    BulkAnswer, BulkAsk, BulkOpen, Content, End, Exchanged, ExecId, Fault, Hello, Item, ItemId, Join, Opening, OutputFrom, Report,
    SessionNo, ToControl, ToNode, Welcome, set_transcript,
};
use ng_nodeproto::{BULK, LINK};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;

/// One line of standard input.
#[derive(Deserialize)]
enum Order {
    /// The whole set from now on.
    Set(Vec<Item>),
    Output { ask: u64, exec: ExecId, from: OutputFrom, most: u32 },
    /// Whether there may be a session. `false` ends the one there is.
    Sessions(bool),
}

/// One line of standard output.
#[derive(Serialize)]
enum Said {
    Listening,
    Session(String),
    Lost,
    Report(Box<Report>),
    Ends(Vec<End>),
    Output { ask: u64, from: u64, ended: bool, hex: String },
}

fn say(what: &Said) {
    let line = serde_json::to_string(what).expect("it is JSON");
    println!("{line}");
}

#[derive(Default)]
struct Wanted {
    version: u64,
    set: BTreeMap<ItemId, Item>,
    /// Asked for on the session that is open.
    outputs: Vec<ToNode>,
    refuse: bool,
    opened: u64,
}

struct Standin {
    wanted: Mutex<Wanted>,
    /// Counts the changes of it.
    changes: watch::Sender<u64>,
    tls: ServerTls,
    files: PathBuf,
}

/// Whatever ends a connection here ends it.
type Done<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

async fn send<S: AsyncWrite + Unpin, M: Frame>(to: &mut S, message: &M) -> Done<()> {
    to.write_all(&encode(message)?).await?;
    Ok(to.flush().await?)
}

/// The next frame. None: the node has closed the connection.
async fn next<S: AsyncRead + Unpin>(from: &mut S, decoder: &mut Decoder) -> Done<Option<Vec<u8>>> {
    loop {
        let n = from.read(decoder.space()).await?;
        if n == 0 {
            return Ok(None);
        }
        if let Some(payload) = decoder.filled(n)? {
            return Ok(Some(payload));
        }
    }
}

impl Standin {
    fn change(&self, how: impl FnOnce(&mut Wanted)) {
        how(&mut self.wanted.lock().unwrap_or_else(PoisonError::into_inner));
        self.changes.send_modify(|n| *n += 1);
    }

    fn look<T>(&self, at: impl FnOnce(&mut Wanted) -> T) -> T {
        at(&mut self.wanted.lock().unwrap_or_else(PoisonError::into_inner))
    }

    async fn serve(&self, socket: TcpStream) -> Done<()> {
        if self.look(|w| w.refuse) {
            return Ok(());
        }
        let mut c = self.tls.accept(socket).await?;
        if c.protocol.as_deref() == Some(BULK) { self.bulk(&mut c.stream).await } else { self.link(&mut c.stream).await }
    }

    async fn link<S: AsyncRead + AsyncWrite + Unpin>(&self, c: &mut S) -> Done<()> {
        let mut decoder = Decoder::new(MAX_FRAME);
        let Some(first) = next(c, &mut decoder).await? else { return Ok(()) };
        decode::<Hello>(&first)?;
        let session = SessionNo { generation: Gen(1), term: 1, count: self.look(|w| { w.opened += 1; w.opened }) };
        let welcome = Welcome {
            session,
            cluster_version: 1,
            address: "fd00:6e67:b5::1".parse()?,
            prefix: serde_json::from_str("\"fd00:6e67:b5::/48\"")?,
            ping_ms: 2000.try_into()?,
            expires_ms: 6000.try_into()?,
            bulk_key: Secret::new(random::<32>()?.to_vec()).ok_or("a key")?,
        };
        send(c, &Opening::Welcome(welcome)).await?;
        say(&Said::Session(session.to_string()));
        let over = self.talk(c, &mut decoder).await;
        say(&Said::Lost);
        over
    }

    async fn talk<S: AsyncRead + AsyncWrite + Unpin>(&self, c: &mut S, decoder: &mut Decoder) -> Done<()> {
        let mut changes = self.changes.subscribe();
        let mut ping = tokio::time::interval(Duration::from_secs(2));
        let mut sent = None;
        loop {
            let (refuse, set, outputs) = self.look(|w| {
                let set = (sent != Some(w.version)).then(|| (w.version, w.set.clone()));
                (w.refuse, set, std::mem::take(&mut w.outputs))
            });
            if refuse {
                return Ok(());
            }
            if let Some((version, set)) = set {
                send(c, &ToNode::SetBegin { version, from: None }).await?;
                let mut hashes = BTreeMap::new();
                for (id, item) in set {
                    hashes.insert(id, Hash(sha256(&item.json()?)));
                    send(c, &ToNode::Put(item)).await?;
                }
                send(c, &ToNode::SetEnd { version, digest: Hash(sha256(&set_transcript(&hashes)?)) }).await?;
                sent = Some(version);
            }
            for wanted in &outputs {
                send(c, wanted).await?;
            }
            tokio::select! {
                _ = changes.changed() => {}
                _ = ping.tick() => send(c, &ToNode::Ping(1)).await?,
                frame = next(c, decoder) => match frame? {
                    None => return Ok(()),
                    Some(payload) => match decode::<ToControl>(&payload)? {
                        ToControl::Report(r) => say(&Said::Report(Box::new(r))),
                        ToControl::Pong(_) => {}
                        ToControl::Exchange(asked) => send(c, &ToNode::Exchanged { ask: asked.ask, said: Exchanged::No(Fault::not_built()) }).await?,
                        ToControl::Ends(ends) => {
                            let ends = ends.as_slice().to_vec();
                            send(c, &ToNode::EndsStored(ends.iter().map(|e| e.id).collect())).await?;
                            say(&Said::Ends(ends));
                        }
                    },
                },
            }
        }
    }

    async fn bulk<S: AsyncRead + AsyncWrite + Unpin>(&self, c: &mut S) -> Done<()> {
        let mut decoder = Decoder::new(MAX_FRAME);
        let Some(first) = next(c, &mut decoder).await? else { return Ok(()) };
        decode::<BulkOpen>(&first)?;
        while let Some(payload) = next(c, &mut decoder).await? {
            match decode::<BulkAsk>(&payload)? {
                BulkAsk::File { sha256: name } => {
                    let name: String = name.0.iter().map(|b| format!("{b:02x}")).collect();
                    let Ok(bytes) = std::fs::read(self.files.join(name)) else {
                        send(c, &BulkAnswer::NotYours).await?;
                        continue;
                    };
                    let length = serde_json::from_value(serde_json::json!(bytes.len()))?;
                    send(c, &BulkAnswer::Content(Content { bytes: length, sha256: Hash(sha256(&bytes)) })).await?;
                    c.write_all(&bytes).await?;
                    c.flush().await?;
                }
                BulkAsk::Output { ask, from, ended, content } => {
                    let mut bytes = vec![0; content.bytes.get() as usize];
                    c.read_exact(&mut bytes).await?;
                    if sha256(&bytes) != content.sha256.0 {
                        return Err("output with another hash than told".into());
                    }
                    say(&Said::Output { ask, from, ended, hex: bytes.iter().map(|b| format!("{b:02x}")).collect() });
                }
            }
        }
        Ok(())
    }
}

/// Reads the orders until there are no more.
fn obey(standin: &Standin) {
    for line in io::stdin().lock().lines().map_while(Result::ok) {
        match serde_json::from_str::<Order>(&line) {
            Ok(Order::Set(items)) => standin.change(|w| {
                w.version += 1;
                w.set = items.into_iter().map(|i| (i.id(), i)).collect();
            }),
            Ok(Order::Output { ask, exec, from, most }) => {
                let most = serde_json::from_value(serde_json::json!(most)).expect("a size within a content's");
                standin.change(|w| w.outputs.push(ToNode::OutputWanted { ask, exec, from, most }));
            }
            Ok(Order::Sessions(may)) => standin.change(|w| w.refuse = !may),
            // Without the line, which may hold a secret.
            Err(e) => eprintln!("ng-standin: an order that is none, at byte {}", e.column()),
        }
    }
}

fn main() -> Done<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [listen, join, files] = args.as_slice() else { return Err("usage: ng-standin ADDRESS:PORT JOIN FILES".into()) };
    let kept = format!("{join}.key");
    let key = match std::fs::read_to_string(&kept) {
        Ok(key) => key,
        Err(_) => random::<32>()?.iter().map(|b| format!("{b:02x}")).collect(),
    };
    std::fs::write(&kept, &key)?;
    let authority = Arc::new(Authority::new(&RootKey::parse(&key)?)?);
    let file = Join {
        server: listen.clone(),
        authority: vec![authority.pin().to_string().parse()?],
        node: "standin".parse()?,
        token: Secret::new(random::<32>()?.to_vec()).ok_or("a token")?,
    };
    std::fs::write(Path::new(join), serde_json::to_vec(&file)?)?;
    let tls = ServerTls::new(authority, &[LINK, BULK])?;
    let standin = Arc::new(Standin { wanted: Mutex::default(), changes: watch::Sender::new(0), tls, files: files.into() });

    tokio::runtime::Builder::new_current_thread().enable_all().build()?.block_on(async {
        let listener = TcpListener::bind(listen).await?;
        say(&Said::Listening);
        io::stdout().flush()?;
        let me = Arc::clone(&standin);
        let mut over = tokio::task::spawn_blocking(move || obey(&me));
        loop {
            tokio::select! {
                _ = &mut over => return Ok(()),
                socket = listener.accept() => {
                    let (socket, me) = (socket?.0, Arc::clone(&standin));
                    tokio::spawn(async move {
                        if let Err(e) = me.serve(socket).await {
                            eprintln!("ng-standin: a connection: {e}");
                        }
                    });
                }
            }
        }
    })
}
