# rewrite

The platform in Rust. [PLAN.md](PLAN.md) is the platform's plan: its programs, boundaries, protocol, budgets and slices. [FOUNDATION.md](FOUNDATION.md) holds the rules of what is built so far, the store and the typed core. Both are the specification, and this folder follows them. The decisions are in [docs/adr](../docs/adr).

A Cargo workspace of fourteen crates under `crates/`, edition 2024, the toolchain pinned in `rust-toolchain.toml`, `Cargo.lock` committed. `checks/deps.sh` holds the boundaries: edges between workspace crates are an allow table; external crates are free if the root `Cargo.toml` declares them, except that only `ng-member` names `openraft`, only `ng-sqlstate` names `rusqlite`, `ng-seglog` names no `tokio`, and `ng-decide` has no dependency at all.

- **Shared (slice 0):** `ng-model` (plain data) and `ng-storeapi` (the `Store` and `Reader` traits), typed in from the plan. They change only between slices, on a request in a hand-back.
- **Track S, the store:** `ng-seglog`, `ng-sqlstate`, `ng-member`, `ng-storebin` (the binary `ngstore`). The load client that retries under request IDs is not a crate: it is a Go program under `tools/`, standard library only, written by track S.
- **Track C, the typed core:** `ng-memstore`, `ng-storecheck`, `ng-kinds`, `ng-authz`, `ng-admission`, `ng-api`, `ng-decide`, `ng-server` (the binary `ngd`).

Build and run the gate on a Linux machine with rustup, which installs the pinned toolchain on first use. Build output goes to a folder outside the tree, one per track:

```sh
export CARGO_TARGET_DIR=/path/outside/the/tree/target
cargo build --workspace --locked
./gate.sh
```

`gate.sh` prints how many local allows of the wildcard lint the workspace holds, builds with `--locked`, runs Clippy with the denied lints, `checks/deps.sh`, `checks/compile.sh` (the compile checks under `checks/compile/`) and `cargo test`, and ends `GATE PASS` or `GATE FAIL`.
