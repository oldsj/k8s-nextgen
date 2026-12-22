# Spike: the control plane's logic in Rust, against the conformance cases

Date: 2026-12-12. The prototype is written in Go, and it will be rewritten; Rust is a candidate. Its lessons ask several times for a rule to be enforced "by type": that a new type construct cannot be missed by a walker, that a controller's function cannot write the store or read the clock (ADR 0030), and that only the authorisation code can say a caller may read a tenant. This spike asks whether those hold in Rust in practice, and how much of the control plane's contract a Rust slice meets in one sitting. It builds a small control plane in Rust that serves the conformance cases' API (`experiments/conformance`), with state in memory, and three compile-time demonstrations beside the Go equivalents.

Everything ran on **the laptop (Apple M2, 8 cores, 24 GB, macOS)**, shared with another long build run. Build times and memory are single runs under that load. Code: `experiments/rust-core/`.

The slice was written in one sitting by an AI coding agent that knows both languages, with the Go server at hand to probe the reply shapes. "Easy" and "hard" below describe the language and libraries, not how long a person new to Rust would take.

## The finding that matters most

**The types pay off for the control plane's structure, not for its data.** All three "by type" rules hold in Rust: adding a type construct makes the compiler name all five walkers; a controller's function cannot write its view, reach the store or read the clock; and a read proof cannot be built, defaulted or kept outside its module. Go cannot express two of those at all. It has no read-only reference, and the zero value of an exported struct is a proof anyone can make. But every refusal the 20 cases test is a check on data at run time, against a kind read from the store (ADR 0001). That code is map lookups and matches on a value's shape, and it would look the same in Go. The types check how the walkers are built, not whether any object is valid. A Rust rewrite gains three enforced invariants and pays in build time, build folder and crate count. It does not gain correctness in admission.

## Answers

**How much of the contract did a Rust slice meet in one sitting?** All 20 cases, on the first run. It took about an hour of writing, one compile fix (a missing crate feature), then 20 of 20 against the debug build, and 20 of 20 again against the release build (two runs). The Go reference passed 20 of 20 on the same runner (two runs). The slice is 1,437 lines of Rust and covers only what the cases touch: eight kinds, in memory, one admin token.

**Does "a walker cannot miss a construct" hold?** Yes, with one condition. With the constructs as a closed enum and no wildcard arm in any walker, adding one variant gave five errors, one per walker, each naming the missing pattern. The condition: a `_ =>` arm turns that off silently, and only a Clippy restriction lint that is off by default (`wildcard_enum_match_arm`) would flag it. The compiler names code that reads the enum, not code that makes it: the parser came from serde's derive and changed by itself. In the first build, `Type.Base` is a string: nine `switch` statements and 53 comparisons over it, across 14 non-test files, compile unchanged when a construct is added. Go's `exhaustive` and `gochecksumtype` linters would close part of that. The first build uses neither.

**Does "a controller's function is pure" hold?** Partly, and it is worth being exact about what enforces what.

