# Design review after the spikes

- **Date:** 2026-12-08. The reviewer wrote none of the design, the spikes or the ADRs.
- **Read:** `AGENTS.md`, `CONTEXT.md`, `design.md` and all 28 ADRs in full; the revised build plan, as committed in `4e7a9dc`; the verdict and verification sections of the ten spike notes. Six sub-reviewers each read one group of spike and research notes in full against the ADRs that cite them, and I checked the quotations I rely on. Nothing was rerun.
- **References:** `0009:21` is line 21 of ADR 0009. `D` is `docs/design.md`, `G` is `CONTEXT.md`, `BP` is `docs/build-plan.md`. `store`, `tracer`, `admission`, `query`, `upgrade`, `fmodel`, `drbd`, `microvm`, `sandbox` and `network` are the `docs/research/spike-*.md` notes, and `audit` is `evidence-audit.md`.

## Summary

The center of the design is coherent, and one person can build the first build, but not as the build plan now scopes it. The model of changesets, admission, identities and evidence is the strongest part: it was built, attacked and corrected, and the ADRs carry most of the corrections. Three things are weaker than the documents say. The store's 42 ms was measured with SQLite's files in memory, so no run with SQLite on a disk has met the limit, and the deciding test names hardware the author's own cluster may not have. The volume epoch is asked to fence writers, to identify the volume state a memory image belongs to, and to be a number in the store, and the evidence supports only a weaker form of the first. And the tenant query boundary that was attacked is not the one ADR 0012 decides, with no tested place for those queries to read. Several ADRs decide in their body what their own Open section leaves open. Stage 1 fixes the tables and the log format, so six choices come before any code. About a third of the first build can be cut without reshaping the store.

## Top ten findings

1. **Six choices come before stage 1, because it fixes the log and the tables.** The bootstrap; whether revisions carry a recovery generation; whether fields have identities apart from their names; whether lists and maps replicate per element; whether declared tables lead their key with the tenant; and what a writer is when an agent acts for a person. The plan blocks on one (BP:51), lists two under "Decides" (BP:49), puts clustering under stage 3 (BP:103) although stage 1 creates the tables (BP:32), and omits two.
2. **Cut the first build.** Query workers and reads off the writer's file, the 150,000-object chunked migration, subscriptions, the fair write queue and the schema budget can all be added later without reshaping the store. Six owner choices block their stage (BP:99-105).
3. **Correct the store's headline, and measure the cheap case first.** "With SQLite's files off that disk" (0009:21, D:77) was SQLite in memory, on a smaller database (store:663, store:784). One machine with a consumer NVMe drive, one member and homelab rates answers what the first build depends on.
4. **The epoch does not identify a volume's state.** 0019:36 lets a memory snapshot be tied to "the volume's epoch". The epoch moves only when authority moves (0019:9), and the verified losses had no change of holder (sandbox:270-271). Tie the image to a volume snapshot.
5. **The query boundary that was attacked is not the one decided.** The red teams attacked views over one generic table (query:18, query:49). 0012:15 decides a physical table per kind revision and no views. The offer rule in 0012:12 was written after the last retest and never tested (query:315).
6. **Where tenant queries read has no tested option, and the rule contradicts one of them.** "Never read the writer's file" (0009:15, 0022:14, G:116) against "a snapshot reader on the same file" (0009:55). A one-member build has no follower. The revocation bound quotes the copy that 0009:33 rejects (0022:28).
7. **ADR bodies decide what their Open sections leave open.** IPsec as "the target" (0024:5, 0024:13, 0018:27) against 0024:38. "L4 in eBPF" (0023:9) against 0023:57. MicroVM "becomes the default" (0013:12) against 0013:41. Signing "moves first" (0018:28) against 0018:35. Degraded running with a witness (0019:11, G:213) against 0019:76.
8. **Two steps of the first demonstration do not match the ADRs.** Step 6 was rehearsed by migrating `port`, a field the server reads (tracer:328, tracer:382), which 0001:15 now refuses. Step 7 needs a name reused while its old object is retiring, which 0008:38 leaves open, and an approval, which was never built (tracer:148) and which the model does not check against the rows that commit (admission:279).
9. **The mesh key exchange is new cryptography, and its corrected form was never built.** 0024:17 rejects designing cryptography. One review found seven faults (network:429-437). 0024:11 describes the corrected protocol and quotes loss figures from the earlier one (network:394).
10. **The three model checks are not the protocols the ADRs describe, and two ADRs give no bounds.** 0019:17 states its bounds; 0027 and 0020 state none. The fencing model puts an epoch on every write, which DRBD does not (fmodel:30, 0019:9). The request rules 0027:16 chose never ran together.

