# Store spike: SQLite under raft, measured

Spike run on the night of 2026-12-07 to 2026-12-08. Tests [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md) with [0002](../adr/0002-one-revision-per-kind.md), [0003](../adr/0003-declared-decisions-and-observed.md), [0012](../adr/0012-sql-over-a-logical-schema.md) and [0027](../adr/0027-admission-and-idempotent-requests.md), against the go/no-go benchmarks in [control-plane-store-ha.md](control-plane-store-ha.md). Code: `experiments/store-spike/`.

## Verdict

(Written last.)

| Benchmark | Threshold (scaled where marked) | Measured | Verdict |
|---|---|---|---|
| B1 | | | |
| B2 | | | |
| B3 | | | |
| B4 | | | |
| B6 | | | |
| B7 | | | not run |
| B8 | | | |

## The questions

1. **B1.** Sustained replicated decision writes with batched apply on three members: highest sustained rate, and commit p99 at 2,000/s.
2. **B2.** Unbatched durable commits: one proposer in flight, through raft.
3. **B3.** A 150,000-object kind migration while decisions arrive at 500/s, three ways: results in one entry, results in 1,000-row chunks behind one switch entry, and a pinned command.
4. **Layouts.** Typed tables per kind (A) against generic object tables with JSON fields (B).
5. **B6.** Partitioned decision history dropped whole.
6. **B4.** Subscriptions, as-of queries, a long reader and an online backup against WAL growth.
7. **B8.** Leader kill. **Drivers.** `modernc.org/sqlite` against the cgo `mattn/go-sqlite3`.

## The setup

(Filled in below as runs happen.)

## Results

### Feasibility and probe

The StatefulSet of three pods (3 CPU, 6 GiB, a 12 GiB `local-path` volume each) scheduled and ran on the cluster node within a minute. Pod DNS works (`store-1.store` resolves from `store-0`).

The planner's probe (`probe/`: one raft member, fsynced log file, batched SQLite apply, 64 closed-loop proposers of 1 KB entries, 20,000 entries), rerun in `store-0` at 3 CPUs: **12,590 entries/s, p50 4.9 ms, p99 18.1 ms** (the planner measured 12,967/s, p99 17.9 ms at 2 CPUs). Single member, closed loop, no indexes: an upper bound, not a B1 result.

### B1: sustained replicated decisions

### B2: unbatched commits

### B3: migration during decisions

### Layouts

(Owned by the layout implementer; `experiments/store-spike/layoutbench/`.)

### As-of across a migration

(Owned by the layout implementer.)

### B6: partition drops

### B4: readers against the WAL

### B8: leader kill

### Drivers

## What could not be verified

## What this means for the ADRs

## How to rerun

## Objects left in the namespace
