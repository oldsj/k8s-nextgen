# What-if: what the cluster would do, asked of the controllers' own functions

A transactional, versioned store answers "what happened and why". Its next use is to answer a question before acting: what would the cluster do if this node were lost, if this volume were gone, if this changeset were applied, if the clock were an hour on. The origin asks for it as the "blast radius" of a change (features 1 and 12), and both second readings kept beside it ask for more: "'lose rack 2' is a query against a fork" ([origin-fable-max.md](../../../docs/origin-fable-max.md)) and "infrastructure that you can fork, inspect, simulate and replay" ([origin-gpt-astra.md](../../../docs/origin-gpt-astra.md)). They decide nothing; this plan is the smallest work that starts on it.

The rule of the plan: the answer comes from the functions the controllers run, with a hypothesis laid over their inputs. It never comes from a second model of them. Where the functions cannot answer, the answer says "not predicted" and does not estimate. Planned at commit `4f22f51`. No code was written or run.

- **(a) A hypothesis about a node,** `nextgen what-if node NAME silent|rebooted`: which instances restart, stay, wait or cannot be placed, and why.
- **(b) The seam it needs,** made a little wider in each slice: a controller's function takes its view, its clock and its observations as values.
- **(c) One script,** `scripts/what-if.sh`, whose main check is that what was predicted is what the controllers then decide when the thing is done for real.

## The three answers

1. **Can the first slice be built with no seed, release or node protocol change?** Yes. The hypothesis is laid over the observations, which live in memory and reach a function through five accessors (fact 7). No controller's declaration changes, because the functions read the same fields and the same observations as today, so P0522 is not met (`internal/admission/declarations.go:15`). No kind, field or diagnosis code is added. What is added is one API route, one command and a value on the evaluation. One condition is under "What could go wrong", 8.
2. **Which of the nine controllers does it cover?** Three: instances, diagnoses and outcomes. They are the ones whose answer a node's silence or reboot can change in one evaluation, because they declare the observations the hypothesis changes (fact 4). Sign-in declares `node.session` but reads only whether the node's agent enforces sign-in, which neither hypothesis changes. Retirement and secrets declare no observation, so their answer cannot change until rows are laid over the view (slice W4). Sessions is not covered: what it would write is the hypothesis itself. Certificates and records are not covered and cannot be: they are timed passes with no function of one object to call (fact 5).
3. **What would it have told the owner in a real case?** The case: the home's one node reboots, with Postgres on a Pinned volume on it.
   - `what-if node N rebooted` would have said: every instance on N restarts at once as its next generation, on N. None is counted as a failure and none waits in backoff (`internal/controllers/instances.go:246-257`). No instance moves and none waits for a node. Postgres keeps its volume: the volume stays fixed on N with its contents recorded as existing, so the node is told to find it and never to make it (`internal/view/read.go:691-692`). No diagnosis opens, because a lost execution is not diagnosed (`internal/controllers/diagnoses.go:225`).
   - `what-if node N silent` would have said what holds between the power-off and the new boot, and for ever if the node does not come back: no controller decides anything. Every instance stays recorded as placed on N. No diagnosis opens. A changeset still progressing fails at its deadline. Nothing is moved until a person runs `node remove N`.
   - It would not have said: whether Postgres comes up on its volume, how long the names do not answer, or what the gateway serves meanwhile. Those are the node's and the application's, and the reboot check in `scripts/home3.sh` measures them.
   - With the third form, `removed` (slice W4), it would have said the thing worth knowing before the day it matters: after `node remove N`, Postgres cannot be placed anywhere, because its volume is pinned to N, and it waits for N by name (`instances.go:186-192`, R0111 at `diagnoses.go:259-270`).

## What exists today, checked against the code

Paths are under `experiments/first-build`.

**The dry path**