## 1. Verdict

**Coherent:** yes at the center, less so toward the edges. Changesets, admission in commit order, identities, one writer and evidence fit together. The volume, network and upgrade ADRs each read as two documents: a body that states a design, and an Open section that takes parts of it back.

**Buildable by one person:** yes, if stage 1 starts with the six choices of finding 1 and the first build loses the items of finding 2. As planned, 14 owner choices block four of the five stages (BP:50, BP:75, BP:99, BP:124).

**Strongest after the evidence.** Admission and requests (0027) and evidence (0028): the prototype broke them in specific ways (tracer:253-268, tracer:652-671), and the ADRs now state the rule that closes each break. The finding that a memory image belongs to one volume state, reproduced on gVisor and both hypervisors. The plain statements of what was not tested in 0019:71 and 0013:30.

**Weakest.** The store's latency claim and its deciding test. The epoch. The tenant query boundary. And everything no spike touched: the managed image, the gateway, the L7 proxy, WASM modules, the scheduler, secrets and peering.

## 2. The eighteen ADRs against their evidence

**0001.** 0001:16 lists "the control plane's own code that reads a changed field" in a plan that 0001:15 always refuses; say it is a rejection. 0001:14 "each declares which facts its decisions copy" is unbuilt: the prototype's decision rows carried no kind revision (tracer:655). The bootstrap is rightly open; only prior art bears on it.

**0002.** 0002:18 decides that subscribers see a migration "in log order". D:854 and BP:98 call that open, and the evidence is an in-process hub with no network client (store:485). 0002:23 "through joins and expressions" is what the prototype got wrong (tracer:617); move it to Open. 0002:12 "rewrites nothing" hides a cost: an added column took 87 ms of the apply transaction at 1,000 kinds and 803 ms at 5,000 (store:625).

**0003.** 0003:32 decides "Scaling to zero and waking are decisions". D:841 leaves open which part is observed, and D:478 and 0019:66 let a cut-off node wake an instance alone.

**0004.** The check is sound, and the prototype lacked it (tracer:260). Two gaps. 0004:9 names one exempt path, but a changeset's entry also carries its opening outcome, written by another actor (0028:16). And "theirs alone" (0004:7) with 0004:22 means a second person cannot roll back a colleague's workload, and nothing says who the writer is when an agent acts for a person. No spike tested either: actors came from unchecked headers (tracer:650).

**0008.** Name reuse is settled for the first build. Step 7 needs the name while the old node is silent, reuse was built and held (tracer:263), and the verifier found the other option "sits uneasily" with 0008's own scenario (admission:332). That option also needs "reports what is unreachable" (0008:15), which is unbuilt (tracer:174).

**0009.** The most important corrections in the set.
- 0009:21 "With SQLite's files off that disk … 68 ms, and 42 ms": the files were in memory (store:784), on a 279 MB database, not 907 MB (store:663). 0009:37 repeats it. "201 to 474 ms across runs" mixes the two databases. No run put SQLite on a second disk.
- 0009:21 "almost every stall contained one" reads as the three-member result. It is one member in a laptop VM with the Raft log in memory (store:707-712). With three members, the Raft side was 60% of the slowest 1% (store:701). The named fallback keeps SQLite writing on each replica, so SQLite's writes would slow the log's sync there too.
- 0009:21 "throughput passed": a 60 s step with p99 638 ms (store:80), against a 30-minute line.
- 0009:17 says the writer "still checkpoints past a size threshold"; 0009:37 says checkpoints "never run inside the apply loop's commit". A background checkpointer alone let the log grow 3.9 GB in 35 s (store:47) and "was not demonstrated" (store:785). Where checkpoints run is open and belongs under Open.
- "What decides the probation is B1" omits B2, B4 and B7 (store:10-14). B2 is the first build's ceiling: 0027:11 admits "one proposal at a time, after the previous one is applied", which measured 101 to 168 commits a second (store:135-137). B1 pipelined through eight senders with no admission (store:40), so 0027:30 is wrong that B1 measures it.
- Missing: one member alone had p99 112 to 148 ms (store:9). Without secondary indexes a decision cost 15 KB of log, not 34 KB (store:754).
- The pass line says "NVMe". Consumer drives without power-loss protection sync in 0.4 to 3 ms (audit:325), like the disk that failed at 2.3 ms, and the consumer-drive repeat was not run (store:489).
- 0009:13 "rolled back and recorded as failed" never ran (tracer:401). 0009:47 decides a recovery generation that D:792 calls not decided.

