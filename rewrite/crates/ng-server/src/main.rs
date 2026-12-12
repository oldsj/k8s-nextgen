//! The binary `ngd`: opens a store, hands it to `ng-authz` and `ng-admission`, serves `ng-api`.
//! Wiring only.
//!
//! ```text
//! ngd --store memory --listen 127.0.0.1:PORT --tokens FILE
//! ngd token add FILE PERSON ROLE TENANT EXPIRES     prints the token
//! ngd token remove FILE TOKEN
//! ```
//!
//! Every token, the root token and any other, is made by `ngd token add`; the server reads the
//! file again when it changes.
#![forbid(unsafe_code)]

// The controller crate is linked here and called from C4 on; until then nothing names it.
use ng_decide as _;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;

const USAGE: &str = "usage: ngd --store memory --listen 127.0.0.1:PORT --tokens FILE\n       ngd token add FILE PERSON ROLE TENANT EXPIRES\n       ngd token remove FILE TOKEN";

/// The features this binary was built with, printed at start: a build with a break says so.
fn features() -> Vec<&'static str> {
    let mut f = Vec::new();
    if cfg!(feature = "break-refcheck") {
        f.push("break-refcheck");
    }
    if cfg!(feature = "break-proof") {
        f.push("break-proof");
    }
    f
}

fn token(args: &[String]) -> ExitCode {
    let out = match args {
        [op, file, person, role, tenant, expires] if op == "add" => {
            ng_authz::add_token(&PathBuf::from(file), person, role, tenant, expires).map(|t| println!("{t}"))
        }
        [op, file, token] if op == "remove" => ng_authz::remove_token(&PathBuf::from(file), token),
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

struct Opts {
    listen: String,
    tokens: PathBuf,
}

fn parse(args: &[String]) -> Result<Opts, String> {
    let (mut store, mut listen, mut tokens) = (None, None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let mut val = || it.next().cloned().ok_or(format!("{a} needs a value"));
        match a.as_str() {
            "--store" => store = Some(val()?),
            "--listen" => listen = Some(val()?),
            "--tokens" => tokens = Some(val()?),
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    match store.as_deref() {
        Some("memory") => {}
        Some(other) => return Err(format!("--store {other:?}: this build has only memory")),
        None => return Err("--store is required".into()),
    }
    Ok(Opts { listen: listen.ok_or("--listen is required")?, tokens: PathBuf::from(tokens.ok_or("--tokens is required")?) })
}

async fn serve(o: Opts) -> Result<(), String> {
    let auth = Arc::new(ng_authz::Auth::open(&o.tokens)?);
    let store = Arc::new(ng_memstore::MemStore::new());
    let admission = ng_admission::Admission::open(store.clone(), auth.clone()).await?;
    let reads = ng_authz::Reads::new(store);
    let app = ng_api::router(ng_api::Api::new(auth, reads, admission));
    let listener = tokio::net::TcpListener::bind(&o.listen).await.map_err(|e| format!("listen {}: {e}", o.listen))?;
    let addr = listener.local_addr().map_err(|e| e.to_string())?;
    println!("ngd: listening on {addr}, store memory, features {:?}", features());
    axum::serve(listener, app).await.map_err(|e| format!("serve: {e}"))
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("token") {
        return token(&args[1..]);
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
