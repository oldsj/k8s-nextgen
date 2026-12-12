//! `rstore run`: a member served over HTTP, with kvmember's contract: POST /propose with a text
//! payload answers {"Index","Result","Failed"} once the entry is applied. A member that does not
//! lead answers 421 with the leader's id, or 503 when it knows of none. With --peers each member
//! listens on its own address (port 7000 for clients, 7001 for Raft); without, it is one member
//! on 127.0.0.1 with its address in DIR/kvmember.addr, as in the first spike.

use crate::net::{self, Net};
use crate::store::{self, Data, LogStore, Sm, SyncMode, TC};
use base64::Engine;
use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::{Request, Response, StatusCode};
use openraft::async_runtime::WatchReceiver;
use openraft::errors::{ClientWriteError, RaftError};
use std::collections::{BTreeSet, HashMap};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Break {
    None,
    AckEarly, // answer before the entry is in the log or applied
    AckLocal, // answer once the leader's own log holds the entry, without a second member
}

pub struct Opts {
    pub id: u64,
    pub dir: PathBuf,
    pub peers: HashMap<u64, String>,
    pub init: Vec<u64>,
    pub mode: SyncMode,
    pub brk: Break,
    pub snapshot_every: u64,
    pub keep: u64,
    pub seg_bytes: u64,
    pub election_ms: u64,
    pub pre_vote: bool,
}

struct App {
    id: u64,
    raft: openraft::Raft<TC, Sm>,
    prefix: [u8; 8],
    next: AtomicU64,
    brk: Break,
    log: LogStore,
    applied: Arc<AtomicU64>,
    stats: Arc<store::SnapStats>,
    started: Instant,
}

fn reply_json(index: u64, result: Option<&[u8]>, failed: &str) -> String {
    let r = match result {
        Some(b) => format!("\"{}\"", base64::engine::general_purpose::STANDARD.encode(b)),
        None => "null".into(),
    };
    format!("{{\"Index\":{index},\"Result\":{r},\"Failed\":{}}}\n", serde_json::to_string(failed).unwrap())
}

fn query<'a>(q: &'a str, k: &str) -> Option<&'a str> {
    q.split('&').find_map(|kv| kv.strip_prefix(k).and_then(|v| v.strip_prefix('=')))
}

