# The rewrite's typed core in Rust, against the conformance cases

Date: 2026-12-12. The first build is Go and will be rewritten. The branch `rust-foundation` starts that rewrite under `rewrite/`. This note covers its typed core: slices C1 to C5 of `rewrite/PLAN.md` and the fix slice after an independent check of the tenant boundary. It decides nothing.

Everything ran on **a Linux virtual machine**, 2 CPUs and 2 GiB where a commit message gives its size. The store under it is in [its own note](rewrite-store.md), and the figures beside the first build in [the measurements](rewrite-measured.md). An AI coding agent wrote each slice. Three kinds of run are kept apart: **the builder** of a slice, **the merge** (the script run again on the merged tree), and **the independent check**. Figures are from the slices' commit messages.

## The finding that matters most

**The contract carried the rewrite, and the types held the boundary only after a check from outside.** The Rust core passes the same cases as the first build, 80 when it was built and 88 now, on a store on disk, killed before every write, and no case was changed to pass it. The compiler holds three rules the first build keeps by hand. But one of them, that a read of a tenant needs a proof, passed every compile check as first built and was open: the independent check planted a route that made a trust root of its own and was given another tenant's objects. All eight of its findings came from running the server. None was a type error.

## The contract

The conformance cases (`experiments/conformance/`) are JSON files, one invariant each. A runner sends each case over the HTTP API and compares named figures, never a sentence. It imports nothing from either build, so the same cases run against the first build (`run.sh`) and `ngd` (`rewrite/scripts/conformance.sh`).

