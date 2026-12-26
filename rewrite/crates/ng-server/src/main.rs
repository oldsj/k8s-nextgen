//! The binary `ngd`: opens a store, hands it to `ng-authz` and `ng-admission`, serves `ng-api` and
//! the nodes' sessions, and runs the controllers. Wiring only.
//!
//! ```text
//! ngd --store memory|DIR --listen ADDRESS:PORT --tokens FILE --root-key FILE [--advertise ADDRESS:PORT]
//!     [--audit-every SECONDS] [--shorter-times N]
//! ngd token add FILE PERSON ROLE TENANT [EXPIRES [AGENT]]   prints the token; AGENT acts for PERSON
//! ngd token remove FILE TOKEN | --hash START   by the token, or by the start of its hash
//! ngd token list FILE                          whose each is and when it ends, as JSON
//! ngd judge DIR                                what this release would bring to the store in DIR, or why it refuses it
//! ngd release                                  which it is, and the node protocols it speaks, as JSON
//! ```
//!
//! `--store DIR` opens one store member in DIR with this process as its only voter, through
//! `ng-member`'s API alone: ngd opens neither the log nor the database. Nothing a request
//! depends on is held only in this process, so a kill loses nothing that was answered. SIGTERM
//! is a clean stop (`Member::stop`), after which the next start trusts the database; any other
//! end of the process is a kill to the store, and the next start applies the log again.
//!
//! It speaks TLS and nothing else, on loopback too, with a certificate of the authority derived
//! from the root key (64 hex digits in a file only its owner reads). The start's line prints the
//! authority's pin, which every client checks. A join file names `--advertise`, or the address it
//! listens on. A test build (`--features plain-listener`) also takes `--plain`, HTTP with no TLS,
//! for the contract cases, which with `--store memory` makes a root key for the run; the build that
//! ships cannot.
//!
//! The values of secrets are in a folder of their own beside the store's, `DIR.secrets`, sealed under
//! a key derived from the root key: a root key that did not seal them is refused before anything is
//! written. With `--store memory` they are in memory too.
//!
//! `--audit-every` is how often the controllers are asked about every object once more, an hour if it
//! is not given. `--shorter-times` divides every length of time they decide by, for a script that
//! cannot wait for hours. Both are printed when they are given.
//!
//! It does not run as root. `ngd token` may, and the file stays its owner's.
//!
//! Every token, the root token and any other, is made by `ngd token add`; the server reads the
//! file again when it changes, and looks once a second whether it has or a line of it ran out.
#![forbid(unsafe_code)]

mod door;
mod raise;
mod room;

use door::{Door, House};
use raise::Raising;
use ng_control::{Clocks, Control, Watched};
use ng_crypto::{SealKey, ServerTls};
use ng_outside::{Keys, Providers};
use ng_secrets::Secrets;
use ng_session::{Exchanging, Sessions};
use ng_storeapi::Store;
use rustix::process::{DumpableBehavior, geteuid, getuid, set_dumpable_behavior};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime};
use tokio::signal::unix::{SignalKind, signal};

const USAGE: &str = "usage: ngd --store memory|DIR --listen ADDRESS:PORT --tokens FILE --root-key FILE [--advertise ADDRESS:PORT]\n           [--audit-every SECONDS] [--shorter-times N]\n       ngd token add FILE PERSON ROLE TENANT [EXPIRES [AGENT]]\n       ngd token remove FILE TOKEN | --hash START\n       ngd token list FILE\n       ngd judge DIR\n       ngd release";

/// How long a start waits for the member to lead and apply its whole log.
const READY_WITHIN: Duration = Duration::from_secs(60);

/// The features this binary was built with, printed at start: a test build says so.
fn features() -> Vec<&'static str> {
    let mut f = Vec::new();
    if cfg!(feature = "plain-listener") {
        f.push("plain-listener");
    }
    f.extend(ng_member::features());
    f
}

fn token(args: &[String]) -> ExitCode {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let add = |file: &str, [person, role, tenant, expires]: [&str; 4], agent| ng_authz::add_token(Path::new(file), person, role, tenant, expires, agent).map(|t| println!("{t}"));
    let out = match args.as_slice() {
        ["add", file, person, role, tenant] => {
            eprintln!("ngd token: the token ends after {}, since no end was given", ng_authz::USUAL_END);
            add(file, [person, role, tenant, ng_authz::USUAL_END], None)
        }
        ["add", file, person, role, tenant, expires] => add(file, [person, role, tenant, expires], None),
        ["add", file, person, role, tenant, expires, agent] => add(file, [person, role, tenant, expires], Some(agent)),
        ["remove", file, "--hash", start] => ng_authz::remove_hash(Path::new(file), start),
        ["remove", file, token] => ng_authz::remove_token(Path::new(file), token),
        ["list", file] => ng_authz::list_tokens(Path::new(file)).map(|all| println!("{all}")),
        _ => Err(USAGE.to_owned()),
    };
    match out {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ngd token: {e}");
            ExitCode::from(2)
        }
    }
}

