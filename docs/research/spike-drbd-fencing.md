# Spike: ADR 0019's epoch fencing on real DRBD 9

Written on 2026-12-08 during the overnight spikes. This note tests the fencing rules of [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) on DRBD 9 under network partitions, with writes in flight. Terms follow [CONTEXT.md](../../CONTEXT.md). P is the primary copy (VM 1), R the replica (VM 2), W a diskless witness (VM 3) and C a stand-in controller (a Python script on the laptop). The code is in [experiments/drbd-fencing/](../../experiments/drbd-fencing/); the plan is [PLAN.md](../../experiments/drbd-fencing/PLAN.md).

Status: in progress. Findings are added as each run finishes.

## 1. Questions

1. How does the epoch rule map onto DRBD 9 (quorum, `on-no-quorum`, fencing handlers, promotion rules, the diskless tiebreaker)? What does DRBD give, what must the control logic add, and is anything impossible?
2. Partition cases, with writes in flight: (a) P cut from R and C; (b) P+W against R+C, where two writers must be impossible; (c) R lost, P runs degraded and acknowledges writes, then P lost and R returns: R must not be promoted; (d) no witness, R lost while C is unreachable: P must stop writing; (e) heal after each, with no split brain and no lost acknowledged write.
3. Indicative timing: from "C decides to replace" to "R is primary and writable".

## 2. Setup

(pending)

## 3. Results

(pending)

## 4. What could not be verified

(pending)

## 5. What this means for the ADRs

(pending)

## 6. How to rerun

(pending)

## 7. Left behind

Lima VMs `nextgen-drbd-1`, `nextgen-drbd-2` and `nextgen-drbd-3` on the laptop. Delete them with `limactl delete -f nextgen-drbd-1 nextgen-drbd-2 nextgen-drbd-3`. Machine-specific state (VM addresses, controller state) is in `~/.cache/nextgen-drbd-spike/` on the laptop, outside the repository.