| Mistake | Rust | Enforced by | Go |
|---|---|---|---|
| Write through the view it was given | refused, E0594 | the type system (`&T`) | compiles; a map in the view is changed (`go-forge`) |
| Reach the store | refused, E0433 | the crate has no dependency on it | compiles unless an import check refuses it |
| Read the clock | refused, E0433 | `#![no_std]`, a build setting | compiles unless an import check refuses it |
| `extern crate std;`, then the clock | **compiles** | a test that reads the crate's files | n/a |
| A `static` atomic, kept between calls | **compiles** | nothing; review or a lint | compiles |
| A reference cast to an address | **compiles** | nothing | compiles (`fmt`'s `%p`) |

Only the first row is the type system. The next two are a crate layout and a build setting, so they need a check to stay true: `core/tests/decide_has_no_deps.rs`, which failed with `decide/src/lib.rs links std 2 times` when an unguarded `extern crate std;` was added. Go would need an import allowlist for the same rows. Rust's check is one line long and closed by default, and Go's would be a list. The last two rows are open in both languages. *Inference:* the purity rule needs a review or lint step in either language. Rust makes the common mistakes compile errors and narrows what review must look for.

**Does an unforgeable authorisation proof hold?** Yes, for construction. Outside its module, a field literal (E0451), `Default::default()` (E0277) and a proof kept past the actor it was checked for (E0515) all fail to compile. In Go, the field literal is refused too, but `var p authz.ReadProof` and `authz.ReadProof{}` compile in any package, and a proof copies and outlives its request. The proof's limits are the same in both languages. It says a check passed for one tenant, and the read still compares the row's tenant with the proof's at run time. The unscoped reads admission needs (`find`, `get`, `all`) are public to the whole crate, so a handler could skip the proof. Closing that needs a module or crate boundary, the same tool Go has in `internal/` packages. The cases have only a root token, so the refusal path never ran.

**How far do static types reach when kinds are data?** Not far. See "What was hard". In short: the type tree and the value tree are Rust enums, and their walkers are checked. Every field of every object is not. A kind is looked up by name, a field by name or number, a value converted from JSON with checks on type, range, length, enum and required fields, and references are found by walking the value along its type, all at run time. A wrong field name or field number compiles. The refusal codes are strings, as in Go.

## Setup

- rustc and cargo 1.96.1, edition 2024. Crates as resolved: axum 0.8.9 (default features off; `http1`, `tokio`, `query`), tokio 1.54.2 (current-thread runtime), hyper 1.13.1, serde 1.0.230, serde_json 1.0.157, uuid 1.29.3 (`v7`, `serde`), sha2 0.11.3. The crate documentation was checked for current versions before writing. In all, 66 crates outside the workspace.
- Go 1.26.5 for the conformance runner, the first build (release 10) and `go-forge`.
- Builds used `CARGO_BUILD_JOBS=4` and `go build -p 4`, one build folder, no containers or virtual machines. Servers listened on 127.0.0.1 only.

## What was built

- **`core`, the server.** Five routes and a token check, on axum. Admission (`admission.rs`) does what the cases need, in this order: refuse an object named twice (P0201), look up the kind (P0202), convert each value against its kind (P0101 to P0106), find what a delete retires (P0205), resolve references against the changeset then the store, refuse a reference that must resolve (P0501), refuse a delete something depends on (P0301), find waiting references this changeset resolves, and hash the canonical diff. Request IDs replay or refuse (P0701). An unchanged put writes nothing. `/v1/plan` returns the same diff and hash as data, refused or not. `/v1/object` reads at a past index.
- **The store** is a trait (`last`, `now`, `at`, `commit`) with one implementation that keeps a snapshot per index. A commit checks previous revisions, name uniqueness and dangling references, then appends.
- **`kinds.rs`.** The type constructs (`string`, `int`, `bool`, `enum`, `quantity`, `ref`, `list`, `map`, `record`) are one enum, parsed from definition JSON by serde. Five walkers match on it with no wildcard arm. Eight seed kinds are definition data, checked at start like any kind.
- **`decide`, a controller's function.** A crate with `#![no_std]`, `#![forbid(unsafe_code)]` and no dependencies. It holds the first build's decision-budget rule (`budgetEnd` in `internal/controllers/hold.go`), ported line for line, and a small decision that returns a decision, nothing or a wait. It is not wired to the server: no controller runs.
- **`authz.rs`, the proof.** `ReadProof<'a>` has private fields and no `Clone`, `Default` or `Deserialize`, and borrows the actor it was checked for. The read routes and admission's naming of a referrer read only through functions that take one.
- **The demonstrations.** Each is a Cargo feature that adds one mistake (`demos.sh`). `go-forge` holds the same shapes in Go. `twin/` runs the Go and Rust budget rules on the same inputs.

## Results

**Conformance.** 20 of 20, two runs (debug, release). The Go reference 20 of 20, two runs.

**The one break.** With `--features break-refcheck`, which takes out admission's reference rule and the store's dangling-reference check, case 09 fails on six checks. The delete is accepted (status 200, codes `[]`, want `[P0301]`), `last` moves, and the workload is gone. Cases 11 and 17 fail with it. Restored, all three pass. One run each.

**The twin.** On the trace of the first build's `TestBudgetUneven` (5,000 steps, budget 5, refill 100 ms, seed 7), Go's `budgetEnd`, run in its own package through `go test -overlay`, and the Rust port give the same 5,001 lines: 4,111 decisions, 1,342 steps held. One run. With the port's parentheses taken out, the traces differ from the first line.

**Lines.** Non-blank lines that are not `//` comments (doc comments excluded too):

| | Lines | What it covers |
|---|---|---|
| Rust `core/src` + `decide/src` | 1,437 | the 20 cases, eight kinds, in memory |
| of which `kinds.rs` | 343 | type enum, five walkers, kind check |
| Go `internal/kinds` (non-test) | 4,004 | the same job and much more: every kind, files, records, text forms |
| of which `types.go`, `validate.go`, `refs.go`, `record.go`, `text.go` | 927 | the nearest match to `kinds.rs` |
| Go `internal/admission` (non-test) | 8,462 | admission for release 10, budgets, quotas, sign-in, secrets, routes |
| Go `internal/store` / `internal/api` (non-test, top level of each) | 4,235 / 3,904 | the SQLite store; the full API |

The Go packages do far more than the slice, so the line counts do not compare the languages. The nearest like-for-like is the type walkers: 343 lines of Rust against 927 of Go. The Rust has fewer kinds and no text form, so even that overstates the gap.

**Builds.** One run each.

| | Rust slice | Go first build (78,675 non-test lines) |
|---|---|---|
| Cold build | debug 8.5 s (23.4 s CPU), release 12.8 s (40.9 s CPU) | not run (see below) |
| Rebuild after one changed line | debug 0.63 s, release 3.41 s | 5.64 s (one line in `internal/kinds`, by overlay) |
| Check after one changed line | `cargo check` 0.19 s | `go vet` on kinds and admission 1.71 s |
| No change | | `go build` 0.17 s; `go vet ./...` 1.44 s |
| Build folder | 345 MB (debug and release), 418 MB with checks and tests | shared Go cache, not measured |
| Binary | release 2,075,376 bytes; stripped 1,656,496 | 47,776,690 bytes; 33,967,762 with `-s -w` |

The Go cold build was not run. It would have needed a second Go cache, and its time would be SQLite, esbuild, goja and Raft, which the slice has no counterpart for. Go's one-line rebuild links a 47 MB program and, judging by its 8.6 s of CPU, recompiles more than `kinds`, so it does not compare with a one-crate slice either.

**Resident memory.** 5 s after start, then after the 20 cases. One run each.

| | Idle | After the cases |
|---|---|---|
| Rust slice, release | 2,928 KB | 4,368 KB |
| Go first build | 39,536 KB | 46,448 KB (46,672 KB in an earlier run) |

Not like for like: the Go server opens SQLite and Raft, seals secrets and starts its controllers. The Rust figure is a floor for an HTTP server with this logic, not a forecast for a full control plane.

## What was easy

- **Serde for the definitions.** One internally tagged enum parsed every type construct, and `deny_unknown_fields` gave the strict request envelope that case 12 checks. Go's decoder has `DisallowUnknownFields` too.
- **Axum.** Five handlers, shared state behind an `Arc`, and a `std` mutex for the one write path, taken after the body is read, so it is never held across an `await`. No async trouble.
- **The borrow checker, because it was avoided.** Snapshots are `Arc`s, rows inside them are `Arc`s, and a commit clones the snapshot. No reference outlives a request, and the only lifetime in the program is the proof's. That kept the slice simple, and it is also the shortcut a real store cannot take (see below).
- **First build to first pass.** About 1,400 lines written before the first compile gave 11 errors, all from one missing crate feature. After that one-line fix it built, and the first run of the cases passed all 20. *Inference:* the types caught slips as the code was written, in the agent's editor loop, but no count of those was kept.

## What was hard

- **Kinds as data (ADR 0001).** This cuts most against Rust, so here is the detail. In `kinds.rs` and `admission.rs` (715 lines), the compiler checks the structure: the five walkers over `Type`, the matches over `Value`, the plan's operations, and that every conversion's error is handled (`Result`). It checks no rule about an object. A kind is found by name (`kinds.get(&c.kind)`), and indexing a missing one (`kinds[&p.kind]`) is a panic at run time. A field is found by name, or by a `u32` field number with nothing to tie it to its kind. Values are a `Value` enum keyed by field number. The fields that must resolve are a table of strings (`("workload", "secrets.secret", "P0501")`). The refusal codes are `&'static str`. Each of these would be a string or a map in Go, written the same way. The cases test refusals, and every one is a run-time check that the compiler cannot see. *Inference:* typed views for the built-in kinds could be generated from the seed at build time, so that a controller of workloads reads `workload.mounts` and not `fields[&9]`. A kind a person adds can never have Rust types. Go could generate the same views.
- **Errors arrive in phases.** rustc stops at the first phase that fails. A name that does not resolve hides a borrow error in the same build, and a missing trait hides a privacy error. Each demonstration needed its own feature to show its error. In daily work it means a fix can uncover a second wave of errors.
- **A silent precedence trap.** Go gives `>>` and `%` the same precedence, and Rust does not. A line-for-line port of `seed>>20%180` compiles in Rust with another meaning and no warning. Only the twin caught it. Ports need tests on the same inputs, whatever the types say.
- **One feature flag.** The first build failed with 11 errors because uuid's `serde` feature was off. One line fixed it.

## What could not be verified

- A Go cold build, and Go's linters (`exhaustive`, `gochecksumtype`, an import allowlist) on the same three rules. The claim that Go can close part of the gap with them is reasoning, not a run.
- Clippy: neither `wildcard_enum_match_arm`, `disallowed_types` nor `precedence` was run.
- The proof's refusal path. The cases use one root token, so no caller was ever refused a read.
- Concurrency. One client at a time, a single-threaded runtime, one write lock.
- Memory as history grows. Each commit copies the snapshot and keeps every one, so memory grows with objects times entries. A real store shares structure or keeps versions per row, and then lifetimes and borrowing return in earnest.
- Whether `decide`'s shape fits a real controller. Only the budget rule was ported. The instances controller's real decision, with its observations and due times from a runtime, was not.
- Anything on arm64 Linux or amd64. Everything ran on the laptop.
- Repeat runs. Every figure rests on one run, or two where stated.

## What this means for a rewrite

- **Model the type constructs as a closed enum and forbid wildcard arms on it** (`#![deny(clippy::wildcard_enum_match_arm)]` on the walkers' module). The compiler then keeps a list the Go build keeps by hand.
- **Put controllers' functions in a `no_std` crate with no dependencies**, behind a test like `decide_has_no_deps.rs`, and pass views by shared reference. Writing the store and reading the clock become compile errors. Review still owns statics and addresses.
- **Make authorisation proofs values with private fields and a lifetime**, and route every cross-tenant read through functions that take one. Put the unscoped reads in a module only admission can see, or the proof is a convention.
- **Do not expect the types to check admission.** Kinds are data, and so are the rules on objects. The conformance cases, and tests like them from outside, stay the main check whatever the language.
- **Budget for the cost.** 66 crates and 345 MB of build output for a slice of 1,437 lines. Cold builds of seconds, not the Go cache's fractions. Incremental builds and `cargo check` were fast at this size. *Inference:* a full control plane of tens of thousands of lines in one crate will rebuild far slower than 0.6 s, and should be split into crates early.
- **Test every port on the same inputs** as the Go it replaces. The one bug in this spike was a port that compiled.

## How to rerun

From the repository root, with `CARGO_TARGET_DIR` set outside the tree:

```sh
experiments/rust-core/run.sh                       # the 20 cases against the Rust server; about 20 s after the build
FEATURES=break-refcheck experiments/rust-core/run.sh experiments/conformance/cases/09-*.json   # the one break
experiments/rust-core/demos.sh                     # the compile failures and go-forge; last line DEMOS OK
experiments/rust-core/twin/run.sh                  # Go and Rust budget rule on 5,000 inputs; last line TWIN SAME 5001
(cd experiments/rust-core && cargo test)           # unit tests and the no-std check
experiments/conformance/run.sh                     # the same cases against the Go first build
```

`experiments/rust-core/README.md` gives the compiler's words for each demonstration.
