# rust-core: the control plane's logic in Rust, against the conformance cases

A time-boxed spike. It asks whether Rust's types pay off for the control plane's logic: the prototype's lessons ask several times for things to be enforced "by type", and this folder checks whether those hold in Rust, and how much of the control plane's contract a Rust slice meets in one sitting. The findings are in `docs/research/spike-rust-core.md`. Nothing here is part of the first build, and nothing in the first build was changed.

Toolchain: rustc and cargo 1.96.1, edition 2024. Crates as resolved in `Cargo.lock`: axum 0.8.9 (http1, tokio and query only), tokio 1.54.2, hyper 1.13.1, serde 1.0.230, serde_json 1.0.157, uuid 1.29.3 (v7, serde), sha2 0.11.3. Go 1.26.5 for the runner, the twin and `go-forge`.

## What is here

| Path | What it is |
|---|---|
| `core/` | The server, `rust-core`: `/v1/apply`, `/v1/plan`, `/v1/changesets`, `/v1/object` (with `at`), `/v1/status`, one admin token. State in memory behind the `Store` trait (`core/src/store.rs`). No SQLite, no Raft. |
| `core/src/kinds.rs` | Type constructs as a closed enum, `Type`, and the five walkers over it: `convert` (JSON to a value), `display`, `refs`, `describe`, `assign` (field IDs at kind check). No walker has a wildcard arm. |
| `core/src/seed.rs` | Eight kinds as definition data (tenant, node, secret, volume, workload, gateway, route, domain), parsed and checked at start like any kind. |
| `core/src/admission.rs` | Admission: the twice check, values against the kind, references resolved in commit order, the reference rule (P0301), the plan's diff and its hash. |
| `core/src/authz.rs` | `ReadProof`: a value that says the caller may read one tenant. Only `may_read` and `may_read_id` in this module make one. |
| `decide/` | A controller's function in a crate with `#![no_std]`, `#![forbid(unsafe_code)]` and no dependencies (ADR 0030). It holds `budget_end`, ported line for line from the first build's `internal/controllers/hold.go`, and `decide_start`, a small decision that uses it. |
| `decide/examples/budget_trace.rs`, `twin/` | The Rust and Go budget rules on the same 5,000 inputs, compared line for line. |
| `core/tests/decide_has_no_deps.rs` | The check the compiler cannot make: `decide` declares no dependency and links `std` nowhere but in its demonstration. |
| `go-forge/` | The same proof and view shapes in Go, to show what Go accepts. Its own module. |
| `run.sh` | The conformance cases against the Rust server. |
| `demos.sh` | Every compile-time demonstration, with its verdict. |

Every demonstration is a Cargo feature that adds one mistake to the code. Each needs its own feature because rustc reports in phases: a name that does not resolve stops the build before the borrow checker runs, so two mistakes in one build show only the first.

## How to rerun

From the repository root. Set `CARGO_TARGET_DIR` to keep the build folder out of the tree (it is about 350 MB).

```sh
experiments/rust-core/run.sh                                 # the 20 cases: "conformance: 20 of 20 cases pass"
FEATURES=break-refcheck experiments/rust-core/run.sh experiments/conformance/cases/09-*.json   # the one break: fails
experiments/rust-core/demos.sh                               # the compile failures: "DEMOS OK"
experiments/rust-core/twin/run.sh                            # Go and Rust budget rule: "TWIN SAME 5001"
(cd experiments/rust-core && cargo test)                     # unit tests and the no-std check
```

`run.sh` builds the server and the runner, makes a token, starts the server on a free port in 47820 to 47860 on 127.0.0.1, runs the cases, and stops the server by its process ID. `twin/run.sh` lays `twin/budget_twin_test.go` into the first build's controllers package with `go test -overlay`, so the first build's own `budgetEnd` runs and its files are not changed.

## The conformance cases

`run.sh`: **20 of 20 pass** on the first run against the debug build, and 20 of 20 again against the release build (two runs). The Go reference passed 20 of 20 on the same runner (two runs).

