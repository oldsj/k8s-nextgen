# AGENTS.md

`k8s-nextgen` (a working name) is the design for a cluster orchestrator built around a transactional, typed, versioned state store. It is in early development: the repository is documents and experiments. A first build lives under `experiments/first-build`, at release 12, which is open: stages 1 to 5 (stage 3 narrowed), the home trial and its standing install (raised from release 6 to release 7 under a running app, from release 7 to release 8 under two, and from release 9 to release 10 and from release 10 to release 11 under two with its store kept), typed references, the node link, the controller model's first four slices and half its fifth, write budgets' three slices, and the work of the home cluster plan so far: a workload held while its data is restored, a job that exits 0 is done, a drain of every instance at machine shutdown, a release raised on the same machine with its volumes, secrets, certificate and DNS records adopted, a restore from a dump under the hold, an instance's output read through the API, what-if for a silent or rebooted node, files declared in a workload and bound read-only into its instances, and an image with zstd layers run from its declared digest. Release 9 narrows a signed-in route to the identity provider's groups. Release 10 carries three plans (the first fifteen minutes, two tenants, losing the machine) and brings a release 8 or 9 store forward with its controllers' declarations. Of those plans, built: the path in `docs/getting-started.md` on a real node, walked to its end in twelve steps with no guess by a fresh agent given only the page, its machine's outbound connections listed, with one install command, a certificate from the cluster's own authority, a sign-in admitted by a code, and an apply that says whether it worked; expiring tokens, scoped reads, names and a memory quota for a tenant, and two tenants on one real node; and backups of volumes and of the store that leave the machine, a volume made from a backup by the control plane's order, one store writing each backup repository, the store's own included, the backup commands that need no cluster, and a lost machine recovered on a second machine, checked independently and its findings fixed. Not built: a backup target that outlives both machines, and a real target off the premises. Release 11 (node protocol 15) stores declared files once by digest in their tenant under a files quota and sends them to a node by digest, orders no backup while every workload that mounts the volume is held, and has the node stop a run it had already started. Releases 10 and 11 are closed, since the standing install took each with its store kept. Built beside them: a second machine joined with one file and one command; a script that gives a running install a backup target; and a workload with no volume placed by the declared memory on each node, with a silent node's workloads left where they are and R0117 open on each, and a placement's reason that carries no figure of another tenant's workloads. In progress: release 12, open, on its seed and node protocol 16. Built on it: a workload's cut-off behavior declared, with `replace-now` refused until it is built; a release 11 or release 10 store carried forward in one finalize entry; and the path between nodes, plain WireGuard with no preshared key, wired to the control plane, each node sent only the peers and instances its own placements need, and run on two real test machines, one peer a node, where each of its three checks held alone. One independent check of the path's isolation, on two real nodes and a third machine, found no defect: a second node taken over by root reached on the first only what its own instances' declared calls and routes name. Placement still knows no trust between nodes. Planned and not built: two machines that disagree, and a workload on a silent node placed again only when it declares it may be. It is a prototype that tests the design, and no code exists outside `experiments/`. Its finish line is running the author's home services, and it will be rewritten: what it teaches goes to the rewrite (`docs/build-plan.md`, "Direction"). Five experiments beside it, `experiments/x1-*` to `x4-*` and `x6-*`, answered questions the documents left open. The public repository is `oldsj/k8s-nextgen`. `CLAUDE.md` only imports this file, so edit this one.

## Layout