**0012.**
- Finding 5. 0012:11 keeps the authorizer "as a second line", but the tested rule needs a view (query:753) and 0012:15 has none. Make it an Open item.
- 0012:13 "so the number of hidden rows does not show" was measured with clustering on (query:286). Without it, interleaved rows cost 28 to 68%, and 0012:37 leaves decision tables unclustered either way.
- 0012:37 "about a third of the write rate" is one run (store:497), where the same layout moved up to two times between runs (store:492). It was measured on the instance table, a decision table. The cost on declared tables is unmeasured.
- 0012:26 "attacked as the subset was" overstates. The high row leak N4 was in every mode from the start and found only in the last round (query:315).
- 0012:19 "a 72 ms reparse" is one reader; eight took 0.76 s each (store:612-621).

**0013.**
- 0013:44 Option C cannot work as written: an image is refused by another build in both directions (sandbox:276), so a node cannot wake an old image under the new build.
- 0013:24 "83 to 128 ms" is two image sizes, 45 MB and 480 MB, with host networking, no memory limit and no volume snapshot in the path.
- 0013:31 "a 2 GiB guest under pgbench" was a near-idle guest with about 180 MiB in use (microvm:197), on a file, with no volume handover. The filled cases were not rerun (microvm:476).
- 0013:30 omits a verified nested cost: starting processes took seven times as long in the guest (sandbox:323).
- 0013:12 and 0013:24 state as fact what 0013:41 and 0013:44 leave open. 0013:42 quotes `design.md` for words it does not contain.

**0014.** The second-agent choice is settled by the design's own rule: a node's identity is "tied to that key" (D:303). Option C is that rule; the prototype had no authentication. 0014:46 decides durable session order while D:857 says where it lives is not chosen. 0014:47 "left the machine's own IPv6 working" held because router advertisements were already off on that VM (`experiments/tracer-bullet/vm/NODE-NOTES.md:146`).

**0017.** Sound and small. One verified finding is in no ADR: a TCP probe passes before the application accepts (`NODE-NOTES.md:234`), and a listener that never answers is ready (tracer:630), so D:236 "accepts connections" claims more than the probe shows. In a cycle the "deepest known cause" is the other workload's diagnosis (tracer:633).

**0018.** 0018:28 "so it moves first" decides Option B of 0018:35. 0018:27 "The target transport is kernel IPsec" decides what 0024:38 leaves open. 0018:27 and 0014:19 promise post-quantum confidentiality without condition, but the exchange is mandatory only on Managed and Attested nodes (0024:11).

**0019.**
- Finding 4. Also "passed integrity checks" (0019:36): the pgbench invariant was false in all four runs while `pg_amcheck` passed (sandbox:270).
- 0019:17 "A TLA+ model of these rules": the model is "not of DRBD" (fmodel:3), and its replica compares an epoch on each write (fmodel:30). The ADR takes the mechanism from DRBD and the rules from the model. Nothing ran the two together, as D:866 admits.
- 0019:13 "current only once … its resync completed": DRBD itself promoted a copy still resyncing (drbd:285). The rule is control logic no run exercised.
- 0019:63 "until the control plane or the replica returns": only the replica's return was run. Safety also rested on `fencing resource-and-stonith` (drbd:143), which the ADR never names.
- 0019:35 decides where the epoch advances in a live move. The note says only "the natural place" (microvm:91), and 0019:75 leaves the handover open.
- 0019:15: the writer wrote 15 blocks a second (drbd:59), and the timings are five or six runs. 0019:27 "passed this way" was a plain directory, with no DRBD (sandbox:219).

**0020.** 0020:24 halts a member at any entry "whose version is above its release". Under limited forms (0020:34), release N must apply N+1's expansion, so that sentence is the option 0020:14 rejects. The ADR gives no bounds: three members, one release step in most runs, a log of at most 14 entries (upgrade:166), and two releases with lagging members did not finish (upgrade:323). 0020:27 states an undecided choice in Consequences. The evidence favours limited forms: one entry of 150,000 rows missed its bar (store:11), which is the condition 0020:34 names. D:768 says so and the ADR does not.