The one break: `--features break-refcheck` takes out the reference check, both admission's (P0301) and the store's dangling-reference check. Case 09 then fails:

```text
FAIL delete-depended-refused
    store.last.moves: got true (3 -> 4), want false
    outcome: got accepted (status 200), want refused
    codes: got [], want [P0301]
    object[root/c60a95e-1-a workload api].exists: got false, want true
```

Cases 11 and 17 fail with it, since each deletes something depended on in an early step. Without the feature all three pass again.

## The compile failures

The compiler's words, from `demos.sh` and `cargo check` on rustc 1.96.1. Line numbers are those of the files as kept.

### 1. A new type construct: the compiler names every walker

`cargo check -p rust-core --features demo-walker` adds one variant, `Tagged { variants }`, to `Type`, and nothing else. Five errors, one for each walker (`convert` at line 129, `display` 259, `refs` 305, `describe` 336, `assign` 356):

```text
error[E0004]: non-exhaustive patterns: `&kinds::Type::Tagged { .. }` not covered
   --> core/src/kinds.rs:129:11
    |
129 |     match t {
    |           ^ pattern `&kinds::Type::Tagged { .. }` not covered
    |
note: `kinds::Type` defined here
   --> core/src/kinds.rs:18:10
    |
 18 | pub enum Type {
    |          ^^^^
...
 35 |     Tagged { variants: Vec<SubField> },
    |     ------ not covered
error[E0004]: non-exhaustive patterns: `(&kinds::Type::Tagged { .. }, _)` not covered
   --> core/src/kinds.rs:259:11
error[E0004]: non-exhaustive patterns: `(&kinds::Type::Tagged { .. }, &kinds::Value::Int(_))`, `(&kinds::Type::Tagged { .. }, &kinds::Value::Bool(_))`, `(&kinds::Type::Tagged { .. }, &kinds::Value::Str(_))` and 3 more not covered
   --> core/src/kinds.rs:305:11
error[E0004]: non-exhaustive patterns: `&kinds::Type::Tagged { .. }` not covered
   --> core/src/kinds.rs:336:11
error[E0004]: non-exhaustive patterns: `&mut kinds::Type::Tagged { .. }` not covered
   --> core/src/kinds.rs:356:11
error: could not compile `rust-core` (bin "rust-core") due to 5 previous errors
```

The parser is not named: serde's derive reads `"base": "tagged"` by itself. The compiler names consumers of the enum, not producers. A walker written with a `_ =>` arm is not named at all; only Clippy's `wildcard_enum_match_arm`, a restriction lint that is off by default, would flag it.

In Go, `Type.Base` is a string, and the walkers switch on it or compare with it: nine `switch` statements and 53 comparisons across 14 non-test files of the first build (among them `internal/kinds/validate.go`, `refs.go`, `record.go`, `kindkind.go`, `migrate.go`, `internal/authoring/types.go`, `lower.go`, `internal/store/schema.go`). Adding a construct compiles with every one unchanged. Go's `exhaustive` or `gochecksumtype` linters could close part of that; the first build uses neither.

### 2. A controller's function: no store, no clock (ADR 0030)

`decide/` writes back what it read (`demo-store-write`):

```text
error[E0594]: cannot assign to `view.revision`, which is behind a `&` reference
   --> decide/src/lib.rs:127:9
    |
127 |         view.revision = view.revision + 1;
    |         ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ `view` is a `&` reference, so it cannot be written to
```

It reaches the store (`demo-store-crate`):

```text
error[E0433]: cannot find module or crate `rust_core` in this scope
   --> decide/src/lib.rs:133:9
    |
133 |         rust_core::store::MemStore::new();
    |         ^^^^^^^^^ use of unresolved module or unlinked crate `rust_core`
```

It reads the clock (`demo-clock`):

```text
error[E0433]: cannot find module or crate `std` in this scope
   --> decide/src/lib.rs:139:20
    |
139 |         let _now = std::time::Instant::now();
    |                    ^^^ use of unresolved module or unlinked crate `std`
```