- **80 cases** when the core was built, 30 on tenants. The first build passes 80 of 80 (the merge).
- **Cases changed under the rewrite: none,** by C5's commit message.
- **A second round, cases 81 to 89:** referrer pages, P0519 and P0518 on kinds, a kind changed between approve and apply, an agent acting for a person. The first 80 pass unchanged on `main`'s first build, one release later (the builder's run), so its progress forced no change to a case. At the merge, 88 of the 89 pass on the first build and on `ngd` on disk with a kill before every write. The one that does not is case 86.
- **One disagreement between an ADR and the first build: case 86.** ADR 0002: "The kind revision names the oldest shape it accepts. Input in an accepted older shape is converted forward through the stored migrations, with a warning". The first build refuses such input (P0101, P0103), and the ADR does not mark that as a limit of the first build. The Rust core fails the case too (the merge's run): `rewrite/crates/ng-kinds/src/kind.rs` builds only the convert step. The case carries the tag `adr`, which keeps it out of a run that lists the other tags.

## What is built

- **`ng-kinds`:** the type tree and value tree as closed enums, nine walkers, the seed as data. Rule: no wildcard arm on `Type`, `Value`, `Op` or `Verdict`.
- **`ng-admission`:** a changeset evaluated into a proposal: references, deletion, Request IDs, plan as the same turn with no commit. In smallest forms: one writer per object, a memory quota, write budgets, approvals, a convert step. Rule: the store is reached through the `Store` trait only.
- **`ng-authz`:** actors and grants from the token file (the code says credential file), and every read of a tenant. Rule: the proof is made and spent inside `Reads::read`; its type is not exported.
- **`ng-api`:** the HTTP routes. Rule: it names no store crate. A handler gives a token and names a read.
- **`ng-decide`:** the outcomes controller's decision. Rule: `#![no_std]`, no dependency, no `unsafe`, its view by shared reference.
- **`ng-memstore`, `ng-storecheck`, `ng-server`:** the store in memory, twelve checks against the trait, and `ngd`, wiring that never opens the log or the database.

## What the compiler enforces, and what it does not

`rewrite/checks/compile.sh` runs ten checks in the gate. Each plants one mistake behind a Cargo feature and wants one error code.

- `walkers`: a new type construct. E0004 in each of the nine walkers.
- `wildcard`: a `_` arm on each of the four enums. Refused by Clippy's `wildcard_enum_match_arm`, denied workspace-wide.
- `proof-literal` (E0422), `proof-default` (E0425), `proof-kept` (E0624), `own-auth` (E0624): a proof by field literal, by `Default`, kept, or from a handler's own token file.
- `raw-read` (E0433): the store's reader named in `ng-api`.
- `decide-write` (E0594), `decide-store` (E0433), `decide-clock` (E0433): a controller's function writes its view, names the store, names the clock.

`rewrite/checks/deps.sh` fails on a crate edge the plan's table does not allow, and on `static`, `unsafe` or any `extern crate` but `alloc` in `ng-decide`.

**Not enforced.** Two checks are the type system proper (E0004, E0594). Four are privacy, three a crate layout or build setting, one a lint; each holds only while the gate runs it. `ng-server` may name every crate, so a route added there is outside the boundary. No type stops a handler writing the server's own token file. A reference cast to an address in `ng-decide` is left to review. No check covers an object: a kind is data.

## What was shown

Scripts are under `rewrite/`.

| Claim | Script | Result | Run by |
|---|---|---|---|
| C1: the core in memory | `scripts/conformance.sh`, five tags | PASS 38/38 | builder, merge |
| Break: the reference rule out of admission | the same | the four delete cases fail | builder |
| C2: tenants and the proof | `conformance.sh`; `scripts/boundary.sh` | PASS 80/80; BOUNDARY PASS, 81 attempts | merge |
| Break: the proof given without the scope test | both | 3 tenant cases and 32 of 81 attempts fail | builder |
| C3: on disk, a kill before every write | `conformance.sh --kill` | PASS 80/80; 282 kills, `last` and `digest` equal across each. 80 of 80 again after the store's fix (merge) | builder, merge |
| Break: request IDs kept in memory, not found by their entry | the same | 4 of 5 request cases fail across a kill | builder |
| The boundary, from outside | `verify/` | about 115 judged attempts; eight findings | independent check |
| The fixes | `verify/`; `conformance.sh --kill`; `boundary.sh` | `creds-attack.sh` 0 failed (3 before); the budget refusal holds; planted routes refused (E0624, E0432, E0425); PASS 80/80; BOUNDARY PASS | builder, merge |
| Break: `prove` and the reads public | `checks/compile.sh` | both proof checks fail | builder |
| C4: the twin, 5,000 generated cases | `scripts/twin.sh` | TWIN SAME 5000; all 27 Go branches reached, the least by 11 cases | builder, merge |
| Break: the deadline waits at the deadline itself | the same | TWIN DIFFER 308 of 5000 | builder, merge |
| C5: both core breaks, on disk with kills | `conformance.sh --kill` | without the reference rule the same 4 of 80 fail; without the scope test 6 fail (3 at C2: every read route now passes the one scope test) | builder |
| The second round, cases 81 to 89 | `experiments/conformance/run.sh`; `conformance.sh --kill`; `boundary.sh` | first build: PASS 88/88 on the default tags, case 86 failing as its `known_failure` says; `ngd` on disk with kills: PASS 88/88; BOUNDARY PASS on disk | builder, merge |
| Break: the agent made the writer | `conformance.sh`, cases 87 to 89 | 1 of 3 | builder |

## What the independent check found

One pass on the second core slice, its scripts kept under `rewrite/verify/`. Found, all seen:

1. **A handler opens a token file of its own and is given a proof for any tenant.** Fixed. The reads own the server's one `Auth` and take a token and the name of a read; `own-auth` holds it.
2. **A handler keeps a proof past its request by leaking its actor.** Fixed. No route is given a proof; `proof-kept` holds it.
3. **A missing or damaged token file leaves the last tokens in force, silently.** Fixed. It admits no token, and `ngd` prints why.
4. **A token line follows its path to a tenant deleted and made again under the same name.** Fixed. A line is bound to the tenant it first enrolled on.
5. **A spent write budget names the tenant above that holds it.** Fixed. A refusal names a tenant, or a figure of one, only when the actor may read it (Q0102, Q0104, Q0201, P0605).

**Three are left by intent, as open questions for the owner.** Each still fails in the check's script.

6. **A plan tells whether a root object exists:** it answers resolved or unresolved for a reference into the root.
7. **A quota above the token's line can be read to the byte by bisecting plans.** Plans cost nothing and leave no entry.
8. **The cluster-wide index in every reply counts every tenant's writes.** ADR 0022 already lists this limit.

**Two places the Rust build chose otherwise.** For a broken token file the first build answers 503 naming the file; the Rust build answers 401 and prints the reason on the server. And the first build also resolves a token line by its path: a finding about the first build, stated by the fix slice with no run recorded.

## What the types bought, and what they did not

Held against [spike-rust-core.md](spike-rust-core.md):

- **The walker rule held,** with the spike's condition: it is a lint.
- **The proof's lifetime did not hold the boundary.** The spike said a proof "cannot be built, defaulted or kept outside its module". A leaked actor kept one. What holds now is privacy and crate edges. *Inference:* Go has that tool too, so the gain over Go here is smaller than the spike claimed.
- **The types do not check admission,** as the spike said. Every rule the second round added is a check on data at run time.
- **A real controller's decision fits the pure shape.** The port matched on the first run that compared anything. It showed what the Go function reads for itself: the running clock, seven store reads, the timing settings. Its writes are left to the port's caller, untwinned. The twin was taken out later in December, once the platform's outcomes no longer decided as the first build's do: a delete, a hold and what is stored are others now ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)).
- **The cost.** 231 lines of Go became 542 of Rust, 182 of them types for what the function is handed. A build from clean took 41.5 s for the first build and 74.0 s for `ngd` (one run, unequal jobs: [the measurements](rewrite-measured.md)). Each request checks its token twice, not measured.

## Both builds hold one admission turn across the commit

