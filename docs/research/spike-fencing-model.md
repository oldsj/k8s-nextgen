# Spike: a model check of ADR 0019's fencing rules

Written on 2026-12-07 and 2026-12-08 during the overnight spikes. This note checks the fencing and voting rules of [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) with an exhaustive model checker (TLA+ and TLC). It is a model of the rules, not of DRBD. Terms follow [CONTEXT.md](../../CONTEXT.md). "Holder" is the copy that takes writes; "replica" is the other copy. In partitions, P is the holder's node, R the replica's node, W the witness and CP the control plane.

Status: in progress. Sections are filled as each variant finishes.

## 1. Questions

1. Invariant A, no two writers: is there ever a pair of copies that both acknowledge writes under the same or overlapping authority?
2. Invariant B, no lost write: does every promoted copy hold every acknowledged write, and does every acknowledged write survive resyncs?
3. The rejected design (the control plane and the witness each authorize alone): what is the counterexample trace for P+W | R+CP?
4. What does ADR 0019 leave unspecified? Each choice the model forces is a finding. Where the rule as written fails A or B, what is the smallest change that restores it?
5. Liveness, informally: for each partition, does the volume stay writable or must it stop?

## 2. Setup

(pending)

## 3. Model

(pending)

## 4. Results

(pending)

## 5. The rejected design

(pending)

## 6. Findings

(pending)

## 7. Partition table

(pending)

## 8. What could not be verified

(pending)

## 9. What this means for the ADRs

(pending)

## 10. How to rerun

(pending)
