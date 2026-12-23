# Verus: proofs for the Rust rewrite, later

Date: 2026-12-12. A pointer, not a study. The author sent an article on Verus and said: "this will probsbly be useful … (maybe once were more stable)", then: "we should save this to repo notes". This note records what the article says, where Verus would fit in the rewrite, and what is not known. It decides nothing. No proof has been written.

## The source

[Developing provably correct Rust code with Verus](https://www.amazon.science/blog/developing-provably-correct-rust-code-with-verus), Bryan Parno, Amazon Science, 31 August 2026.

What it says, quoted where a claim is made:

- "Verus is an open-source, automated program verifier for Rust."
- "Developers annotate Rust source code directly with preconditions and postconditions using Rust-like syntax". The ordinary compiler ignores the annotations. The article gives one timing: feedback "(under one second)".
- It covers "Rust's "unsafe" code blocks and concurrent code with custom locking schemes".
- Amazon uses it "to prove correctness of key primitives in critical infrastructure". Among other uses it names "distributed systems like Kubernetes controllers".
- It speaks of "allowing AI agents to assist in proof generation".

**Not verified.** Only the first half of the page was read word for word. The rest was read through a summary, which named projects (Anvil for Kubernetes controllers, CapybaraKV, Vest, Verdict, Atmosphere) and said a project can reach thousands of lines of code and proof. Those names and that size are from the summary, not checked against the page. The article gives no ratio of proof to code, no cost, and no list of Rust features Verus does not support. The solver it uses is not named in the part read.

## Where it would fit

`AGENTS.md` already says where machine-checked guarantees belong: small pure functions that safety rests on, and protocols across machines, both after the code settles. It names Gobra for the first, because the first build is Go. Verus is the same idea for Rust. This is inference from the article and from the rewrite's shape, not a tested claim.

Candidates, most ready first:

- **A controller's decision** in `ng-decide`. The crate is `no_std` with no dependency. A decision takes a view, what was observed and the times as values, and returns a decision, nothing to do with a reason, or a wait that names what ends it. The outcomes controller's decision was first a port, held to the first build's by 5,000 generated cases; it decides by other rules now, and tests give it its cases. A proof would say something neither can: that a property holds for every input, for instance that a failed outcome is never decided before its deadline.
- **Quota and write-budget arithmetic.** Small, pure, and where an off-by-one is a tenant's data or another tenant's capacity.
- **The volume epoch majority rule**, when the rewrite reaches volumes.
- **The store's applier**, with care. Its verdict order is a pure function of an entry and the state. The file handling around it is not.

What Verus would not cover: protocols across machines, such as volume fencing under partition, admission in commit order and upgrade finalize. Those want a model checker, as `AGENTS.md` says. Whether the verified-controller work the summary names changes that for controllers is worth reading when the time comes.

## Costs and limits to find out first

Unknown from this article, so a small trial would have to answer them before anything rests on it:

- How much proof a small function needs, and how long verification takes on this code.
- Which Rust the verifier accepts. The rewrite's pure code uses enums, pattern matching, `alloc` collections and integer arithmetic that wraps as Go's does. Each needs checking.
- Whether annotated code still builds with the pinned toolchain and passes the gate unchanged.
- How a proof ages when the function changes. The foundation will move until v0.1.0, and a proof that must be rewritten with each change costs more than it saves.

## When

Not now. The author's words set the time: once the rewrite is more stable. A sensible first trial then is one function of `ng-decide` and one property, time-boxed, with the proof's size and verification time written down.