enum StoreArg {
    Memory,
    Dir(PathBuf),
}

struct Opts {
    store: StoreArg,
    listen: String,
    advertise: Option<String>,
    tokens: PathBuf,
    door: Door,
    seal: SealKey,
    outside: Keys,
    clocks: Clocks,
}

fn parse(args: &[String]) -> Result<Opts, String> {
    let (mut store, mut listen, mut advertise, mut tokens, mut key) = (None, None, None, None, None);
    let mut clocks = Clocks::default();
    #[cfg(feature = "plain-listener")]
    let mut plain = false;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let mut val = || it.next().cloned().ok_or(format!("{a} needs a value"));
        match a.as_str() {
            "--store" => store = Some(val()?),
            "--listen" => listen = Some(val()?),
            "--advertise" => advertise = Some(val()?),
            "--tokens" => tokens = Some(val()?),
            // Read here, before the store is opened: a wrong key starts nothing.
            "--root-key" => key = Some(door::root_key(&PathBuf::from(val()?))?),
            "--audit-every" => clocks.audit_every = Duration::from_secs(number(a, &val()?)?.into()),
            "--shorter-times" => clocks.shorter_by = number(a, &val()?)?,
            #[cfg(feature = "plain-listener")]
            "--plain" => plain = true,
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    let store = match store.as_deref() {
        Some("memory") => StoreArg::Memory,
        Some("") => return Err("--store needs memory or a folder".into()),
        Some(dir) => StoreArg::Dir(PathBuf::from(dir)),
        None => return Err("--store is required".into()),
    };
    // With no TLS a key is there for the values of secrets alone, and one in memory is read by
    // nobody again.
    #[cfg(feature = "plain-listener")]
    if plain && key.is_none() && matches!(store, StoreArg::Memory) {
        let drawn: [u8; 32] = ng_crypto::random().map_err(|e| e.to_string())?;
        let text: String = drawn.iter().map(|b| format!("{b:02x}")).collect();
        key = Some(ng_crypto::RootKey::parse(&text).map_err(|e| e.to_string())?);
    }
    let key = key.ok_or("--root-key is required")?;
    let seal = SealKey::new(&key).map_err(|e| format!("the root key: {e}"))?;
    let outside = Keys::new(&key).map_err(|e| format!("the root key: {e}"))?;
    let door = Door::Tls(key);
    #[cfg(feature = "plain-listener")]
    let door = if plain { Door::Plain } else { door };
    Ok(Opts {
        store,
        listen: listen.ok_or("--listen is required")?,
        advertise,
        tokens: PathBuf::from(tokens.ok_or("--tokens is required")?),
        door,
        seal,
        outside,
        clocks,
    })
}

/// Where the values of a store's secrets are: beside it, so that a copy of the store has none.
fn beside(store: &Path) -> Result<PathBuf, String> {
    let mut name = store.file_name().ok_or("--store needs a folder with a name, since the values of secrets go in one beside it")?.to_owned();
    name.push(".secrets");
    Ok(store.with_file_name(name))
}

fn number(option: &str, value: &str) -> Result<u32, String> {
    value.parse().ok().filter(|n| *n > 0).ok_or(format!("{option} needs a whole number above zero, and not {value:?}"))
}

/// A folder that only this user reads, outside the store's, removed when it is dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Result<Scratch, String> {
        let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap_or_default().as_nanos();
        let dir = std::env::temp_dir().join(format!("ngd-{}-{now}", std::process::id()));
        std::fs::DirBuilder::new().mode(0o700).create(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        Ok(Scratch(dir))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        if let Err(e) = std::fs::remove_dir_all(&self.0) {
            eprintln!("ngd: {} is left: {e}", self.0.display());
        }
    }
}

/// What this release brings to the store in `dir`, a line each, or every reason it refuses it. Costs
/// one rebuild of the store, in TMPDIR, and writes nothing in `dir`.
fn verdict(dir: &Path) -> Result<Vec<String>, String> {
    use ng_member::offline::{open_reader, rebuild};
    let scratch = Scratch::new()?;
    let copy = scratch.0.join("copy.db");
    rebuild(dir, &copy, None).map_err(|e| format!("no copy at {} to judge this release on: {e}", copy.display()))?;
    ng_admission::Admission::judge(&open_reader(&copy)?, &ng_kinds::seed()?)
}