`rewrite/scripts/measure.sh` gave both builds the same work through the API. Neither build's throughput rises with clients: each holds one admission turn across the commit, so one sync carries one apply and more clients wait in line. The store underneath is not the limit: alone, it went from 209 commits a second at one client to 2,150 at 64. The plan names the ceiling, one sync a turn; admission against proposals not yet applied is what would lift it, and it is built in neither. The same runs found a defect in the Rust core: its apply slows as the store grows, from about 185 applies a second to 98 at about 6,600 entries. The cause is not found. The figures, two runs, are in [the measurements](rewrite-measured.md).

## What is not built

Of the plan's "Left out", what bears on the core: the node agent and protocol; a controller runtime, due times and decision budgets (one controller of nine is ported, and nothing invokes it); observed objects; policy; the fair write queue; admission against proposals not yet applied; kind migrations; a table per kind revision and SQL reads; sign-in, secrets, backups, the gateway, the scheduler. The list also names write budgets, which C2 built in a smallest form.

The second round lists as not covered: a referrer list past the default page of 500; an agent's Request IDs replayed; an agent's line expiring or removed; referrer pages across a deletion or across tenants; a crash during a kind change; a kind change racing an apply, covered only in sequence; P0519 on seeded kinds other than secret.

## Held against the design: proposals

Each is a proposal for the owner to accept or not.

**Proposal 1. A new ADR.**

> status: proposed
>
> **The language of the foundation is Rust**
>
> The first build's lessons ask for three rules held by the build: a walker cannot miss a type construct, a controller's function cannot write, reach the store or read the clock (ADR 0030), and a read of a tenant needs a proof (ADR 0022). The store, the typed core and controllers' functions are written in Rust. The contract stays outside the language: the conformance cases, the fault scripts, and a twin run for each port.
>
> **Considered Options**
>
> - **A clean rewrite in Go.** The Go build passes the same cases. Admission's rules are data in either language, so Rust adds no correctness there. The proof now rests on privacy and crate edges, which Go has. Go builds faster, with fewer outside modules, on a Raft library the first build already runs. Rejected: Go has no read-only reference, its purity rule would be an import list, and a closed enum needs linters that were not run.
> - **Rust on a port of etcd raft.** Rejected: unreleased since March 2023 (the store spike).
>
> **Consequences**
>
> - Two runs on one small virtual machine, unequal jobs: a start after a kill in 0.3 s against 3.0 to 3.2 s; 26 MiB resident after a write load against 74 to 94 MiB; a stripped binary of 8.6 MiB against 35.8 MiB. Throughput gave no winner: the machine's own noise was a factor of two, and the Rust core slowed as its store grew, a defect since found and fixed (the read held across the commit) and not measured again in the table.
> - The store rests on `openraft`, a 0.x crate pinned to one version, with two fixes merged and not released.
> - Builds are slower and the build folder larger.
> - Two of the ten compile checks are the type system proper. The rest hold only while the gate runs them.
> - The language did not prevent the store's checkpointer never copying a frame, or any of the boundary's eight findings.
> - An AI coding agent wrote all of it. Nothing shows the cost to a person new to Rust.
>
> **Open**
>
> - The node agent, the gateway and the command-line tool. Three members run on one machine; three machines and a power cut are not built here.

**Proposals 2 to 5. ADR 0022.**

- **A broken token file.** Now: "A token file that cannot be read refuses every new request, with a message naming the file, until it reads again". Proposed: "A token file that cannot be read or does not parse admits no token until it reads again. Each request is refused as an unknown token is, and the server prints the reason and does not send it."
- **A token line's tenant.** Now: "The token's tenant is kept in the token file as a path, not an identity". Proposed, after it: "Enrolment binds a line to the identity of the tenant it first resolved to. A line whose tenant is gone gets no grant, and a tenant made again under the same name does not admit it."
- **What a budget refusal names.** Now: it "names the tenant written in, the tenant whose budget it draws on, the level, the rate and when to retry". Proposed: "names the tenant written in and when to retry, and the tenant whose budget it draws on, its level and its rate only when the actor may read that tenant."
- **Limits.** If channels 6 and 7 stay, add after "Limits: log indexes show how many entries the whole cluster has written": "a plan tells whether a name exists in a tenant the token may not read, and a quota above the token's line can be found to the byte by bisecting plans."

**A question, not a proposal.** Case 86: ADR 0002 moves, or both builds do.

## What could not be verified

- Nothing was run for this note. It rests on commit messages, the plan, the README and the code.
- The first build's path rule for a token line, as a run. `main`'s first build against the first 80 cases was run by the builder only.
- A token removed while its request is in flight. The timing of a forbidden and a missing answer was measured (0.70 against 0.69 ms) and not made equal.
- A power cut, a kill during a commit, and more than one member.
- Repeat runs: each figure is one run, or two where builder and merge both ran it.
