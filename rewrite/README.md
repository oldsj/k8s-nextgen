# rewrite

The platform in Rust. [PLAN.md](PLAN.md) is the platform's plan: its programs, boundaries, protocol, budgets and slices. [FOUNDATION.md](FOUNDATION.md) holds the rules of what is built so far, the store and the typed core. Both are the specification, and this folder follows them. The decisions are in [docs/adr](../docs/adr).

A Cargo workspace of 33 crates under `crates/`, edition 2024, the toolchain pinned in `rust-toolchain.toml`, `Cargo.lock` committed. `checks/deps.sh` holds the boundaries: edges between workspace crates are an allow table; external crates are free if the root `Cargo.toml` declares them, but for the ones a table there gives to one crate alone (`openraft`, `rusqlite`, the TLS crates and others), and `ng-decide` has no dependency at all. For the two programs that run as root, `ng-agent` and `ng-super`, it also reads their whole trees: `checks/root-crates.txt` lists every external crate in them.

- **Shared (slice 0):** `ng-model` (plain data) and `ng-storeapi` (the `Store` and `Reader` traits), typed in from the plan. They change only between slices, on a request in a hand-back.
- **Track S, the store:** `ng-seglog`, `ng-sqlstate`, `ng-member`, `ng-storebin` (the binary `ngstore`). The load client that retries under request IDs is not a crate: it is a Go program under `tools/`, standard library only, written by track S.
- **Track C, the typed core:** `ng-memstore`, `ng-storecheck`, `ng-kinds`, `ng-authz`, `ng-admission`, `ng-api`, `ng-decide`, `ng-server` (the binary `ngd`).
- **Fair turns ([ADR 0022](../docs/adr/0022-control-plane-quota-and-authorization.md)):** `scripts/fair.sh` measures what one tenant's writes and reads do to another tenant, and with `NODE` to a node's session, against a release build of `ngd`. It takes three minutes of load on a machine that does nothing else, so `check-all.sh` does not run it.
- **Budgets ([PLAN.md](PLAN.md), section 5):** `scripts/budget.sh BIN BUNDLE` measures every row but b2, as root, on a machine that is no node and does nothing else. Its parts add up to about 80 minutes, and each can be run alone. It fails today: PLAN.md names the rows that are missed.
- **The seams of M1 ([PLAN.md](PLAN.md), section 1):** `ng-nodeproto`, `ng-apitypes` and `ng-crypto` are built, and the gateway of `ng-edge`, which `scripts/edge.sh` tries from outside. That needs root and about six minutes, so `check-all.sh` does not run it; the job `edge` of `rewrite.yml` does, on amd64 and arm64. It prints the figures of row m5, which `scripts/budget.sh` judges. The gateway's known limits are at the head of `crates/ng-edge/src/gateway.rs`. The others hold a program that answers "declared, not built", or the types their neighbors need. A slice fills each in.

`ngd` speaks TLS only, on loopback too. The contract cases speak plain HTTP, so they run against a test build with the cargo feature `plain-listener`; a default build does not know `--plain`. With `--store memory`, `--plain` makes a root key for the run if it is given none.

**The node protocol is pinned.** `pins/` holds the description of each version and its SHA-256, and `golden/` its frames byte for byte; a test fails when the types say something else. Version 1 may still change until a node outside the tests speaks it. Then a change is a new version. To write the files again after such a change:

```sh
cargo run -q -p ng-nodeproto --example describe >pins/node-1.txt
(cd pins && sha256sum node-1.txt >SHA256SUMS)
cargo test -p ng-nodeproto --test pins -- --ignored record
```

**So is the seed, once its release is cut:** `(cd seed && sha256sum kinds.json) >pins/seed-1.txt` in the commit that cuts release 1. A test then fails when the seed changes and the release (`RELEASE` in `ng-model`'s `raise.rs`) does not. Until then there is no such file, and the seed may change.

Build and run the gate on a Linux machine with rustup, which installs the pinned toolchain on first use. Build output goes to a folder outside the tree, one per track:

```sh
export CARGO_TARGET_DIR=/path/outside/the/tree/target
cargo build --workspace --locked
./gate.sh
```

`ng-super` stays beside every instance, so a release has it linked statically against musl, which takes 0.5 MiB resident against 1.8 for a plain build (budget m6). Both work the same. On the machine it is for:

```sh
rustup target add "$(uname -m)-unknown-linux-musl"
cargo build --release --locked --target "$(uname -m)-unknown-linux-musl" -p ng-super
```

`gate.sh` prints how many local allows of the wildcard lint the workspace holds, builds with `--locked`, runs Clippy with the denied lints, `checks/deps.sh`, `checks/jobs.py` (every script is run by a job, or listed as a run by hand), `cargo deny` (`deny.toml`: known faults, licenses, sources), `checks/compile.sh` (the compile checks under `checks/compile/`), and `cargo test` (among it `ng-server`'s test `core`: a controller's decisions, a release's finalize, and `ngd` started on the store of an earlier release under `golden/`), and ends `GATE PASS` or `GATE FAIL`. It needs `cargo-deny` at the version it names; the workflow `rewrite.yml` shows the download and its checksum. `check-all.sh` is what a change must pass, in three parts: `gate` (the gate, `scripts/tls.sh`, `scripts/cli.sh`, `scripts/secrets.sh`, `scripts/views.sh`), `control` (`scripts/node/link.py`, `scripts/node/control.py`, `scripts/controllers.sh`) and `cases` (the contract cases in memory, on disk and with kills). `check-all.sh PART` runs one, as each CI job does; with no argument it runs all. `scripts/secrets.sh` needs `strace` and, unless root runs it, a `sudo` that asks nothing: it kills `ngd` at chosen steps, and nobody but root may look at `ngd` closely enough for that.