/// Judges what this release brings to a store of an earlier one, on a copy and before the store
/// is opened (ADR 0020): opening writes, so a release that is refused only then would leave its
/// marks in a store the release before goes on with. Only at the first start of a release.
fn judge(dir: &Path) -> Result<(), String> {
    let refused = |why: String| format!("the store's start is refused: {why}");
    if ng_member::offline::may_be_older(dir).map_err(|r| refused(r.to_string()))? {
        for line in verdict(dir).map_err(refused)? {
            eprintln!("ngd: this release brings: {line}");
        }
    }
    Ok(())
}

/// Opens the member in `dir`, makes it the store's only voter when the store is new, and waits
/// until it leads with its whole log applied. A refused start is an error naming why.
async fn open_member(dir: &Path, listen: &str) -> Result<(ng_member::Member, String), String> {
    std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let member = ng_member::Member::open(dir, ng_member::MemberConfig::new(1, listen))
        .await
        .map_err(|r| {
            // A refusal wrote nothing; the others failed after the start had begun to write.
            let what = if r.is_refusal() { "is refused" } else { "failed after it began to write" };
            format!("the store's start {what}: {r}")
        })?;
    let made = member.init().await.map_err(|e| format!("the store's member: {e}"))?;
    let since = Instant::now();
    loop {
        let st = member.status();
        if let Some(why) = &st.halted {
            return Err(format!("the store halted: {why}"));
        }
        if st.ready {
            let torn = st.torn.as_ref().map(|t| format!("; cut a torn tail: {t}")).unwrap_or_default();
            let made = if made { "; made a new store with this member as its only voter" } else { "" };
            return Ok((member, format!("{}{torn}{made}; ready in {} ms", st.start, since.elapsed().as_millis())));
        }
        if since.elapsed() > READY_WITHIN {
            return Err(format!("the store was not ready after {} s: {st:?}", READY_WITHIN.as_secs()));
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

async fn serve(o: Opts) -> Result<(), String> {
    let Opts { store, listen, advertise, tokens, door, seal, outside, clocks } = o;
    let auth = Arc::new(ng_authz::Auth::open(&tokens)?);
    match &store {
        StoreArg::Memory => {
            let secrets = Secrets::open(None, seal)?;
            serve_on((&listen, advertise), (door, outside), auth, clocks, secrets, (Arc::new(ng_memstore::MemStore::new()), "memory".into()), None).await
        }
        StoreArg::Dir(dir) => {
            let values = beside(dir)?;
            let raising = Raising::of(dir)?;
            raising.hand_over()?;
            raising.door()?;
            ng_secrets::check(&values, &seal)?;
            judge(dir)?;
            let (member, start) = open_member(dir, &listen).await?;
            // Once the store is this process's, nobody else writes there.
            let secrets = Secrets::open(Some(&values), seal)?;
            let stopping = Arc::new(AtomicBool::new(false));
            // A halted member answers every write Stopped; the process ends so that a
            // supervisor sees it, as `ngstore` does. Not while a clean stop runs.
            let (watch, quiet) = (member.clone(), Arc::clone(&stopping));
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    if quiet.load(Ordering::Acquire) {
                        return;
                    }
                    if let Some(why) = watch.halted() {
                        eprintln!("ngd: the store halted: {why}");
                        std::process::exit(1);
                    }
                }
            });
            // SIGTERM is a clean stop: the member writes its clean-stop marker, so the next
            // start trusts the database and does not apply the log again. Any other end of
            // the process is a kill to the store.
            let mut term = signal(SignalKind::terminate()).map_err(|e| format!("SIGTERM: {e}"))?;
            let stopper = member.clone();
            tokio::spawn(async move {
                term.recv().await;
                stopping.store(true, Ordering::Release);
                match stopper.stop().await {
                    Ok(how) => {
                        eprintln!("ngd: stopped on SIGTERM: {how}");
                        std::process::exit(0);
                    }
                    Err(e) => {
                        eprintln!("ngd: the clean stop on SIGTERM failed, so the next start applies the log again: {e}");
                        std::process::exit(1);
                    }
                }
            });
            serve_on((&listen, advertise), (door, outside), auth, clocks, secrets, (Arc::new(member), format!("{} ({start})", dir.display())), Some(raising)).await
        }
    }
}