1. **Explain runs a controller's own function and does not apply it.** `Controllers.Explain` builds an invocation with `dry` set, a view of what the controller declared, and calls the same function the runtime calls (`internal/controllers/explain.go:234-247`; `internal/controllers/hold.go:482-495`). It does this for one object, for each of the six controllers on the runtime that acts on the object's kind, at one read point.
2. **"Not applied" is five checks of one flag.** A dry invocation proposes nothing (`internal/controllers/runtime.go:665-679`), registers no observation (`:798-804`), keeps a due time as an answer (`:781-784`), takes no step outside the store (`explain.go:121-130`) and works on a copy of the damping buckets (`explain.go:160-170`). Nothing in the types enforces it: a function that wrote without asking the flag would write.
3. **A dry decision keeps its reason and drops its rows.** `in.dry.decides = append(in.dry.decides, d.Reason)` (`runtime.go:677`). So explain can say "it would decide" in words, and cannot say which instance, node or generation as figures.
4. **The nine controllers and what they observe.** The seed declares nine (`internal/kinds/controllers.go:556-663`). Six run on the runtime: instances, outcomes, diagnoses, retirement, secrets, sign-in. Their observations: instances reads an instance's readiness, state and execution, a volume's state and the nodes' sessions (`:572`); outcomes an instance's readiness and state (`:588`); diagnoses an instance's readiness, state and execution and the nodes' sessions (`:608`); sign-in the nodes' sessions (`:650`); retirement and secrets none (`:615-634`).
5. **Three do not run on the runtime.** Sessions decides from inside a node's session (`:558`). Certificates and records are timed passes that declare only what they write (`:623`, `:657`), started as loops (`internal/controllers/controllers.go:137-138`). They read the wall clock (`internal/controllers/certificates.go:210`, `internal/controllers/records.go:255`) and call ACME and DNS inline. There is no function of one object and no dry flag for them.
6. **Explain needs the running control plane,** because reports and sessions are in its memory, and it answers for one object per command (`internal/api/nodes.go:365-443`; `internal/cli/explain.go:16`).

**Observations**

7. **A function reads observations through five accessors on its invocation**: `health`, `ended`, `volume`, `placeableFor` (`runtime.go:818-840`) and `enforcesSignIn` (`internal/controllers/signin.go:400-403`). Each reads the live evidence store or session registry. This is the seam a hypothesis fits: they are the only way the six functions learn what a node says.
8. **Three reads go round the accessors.** The cluster's address prefix (`instances.go:490`), which does not change after a start; two tests of whether the control plane keeps reports at all (`instances.go:410`, `:441`); and explain's own summary line, which is not a controller (`explain.go:421`).
9. **A report's age is read from the wall clock when it is asked for** (`internal/evidence/evidence.go:152`), and one branch of diagnoses computes a due time from it (`diagnoses.go:303`).

**What a lost node is, in this build**

10. **Silent.** The node's connection closes and its reports go stale. Nothing is written to the store. An instance placed there with no failure in a row has "nothing to do" (`instances.go:221-228`). Readiness reads unknown, and a stale report judges nothing (`diagnoses.go:292-296`). So no instance moves and no diagnosis opens.
11. **Rebooted.** The node joins again with a new boot. Each execution it was told of is counted as lost and restarted (`internal/evidence/count.go:143`). Instances restarts each at once as the next generation on the same node, with no failure (`instances.go:246-257`; the restart keeps the node, `:108-115`).
12. **Removed.** `node remove` writes the node's session row as removed. Each instance there loses its placement and waits (`instances.go:165-172`). A second invocation places it on the placeable node with the smallest name (`:174-203`), or waits for the pinned volume's node and no other (`:186-192`). That is two decisions, and the second reads the first's row.

**Plan**

13. **`plan` is admission's evaluation of a changeset against one view, and it writes nothing** (`internal/admission/admit.go:22-41`; `internal/admission/evaluate.go:86-87`). It builds the entry the apply would write. The plan lists objects, references, rejections and what a delete waits for (`internal/admission/types.go:57-77`). It lists nothing a controller would then decide.
14. **A decision has the same split.** `Admitter.decide` checks one decision against a view and builds its entry (`internal/admission/decide.go:141`); `Decide` commits it (`:88-120`). A dry decision is not passed through either, so explain's "it would decide" was not checked by admission.

