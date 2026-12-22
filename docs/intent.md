# Intent

What the author wants from this project, in their own words, with the date each was said. [origin.md](origin.md) is the first answer the design grew from. This page is what the author has said since. Where a choice in the design or the build is unclear, read this page first, then the [principles](design.md#principles). It is a direction, not a rulebook: the project is an experiment, and nothing here is rigid.

The quotes are word for word, typing errors included. New ones are added at the end of "In the author's words" when the author gives them. Nothing is removed: a later statement that changes an earlier one says so under "What changed".

## The aim today

A successor to Kubernetes, built from nothing, for small clusters first. The author's home cluster is its first user. Lessons from operating Kubernetes at work are evidence for the design, not a second target yet. The project is early and experimental, and says so.

## Four questions

Each comes from a statement below. They are questions to ask of a design choice, a default or a slice of the build, not gates. An experiment may answer no to one of them on purpose; it helps to say so.

1. **Is the first cluster still easy?** One machine, one command, one service hosted, with nothing to learn first. Complexity appears only when someone asks for what needs it.
2. **Is it safe with nothing set?** The safe behavior is the default and needs nothing remembered: what a workload may reach, what it runs as, where a secret's value can appear. Where a document states a safety rule and the build does not yet enforce it, that is worth knowing and usually worth closing.
3. **Does it hold with several tenants?** Isolation, quota, and who may read and change what are part of the first version of a feature, not a later layer.
4. **Is it simpler than what it replaces?** Fewer objects to write, fewer tools holding part of the truth, fewer things to operate. A feature that copies Kubernetes' shape needs a reason.

## In the author's words

**9 December 2026**

> i basically want to build the best possible, completely greenfield implementation of a cluster orchestrator

Of [origin.md](origin.md):

> origin isnt dogma but i think itd be cool to include and sorta be a north star

**10 December 2026**

> i want to get this go based experiment done so i can start running it as my home cluster, and take learnings forward to the potential rust rewrite

**11 December 2026**, asked where they want to be:

> (run all my current setvices on the mew cluster architecture) woth a rust rewrite from all our learnings later

On whether to freeze the store's seed:

> yea no freeze were still very experimental

On the end of the first build:

> im thinking my goal at the end of this will be a clean rewrite if that makes sense but we'll see

**12 December 2026**, after reading notes from operating a shared Kubernetes platform at work:

> in general i guess i want to build next gen k8s and just started with my home and am now including work notes. i do strongly feel we should start with and target smaller clusters of course and with that id love more simplicity than k8s and should be really easy to get a cluster up and running and a service hosted (progressive disclosure of complexity / caddy / apple approach). also security is super important more than ever and k8s drops the ball in every step from network policy, container escapes, encouraging secrets on cli etc so thats why i want it thought of at the start including multi tenancy so nothings bolted on later like k8s. (but understanding were still early and experimental and just figuring everything out)

Of those notes:

> it should inform us but we'll need to figure out priorities

Of this page's first draft, which called the questions above tests:

> good i just dont want any rule to be too rigid at this stage while we experiement

After a second model read the plan and the build and said what to work on next (ease of the first cluster, then two tenants that can each deploy, then surviving the loss of the machine, before more home services):

> adopt astras order

Of when that work is finished:

> i want feature completion the deadline

Of how much to test the first build, after hearing that a small correction to a release cost hours of review and gate:

> yea dont over test, we are going to rewrite this anyways make sure that is documented

Of the language of the rewrite, asking what Rust would gain over a clean rewrite in Go:

> would it help with keeping resource usage minimum compared to go?

Of how workloads are run, in the same conversation:

> i really like sandboxing and snapshotting, but microvm feels kinda heavyweight and at odds with my low resource usage goal. do we need to think bigger on how apps are run? can we use or target wasm or a more lightweight/more safe sandbox?

Of the newer sandboxes that need hardware virtualization:

> im ok with requiring kvm, for some stuff/tiers

Of the Sandbox class being the default, after reading that Postgres under gVisor without KVM ran at about half speed:

> i thought gvisor without kvm is going to make postgres and other stuff slow and i dont want stuff to be unexpectedly slow by default is all

Of clusters whose nodes differ:

> so my cluster(s) will have a mix of kvm compatible nodes (some bare metal some nested virt) and some that cant do kvm like my macbook. i need to figure out how to abstract over that while providing consistent good performance. so we might want to have a built in concept of optimizing where workloads should go (ie never schedule a db like postgres on non kvm gvisor, but non kvm gvisor is still good to have in the cluster where we can make use of it). not sure how best to handle it

Of stateful workloads:

> running stateful apps and especially databases used to bea a big no no on k8s in the early days. what were the lessons learned and how can we support them more natively up front

Of clusters on rented clouds, after reading that a cloud VM offers a database only gVisor without KVM or a nested microVM:

> i dont want to have unnecessary storage or sandboxing layers on cloud. theres a couple ways to think about it. 1 is like me where i would want 'hybrid' or to 'scale out' to various clouds or vps for some extra compute for my cluster if needed. i would have the vm isolated using the lcoud's primitives and would trust/not care about their cloud level sandboxing its not my problem. others would have the cluster primarily deployed to a cloud

After a second reading by another model of the plan for a second node: a path between nodes in the first build, plain WireGuard between two machines, as release 12; a workload on a silent node placed again only when it declares it may be; the path before any automatic replacement; and mutual TLS on every workload connection not a goal:

> plan sounds good update docs if needed

**13 December 2026**, the goal the author set that morning:

> Finish the release 12 raise on the standing install: run the raise to its end, have the store-start fix checked independently, and update the install to the fixed build. Then close release 12 in the documents.
>
> Make recovery trustworthy for one application: only one restore of a volume set can be under way, an application's volumes are backed up at one instant, a backup can be taken now, and a restore says what it does not bring back. Check the data-safety claims independently.
>
> Make operating that application easier than the second walk found it: a change can be seen before it is made from the page's own commands, a removed dependency is diagnosed, and volumes get a sensible backup period by default. Walk it once more with a fresh agent and compare the counts.
>
> Measure the whole one-application install's resource cost under realistic use and fix the largest avoidable cost.
>
> Capture what the rewrite should retain and change, including what a node keeps back for itself when memory runs short. Use independent work in parallel where useful. No production changes, no real data or credentials, no deferred subsystems.
>
> Finish when those outcomes are demonstrated and my remaining decisions are listed.

The same day:

> when can i use my cluster

**22 December 2026**, on what comes after the Go build:

> i'm not sure what to do next but i have a ton of claude usage left and i think i want to go the rust route it just makes more sense. give me a goal i can set that will basically build out a whole k8s replacement for me based on what we've built and learned on the go side and my docs.

## What changed

- **10 December.** The first build gained a finish line: running the author's home services. Before that the order of work followed the origin's ideas alone.
- **11 December.** The finish line became every service the home runs today, with a rewrite from the learnings afterwards.
- **12 December.** The scope was said plainly: a successor to Kubernetes, small clusters first, with ease of the first cluster, security by default and several tenants thought of from the start. The home stays the first user and the first build's finish line.
- **12 December, later.** The order of work changed. Progress is counted in three things the aim rests on and the first build had not shown: a first cluster and service that are easy, with nothing to learn first; two tenants on one machine that can each deploy and cannot touch each other; and an application recovered on a fresh machine after its own is lost. Moving more home services waits behind them. The work is done when those are shown, not at a date.
- **12 December, later still.** The rewrite went from a thought ("we'll see", 11 December) to a statement: the first build will be rewritten. Testing it is kept to what the rewrite learns from and what protects real data.
- **12 December, on how workloads run.** Low resource use was named as a goal, and the MicroVM class was questioned against it, with WASM and lighter sandboxes asked about. Sandboxing and snapshots stay wanted. No decision changed.
- **12 December, on a second node.** The first build takes one part of the mesh it had left to the rewrite: a plain WireGuard path between two machines, below the crypto baseline, as release 12. A workload on a silent node is placed again only when it declares it may be. The rest of the mesh stays with the rewrite.
- **13 December.** The finish line is in sight, and the author now asks when, not whether: a first real service on the standing install is the next step the author weighs.
- **22 December.** The Rust build is now the product: a whole replacement for Kubernetes, built from the design, the lessons and the author's documents. The Go build is frozen and kept as the reference for behavior.

## What this page is not

It decides nothing. [design.md](design.md) and the ADRs are the decisions, and a statement here that the design does not yet meet is a gap to close in them. It is not a plan: [rewrite/PLAN.md](../rewrite/PLAN.md) holds the order of work.
