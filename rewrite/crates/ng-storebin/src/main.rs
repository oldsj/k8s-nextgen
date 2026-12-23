//! The binary `ngstore`: a member served over HTTP for the fault scripts and the measurements,
//! with `rebuild`, `verify`, `chain`, `digest`, `check` and `meta-page` commands on files. Owned by track
//! S. `POST /stop` makes a clean stop, answers, and ends the process. `POST /snapshot` asks for a
//! snapshot now; `GET /status` shows the newest once it is whole. `NG_PAUSE` in the environment
//! names pause points for the fault script, and `NG_PAUSE_GO` the file that ends a pause
//! (ng-member's `pause`).
//!
//! With `--raft ADDR` (slice S4) the member is one of several: it serves raft messages at ADDR,
//! takes the store identity `--store HEX` (the same on every member), and makes the store only
//! when given `--init ID=ADDR,...`, the first voters and their raft addresses. Without `--raft`
//! it is a store of one, made at its first start. `POST /add-learner?id=N&addr=ADDR` and
//! `POST /replace-voters?ids=1,2,3` change the membership on the leader. `GET /latest` reads
//! through the check and answers the newest applied index. A member that does not lead answers
//! a commit or a read 421 with the leader's id and raft address when it knows them.
//!
//! ```text
//! ngstore run --dir DIR --listen ADDR:PORT [--id N] [--commit-timeout-ms MS]
//!             [--raft ADDR:PORT --store HEX [--init ID=ADDR:PORT,...]]
//! ngstore rebuild --dir DIR --out FILE [--through INDEX]
//! ngstore verify --dir DIR
//! ngstore chain --dir DIR --at INDEX
//! ngstore digest --db FILE
//! ngstore check --db FILE --actor HEX --tenant HEX [--unrecorded N] ACKFILE...
//! ngstore meta-page --db FILE
//! ```
#![forbid(unsafe_code)]