**0022.** 0022:28 rests on the rejected copy; the lag is unmeasured for every option still open. 0022:11 "which bounds how long a query can hold back the store's checkpoints" bounds one query: back-to-back queries still blocked 18 of 19 log resets (query:420-421). 0022:7 "an estimate before a query runs" was not built (query:95). 0022:27 holds four unresolved mechanisms outside Open. 0022:34 leaves delegation open while 0027:14 and 0027:31 already record it.

**0023.** 0023:9-10 state "L4 in eBPF". Only the source check exists in eBPF (0023:41), and 0023:57 leaves the first build's choice open. The evidence favours nftables there, because every rule was shown working in it. 0023:41 "about 5 to 20%" is inside the noise: two baseline runs differed by 18% (network:468). 0023:15 "so an IPv4-only home network works" and the relays of 0023:13 have crossed no NAT. The path-MTU probe of 0023:15 was not built; route MTUs stood in for it (network:534). 0023:12 rests identity on "WireGuard's AllowedIPs", which the IPsec target does not have.

**0024.** Finding 9. The prototype that was measured installed the key on the initiator first, used a one-byte acknowledgment, and ran without the ephemeral ML-KEM key that 0024:9 requires (`experiments/network-spike/verify/results/p2-proof.txt:2`). 0024:13 "15 to 25% more … raw and in UDP" is 21 to 25% raw and 9 to 16% in UDP (network:520-525). The "3.5 cores" of 0024:33 come from the pod run the verifier put down to the environment (network:531). One option is missing from Considered Options: take the preshared key from an exporter on a mutually authenticated TLS 1.3 connection with the baseline's hybrid group, the channel 0024:13 already assumes for IPsec keys. It needs no new protocol.

**0027.** The rules chosen in 0027:16 never ran together: "a rejection is not stored" ran in one variant of 495 states with no approval, and the high-water mark in one of 12 states (`experiments/admission-model/cfg/pipe_narrow.cfg`, `out/expire_hwm.log`). The bounds are two clients and at most three single-operation requests (admission:139); the ADR states none. 0027:7 "what was approved is what is applied" is unchecked: a planted bug in which the committed row differs from the diff survived every variant (admission:270). 0027:11 "about 0.7 s" is one run at 500 decisions a second. 0027:29 "apply re-plans from it" contradicts 0027:14. 0027:16 "kept for a window" conflicts with reading an outcome "later by … request ID" (0028:24).

**0028.** 0028:19 keeps a late report "as history"; 0028:20 refuses it, and the prototype did not keep it (tracer:392). 0028:22 "is damped" and 0028:20 "durably" are decided with nothing built, and their parameters are open in D:856-857 but not under 0028's Open. 0028:35 "can lose everything on a leader change" ran only as a kill of one member, and that run wrote a wrong diagnosis (tracer:646). 0028:17 makes a restart a control-plane decision; D:491 lets a cut-off node restart its own instances.

## 3. Consistency

**Contradictions between documents.**
- First build volumes: "local volumes only" (D:254, 0019:41) against none (BP:114, BP:144).
- What comes next: the MicroVM class (D:226, D:714, 0013:12) against serverless Postgres on Sandbox, then MicroVM (BP:143-148).
- A follower for queries (BP:100) against "Out: multiple control-plane members" (D:714).
- Admission reads "never through SQL" (BP:23), so the first build writes joins and reference checks by hand, the cost 0009:30 gives for rejecting the in-memory store.
- D:106 says "An instance is a decision" and then gives "an instance" as its example of an observed object.
- D:391 "On by default where waking is a snapshot resume" against D:394, which has it off on Sandbox.

**Open questions without a home.** D:743 says an open choice lives in its ADR's Open section. Six "still open" entries are choices with no such entry: the damping bound, session order, chain order, subscribers during a migration, IPv6 egress on a delegated prefix and stale mappings (D:854-862, D:871).