**The view**

15. **A view is an interface of about fifty reads** (`internal/store/view.go:20-121`), served by SQL. The declared view wraps it by embedding and overrides thirteen reads to trim fields (`internal/view/declared.go:21-35`, `:102-162`). A view with rows laid over it would be built the same way.
16. **What a node is sent is a function of the view.** `view.Assignments(v, k, node)` (`internal/view/read.go:350`) builds the set, the volume's `existing` flag included (`:691-692`).

**For the script**

17. A fake node can pretend its machine restarted (`cmd/nextgen/fake_run.go:46`, `--reboot`) and can lose a volume by its file being removed (`internal/fakenode/volumes.go:13-15`). `nextgen waits` lists the registered due times (`runtime.go:1126`).

## What the decision logic must be a function of

A what-if, a replay and a check of a later implementation all need the same thing: a controller's function takes values in and gives values back. ADR 0030 says it: "A controller is a function, and it does not read the clock." The table is where the code stands.

| Input | The seam today | Where the code breaks it |
|---|---|---|
| **A view**: one object's declared reads at one log index | `invocation.v`, the declared view. Sound: an undeclared read fails the invocation | Nothing can be laid over it. The functions ask the base view for an entry's running time (`instances.go:277`, `outcomes.go:92`), which a row that was never written does not have |
| **A clock**: the running time, and the last resume | None. The functions call the control plane's clock themselves | `c.running()` at `instances.go:268`, `:282`; `outcomes.go:100`, `:176`; `diagnoses.go:62`; `signin.go:221`, `:265`, `:371`; `runtime.go:793`; `explain.go:150`; five places in `hold.go`. `c.lastResume()` at `outcomes.go:97`, `:173`. The wall clock inside a decision's row: `checked_at` (`signin.go:351`). So a function asked before and after its due time answers differently by reading the clock, where the ADR has the passing of the due time delivered to it |
| **Observations**: reports and sessions, as delivered | The five accessors (fact 7) | They read live memory, not a value. A report's age is wall time at the moment of asking (fact 9). The three reads of fact 8 |
| **This run's memory** | None | The damping buckets (rebuilt from the store when memory has none, `diagnoses.go:195-217`); the due time registered before, which decides whether a periodic check is due (`explain.go:149-158`); whether a restored control plane is held (`signin.go:148`) |
| **Outside systems** | `in.outside` names the step and does not take it (`signin.go:176`, `:252`); the secrets check is skipped when dry (`internal/controllers/secrets.go:121`) | Certificates and records have no seam (fact 5) |
| **Chance**: new identities, random bytes | None | `ident.New()` for every decision's request and every new row (`instances.go:57`, `:86`, `:109`); random bytes at `signin.go:196`. Two evaluations of one state give different identities, so predictions are compared by name and figure |
| **The result** | The dry flag (fact 2) | The function proposes its decision itself and goes on. It does not return it. Dry decisions keep no rows (fact 3) and skip admission (fact 14) |

This plan closes three of these for the six runtime controllers: the observations (W1), the clock (W1 and W6) and the result's rows and admission's verdict (W1, W2). It lays rows over the view in W4. It leaves memory, chance and the shape of the result as findings for a rewrite, where a function returns its decision, its wait and what it observed, and only the runtime writes.

## Slices, in order

| | Slice | Size | Seed | Release or pin | Node protocol | Packages |
|---|---|---|---|---|---|---|
| W1 | A hypothesis over the observations, one evaluation: `what-if node NAME silent\|rebooted` | M | none | none | none | `internal/controllers`, `internal/api`, `internal/cli`, `cmd/nextgen`, scripts |
| W2 | Admission's verdict on each decision a what-if names | S | none | none | none | `internal/admission`, `internal/controllers` |
| W3 | A volume the node cannot find: `what-if volume NAME missing` | S | none | none | none | `internal/controllers`, `internal/cli`, scripts |
| W4 | Rows laid over the view, and steps to rest: `what-if node NAME removed` | L | none | none | none | `internal/view`, `internal/controllers`, `internal/api`, `internal/cli`, scripts |
| W5 | A changeset's consequences: `plan --consequences` | M | none | none | none | `internal/admission`, `internal/controllers`, `internal/api`, `internal/cli`, scripts |
| W6 | The clock moved on: `what-if clock +DURATION` | M | none | none | none | `internal/controllers`, `internal/evidence`, `internal/cli`, scripts |