use axum::extract::{DefaultBodyLimit, Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use ng_member::{Member, MemberConfig, StartRefusal, offline};
use ng_model::{Id, Proposal};
use ng_storeapi::{Reader, Store, StoreError};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

const USAGE: &str = "usage:
  ngstore run --dir DIR --listen ADDR:PORT [--id N] [--commit-timeout-ms MS] [--raft ADDR:PORT --store HEX [--init ID=ADDR:PORT,...]]
  ngstore rebuild --dir DIR --out FILE [--through INDEX]
  ngstore verify --dir DIR
  ngstore chain --dir DIR --at INDEX
  ngstore digest --db FILE
  ngstore check --db FILE --actor HEX --tenant HEX [--unrecorded N] ACKFILE...
  ngstore meta-page --db FILE";

/// Flags of the form `--name value`, every name known, and the words left over.
struct Args {
    flags: BTreeMap<String, String>,
    rest: Vec<String>,
}

impl Args {
    fn parse(words: &[String], known: &[&str]) -> Result<Args, String> {
        let mut flags = BTreeMap::new();
        let mut rest = Vec::new();
        let mut it = words.iter();
        while let Some(w) = it.next() {
            if let Some(name) = w.strip_prefix("--") {
                if !known.contains(&name) {
                    return Err(format!("unknown flag --{name}"));
                }
                let v = it.next().ok_or_else(|| format!("--{name} needs a value"))?;
                flags.insert(name.to_string(), v.clone());
            } else {
                rest.push(w.clone());
            }
        }
        Ok(Args { flags, rest })
    }
    fn need(&self, name: &str) -> Result<&str, String> {
        self.flags.get(name).map(String::as_str).ok_or_else(|| format!("--{name} is required"))
    }
    fn num(&self, name: &str) -> Result<Option<u64>, String> {
        self.flags.get(name).map(|v| v.parse::<u64>().map_err(|e| format!("--{name}: {e}"))).transpose()
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex<const N: usize>(s: &str) -> Result<[u8; N], String> {
    if s.len() != 2 * N {
        return Err(format!("{s:?} is not {N} bytes of hex"));
    }
    let mut out = [0u8; N];
    for (i, o) in out.iter_mut().enumerate() {
        *o = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).map_err(|e| format!("{s:?}: {e}"))?;
    }
    Ok(out)
}

fn main() -> ExitCode {
    let words: Vec<String> = std::env::args().skip(1).collect();
    let Some((cmd, rest)) = words.split_first() else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let r = match cmd.as_str() {
        "run" => run(rest),
        "rebuild" => rebuild(rest),
        "verify" => verify(rest),
        "chain" => chain(rest),
        "digest" => digest(rest),
        "check" => check(rest),
        "meta-page" => meta_page(rest),
        _ => Err(format!("unknown command {cmd:?}\n{USAGE}")),
    };
    match r {
        Ok(code) => code,
        Err(e) => {
            eprintln!("ngstore: {e}");
            ExitCode::from(2)
        }
    }
}

/// How the member takes part: a store of one, or one of several.
enum Mode {
    One,
    /// The first voters when this member makes the store, else empty.
    Several { init: Vec<(u64, String)> },
}

fn parse_init(v: &str) -> Result<Vec<(u64, String)>, String> {
    v.split(',')
        .filter(|w| !w.is_empty())
        .map(|w| {
            let (id, addr) = w.split_once('=').ok_or_else(|| format!("--init: {w:?} is not ID=ADDR"))?;
            Ok((id.parse::<u64>().map_err(|e| format!("--init: {id:?}: {e}"))?, addr.to_string()))
        })
        .collect()
}

fn run(words: &[String]) -> Result<ExitCode, String> {
    let a = Args::parse(words, &["dir", "listen", "id", "commit-timeout-ms", "raft", "store", "init"])?;
    if !a.rest.is_empty() {
        return Err(format!("unexpected words {:?}", a.rest));
    }
    let dir = PathBuf::from(a.need("dir")?);
    let listen = a.need("listen")?.to_string();
    let (addr, mode) = match a.flags.get("raft") {
        Some(raft) => {
            let init = match a.flags.get("init") {
                Some(v) => parse_init(v)?,
                None => Vec::new(),
            };
            (raft.clone(), Mode::Several { init })
        }
        None => {
            if a.flags.contains_key("init") {
                return Err("--init needs --raft".into());
            }
            (listen.clone(), Mode::One)
        }
    };
    let mut cfg = MemberConfig::new(a.num("id")?.unwrap_or(1), addr);
    if let Some(ms) = a.num("commit-timeout-ms")? {
        cfg.commit_timeout = Duration::from_millis(ms);
    }
    match (a.flags.get("store"), &mode) {
        (Some(h), Mode::One | Mode::Several { .. }) => cfg.store = Some(unhex::<16>(h)?),
        (None, Mode::Several { .. }) => return Err("--raft needs --store: every member of a store has its identity".into()),
        (None, Mode::One) => {}
    }
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().map_err(|e| e.to_string())?;
    rt.block_on(serve(dir, listen, cfg, mode))
}

async fn serve(dir: PathBuf, listen: String, cfg: MemberConfig, mode: Mode) -> Result<ExitCode, String> {
    let f = ng_member::features();
    eprintln!("ngstore: features: {}", if f.is_empty() { "none".to_string() } else { f.join(",") });
    // Exit 3: refused, nothing written. Exit 1: halted on an entry. Exit 4: failed after the
    // start had begun to write; the message says what it changed.
    let member = match Member::open(&dir, cfg).await {
        Ok(m) => m,
        Err(r) if r.is_refusal() => {
            eprintln!("ngstore: the start is refused: {r}");
            return Ok(ExitCode::from(3));
        }
        Err(r @ StartRefusal::Halted { .. }) => {
            eprintln!("ngstore: halted: {r}");
            return Ok(ExitCode::from(1));
        }
        Err(r) => {
            eprintln!("ngstore: {r}");
            return Ok(ExitCode::from(4));
        }
    };
    let st = member.status();
    if let Some(t) = st.torn {
        eprintln!("ngstore: cut a torn tail: {t}");
    }
    eprintln!("ngstore: start: {}", st.start);
    match &mode {
        Mode::One => {
            if member.init().await? {
                eprintln!("ngstore: made a new store with this member as its only voter");
            }
        }
        Mode::Several { init } => {
            member.serve_raft().await?;
            eprintln!("ngstore: serving raft");
            if !init.is_empty() && member.init_with(init).await? {
                eprintln!("ngstore: made a new store with voters {:?}", init.iter().map(|(id, _)| *id).collect::<Vec<_>>());
            }
        }
    }
    let listener = tokio::net::TcpListener::bind(&listen).await.map_err(|e| format!("{listen}: {e}"))?;
    eprintln!("ngstore: listening on {listen}");
    let watch = member.clone();
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_millis(100)).await;
            if let Some(why) = watch.halted() {
                eprintln!("ngstore: halted: {why}");
                std::process::exit(1);
            }
        }
    });
    let app = Router::new()
        .route("/commit", post(commit))
        .route("/status", get(status))
        .route("/digest", get(live_digest))
        .route("/stop", post(stop))
        .route("/snapshot", post(snapshot))
        .route("/latest", get(latest))
        .route("/add-learner", post(add_learner))
        .route("/replace-voters", post(replace_voters))
        .layer(DefaultBodyLimit::max(ng_member::MAX_PAYLOAD + (1 << 20)))
        .with_state(member);
    axum::serve(listener, app).await.map_err(|e| e.to_string())?;
    Ok(ExitCode::SUCCESS)
}