**Glossary.**
- "Host" is on the Avoid lists of Machine and Node (G:248, G:252) and is used for the node in 0013:26, 0013:29, 0014:47, 0019:27, D:254, D:358 and D:718.
- "Registration" (Avoid, G:202) in 0014:46, 0014:52, 0028:20. "Assignment" (G:31) in 0001:23, 0020:28. "Tiebreaker" (G:214) in 0019:48. "Schema version" (G:19) in 0009:44.
- "Memory image" (D:224, 0013:24) and "memory snapshot" (D:260, 0013:33) are one concept under two names, and neither is defined. "Recovery generation" (0009:47), "holder" and "voter" are used and not defined.
- G:209 calls the epoch "A number the control plane grants"; 0019:9 says that on DRBD it "is not a number on the copies". G:213 states the witness rule that 0019:76 leaves open.
- "Moving an object between tenants" (0012:37, BP:94) is an operation no document defines.

**Links.** No broken link, anchor or ADR number in `design.md`, `CONTEXT.md`, the build plan or the ADRs.

**History narration.** 0013:42 ("no longer supports"); 0013:40 ("The spike's author recommends"); 0013:43 ("as built"); 0023:56 ("An independent rerun measured"); 0019:17 ("rerun independently"); 0009:21 ("The cause was found"); 0012:12 ("the red teams found"). A measurement in an ADR is evidence. Who measured, and what changed, is history.

## 4. The findings read together

**A simpler statement.** The documents lead with five principles about the product. The night's findings are about six invariants that no document states in one place:

1. **One log orders everything that must be remembered.** Every check runs before an entry is proposed, a committed entry always applies, and only the apply loop writes state.
2. **Everything that acts holds an identity the control plane issued and ordered, and an older one counts for nothing.** Request ID, session, placement generation, epoch, cluster version, recovery generation.
3. **Only the control plane grants authority to act.** A cut-off node may continue and may not begin.
4. **What must be used together is named together.** A memory image names its volume state and runtime build. An approval names its diff by identity. A decision copies its facts. A report names its execution. A query answer names its read point.
5. **Nothing slow holds the writer.** Queries, checkpoints, migrations and backups stay off the apply loop's commit and say how stale they are.
6. **Unknown is an answer.** Missing evidence, an expired request and an interrupted transaction all read as unknown.

Stated this way, the gaps show. Invariant 2 needs one table: each counter, who issues it, where it is kept, and what a restore does to it. Today each sits in a different ADR. Invariant 3 has three exceptions the documents do not reconcile. A cut-off node restarts an instance, which is a new placement generation (D:491, 0028:17). A cut-off node wakes an instance, which is a decision (D:478, 0003:32). A holder and its witness advance the epoch alone (0019:11). Invariant 4 is where the epoch fails.

**Findings that pull against each other.**
- **Explain against the single writer.** Every restart, wake, sleep, diagnosis and outcome is a decision, and each cost 23 to 53 KB of log. Damping and fewer indexes are the levers, and neither is chosen.
- **Partitions against schema size.** A history partition holds 500,000 rows (0009:19). At 2,000 decisions a second that is a new table every 250 seconds, and every new table makes every connection reparse the schema (0012:15).
- **Stale reads against revocation and against agents.** As-of queries apply today's rights to all history (0002:25), so a lagging grant exposes all of it for the lag. An agent that applies and then queries may not see its own write (0012:32). A query that names a minimum log index fixes the second. Only resolving grants live fixes the first.
- **Chunked migrations against the point of no return.** Chunks need the expansion before finalize. That forces limited forms, which force finalize to recompute rows written meanwhile, in the one entry that cannot roll back.
- **Fast wake against image validity.** A runtime upgrade, any volume write, a secret rotation and another node each turn a wake into a cold start. How often a wake is a resume is unmeasured, and it decides what scale to zero is worth.

## 5. Risks that remain

**Could sink the first build.**
- **Scope, and waiting on choices.** Next step: findings 1 and 2.
- **Log compaction on one member.** The prototype replayed from entry 1 because a restart lost its voters (tracer:180), a claim the verifier did not check (tracer:264). Next step: build the snapshot and the restart first in stage 1, before changesets.
- **Approval binding.** Never built, and the model does not check it. Next step: derive the diff from the committed rows in the model's invariant and rerun the surviving mutation.

**Could sink the design after it.**
- **Store latency with SQLite on a disk.** Next step: the spike's harness with both fixes, SQLite and the log on two drives of one machine, then both on one consumer drive.
- **No safe live move on a replicated volume.** Each handover option is unexercised, unbuilt or gives up live moves (0019:75). Next step: one live move on DRBD between two machines.
- **The epoch on DRBD.** Next step: write down what the store records per volume, then model DRBD's rule with a restore and with accepted data loss.
- **The tenant boundary without views.** Next step: port the compiler to physical tables and rerun the nine reproductions.