async fn serve_on<S: Store>(
    (listen, advertise): (&str, Option<String>),
    (door, outside): (Door, Keys),
    auth: Arc<ng_authz::Auth>,
    clocks: Clocks,
    secrets: Secrets,
    (store, what): (Arc<S>, String),
    raising: Option<Raising>,
) -> Result<(), String> {
    // Admission writes through the store the controllers are woken by.
    let store = Arc::new(Watched::new(store));
    let admission = ng_admission::Admission::open(Arc::clone(&store), auth).await?;
    admission.keep_values(secrets.vault()).await?;
    // The controllers of every crate that holds some, each crate's own list.
    let controllers = [ng_control::controllers(), ng_secrets::controllers(), ng_outside::controllers()].into_iter().flatten().collect();
    let systems = [ng_secrets::systems(&secrets), ng_outside::systems(&secrets, outside)].into_iter().flatten().collect();
    let control = Control::new(store, admission.clone(), controllers, systems, clocks).await?;
    let listener = tokio::net::TcpListener::bind(listen).await.map_err(|e| format!("listen {listen}: {e}"))?;
    let addr = listener.local_addr().map_err(|e| e.to_string())?;
    let (tls, sessions, pin) = match door {
        Door::Tls(key) => {
            let (authority, join) = door::authority(&key)?;
            let pin = authority.pin().to_string();
            let tls = ServerTls::new(authority, &[door::HTTP, ng_session::LINK, ng_session::BULK]).map_err(|e| e.to_string())?;
            let providers = Providers::new(control.clone(), admission.clone(), secrets.clone());
            let exchange = Box::new(move |asked| -> Exchanging {
                let providers = providers.clone();
                Box::pin(async move { providers.exchange(asked).await })
            });
            let sessions = Sessions::new(control.clone(), ng_session::areas(secrets.clone()), join, exchange, advertise.unwrap_or_else(|| addr.to_string()), &pin)?;
            (Some(tls), Some(sessions), pin)
        }
        #[cfg(feature = "plain-listener")]
        Door::Plain => (None, None, String::new()),
    };
    let how = if tls.is_some() { format!("authority {pin}") } else { "plain".to_owned() };
    println!("ngd: listening on {addr}, {how}, store {what}, features {:?}", features());
    let Clocks { shorter_by, audit_every } = Clocks::default();
    if clocks.shorter_by != shorter_by {
        println!("ngd: every length of time that the controllers decide by is divided by {}", clocks.shorter_by);
    }
    if clocks.audit_every != audit_every {
        println!("ngd: the controllers are asked about every object again each {} s", clocks.audit_every.as_secs());
    }
    // Before anything here writes or says yes to anyone.
    if let Some(raising) = raising {
        raising.wait(&control, &listener, tls.as_ref()).await?;
    }
    tokio::spawn(admission.clone().keep_enrolled());
    let api = ng_api::router(ng_api::Api::new(admission, secrets.clone(), sessions.clone(), ng_view::Views::new(control.clone()), ng_outside::Trust::new(control.clone(), pin), raise::bundle()?.map(|b| b.bundle)));
    tokio::spawn(control.run());
    House::new(api, sessions).open(&listener, tls).await;
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("token") {
        return token(&args[1..]);
    }
    if args.as_slice() == ["release"] {
        println!("{}", serde_json::json!({ "release": ng_model::raise::RELEASE, "protocols": [ng_nodeproto::v1::PROTOCOL] }));
        return ExitCode::SUCCESS;
    }
    if let [word, dir] = args.as_slice()
        && word == "judge"
    {
        return match verdict(Path::new(dir)) {
            Ok(brings) => {
                brings.iter().for_each(|line| println!("{line}"));
                ExitCode::SUCCESS
            }
            Err(why) => {
                eprintln!("{why}");
                ExitCode::FAILURE
            }
        };
    }
    if getuid().is_root() || geteuid().is_root() {
        eprintln!("ngd: it does not run as root: start it as a user of its own, who owns its store and its files");
        return ExitCode::FAILURE;
    }
    // It holds the root key and values of secrets: no core file, and no other process reads its memory.
    if let Err(e) = set_dumpable_behavior(DumpableBehavior::NotDumpable) {
        eprintln!("ngd: closing its memory to others: {e}");
        return ExitCode::FAILURE;
    }
    let o = match parse(&args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("ngd: {e}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("ngd: runtime: {e}");
            return ExitCode::FAILURE;
        }
    };
    match rt.block_on(serve(o)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ngd: {e}");
            ExitCode::FAILURE
        }
    }
}