fn refused(code: StatusCode, why: &str) -> Response {
    (code, Json(serde_json::json!({ "error": why }))).into_response()
}

/// A store error as an answer. A member that does not lead answers 421 with the leader's id and
/// the raft address its membership gives, when it knows them.
fn store_error(m: &Member, e: StoreError) -> Response {
    match e {
        StoreError::NotLeader { leader } => {
            let raft = leader.and_then(|l| m.leader_addr(l));
            (StatusCode::MISDIRECTED_REQUEST, Json(serde_json::json!({ "error": "not leader", "leader": leader, "leader_raft": raft }))).into_response()
        }
        StoreError::Unknown => refused(StatusCode::GATEWAY_TIMEOUT, "unknown"),
        StoreError::TooLarge => refused(StatusCode::PAYLOAD_TOO_LARGE, "too large"),
        StoreError::NotYet => refused(StatusCode::TOO_EARLY, "not yet"),
        StoreError::Busy => refused(StatusCode::SERVICE_UNAVAILABLE, "busy"),
        StoreError::Stopped => refused(StatusCode::SERVICE_UNAVAILABLE, "stopped"),
        StoreError::Engine(_) => refused(StatusCode::INTERNAL_SERVER_ERROR, "engine"),
    }
}

async fn commit(State(m): State<Member>, Json(p): Json<Proposal>) -> Response {
    match m.commit(p).await {
        Ok(c) => Json(c).into_response(),
        Err(e) => store_error(&m, e),
    }
}

/// A read through the check: the newest applied index once this member has confirmed it leads.
async fn latest(State(m): State<Member>) -> Response {
    let b = ng_model::Budget { caller: ng_model::Caller::System, millis: 5_000 };
    match m.read_latest(b).await {
        Ok(r) => Json(serde_json::json!({ "index": r.point().index.0 })).into_response(),
        Err(e) => store_error(&m, e),
    }
}

async fn add_learner(State(m): State<Member>, Query(q): Query<BTreeMap<String, String>>) -> Response {
    let (Some(id), Some(addr)) = (q.get("id").and_then(|v| v.parse::<u64>().ok()), q.get("addr")) else {
        return refused(StatusCode::BAD_REQUEST, "id and addr are required");
    };
    match m.add_learner(id, addr).await {
        Ok(index) => Json(serde_json::json!({ "learner": id, "index": index })).into_response(),
        Err(e) => refused(StatusCode::SERVICE_UNAVAILABLE, &e),
    }
}

async fn replace_voters(State(m): State<Member>, Query(q): Query<BTreeMap<String, String>>) -> Response {
    let ids: Result<Vec<u64>, _> = q.get("ids").map(String::as_str).unwrap_or("").split(',').filter(|w| !w.is_empty()).map(str::parse::<u64>).collect();
    let ids = match ids {
        Ok(v) if !v.is_empty() => v,
        Ok(_) | Err(_) => return refused(StatusCode::BAD_REQUEST, "ids is a list of node ids"),
    };
    match m.replace_voters(&ids).await {
        Ok(index) => Json(serde_json::json!({ "voters": ids, "index": index })).into_response(),
        Err(e) => refused(StatusCode::SERVICE_UNAVAILABLE, &e),
    }
}

async fn status(State(m): State<Member>) -> Response {
    Json(m.status()).into_response()
}