async fn handle(app: Arc<App>, req: Request<hyper::body::Incoming>) -> Result<Response<Full<Bytes>>, hyper::Error> {
    let path = req.uri().path().to_string();
    let q = req.uri().query().unwrap_or("").to_string();
    let method = req.method().clone();
    let respond = |code: StatusCode, body: String| Ok(Response::builder().status(code).body(Full::new(Bytes::from(body))).unwrap());
    let refuse = |e: String| {
        // A member that does not lead says who does, so the client can follow.
        if let Some(rest) = e.strip_prefix("leader ") {
            return respond(StatusCode::MISDIRECTED_REQUEST, format!("leader {rest}\n"));
        }
        respond(StatusCode::SERVICE_UNAVAILABLE, format!("{e}\n"))
    };
    match (method.as_str(), path.as_str()) {
        ("POST", "/propose") => {
            let body = req.into_body().collect().await?.to_bytes();
            let mut env = Vec::with_capacity(store::ENVELOPE + body.len());
            env.push(1);
            env.extend_from_slice(&app.prefix);
            env.extend_from_slice(&app.next.fetch_add(1, Ordering::Relaxed).to_le_bytes());
            env.extend_from_slice(&body);
            match app.brk {
                Break::AckEarly => {
                    let a = app.clone();
                    tokio::spawn(async move {
                        let _ = a.raft.client_write(Data(env)).await;
                    });
                    return respond(StatusCode::OK, reply_json(0, Some(b"ok"), ""));
                }
                Break::AckLocal => {
                    let m = app.raft.metrics().borrow_watched().clone();
                    if m.current_leader != Some(app.id) {
                        return refuse(m.current_leader.map(|l| format!("leader {l}")).unwrap_or("no leader".into()));
                    }
                    // The Go index the next entry will take: once the local log is synced to it,
                    // answer, whether or not any other member has it.
                    let want = m.last_log_index.map(|i| i + 2).unwrap_or(1);
                    let a = app.clone();
                    tokio::spawn(async move {
                        let _ = a.raft.client_write(Data(env)).await;
                    });
                    let t0 = Instant::now();
                    while app.log.counters.durable.load(Ordering::Relaxed) < want {
                        if t0.elapsed() > Duration::from_secs(2) {
                            return respond(StatusCode::SERVICE_UNAVAILABLE, "not in the local log after 2 s\n".into());
                        }
                        tokio::time::sleep(Duration::from_millis(1)).await;
                    }
                    return respond(StatusCode::OK, reply_json(0, Some(b"ok"), ""));
                }
                Break::None => {}
            }
            match app.raft.client_write(Data(env)).await {
                Ok(r) => respond(StatusCode::OK, reply_json(r.data.index, r.data.result.as_deref(), &r.data.failed)),
                Err(RaftError::APIError(ClientWriteError::ForwardToLeader(f))) => refuse(f.leader_id.map(|l| format!("leader {l}")).unwrap_or("no leader".into())),
                Err(e) => respond(StatusCode::INTERNAL_SERVER_ERROR, format!("{e}\n")),
            }
        }
        ("GET", "/status") => {
            let m = app.raft.metrics().borrow_watched().clone();
            let go = |l: Option<store::LogIdT>| l.map(|l| l.index + 1).unwrap_or(0);
            let voters: Vec<u64> = m.membership_config.membership().voter_ids().collect();
            let learners: Vec<u64> = m.membership_config.membership().non_write_voter_ids().collect();
            respond(
                StatusCode::OK,
                format!(
                    "{{\"Id\":{},\"State\":\"{:?}\",\"Leader\":{},\"Term\":{},\"LastLog\":{},\"Committed\":{},\"Applied\":{},\"Snapshot\":{},\"Purged\":{},\"Voters\":{:?},\"Learners\":{:?},\"MillisSinceQuorumAck\":{},\"LogSyncs\":{},\"SnapshotsBuilt\":{},\"LastBuildMs\":{},\"LastBuildBytes\":{},\"SnapshotsInstalled\":{},\"LastInstallMs\":{},\"UptimeMs\":{}}}\n",
                    app.id,
                    m.state,
                    m.current_leader.unwrap_or(0),
                    m.current_term + 1,
                    m.last_log_index.map(|i| i + 1).unwrap_or(0),
                    go(m.local_committed),
                    app.applied.load(Ordering::Relaxed),
                    go(m.snapshot),
                    go(m.purged),
                    voters,
                    learners,
                    m.millis_since_quorum_ack.map(|x| x as i64).unwrap_or(-1),
                    app.log.counters.syncs.load(Ordering::Relaxed),
                    app.stats.builds.load(Ordering::Relaxed),
                    app.stats.build_ms.load(Ordering::Relaxed),
                    app.stats.build_bytes.load(Ordering::Relaxed),
                    app.stats.installs.load(Ordering::Relaxed),
                    app.stats.install_ms.load(Ordering::Relaxed),
                    app.started.elapsed().as_millis(),
                ),
            )
        }
        ("POST", "/admin/add-learner") => {
            let id: u64 = query(&q, "id").and_then(|v| v.parse().ok()).unwrap_or(0);
            let t0 = Instant::now();
            match app.raft.add_learner(id, openraft::EmptyNode {}, true).await {
                Ok(r) => respond(StatusCode::OK, format!("learner {id} added and caught up at index {} in {} ms\n", r.log_id.index + 1, t0.elapsed().as_millis())),
                Err(e) => respond(StatusCode::INTERNAL_SERVER_ERROR, format!("{e}\n")),
            }
        }
        ("POST", "/admin/change-membership") => {
            let ids: BTreeSet<u64> = query(&q, "voters").unwrap_or("").split(',').filter_map(|v| v.parse().ok()).collect();
            let t0 = Instant::now();
            match app.raft.change_membership(openraft::impls::ChangeMembers::ReplaceAllVoters(ids.clone()), false).await {
                Ok(r) => respond(StatusCode::OK, format!("voters now {ids:?}, at index {}, in {} ms\n", r.log_id.index + 1, t0.elapsed().as_millis())),
                Err(e) => respond(StatusCode::INTERNAL_SERVER_ERROR, format!("{e}\n")),
            }
        }
        ("POST", "/admin/snapshot") => match app.raft.trigger().snapshot().await {
            Ok(()) => respond(StatusCode::OK, "snapshot requested\n".into()),
            Err(e) => respond(StatusCode::INTERNAL_SERVER_ERROR, format!("{e}\n")),
        },
        _ => respond(StatusCode::NOT_FOUND, "not found\n".into()),
    }
}