No slice changes the seed, the release or the node protocol, on one condition that holds for all six: no controller's declaration changes. W1 owns the new script and the new files; each later slice adds its steps. W2 and W3 need W1 and can be built side by side. W4 needs W2. W5 and W6 need W4. Certificates, records and sessions are covered only after their own slice moves them onto the runtime, which changes their declarations and so is a release; that slice is not this plan's.

### W1. A hypothesis over the observations: a node that is silent, or rebooted

- **The hypothesis is a value on the evaluation.** It names a node and a form. The five accessors (fact 7) ask it before they ask the live stores. It changes nothing else, and it is never written.
  - `silent`: the node is not placeable. An instance whose row places it on the node reads unknown and stale, with what its last report said kept as the evidence store keeps it. Ends already counted stand. Volume reports stand.
  - `rebooted`: the node is placeable. An instance placed on it with no counted end reads as lost and restarted (fact 11). Its readiness reads unknown: no report is about it since the boot. The node's volume reports read empty.
- **The clock is read once.** The functions of the six controllers take the running time and the last resume from their invocation. A live invocation serves them from the clock, as today. A what-if fixes one reading for all its evaluations. The decision budget's own reads of the clock in `hold.go` are left as they are.
- **A dry decision keeps its rows** (fact 3). Explain's printed text does not change.
- **One evaluation of each of the three controllers**, for the objects a start invokes them for (`runtime.go:877-956`): every workload, every retiring object, the target of every progressing outcome. Each is evaluated twice in one view: with the observations as they are, and under the hypothesis. Only the answers that differ are consequences. The rest are counted as unchanged.
- **Order.** The controllers are taken in the derived order. Once one would decide about an object, those after it are not printed for that object: their input would be that decision, which one evaluation does not have. The answer says so.
- **The answer** names, for each instance on the node and each workload with no placed instance, one of: `restarts` (generation from and to, node, the placement's reason), `placed` (node), `stays`, `waits` (for which node, and the pinned volume that fixes it when one does), `stops`. An instance that `stays` is printed with why no controller moves it, although nothing differs for it. Then the diagnoses that would open or end, by code, and the outcomes that would fail or converge, with the due time. Then what is on the node as the store records it, marked as facts and not as predictions: pinned volumes fixed there, and gateways.
- **Every answer carries its limits**: the index read at, the clock reading, "one evaluation", "reports as of now", how many evaluations failed and why, and the forms not asked.
- **Asking.** `GET /v1/what-if?node=NAME&form=silent|rebooted`, and `nextgen what-if node NAME silent|rebooted [--json]`. A root token only. It needs the running control plane (fact 6). Above 5,000 objects it refuses and says so.
- **What W1 does not answer.**
  - What the node then does: whether an application starts, and how long it takes.
  - The second decision. After a restart is decided, what the next report leads to is not evaluated.
  - `node remove`, and so every move to another node (W4).
  - Anything certificates, records or sessions would do: a silent node's session expiring, a second agent taking the name over, a DNS record, a certificate.
  - Whether a name answers. A gateway on the node is listed as a fact.
  - Whether admission would accept each decision (W2), and whether a write budget would hold it.
  - Any later moment (W6), any past index (reports of a past moment are not kept), and two hypotheses at once.
- **Steps in `scripts/what-if.sh`**, with two fake nodes `a` and `b`, a workload `pg` that mounts a pinned volume and four that mount none. Placement takes the smallest name, so all five are on `a`.
  - `PASS 1.1 five workloads are ready on a; volume db is fixed on a with its contents existing`
  - `PASS 1.2 what-if node a rebooted names five instances as restarts, each from its generation to the next, on a, reason lost, failures unchanged; none moves and none waits; db is listed as fixed on a`
  - `PASS 1.3 asking changed nothing: after forty asks the log's index, the count of decisions, the list of waits and the damping figures in status are as before, and no decision budget was spent`
  - `PASS 1.4 a is rebooted for real: the decisions controller:instances then makes about the five workloads are the ones 1.2 named (instance, generations, node, reason, failures), and it makes no other about them`
  - `PASS 1.5 what-if node a silent, asked just after a new revision of one workload: no decision by instances is named and five instances stay; no diagnosis would open; that revision's outcome would not converge, and fails at the due time named`
  - `PASS 1.6 a is stopped for real and its reports go stale: no decision by instances or diagnoses follows, and that outcome fails at the due time 1.5 named`
  - `PASS 1.7 a node the store does not know, a form it does not know and a token below the root are each refused, and the refusal says what may be asked`
  - `PASS 1.8 the step ends with a failure when a command does not return`

### W2. Admission's verdict on each decision

- Each decision a what-if names is passed through admission's own check against the same view (fact 14), and not committed. A decision admission would refuse is printed as refused, with its code, and is not listed as a consequence. The entry admission builds gives the rows as typed values, which W4 lays over the view.
- **Steps:**
  - `PASS 2.1 each decision named in 1.2 carries admission's verdict at the index read: accepted`
  - `PASS 2.2 the rows admission built for each are equal, field by field, to the rows the real decision wrote in 1.5, but for identities and times`

### W3. A volume the node cannot find

- A third form of hypothesis, of a volume: the node it is fixed on reports it missing when told it exists. The instance that mounts it ends with the volume named (`describe`, `instances.go:512-513`). One evaluation gives the failure, the backoff, and R0112 with the volume and the node (`diagnoses.go:235-240`).
- The answer also says, as a fact of the store, that the node is told the contents exist and so makes nothing empty, and names `volume replace --empty` as the one command that changes that.
- **Steps:**
  - `PASS 3.1 what-if volume db missing: pg's instance would end with the volume named, failures 1, a backoff; R0112 would open naming db and a; the four other workloads are unchanged`
  - `PASS 3.2 the fake node's volume file is removed and pg is restarted: the decisions made are the ones 3.1 named, and no volume was made`

### W4. Rows laid over the view, and steps to rest

- **A view with rows laid over it.** It wraps a view as the declared view does (fact 15) and holds the rows of entries that were never committed, keyed by identity. The reads the six functions make are served from the base and the laid-over rows together. Every other read that a laid-over row could change is refused by name, and the evaluation ends as "not predicted: the what-if cannot answer this read". It never passes such a read through to the base.
- **Steps to rest.** One step evaluates every controller that a change to its declared reads would invoke, in the derived order, passes each decision through admission (W2) and lays the entry's rows over the view. Steps repeat until none decides, or to a bound of 16, with the clock fixed. The answer lists the decisions in order with the step each was made in, and says "at rest" or "stopped at the bound". All six runtime controllers take part.
- **`what-if node NAME removed`** lays the row `node remove` would write over the view. It first runs the check `node remove` runs (A0105, an object that names the node) and answers with that refusal when it applies. `node remove NAME --plan` prints the same answer.
- **What each node would be sent** after the steps is printed from `view.Assignments` over the same view (fact 16).
- The scheduler plan's `node drain --plan` ([scheduler.md](scheduler.md), section 11) is the same question with another first row. It should be built on this slice and not beside it.
- **Steps:**
  - `PASS 4.1 what-if node a removed: four instances move from a to b in two decisions each (the placement lost; placed again as the next generation on b); pg cannot be placed, waits for a, and names volume db; R0111 would open; at rest after the steps it names`
  - `PASS 4.2 node remove a for real: the decisions made are the ones 4.1 listed, in its order for each workload`
  - `PASS 4.3 under a test fault that makes a function ask a read the laid-over view does not serve, the answer for that object is "not predicted" with the read's name, and the others are answered`
  - `PASS 4.4 a node that a gateway names is refused as node remove refuses it, with A0105`

### W5. A changeset's consequences

- `plan -f FILE --tenant T --consequences` evaluates the changeset as today (fact 13), lays its entry over the view, and runs W4's steps with the observations as they are. The plan gains a list of the decisions the controllers would make at once. The diff, its hash and the rejections do not change, so an approval of the plan still matches its apply.
- A changeset with a rejection gets no consequences. An evaluation that fails does not fail the plan: the list says what was not predicted.
- It stops where the node begins: a new generation is listed, and whether it becomes ready is not.
- **Steps:**
  - `PASS 5.1 the plan of a new image for one workload lists one consequence: its instance restarts as the next generation on a, reason revision, failures reset; the diff hash is the one plan gives without the flag`
  - `PASS 5.2 the apply is followed by that decision and no other from instances`
  - `PASS 5.3 the plan of a delete of pg and db together lists the stop that is waited for and the volume set aside after it; a plan with a rejection lists none`

### W6. The clock moved on

- The evidence store answers for a stated moment and no longer reads the wall clock when asked (fact 9). The budget's reads of the clock in `hold.go` move to the invocation too.
- `what-if clock +DURATION` lists every registered due time that passes within the duration, in order. For each it evaluates the controller with the clock at that moment and lays its decision over the view (W4). A due time computed from a report is listed and marked unknown: what the node will report by then is not predicted. Reports are taken to go on saying what they say now, and the answer says that this is assumed.
- **Steps:**
  - `PASS 6.1 with one workload in backoff and one outcome progressing: what-if clock +1h lists the restart and the outcome's failure in order, each at its due time, and marks the wait that rests on a report unknown`
  - `PASS 6.2 once that much running time has passed, the decisions made are the ones 6.1 listed for the waits it did not mark unknown`

## Decisions, each for the owner to overturn

1. **A what-if is the controllers' own functions, evaluated and not applied, with a hypothesis laid over their inputs.** *New; design.* It serves the origin's blast radius (features 1 and 12) and extends ADR 0030's explain from one object now to the cluster under a condition. What the functions cannot give is "not predicted". Nothing is estimated from a second model.
2. **A hypothesis is never written, not to the store and not to a copy of it.** *New; design.* Rejected for now: a fork. The store is copied by its snapshot path, restored into a scratch directory, started as a second control plane that is held and has no nodes, and the hypothesis is done to it for real. It would use the real admission, the real apply and the real reads, where W4 writes a second model of how rows are read. Its costs: disk and a start for each question, and its observations still have to be supplied. The second readings both describe the fork. The owner may prefer it from W4 on.
3. **"Lose a node" is three questions, and the command makes the person choose.** *New; design.* Silent, rebooted and removed give three different answers in this build (facts 10 to 12). One flag named "lose" would hide that a silent node's instances are never moved.
4. **One evaluation in the first slice.** *New; design.* A step further needs rows laid over the view. The first slice says what the controllers decide at once and stops.
5. **Differences only.** *New; code.* Each object is evaluated with and without the hypothesis, and only what differs is a consequence. Cost: twice the reads.
6. **Figures first.** *New; code.* The answer's JSON names each consequence by verb, instance, generations, node, reason and code. The script compares those and never a sentence.
7. **Rows are laid over the view in memory, and a read they cannot serve is refused by name.** *New; design.* This is where the plan comes closest to the second model it forbids: it models the store's reads, not the controllers. Steps 4.2 and 4.3 are its check. See decision 2 for the other way.
8. **The clock becomes a value of the invocation.** *New; code.* The code does not meet ADR 0030's sentence that a controller does not read the clock (the table above). This plan moves the reads to one place. It does not rewrite the ADR; a documents pass says which of the two is the decision.
9. **A root token only.** *New; design.* The answer crosses tenants. A tenant's `plan --consequences` limited to its own objects is not built.
10. **A hypothesis about the world is `what-if`; a changeset's consequences are part of `plan`.** *New; design.* The glossary's Plan is the evaluation of a changeset "and what they would affect", so W5 widens it and W1 does not use the word. The glossary has no term for the rest and puts "dry run" and "preview" on Plan's Avoid list. A documents pass picks the words.
11. **A what-if is not recorded.** *New; design.* Nothing says one was asked. Cost: the answer names its index, but the reports of that moment are not kept, so the same question cannot be asked again of the same state.
12. **Order: W1, W2, W3, W4, W5, W6.** *New; code.* The node comes before the changeset because it needs no rows laid over the view and the home has no other way to ask it.
13. **A bound of 5,000 objects, and 16 steps.** *New; code.* Neither was measured.

## What could go wrong

1. **A hypothesis is not what happens.** `rebooted` takes every execution as lost in the node's first inventory. A real reboot has a silent stretch first, and sessions, which is not covered, may expire the session or admit a second agent in it. Step 1.5 checks the fake node; the same comparison on a real node belongs in the home's reboot check.
2. **The answer is read as a promise.** It is what three controllers decide at once, from reports as of now. The limits are printed with every answer for that reason.
3. **Not applied is a convention** (fact 2). A what-if evaluates every workload, where explain evaluated one object when asked. A path in a function that writes without asking the flag would write for all of them. W1 takes only the three controllers that take no step outside the store, and step 1.4 is the check. W4 brings in sign-in and secrets, whose outside steps are behind the flag today.
4. **Load.** One what-if reads every workload twice for three controllers and holds one of the store's four reader connections while it does (`runtime.go:44-46`). At the home's size this is small. It was not measured at any size.
5. **It runs beside live invocations.** Explain already does. The damping buckets are copied; the due time registered before is read under the runtime's lock.
6. **The laid-over view is wrong and nobody sees it.** A read served from the base where a laid-over row should have changed it gives a confident wrong answer. Refusing by default, and comparing with the real thing in every slice's last step, are the defences. This is the risk that argues for the fork.
7. **Identities differ between the prediction and the real decision.** Every comparison is by name and figure.
8. **A slice may turn out to change a controller's declaration.** Then it is a seed change, the store is refused (P0522) and the slice needs a release and a fresh store. The builder says so before writing code.
9. **Explain's text may move.** W1 changes what a dry decision keeps. The demonstration scripts match explain's words, so `scripts/controllers.sh` is run after W1.
10. **`plan --consequences` makes plan slower** and holds a reader longer. It is a flag for that reason.
11. **A finding the first slice will show.** A silent node's instances are not moved by any controller, and no diagnosis opens for them. The home's finish line says work is "placed again when a node is lost" ([home-cluster.md](home-cluster.md)); today that needs `node remove`. Whether silence should lead to a move is the scheduler plan's question, not this one's.

## Not in this plan

Certificates, records and sessions on the runtime; a fork of the store; a what-if at a past index; two hypotheses at once; a tenant's own what-if; capacity ("what if this node had 16 GiB"), which needs the scheduler plan's slices; a replay of a new build's controllers against recorded history; recording why a placement won and which nodes lost, which is the scheduler plan's.

## Not verified

- No code was run. Every fact above is from reading at `4f22f51`.
- That a rebooted node's first inventory counts every execution as lost and restarted was read from one line of `internal/evidence/count.go` and the type's comments, not followed from the agent's Hello.
- Whether a silent node keeps its current session for `enforcesSignIn` until it expires was not read through. The plan leaves sign-in out of W1 on the strength of it.
- That only a root token may ask explain's controllers section is taken from design.md. The check was not found in the code read.
- `Admitter.decide` was read at its head and its caller. That its whole body writes nothing was not checked line by line. Where a write budget is charged was not read.
- `view.Assignments` was not read line by line for reads outside the view.
- Which of the view's reads the six functions make was not listed. W4's builder lists them first; the list decides whether W4 is L or larger.
- The count of the view's reads is by eye.
- The fake node's reboot and its volume file were read from their flags and comments, not run.
- design.md was read at Controllers and Scheduling and searched elsewhere. ADR 0030 was read at its Decision items on functions, time and explain, and its first-build limits. ADR 0028 and the scheduler plan were searched, not read through.
- The real case is taken from the plans for the home, not from the standing install.