/// The clean stop: answers once the marker is written, then ends the process.
async fn stop(State(m): State<Member>) -> Response {
    let r = m.stop().await;
    let code = match &r {
        Ok(line) => {
            eprintln!("ngstore: {line}");
            0
        }
        Err(e) => {
            eprintln!("ngstore: the clean stop failed: {e}");
            1
        }
    };
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(100)).await;
        std::process::exit(code);
    });
    match r {
        Ok(line) => Json(serde_json::json!({ "stopped": line })).into_response(),
        Err(e) => refused(StatusCode::INTERNAL_SERVER_ERROR, &e),
    }
}

async fn snapshot(State(m): State<Member>) -> Response {
    match m.snapshot_now().await {
        Ok(()) => Json(serde_json::json!({ "asked": true, "snapshot": m.status().snapshot })).into_response(),
        Err(e) => refused(StatusCode::SERVICE_UNAVAILABLE, &e),
    }
}

async fn live_digest(State(m): State<Member>) -> Response {
    match m.digest().await {
        Ok((index, d)) => Json(serde_json::json!({ "index": index, "digest": hex(&d) })).into_response(),
        Err(e) => refused(StatusCode::SERVICE_UNAVAILABLE, &e),
    }
}

fn rebuild(words: &[String]) -> Result<ExitCode, String> {
    let a = Args::parse(words, &["dir", "out", "through"])?;
    let r = offline::rebuild(&PathBuf::from(a.need("dir")?), &PathBuf::from(a.need("out")?), a.num("through")?)?;
    println!(
        "rebuild: store={} applied={} change={} entries={} from={} torn={}",
        r.store,
        r.applied.map(|i| i.to_string()).unwrap_or_else(|| "-".into()),
        r.change,
        r.entries,
        r.snapshot.map(|s| format!("snapshot-{s}")).unwrap_or_else(|| "log".into()),
        r.torn.unwrap_or_else(|| "-".into())
    );
    Ok(ExitCode::SUCCESS)
}

fn verify(words: &[String]) -> Result<ExitCode, String> {
    let a = Args::parse(words, &["dir"])?;
    println!("verify: {}", offline::verify(&PathBuf::from(a.need("dir")?))?);
    Ok(ExitCode::SUCCESS)
}

/// The log's chain at an entry, for a script that asks whether a later log holds the same entries.
fn chain(words: &[String]) -> Result<ExitCode, String> {
    let a = Args::parse(words, &["dir", "at"])?;
    let at = a.num("at")?.ok_or("--at is required")?;
    println!("{}", hex(&offline::chain(&PathBuf::from(a.need("dir")?), at)?));
    Ok(ExitCode::SUCCESS)
}

fn digest(words: &[String]) -> Result<ExitCode, String> {
    let a = Args::parse(words, &["db"])?;
    let (index, d) = offline::digest(&PathBuf::from(a.need("db")?))?;
    println!("index={index} digest={}", hex(&d));
    Ok(ExitCode::SUCCESS)
}

/// The page size and the root page of the `meta` table, for the fault script.
fn meta_page(words: &[String]) -> Result<ExitCode, String> {
    let a = Args::parse(words, &["db"])?;
    let (root, page) = offline::meta_page(&PathBuf::from(a.need("db")?))?;
    println!("page_size={page} root={root}");
    Ok(ExitCode::SUCCESS)
}

/// One line of a load client's acknowledgement file.
struct Ack {
    kind: char,
    request: [u8; 16],
    verdict: String,
    index: u64,
    landed: Option<[u8; 16]>,
    attempts: Vec<[u8; 16]>,
}

fn parse_ack(line: &str) -> Result<Ack, String> {
    let f: Vec<&str> = line.split_whitespace().collect();
    if f.len() != 6 {
        return Err(format!("{line:?}: six fields expected"));
    }
    let kind = match f[0] {
        "A" => 'A',
        "U" => 'U',
        "F" => 'F',
        k => return Err(format!("{line:?}: kind {k:?}")),
    };
    let attempts = f[5].split(',').filter(|s| !s.is_empty()).map(unhex::<16>).collect::<Result<Vec<_>, _>>()?;
    Ok(Ack {
        kind,
        request: unhex::<16>(f[1])?,
        verdict: f[2].to_string(),
        index: f[3].parse().map_err(|e| format!("{line:?}: {e}"))?,
        landed: if f[4] == "-" { None } else { Some(unhex::<16>(f[4])?) },
        attempts,
    })
}