pub async fn run(o: Opts) -> Result<(), String> {
    let started = Instant::now();
    std::fs::create_dir_all(&o.dir).map_err(|e| e.to_string())?;
    std::fs::write(o.dir.join("pid"), std::process::id().to_string()).map_err(|e| e.to_string())?;
    let addr_file = o.dir.join("kvmember.addr");
    let _ = std::fs::remove_file(&addr_file);
    let opened = LogStore::open(&o.dir, o.mode, o.seg_bytes)?;
    let opened_ms = started.elapsed().as_millis();
    let log = opened.log;
    let sm = Sm::open(&o.dir).map_err(|e| e.to_string())?;
    let applied_before = sm.applied.load(Ordering::Relaxed);
    // An entry is applied only after it is in the log: a log that ends below the database's
    // applied index has lost acknowledged entries (the Go member's evidence check).
    if applied_before > opened.last_go_index.max(opened.purged_go_index) {
        return Err(format!(
            "the log ends at index {}, but state.db has applied index {applied_before}: acknowledged entries are missing; refusing to start",
            opened.last_go_index
        ));
    }
    let applied = sm.applied.clone();
    let stats = sm.stats.clone();
    let single = o.peers.is_empty();
    let peers: HashMap<u64, String> = if single { HashMap::from([(o.id, "127.0.0.1".to_string())]) } else { o.peers.clone() };
    let config = openraft::Config {
        heartbeat_interval: 100,
        election_timeout_min: o.election_ms,
        election_timeout_max: o.election_ms * 2,
        snapshot_policy: if o.snapshot_every > 0 { openraft::SnapshotPolicy::LogsSinceLast(o.snapshot_every) } else { openraft::SnapshotPolicy::Never },
        max_in_snapshot_log_to_keep: o.keep,
        enable_pre_vote: Some(o.pre_vote),
        ..Default::default()
    }
    .validate()
    .map_err(|e| e.to_string())?;
    let raft = openraft::Raft::<TC, Sm>::new(o.id, Arc::new(config), Net { peers: Arc::new(peers.clone()) }, log.clone(), sm).await.map_err(|e| e.to_string())?;
    let my_ip = peers.get(&o.id).cloned().ok_or("--peers does not name this member")?;
    if !single {
        let (r, a) = (raft.clone(), format!("{my_ip}:{}", net::RAFT_PORT));
        tokio::spawn(async move {
            if let Err(e) = net::serve(r, a.clone()).await {
                eprintln!("raft listener on {a}: {e}");
                std::process::exit(1);
            }
        });
    }
    if opened.fresh && !o.init.is_empty() {
        raft.initialize(store::voters(&o.init)).await.map_err(|e| e.to_string())?;
    }
    if single {
        let deadline = Instant::now() + Duration::from_secs(30);
        while raft.metrics().borrow_watched().current_leader != Some(o.id) {
            if Instant::now() > deadline {
                return Err("did not become leader within 30 s".into());
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }
    let seed = crate::seg::sha256(format!("{:?}{}", std::time::SystemTime::now(), std::process::id()).as_bytes());
    let app = Arc::new(App { id: o.id, raft: raft.clone(), prefix: seed[..8].try_into().unwrap(), next: AtomicU64::new(0), brk: o.brk, log, applied: applied.clone(), stats, started });

    let bind = if single { "127.0.0.1:0".to_string() } else { format!("{my_ip}:7000") };
    let ln = tokio::net::TcpListener::bind(&bind).await.map_err(|e| e.to_string())?;
    let addr = ln.local_addr().map_err(|e| e.to_string())?;
    let tmp = o.dir.join("kvmember.addr.tmp");
    std::fs::write(&tmp, addr.to_string()).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, &addr_file).map_err(|e| e.to_string())?;
    println!(
        "member {} up in {} ms (log read in {opened_ms} ms: {} entries kept, purged through {}, last {}); applied {}; sync {:?}; break {:?}; snapshot every {}; listening on {addr}",
        o.id,
        started.elapsed().as_millis(),
        opened.entries,
        opened.purged_go_index,
        opened.last_go_index,
        applied_before,
        o.mode,
        o.brk,
        o.snapshot_every
    );

    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).map_err(|e| e.to_string())?;
    loop {
        tokio::select! {
            r = ln.accept() => {
                let Ok((stream, _)) = r else { tokio::time::sleep(Duration::from_millis(10)).await; continue };
                let _ = stream.set_nodelay(true);
                let app = app.clone();
                tokio::spawn(async move {
                    let svc = hyper::service::service_fn(move |req| handle(app.clone(), req));
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(hyper_util::rt::TokioIo::new(stream), svc).await;
                });
            }
            _ = term.recv() => break,
            _ = tokio::signal::ctrl_c() => break,
        }
    }
    let _ = std::fs::remove_file(&addr_file);
    let _ = raft.shutdown().await;
    Ok(())
}
