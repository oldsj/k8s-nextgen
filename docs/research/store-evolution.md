# How the store and what feeds it evolve over time

Compiled on 2026-12-08. [The design sketch](../design.md) lists six open questions about how the store changes over time and what feeds it: how the first kind is validated, how derivations are bounded, how history is kept at machine rate, how redaction reaches every copy, what a restore from backup must invalidate, and what delivery from Git and import from Kubernetes mean exactly. This note studies how existing systems answer each from primary sources, then recommends what this design should do, naming the section or ADR sentence to change and the cost. Terms follow [CONTEXT.md](../../CONTEXT.md) when speaking of this design; each system is described in its own terms.

[state-model-prior-art.md](state-model-prior-art.md) already covers OVSDB's schema conversion, the FoundationDB Record Layer's schema evolution, Datomic's excision and its cost, Dolt's history across schema changes and Terraform's saved plans. This note does not repeat them and cites that note where they bear on a question. [cue.md](cue.md) and [config-language-bakeoff.md](config-language-bakeoff.md) cover termination and budgets for the authoring language; question 2 here is about derivations run by the control plane, not about evaluating a source. [k8s-lessons.md](k8s-lessons.md) lesson 11.3 covers `kubectl apply --prune` and ApplySet.

Sourcing: a plain link was opened on that date and the claim was checked against its text. A link marked "(search)" was not opened; the claim rests on what the search result showed. Where source code was read, the link points at the file read. Statements marked "Inference" are this note's reading, not something a source says. Anything else is under "Not verified" at the end of each section.

## Summary

(Filled in at the end.)

## 1. Kind bootstrap

(In progress.)

## 2. Derivation limits

(In progress.)

## 3. History storage at machine rate

(In progress.)

## 4. Redaction

(In progress.)

## 5. Restore from backup

(In progress.)

## 6. Delivery and import semantics

(In progress.)