**What the spikes could not reach.**
- Real disks, three machines, power loss. Nothing in 0009 or 0019 ran on them.
- Real NATs and relays, which the need-to-know mesh depends on.
- A real upgrade across two releases, and a self-managed agent's own upgrade.
- Bare metal for either hypervisor, and ARM for the Sandbox class's costs, though ARM cloud VMs are the nodes that need it.
- The managed image. It is a new operating system, and no evidence bears on it.

## 6. The open questions in `design.md`

**Grouping.**
- **Listed more than once:** the bootstrap (D:747, D:787); tenant code (D:771, D:816); old runtimes (D:761, D:838); the hypervisor and its default (D:757-758, D:845); the witness (D:766, D:846); IPv4-only listeners (D:773, D:826); the proxy's memory (D:829, D:864). Keep one entry each.
- **Missing:** the key exchange as specified, and forcing a handshake against waiting for WireGuard's own (network:394).
- **In the wrong group:** "Runtime defaults" (D:835) is the prototype's choices, not research. "A warm pool" (D:836) was measured: about 22 ms a wake (sandbox:212). Tenant code and ML-DSA sit under "measurements leave open" with no measurement.
- **Missing the first-build mark:** name reuse (D:750), start order (D:751), tenants and a migration (D:749), shape-only outcomes (D:748) and runtime defaults (D:835). The build plan depends on all five. Restore (D:792) and field identity (D:788) shape stage 1.
- **Marked first build without need:** how grants are resolved (D:770), with one admin role.
- **Settled by evidence, still listed as open:** the second agent (by D:303); name reuse for the first build; nftables for the first build's L4 rules; limited forms.

**The five to make first.**
1. **The bootstrap.** Favoured: a first entry of three objects, with the seed admitted as a changeset. The evidence is prior art only (`store-evolution.md`, section 1).
2. **The format of a revision and a log entry:** recovery generation, field identity, element changes. Favoured: all three, on prior art alone. No measurement here bears on them. They cost little now and every row later.
3. **Clustering declared tables by tenant.** The threat model decides it. The red team lists it as required for a shared store (query:333). The evidence on its cost is too thin to use: one run, on a decision table. Declared tables change at human rate, so the cost there should matter little.
4. **What a writer is,** for a team and for an agent acting for a person. No evidence at all. It is the writer column on every row, and the first actor on the first build will be an agent.
5. **Name reuse and the node's identity,** which block stage 2. The evidence favours reuse at once, and a node that is its admitted key.

**Too thin to favour anything:** what makes an outcome fail; where tenant queries read; the SQLite driver beyond "start with pure Go, since only the store depends on it".

## 7. The build plan

**Is stage 1 the right first stage?** Its subject is right. Everything stands on the log, the store and changesets, and its script is made of the prototype's real failures (BP:39-47). Its size is wrong: nine script steps and five format decisions. Split it at the log. First a member that survives every crash point and restarts from a snapshot (steps 1 and 3). Then kinds, changesets and approvals.

**Cut from the first build.**
- Query workers, per-tenant admission and reads off the writer's file (BP:86). Keep the restricted grammar, the visibility rule and a result that names its read point. With those in the contract, where queries read is a later change behind the store interface.
- The chunked migration at 150,000 objects (BP:93). At homelab size one entry took 182 ms (0009:31). Keep a table per kind revision, which makes chunks possible later, and refuse a migration above a measured size.
- Subscriptions (BP:87). No step of the demonstration uses one.
- The fair write queue and the schema budget (BP:32, BP:36), with one tenant and one role.

**Missing, and would reshape the store.**
- The six choices of finding 1.
- The cluster version from the first entry, with the start check, and an entry envelope every later release can decode (0020:24). BP:152 leaves upgrades out as safe. The envelope is not.
- Source positions in the entry. D:171 prints them, and the prototype's server did not store them (tracer:558).
- A kind revision on decision rows, and the record for an entry that failed to apply (0009:13).
- A minimum log index on a query, so a client can read its own write.

**Also.** Step 6 of the demonstration needs a field the release does not read; the plan should say which. "Keeps the fallback reachable" (BP:23) deserves a decision of its own, because it removes SQL from admission.
