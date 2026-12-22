//! A small control plane in Rust that serves the conformance cases' API, with its state in
//! memory behind a store trait.
//!
//!     rust-core --listen 127.0.0.1:PORT --token-file FILE
//!
//! The token file holds the one admin token. No persistence, no Raft, no controllers that
//! run, no nodes, no sign-in.
#![forbid(unsafe_code)]

mod admission;
mod api;
mod authz;
mod kinds;
mod seed;
pub mod store;

use std::sync::{Arc, Mutex};

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let arg = |name: &str| args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned();
    let (Some(listen), Some(token_file)) = (arg("--listen"), arg("--token-file")) else {
        eprintln!("usage: rust-core --listen 127.0.0.1:PORT --token-file FILE");
        std::process::exit(2);
    };
    let token = match std::fs::read_to_string(&token_file) {
        Ok(t) if !t.trim().is_empty() => t.trim().to_owned(),
        _ => {
            eprintln!("rust-core: {token_file} holds no token");
            std::process::exit(2);
        }
    };
    let kinds = match seed::kinds() {
        Ok(k) => k,
        Err(e) => {
            eprintln!("rust-core: the seed does not check: {e}");
            std::process::exit(1);
        }
    };
    let app = Arc::new(api::Inner {
        store: Box::new(store::MemStore::new()),
        kinds,
        tokens: authz::Tokens::new(token),
        write: Mutex::new(()),
    });
    let listener = match tokio::net::TcpListener::bind(&listen).await {
        Ok(l) => l,
        Err(e) => {
            eprintln!("rust-core: listen on {listen}: {e}");
            std::process::exit(1);
        }
    };
    eprintln!("rust-core: serving on {}", listener.local_addr().map(|a| a.to_string()).unwrap_or(listen));
    if let Err(e) = axum::serve(listener, api::router(app)).await {
        eprintln!("rust-core: {e}");
        std::process::exit(1);
    }
}