```text
docs/design.md        The design sketch. The entry point.
docs/build-plan.md    The stages of the first build, each ending in a demonstration.
docs/getting-started.md   The written path to a first cluster on one machine, measured from a clean one.
docs/rewrite-lessons.md   What a rewrite should retain and change, drawn from the first build's logs, ADRs, checks and commits, each with where it is shown.
docs/origin.md        The prompt and first answer the design grew from, word for word. The north star, not dogma. Never edited.
docs/intent.md        What the author has said they want since, word for word with dates, and four questions cut from it. A direction, not a rulebook. Add to it when the author says more.
docs/origin-fable-max.md, docs/origin-gpt-astra.md   The same prompt answered again on 11 December 2026, by the first model at max effort and by another model. Second readings, word for word. They decide nothing. Never edited.
CONTEXT.md            The glossary. Each term has an "Avoid" list.
docs/adr/             Decisions, one per file, numbered 0001 upward with no gaps.
docs/research/        Research notes behind the decisions, with sources.
docs/research/operating-a-shared-platform.md, docs/research/cluster-needs.md   What operating a shared Kubernetes platform taught, and what an operator needs from a cluster, each held against the design. They decide nothing.
docs/research/sources.md   Generated by experiments/tools/gen_sources.py.
reports/              Local only, ignored by git: status, review and verification reports.
experiments/          Spikes, authoring-language bake-offs, and the first build.
experiments/x1-* to x4-*   Four experiments, each one question with its script and a README of the runs: hard links over NFS between sandboxes, a WireGuard exit, holding a first UDP datagram while a workload wakes, a second interface in a sandbox.
experiments/x6-image-sweep  Which public images a home cluster runs start in the Sandbox class under the build's rules.
experiments/first-build/   Release 12, open. The stages, the home trial and its standing install, the plans built so far (typed references, node link, controllers, write budgets, recoverable, home cluster, what-if, release 10's shapes, carrying a store forward, release 11), release 10's three (first fifteen minutes, two tenants, lose the machine), and two in progress (a second node, its join and placement by memory built; release 12 in plans/release-12.md, its shapes and the path between nodes wired and run on two machines, disagreement and Replace now not built): code, plans with build logs, demonstration scripts, the verifier's attacks.
```

## The documents agree

`design.md`, `CONTEXT.md` and the ADRs describe one design. A change to a decision lands in all three in the same commit. Use the glossary's terms, and the words on its Avoid lists only when quoting Kubernetes or another system.

## ADRs are the current decision

- Every ADR has `status: proposed`. It is the starting point, and building tests it. `accepted` comes later, once a prototype has proved a decision out.
- An ADR reads as if written today: the problem, the decision, the options considered, the consequences. When a decision changes, rewrite the ADR in place. When two ADRs cover one decision, merge them into the lower number, then renumber so there are no gaps, and update every link and every "ADR nnnn" mention across the docs.
- History of the design (superseded options, amendment notes, what changed and why) starts once the design is stable. Until then, git holds it.

## Research and sources

A research note quotes primary sources where it can, marks inference as inference, and says what it could not verify. After adding or changing links in `docs/research`, `docs/design.md` or `docs/adr`, regenerate the source list with `python3 -I experiments/tools/gen_sources.py`.

## Writing

Plain English, short sentences and concrete facts, in the style of the existing documents. State what the system does. Give limits and costs where they apply, as the design's own principle asks of every choice. Leave timelines and effort estimates out of the design.

## Tests: a minimal set until v0.1.0

The foundation will move, so tests cover only the most important behavior: the first-build demonstration in `design.md` (Build path) and the store's invariants it rests on. Scenarios listed in an ADR are what the design must survive, written down for later, not a test list to build now. Property tests, fuzzing and broader suites come as the code approaches v0.1.0.

## The first build will be rewritten: do not over-test it

The author said on 12 December 2026 that the first build will be rewritten. A test of it is worth what it tells the rewrite, or what it protects on an install that holds real data, and nothing more.

- An independent check is for a slice that makes a security, isolation or data-safety claim. It is one short pass aimed at that claim. Scripts, tools, command wording and read-only features merge on the builder's own script.
- A builder shows one break of its slice's main claim: remove the thing, show the script fails, restore. It lists what it did not verify and does not chase each item.
- A release stays open and is amended in place until an install that keeps its store takes it. A correction to the seed is then a change, not a release.
- What carries over is the decisions, the lessons, and scripts that test behaviour from outside. Write a lesson down when it appears.

## Depth: enough to proceed

A benchmark, fault test or verification pass answers one question: is this good enough to keep building on? Give each about an hour, with single short runs and a fix checked by the one command that showed the defect. Past the hour, stop and report what is known, what was not run, and what the rest would cost.

## Proofs and models: later

Machine-checked guarantees fit two places, both after the code settles:

- **Small pure functions** that safety rests on, such as the volume epoch majority rule and quota arithmetic, can be proved with [Gobra](https://github.com/viperproject/gobra). The author's `runway` project does this for its money arithmetic (`internal/core`, `make prove`).
- **Protocols** across machines (volume fencing under partition, admission in commit order, upgrade finalize) are checked with a model checker such as TLA+ or Quint. Gobra proves one Go function at a time and does not cover them.

## Commits

Commits are signed through the 1Password SSH agent when it is unlocked. A signature is not required: when signing fails, make the same commit with `--no-gpg-sign` and carry on. The repository is public, so check a change for personal details and secrets before pushing.