What a determined author can still do (`demo-escape` compiles): write `extern crate std;` at the top, and the clock, files and sockets are back. So are a dependency added to `decide/Cargo.toml`, a `static` atomic in `core::sync::atomic` (state kept between calls, so the same inputs give different answers), a reference cast to an address (safe code, and different on each run), and a `Cell` added to an input type by whoever owns the crate. The compiler stops none of these. `core/tests/decide_has_no_deps.rs` catches the first two: with an unguarded `extern crate std;` added, it fails with `decide/src/lib.rs links std 2 times`. The atomic, the address and the cell need review or a lint (Clippy's `disallowed_types`; not tried here).

What is enforced by what: writing through the view is refused by the type system and needs nothing else. Reaching the store and reading the clock are refused because the crate has no `std` and no dependencies, which is a build setting and needs the test to stay true. Go has no read-only reference: `go-forge` passes a view to a function that changes the map inside it, and it compiles and changes it.

The port: `budget_end` is `budgetEnd` line for line. On `TestBudgetUneven`'s trace (5,000 steps, budget 5, refill 100 ms, seed 7), the two give the same 5,001 lines: 4,111 decisions, 1,342 steps held (one run). One trap in the port: Go's `seed>>20%180` is `(seed>>20)%180`, because Go gives shifts and `%` the same precedence; in Rust `>>` binds looser, so the same text means `seed >> (20 % 180)`, a shift with no remainder taken. rustc compiles it without a warning (Clippy's `precedence` lint may flag it; not run). With the parentheses taken out, `twin/run.sh` prints `TWIN DIFFER` from the first line.

### 3. An authorisation proof code outside its module cannot make

A field literal outside `authz` (`demo-forge`):

```text
error[E0451]: fields `tenant` and `_actor` of struct `ReadProof` are private
   --> core/src/api.rs:212:24
    |
212 |     authz::ReadProof { tenant: view.root(), _actor: std::marker::PhantomData }
    |                        ^^^^^^ private field ^^^^^^ private field
```

A default value (`demo-forge-default`):

```text
error[E0277]: the trait bound `ReadProof<'_>: Default` is not satisfied
   --> core/src/api.rs:217:5
    |
217 |     Default::default()
    |     ^^^^^^^^^^^^^^^^^^ the trait `Default` is not implemented for `ReadProof<'_>`
```

A proof kept past the actor it was checked for (`demo-forge-outlive`):

```text
error[E0515]: cannot return value referencing local variable `actor`
   --> core/src/api.rs:224:5
    |
224 |     authz::may_read(&actor, view, "root").unwrap()
    |     ^^^^^^^^^^^^^^^^------^^^^^^^^^^^^^^^^^^^^^^^^
    |     |               |
    |     |               `actor` is borrowed here
    |     returns a value referencing data owned by the current function
```

Go (`go-forge`, `go run .`) refuses the field literal, `cannot refer to unexported field tenant in struct literal of type authz.ReadProof`, but accepts `var p authz.ReadProof` and `authz.ReadProof{}` in any package, and any proof copies and outlives its request:

```text
zero proof names tenant ""; empty literal ""; copy ""
after decide, the view's api is "changed"
```

Where the proof is used: `/v1/object` and `/v1/changesets` read only through `Snapshot::object` and `Snapshot::changesets`, which take a proof. Admission's reference rule names a referrer in another tenant only through `may_read_id` and `Snapshot::describe`, which takes a proof (case 11). Its limits: the proof says a check passed for one tenant, and `describe` still compares the row's tenant to the proof's at run time; admission's unscoped reads (`find`, `get`, `all`) are public to the whole crate, so a handler could skip the proof; and the cases have only a root token, so the refusal path never runs in them.

## What was not built

Persistence, Raft, controllers that run, nodes, sign-in, the CLI, quotas, write budgets in admission, tenant-scoped tokens, and every kind past the eight in `seed.rs` (workload without `files` and `secret_versions`). Each commit copies the whole snapshot and keeps every one, so memory grows with objects times entries; a real store would share structure or keep versions per row.