/// Checks a state database against the load client's acknowledgements: every acknowledged
/// write is there at the index it was acknowledged at, no request landed twice, and the
/// tenant's Applied entries are exactly the objects the attempts made.
fn check(words: &[String]) -> Result<ExitCode, String> {
    let a = Args::parse(words, &["db", "actor", "tenant", "unrecorded"])?;
    // When the client died with the machine, writes it had in flight or had not yet synced may
    // have landed with no line naming them: at most this many are allowed, and counted.
    let unrecorded_ok = a.num("unrecorded")?.unwrap_or(0);
    let r = offline::open_reader(&PathBuf::from(a.need("db")?))?;
    let actor = Id(unhex::<16>(a.need("actor")?)?);
    let tenant = Id(unhex::<16>(a.need("tenant")?)?);
    if a.rest.is_empty() {
        return Err("no acknowledgement files".into());
    }
    let e = |x: ng_storeapi::ReadError| format!("{x:?}");
    let (mut acked, mut unknown, mut failed, mut objects) = (0u64, 0u64, 0u64, 0u64);
    let (mut lost, mut twice, mut wrong) = (0u64, 0u64, 0u64);
    for file in &a.rest {
        let text = std::fs::read_to_string(file).map_err(|x| format!("{file}: {x}"))?;
        for line in text.lines().filter(|l| !l.trim().is_empty()) {
            let k = parse_ack(line)?;
            let mut found = Vec::new();
            for at in &k.attempts {
                if let Some(row) = r.get(Id(*at)).map_err(e)? {
                    found.push((*at, row));
                }
            }
            objects += found.len() as u64;
            if found.len() > 1 {
                twice += 1;
                println!("TWICE request {} landed {} times", hex(&k.request), found.len());
            }
            match k.kind {
                'A' => {
                    acked += 1;
                    let landed = k.landed.ok_or_else(|| format!("{line:?}: an acknowledgement names no object"))?;
                    let req = r.request(actor, Id(k.request)).map_err(e)?;
                    let row = found.iter().find(|(id, _)| *id == landed).map(|(_, row)| row);
                    match (req, row) {
                        (None, _) | (_, None) => {
                            lost += 1;
                            println!("LOST request {} acknowledged {} at {}: not in the state", hex(&k.request), k.verdict, k.index);
                        }
                        (Some(req), Some(row)) => {
                            // An Applied answer names the entry that stored the request and made
                            // the object; a Replayed one names a later entry that found it stored.
                            // Index 0 is an answer that named no entry.
                            let at_ok = k.index == 0
                                || match k.verdict.as_str() {
                                    "Applied" => req.index.0 == k.index && row.index.0 == k.index,
                                    "Replayed" => req.index.0 < k.index,
                                    _ => false,
                                };
                            let entry_ok = k.index == 0
                                || r.entry(ng_model::Index(k.index))
                                    .map_err(e)?
                                    .is_some_and(|en| format!("{:?}", en.verdict) == k.verdict && en.actor == actor);
                            if req.reply != landed || !at_ok || !entry_ok {
                                wrong += 1;
                                println!(
                                    "WRONG request {} acknowledged {} at {}: stored at {} with reply {}, object at {}",
                                    hex(&k.request),
                                    k.verdict,
                                    k.index,
                                    req.index.0,
                                    hex(&req.reply),
                                    row.index.0
                                );
                            }
                        }
                    }
                }
                'U' => unknown += 1,
                _ => {
                    failed += 1;
                    if !found.is_empty() {
                        wrong += 1;
                        println!("WRONG request {} failed {} and landed", hex(&k.request), k.verdict);
                    }
                }
            }
        }
    }
    let applied = r.count(tenant, true).map_err(e)?;
    let unrecorded = applied.saturating_sub(objects);
    if applied < objects || unrecorded > unrecorded_ok {
        wrong += 1;
        println!("COUNT the tenant has {applied} entries Applied and the attempts made {objects} objects");
    } else if unrecorded > 0 {
        println!("UNRECORDED {unrecorded} entries Applied that no recorded attempt names (at most {unrecorded_ok} allowed: the client died with writes in flight)");
    }
    println!(
        "check: index={} acknowledged={acked} unknown={unknown} failed={failed} objects={objects} applied={applied} lost={lost} twice={twice} wrong={wrong} unrecorded={unrecorded}",
        r.point().index.0
    );
    Ok(if lost == 0 && twice == 0 && wrong == 0 { ExitCode::SUCCESS } else { ExitCode::from(1) })
}
