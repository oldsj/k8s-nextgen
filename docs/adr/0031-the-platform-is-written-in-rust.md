---
status: proposed
---

# The platform is written in Rust

The first build, in Go, was made to test the design. What it taught carries over and its code does not. Its lessons ask for rules held by the build and not by review: a walker over types cannot miss a construct, a controller's function cannot write, reach the store or read the clock ([ADR 0030](0030-controllers-run-on-declared-reads-and-due-times.md)), a read of a tenant needs a proof ([ADR 0022](0022-control-plane-quota-and-authorization.md)), and what runs as root is small and known ([ADR 0032](0032-each-privilege-is-its-own-program.md)). The project also wants low use of memory and processor on small machines.

## Decision

The whole platform is written in Rust: the store, the control plane, the node agent and its supervisors, the gateway and the resolver, and the command-line tool. Four things stay outside the language, so that the language can be changed again and the rewrite can be checked against what came before:

- **The contract.** The conformance cases drive any build through its API and nothing else.
- **The scripts** that kill, cut power, attack and measure. They test from outside.
- **Adopted programs**: gVisor's `runsc` with three of its sidecars, `restic`, the kernel's WireGuard, and the distribution's tools for nftables, volumes and filesystems.
- **What a person writes**, which is TypeScript ([ADR 0016](0016-typescript-as-the-authoring-language.md)).

The first build stays in the repository, frozen, as the reference for behavior.

The rules that go with the language:

- `unsafe` code is forbidden in every crate but the two that hold the log's files and SQLite, each of which says why at the line.
- A crate's edges are a table the gate checks, and so are the crates a program that runs as root may contain, counted through the whole dependency tree.
- One crate names each library the platform rests on: `openraft`, SQLite, TLS and cryptography, the script engine.
- The toolchain and every version are pinned, `Cargo.lock` is committed, and the gate builds with it unchanged.
- To show that a test fails without a guard, the guard is taken out by a patch and put back, never by a compile-time feature, a flag or a variable. What only a test build has is a compile-time feature, absent from what ships, and the control plane's program prints the ones it was built with.

## Considered Options

- **A clean rewrite in Go.** The Go build passes the same cases. Admission's rules are data in either language, so Rust adds no correctness there, and a proof of a read could rest on packages. Go builds much faster, needs fewer outside modules, and has the Raft library the first build runs. Rejected: Go has no read-only reference and no closed enum the compiler checks, its memory was about three times higher in the store and core as measured, the first build's process for each instance holds 22 MiB, and its TLS does not let the cipher suite be chosen, so the baseline of [ADR 0018](0018-p384-and-ml-kem-1024-crypto-baseline.md) needed an exception.
- **Rust for the store and the core, Go for the node and the edge.** Rejected: the node is where low memory and a short list of what runs as root matter most, the protocol between the two would need a second definition, and two toolchains would have to agree on every release. What Go has and Rust lacks there, one library for each of the node's tools, matters less than it seems: the node runs those tools as programs in either language.
- **Rust on a port of etcd's Raft.** Rejected: the port had no release after March 2023 when it was read ([spike-rust-raft.md](../research/spike-rust-raft.md)).
- **Go on, and rewrite later.** The build plan first said to wait until several services had run through releases, more than one machine had shown what the abstractions get wrong, and the interfaces had settled. The author chose on 22 December 2026 to go on in Rust now. What that gives up is stated below.

## Consequences

- Measured, on small virtual machines, mostly single runs and unequal jobs: a start after a kill in 0.3 s against 3.0 to 3.2 s; 26 MiB resident after a write load against 74 to 94 MiB; a stripped control-plane program of 8.6 to 8.9 MiB against 35.8 MiB for the Go binary that is every program at once; a proxy at a little over half the memory for each connection and about 60% of the processor time for each request. Throughput of small writes gave no winner, since both builds wait for one disk sync a write ([rewrite-measured.md](../research/rewrite-measured.md), [spike-rust-proxy.md](../research/spike-rust-proxy.md)).
- The store rests on `openraft`, a 0.x library, pinned, with the fixes this project needs not all released. It has run with three members on one machine only.
- Three libraries are C or hold C: SQLite, `aws-lc` and QuickJS. A defect in memory safety is still possible there, which is one reason each is in a process with no privilege, except TLS in the node agent.
- Builds are slower and build folders are large. An optimized rebuild of the spike's proxy took ten times what Go's took. Budgets for both are in the plan and are measured.
- There are more outside crates than Go modules, and each is code that somebody could take over. The gate checks advisories, licenses and sources, and lists what runs as root by name.
- Most of the rules above hold only while the gate runs them; two of the ten compile checks of the core are the type system proper.
- The language did not prevent the store's first checkpointer from never copying a frame, nor any of the eight findings of the tenant boundary's first check. Scripts and independent checks found them. Nothing here is a reason to do fewer of either.
- The first build ran before several services had been moved to it and before more than one machine had been used for long, so the rewrite carries the design's untested parts with it: placement over nodes, the mesh, a control plane of three machines. Each comes in a stage of its own that ends in a demonstration.
- An AI coding agent writes it. Nothing shows the cost to a person new to Rust.

## Open

- **Three control-plane members on three machines** under partitions and power cuts. The rule that one crate names the Raft library is what keeps a change of library possible.
- **When the formal checks come.** [Verus](https://github.com/verus-lang/verus) checks Rust code against a written specification; the controllers' functions and quota arithmetic are small and pure enough for it. It waits until they have settled.

## Not built yet

Three members on three machines, the mesh and placement over several nodes ([rewrite/PLAN.md](../../rewrite/PLAN.md), M3), so what this ADR says of them rests on the design alone.
