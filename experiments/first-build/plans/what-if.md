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

## Build log: W1

### What was built

- **The hypothesis is a value on the invocation** (`internal/controllers/whatif.go`). It names a node and a form. Four of the five accessors ask it after the live store and before they answer (`internal/controllers/runtime.go`, `health`, `ended`, `volume`, `placeableFor`); `enforcesSignIn` does not, because sign-in is not evaluated. With no hypothesis an accessor answers as before.
  - `silent`: the node is left out of `placeableFor`. An instance whose row places it on the node reads unknown and stale, with its last report kept (generation, node, session, report number, the execution it described). Ends already counted stand. Volume reports stand.
  - `rebooted`: the node is placeable, for the isolation classes of its last Hello in this run. Each instance that `view.Placements.Placed(node)` lists with no counted end for its generation reads as an end that is lost and restarted, as `internal/evidence/count.go:143` counts a new boot's first inventory (not dropped, lost unless retiring, the execution stopped). The new session is not known, so the end's session reads as zero. Readiness of every instance on the node reads unknown with no report. The node's volume reports read empty.
- **The clock is read once.** The invocation gains `running()` and `lastResume()`. A live invocation serves them from the control plane's clock, as before; a what-if serves one reading for all its evaluations (`fixedClock`). Every read of the running clock and the last resume inside the three controllers' functions, sign-in's and explain's periodic check goes through them: `instances.go:360`, `:374`; `outcomes.go:128`, `:131`, `:207`, `:210`; `diagnoses.go:65`; `signin.go:221`, `:265`, `:371`; `explain.go:155`; `runtime.go:820` (a due time computed from a report). A report's age, which the evidence store measures to the moment of asking, is measured to the same reading. The decision budget's reads in `hold.go` (five places), the runtime's own scheduling (`runtime.go:551`, `:578`, `:751`, `:1177`, `:1203`), explain's summary of this run's memory (`explain.go:194`, `:375`, `:387`) and sign-in's wall-clock `checked_at` (`signin.go:351`) are left as they were.
- **A dry decision keeps its rows.** The evaluation keeps each decision whole beside its reason, and each decision a hold kept back. Explain prints the reasons alone, as before: `scripts/controllers.sh` passes unchanged.
- **`Controllers.WhatIf(node, form)`.** It reads the node's record from the session registry first (that read opens a view of its own, so it comes before the what-if's view, or the nested-read check fails), reads the clock once, opens one view with the controllers' scan budget, and builds the hypothesis from that view. It lists the objects a start invokes the runtime's controllers for (every workload, every retiring object, the target of every progressing outcome) and refuses above 5,000. For each object it takes instances, diagnoses and outcomes in the derived order, each only when it acts on the object's kind, as the runtime does. It evaluates each twice in the same view at the same reading: with the observations as they are, and under the hypothesis. The evaluation is explain's: a dry invocation, a declared view, the due time registered before, an undeclared read or an undeclared wait counted as a failed evaluation. Two evaluations are compared by their decisions' rows, holds, due times and steps, with new identities named "new" and a new instance's address left out. Once one controller would decide about an object under the hypothesis, the controllers after it are not evaluated for it, and the answer says so.
- **The answer.** For each instance on the node, each live workload with no instance, each instance that waits, and any other whose answer differs: a verb with figures (`restarts` with generations from and to, node, the placement's reason, failures before and after, and the last end the decision records; `placed`; `stays` with why; `waits` with the node and the pinned volume; `stops`; `backoff`; `decides`; `not predicted` with why). Then the diagnoses that would open or end, by code. Then every progressing outcome: `converges`, `fails` now, `fails at D ms` (the function registered its deadline and no due time a report could bring first), `may converge` (a report could converge it before D), or `not predicted`. Then any other answer that differs (a due time that moves), the objects not evaluated after a decision, the volumes and gateways the store records on the node as facts, and the limits: the index and its commit time, the clock reading, "one evaluation", "reports as of now", the counts of evaluations unchanged, changed and failed with why, the forms not asked, what is not covered, the zero session of a predicted lost end, the classes taken for a rebooted node, and the decisions due with the observations as they are (the cluster is not at rest).
- **Asking.** `GET /v1/what-if?node=NAME&form=silent|rebooted`, authorized on the root as `waits` and `audit` are, so a token below the root is refused by the existing rule. `nextgen what-if node NAME silent|rebooted [--json]`. A node or form the control plane does not know, and a store above the bound, are refused with 422 (exit 2), and the refusal names the nodes it knows or the forms it answers.
- **`scripts/what-if.sh`**, ten sub-steps: 1.1 to 1.8 as planned, and 1.9 and 1.10, asked by the supervisor. Every nextgen command in it is bounded (30 s, `WHATIF_BOUND`); 1.8 runs last, because it stops the server.

### Files

- `internal/controllers/whatif.go` (new, 843 lines with its comments): the hypothesis, the fixed clock, `WhatIf`, the start set, the evaluation, the comparison, the verdicts, the limits.
- `internal/controllers/runtime.go` (+53 −4): two fields on the invocation, `running()` and `lastResume()`, the overlays in four accessors, a dry decision's rows kept, the due time of a report read from the invocation.
- `internal/controllers/explain.go` (+15 −10): the evaluation's two new lists; the periodic check reads the invocation's clock.
- `internal/controllers/instances.go`, `outcomes.go`, `diagnoses.go`, `signin.go` (2, 4, 1 and 3 lines): the clock reads.
- `internal/api/whatif.go` (new, 42 lines) and one line in `internal/api/server.go`: the route and the client.
- `internal/cli/whatif.go` (new, 145 lines) and one line in `cmd/nextgen/controllers.go`: the command.
- `scripts/what-if.sh` (new).

Not touched: the seed, the release, the node protocol, the entry format, `internal/evidence`, `internal/session`, `internal/store`, `hold.go`, and every other script.

### Differences from the plan, and why

1. **Three more verbs.** The plan names five. `backoff` is an instance put in backoff: a failure under the hypothesis, which neither form produces on the script's cluster but a lost end with a dropped flag would. `decides` is any other decision about an instance. `not predicted` is a failed evaluation. `stops` covers an instance the decision stops, holds or marks done.
2. **1.3 compares the runtime's and admission's figures, not damping figures.** Status has no figure of the damping buckets: they are this run's memory, and a dry evaluation works on a copy (fact 2). The step compares 31 figures: the decisions, admission's turns, refusals and resends, every invocation count, the controllers' store reads, waits, retries, undeclared reads, held failures, the holds begun, the budget reads, the records, and the decisions held per controller. The PASS line is the plan's, word for word.
3. **1.4 also compares the whole last end each decision records, but its session**, which a what-if cannot know. The plan names instance, generations, node, reason and failures.
4. **1.2 does not check the last end's reason as a literal.** 1.4 compares it with what 1.2 named. So a hypothesis that lies in that field passes 1.2 and fails 1.4, which is the break the supervisor asked for.
5. **Answers that differ outside the three lists** go to a list of their own ("other answers that differ"), with both answers in one line each. On the script's cluster, under `silent`, the diagnoses controller's due time for w4's not-ready check moves, because the stale branch computes it from the report's age.
6. **Every progressing outcome is listed**, changed or not, because the plan's 1.5 asks for an outcome whose answer does not change under `silent` (w4's deadline is the same with and without the hypothesis).
7. **A rebooted node's classes.** The plan says the node is placeable. This build places by isolation class, so the what-if takes the classes of the node's last Hello in this run; with no Hello since the start it is placeable for no class, and a limit says so.
8. **The order of the script's steps** is 1.1 to 1.7, 1.9, 1.10, 1.8. 1.8 stops the server.

### Shortcuts

- **The start set is a copy of `scanAll`'s three lists** (`startSet`, about 30 lines), not a shared function, because `scanAll` also fills this run's memory and applies the drop-start test fault. The two can drift apart.
- **The verdicts read the decision's rows by field name** (state, generation, node, reason, failures, last end). That reads what the function returned; it is not a model of it. A row of a new shape reads as `decides`.
- **One reader is held for the whole what-if**, with the controllers' scan budget. It was not measured at any size.

### The plan's facts that are no longer true

- **Line numbers moved** since `4f22f51`. `scanAll` is at `runtime.go:926-1004`; the accessors at `runtime.go:849-889` and `signin.go:400`; the lost restart at `instances.go:291-303`; "nothing to do" for a placed instance with no failure at `instances.go:270`. The table's clock reads are at the lines above (What was built).
- **Fact 3 is closed by this slice**: a dry decision keeps its rows.
- **Fact 7 is now true as a seam for four accessors**: they ask the hypothesis. `enforcesSignIn` does not.
- **Fact 8**: the two tests of whether the control plane keeps reports are at `instances.go:599` and `:630`, the prefix at `:679`. Neither form changes them.
- **Fact 9 is closed for a what-if**: a report's age is measured to the what-if's one reading.
- **Facts 10 and 11 hold** and are shown for real by 1.4 to 1.6. Release 7 added two branches the plan did not have: a held workload's instance and a done job's are not in `Placed(node)`, so a new boot counts no end for them, and neither branch reads an observation. No hypothesis about a node changes their answer. 1.9 and 1.10 show it.

Nothing was done about these but this note: the plan's text above stays as the plan.

### Pins

`nextgen debug seed --check` prints `ok sha256:fc30f37089892d73baf2712f960891d19c44b8ac74987378ec1193b2a7a0ded2` and `nextgen debug protocol --check` prints `ok sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`, the pins of `9e2dc04`; neither pin file was changed. Release 7. No diagnosis code was given out.

### Results

One run each unless said, on the laptop, loopback only, from `experiments/first-build`.

- `scripts/what-if.sh`, NEXTGEN set to this tree's binary: 10 of 10 passed in four runs while building. Two earlier runs stopped at setup and at 1.1 on mistakes of the script (it asked for a session before the node had a record, and read the view's ready field as `true` where it prints `ready`), and one at 1.5 on a check of mine (below, breaks).
- `scripts/precheck.sh scripts/what-if.sh`, NEXTGEN unset, on the final tree: build, vet, imports, stage1 and stage1 with a linked temporary folder passed, then what-if passed; `PRECHECK PASS (logs removed)`.
- `scripts/controllers.sh`, NEXTGEN set to this tree's binary: PASS, 47 sub-steps (1.1 to 5.10). Explain's text did not move.
- `go test ./internal/controllers/... ./internal/api/... ./internal/cli/...`: ok (the last two have no tests).
- `gofmt -l cmd internal`: nothing.

The figures one run judged:

- 1.2: five lines `restarts  W/0 of root/wi/W: generation 1 to 2 on node a, reason lost, failures 0 (unchanged), last end restarted`, each with `the last end recorded, without its session: {"ever_ready":"false","max_ready_for_ms":"0","node":"a","reason":"restarted"}`; "5 objects, 10 evaluations: 0 answers unchanged, 5 differ, 0 failed"; diagnoses and outcomes not printed for the five, because instances would decide first; `volume wi/db: pinned, 67108864 bytes, active, contents existing, fixed on a`.
- 1.3: forty asks (twenty of each form): the index stayed at 22, the decisions at 14, the waits list empty before and after, and the 31 figures equal, `decision_budget_reads` 0 and `decision_holds_begun` 0.
- 1.4: five decisions after the reboot, `W/0: execution 1 lost: node a restarted (session 1.2.3); restart at once as generation 2 [update instance W/0 placed generation 2 node a, insert placement W/0.2 lost node a generation 2]`, and no other; each last end equal to 1.2's but for `"session":"1.2.3"`.
- 1.5: after w4's second revision restarted it as generation 3, five `stays` lines with "no failure in a row, and no report says its execution ended"; "none would open or end"; `workload root/wi/w4 rev 1.2: fails at 26905 ms (unchanged)`; "5 objects, 30 evaluations: 14 answers unchanged, 1 differ, 0 failed".
- 1.6: no decision by instances or diagnoses after the stop; `controller:outcomes workload w4: w4: rev 1.2 not converged within 20 s; no counted report since session 1.2.3 seq 13 [update outcome w4 failed]`, cause `the due time of outcome (entry), 26905 ms on the running clock`.
- 1.9: under both forms, `stays     w1/0 of root/wi/w1: held on node a, generation 2, failures 0 (unchanged) (unchanged): it waits for the hold on w1 to be lifted: it is held (recovering since ...`.
- 1.10: under both forms, `stays     j/0 of root/wi/j: done on node a, generation 1, failures 0 (unchanged) (unchanged): j/0: the job is done (generation 1 exited 0), and is not started again until a revision needs a new generation`.
- 1.8: with the server stopped by SIGSTOP, the probe printed `FAIL in step "1.8 probe: a what-if against a server that does not answer": nextgen what-if node a rebooted did not return within 3 s` and exited 1; after SIGCONT the server answered.

### PASS lines

- `PASS 1.1 five workloads are ready on a; volume db is fixed on a with its contents existing`
- `PASS 1.2 what-if node a rebooted names five instances as restarts, each from its generation to the next, on a, reason lost, failures unchanged; none moves and none waits; db is listed as fixed on a`
- `PASS 1.3 asking changed nothing: after forty asks the log's index, the count of decisions, the list of waits and the damping figures in status are as before, and no decision budget was spent`
- `PASS 1.4 a is rebooted for real: the decisions controller:instances then makes about the five workloads are the ones 1.2 named (instance, generations, node, reason, failures), and it makes no other about them`
- `PASS 1.5 what-if node a silent, asked just after a new revision of one workload: no decision by instances is named and five instances stay; no diagnosis would open; that revision's outcome would not converge, and fails at the due time named`
- `PASS 1.6 a is stopped for real and its reports go stale: no decision by instances or diagnoses follows, and that outcome fails at the due time 1.5 named`
- `PASS 1.7 a node the store does not know, a form it does not know and a token below the root are each refused, and the refusal says what may be asked`
- `PASS 1.9 a held workload stays held under both forms, and the answer says why`
- `PASS 1.10 a done job stays done under both forms, and the answer says why`
- `PASS 1.8 the step ends with a failure when a command does not return`

### Each new sub-step broken once

Each break was built into a binary of its own, run with NEXTGEN set to it, and taken out before the next build.

- **1.4, the hypothesis lies in one field**: `Restarted: false` in the end the `rebooted` form lays over the evidence (`hypothesis.ended`). 1.1 to 1.3 passed; 1.2 printed `last end lost`. 1.4 failed: `pg's last end is {"ever_ready":"false","max_ready_for_ms":"0","node":"a","reason":"restarted","session":"1.2.3"}, want reason lost as 1.2 named`.
- **1.9, the held branch decides again for an instance already held**: `case "backoff", "waiting", "held":` in `holdInstance`. 1.1 to 1.7 passed. 1.9 failed: `what-if silent does not say w1 stays held`; the answer was `stops     w1/0 of root/wi/w1: held on node a, ...: w1/0: held; no execution runs (it was in held), ...`.
- **1.10, a done job read as a placed one**: `case "placed", "done":` in the instances function, and its own `done` case renamed. 1.1 to 1.9 passed. 1.10 failed: `what-if silent does not say j stays done`; the answer was `stops     j/0 of root/wi/j: done on node a, ...: j/0: execution 1 finished (exit 0 after 0.08 s, never ready); the job is done, ...`.

The breaks for 1.9 and 1.10 are in the controller, not in the hypothesis: the hypothesis cannot reach a held or a done instance (above, facts). Because the what-if runs the controller's own function, a regression of release 7's rules shows as a wrong answer.

1.1, 1.2, 1.3, 1.5, 1.6, 1.7 and 1.8 were not broken on purpose. 1.5 failed once on a check of mine (it looked for "not predicted" in the whole answer and found it in the limits) and 1.8's probe was seen to fail as it must in every run.

### Limits and assumptions

- One evaluation: what the three controllers decide at once. What the node then does, and the decision the next report leads to, are not predicted.
- Reports as of now. A past index cannot be asked.
- `rebooted` takes the node's first inventory to be empty and every execution lost; the silent stretch a real reboot has first, and what sessions do in it, are not covered. The new session's number is not known.
- The `waits`, `placed`, `backoff` and `may converge` verdicts were not exercised by the script. Neither was a node that offers a class another workload needs.
- The what-if was asked at rest in 1.3. Asked while live invocations run, it reads the due time registered before under the runtime's lock, as explain does; that was not shown.
- The bound of 5,000 objects and the one reader held were not measured.
- Admission's verdict on each decision and a write budget's hold are not asked (W2).

### Decisions, each for the owner to overturn

1. **Three more verbs: `backoff`, `decides`, `not predicted`.** *New; design.* The plan's five do not cover a failure under the hypothesis or a failed evaluation.
2. **A rebooted node joins with the classes of its last Hello in this run, and with none when none was heard.** *New; design.* The other choice, every class, would place a workload on a node that cannot run it.
3. **Every progressing outcome is listed, changed or not.** *New; design.* An outcome that fails at its deadline whatever the node does is still a consequence a person wants to see.
4. **The decisions due with the observations as they are are listed in the limits.** *New; design.* A what-if asked while the cluster is not at rest may be overtaken by them.
5. **Two evaluations are compared by their rows, with new identities named "new" and a new instance's address left out.** *New; code.* The address is chosen from the identity.
6. **A predicted lost end has session zero, and 1.4 compares the last end without its session.** *New; code.*
7. **Every command in the script is bounded, at 30 s by default.** *New; code.* 1.8's probe runs the script itself as a child, so the failure it shows is the step's own.

### Sentences for the documents pass

- **ADR 0030** (Consequences, or Explain): "A what-if evaluates controller:instances, controller:diagnoses and controller:outcomes twice for every object a start invokes them for, in one view and at one reading of the running clock: with the observations as they are, and with a hypothesis about one node laid over the accessors through which a function reads what nodes say. Only the answers that differ are consequences. A what-if writes nothing, registers nothing and spends no decision budget, and its answer carries its limits." And, for the clock: "A function reads the running time and the last resume from its invocation; a live invocation serves them from the clock, a what-if from one reading."
- **CONTEXT.md**, a new term: "**What-if**: what the controllers would decide at once if a node were silent or rebooted, from their own functions evaluated and not applied, with the hypothesis laid over the observations. It is never written. *Avoid*: simulation, dry run, forecast."
- **design.md** (Controllers, beside explain): "`nextgen what-if node NAME silent|rebooted` answers for the whole cluster what explain answers for one object: what each controller would decide now, under a hypothesis about a node."

### Invariants the step proves

- Asking writes nothing, registers no due time and spends no decision budget (1.3).
- The prediction for a rebooted node equals the decisions controller:instances then makes, field by field but the new session (1.4).
- The prediction for a silent node equals what follows when it goes silent: no instance moves, no diagnosis opens, and an outcome fails at the due time named (1.5, 1.6).
- Neither form restarts a held workload or a done job (1.9, 1.10).

### The feature table

"What-if (W1): `nextgen what-if node NAME silent|rebooted` says what controller:instances, controller:diagnoses and controller:outcomes would decide at once if a node went silent or rebooted, from their own functions, with figures and its limits; checked against the real thing on fake nodes."

### Not verified

- A real node and a real reboot. The fake node's `--reboot` was the reboot.
- The what-if's answer on the standing install or on any store larger than seven workloads.
- The reset of failures in a row under `silent`: no instance on the script's cluster had a failure, so controller:instances never read readiness under the hypothesis. Outcomes and diagnoses did read it (w4), and 1.6 agreed with them.

### Fix round

An independent check found the live path unchanged and asked for five fixes, all in what-if. Same base, `9e2dc04`. Where this section and the text above disagree, this section holds.

1. **`fails at` is said only where the functions show it.** Before, `outcomeVerdict` said `fails at D` of any progressing outcome whose function registered its deadline and no report's due time. So an instance on any node that had not yet reported ready read as failing, and the check showed one that then converged. Now `fails at` needs the outcome's instance on the node asked about, under `silent`: no report about it can come. An outcome whose answer the hypothesis leaves as it is reads `unchanged by the hypothesis`. It gives its deadline, and the report's due time when its function registered one, and says that what the next report would say is not predicted. One whose answer changes reads `not predicted`, with the answer under the hypothesis. `may converge` is gone: it is `unchanged` with both due times. A new limit states the rule. New step 1.11 is the check's case. A workload that reads ready 6 s after its start (`late:6s`) is placed on a. `what-if node b silent` says `unchanged by the hypothesis, fails at 48186 ms unless a report converges it first`. b is stopped for real, and `late: ready for 1.12 s at generation 1 on a ... [update outcome late converged]` follows.
2. **1.3 reads a damping figure.** Status gains `damping_writes`: the calls that may have changed this run's damping buckets (a load, a refill, a spend, an end or a replacement held back or released, a forget). The count is kept on each bucket, so a write through anything that shares the bucket counts too. A forgotten bucket's count is kept. Explain and what-if write a copy, so asking leaves the figure as it was. 1.3 checks that the figure is above zero before the asks: it was 30 after five workloads were diagnosed. It then compares it with the 31 other figures. A `silent` ask evaluates controller:diagnoses for each of the five workloads, which loads and refills its bucket. The check's break (`if in.dry == nil || in.reading != nil` in `buckets()`, `explain.go`) now fails 1.3: `status figures moved`, with `damping_writes=30` before and `damping_writes=330` after. The counter is in `internal/diag/bucket.go` (+27 lines), outside the slice's files; no other agent holds that file.
3. **One what-if at a time.** `WhatIf` sets a flag before any read. A second ask meanwhile is refused at once with 409 (exit 2): "a what-if is running now, and one runs at a time so that asking never holds more than one of the API's readers: ask again when it has answered". Asks therefore hold at most one of the four API readers. Each answer says how long it held its reader (`took_ms`) and carries a cost limit with the check's figures: `silent` took 0.7 s at 300 workloads, 5.4 to 6.6 s at 1,500 and 11.2 s at 5,000 with no instance placed; `rebooted` took 0.2 s, 1.4 s and 2.3 s. A test fault, `runtime:slow-what-if:NODE/FORM:MS`, holds one ask MS longer; it works only with the test hooks. New step 1.12 holds `what-if node b rebooted` for 4 s and asks it four times at once. 1.5 s later three had answered, each refused with those words. An apply then committed while the fourth held its reader, and the fourth answered with its limits. With the flag switched off (`&& false`), 1.12 fails: see Results.
4. **The reports are read once for both evaluations.** The what-if's reading (`reading`, which replaces `fixedClock`) keeps each accessor's answer from the first evaluation that asks: a report's readiness and end by instance and generation, a volume report by node and volume, and the placeable nodes by class. Every later evaluation gets that copy. So the two evaluations of one object read the same reports and differ only by the hypothesis. A report's age is still measured to the one reading of the wall clock. The limit now says: "each report this control plane holds is read once, when an evaluation first asks for it during this what-if, and every later evaluation reads that one".
5. **`hold.go:171` is listed, not changed.** A dry decision's budget hold reads `c.running()`, not the what-if's reading. The fix is not one line. `budgetVerdict` would take the time as an argument, the live callers would keep `c.running()` through a wrapper, and the dry caller in `runtime.go` would pass `in.running()`: about six lines. Its effect: in a what-if, a decision withheld by its budget names a hold end that may be measured from a moment up to the ask's length after the reading.

**The live path.** With no reading and no hypothesis, each of the four accessors asks the evidence store or the registry once per call, as at base. The budget, the scheduling and every other live read are as they were. The one addition on the live path is the counter: each write to a live bucket adds one, under the bucket set's lock, which the write already takes. Status reads the counter before it takes the runtime's lock.

**Listed, not fixed:**

- `instances.go:49` calls `noteOnHold` for a retired workload without the dry guard. This predates the slice. A dry evaluation of a retired workload removes it from status's map of held workloads, as the next live invocation would.
- The three things the check saw outside the slice: `token add --role reader` writes a line that the server then refuses to start with (P0105); an outcome's reason prints `ready for 1.3559999999999999 s`; one ask of forty came back with the readers-busy text and exit 2.
- `hold.go:171`, above.
- `startSet` still copies `scanAll`'s three lists.
- The verdicts `waits`, `placed` and `backoff`, and an outcome's `unchanged` with a report's due time, are still not produced by the script.

**Files in this round:** `internal/controllers/whatif.go` (the rule, the reading, the flag, the fault, two limits, `took_ms`), `runtime.go` (the four accessors read through the reading, the fault's line, the figure), `controllers.go` (the flag), `internal/diag/bucket.go` (the counter), `internal/api/whatif.go` (409), `internal/cli/whatif.go` (the outcome line), `scripts/what-if.sh` (1.3's figure, 1.11, 1.12, the fault on the server).

**Results**, one run each, on the laptop, loopback only:

- `scripts/what-if.sh`, NEXTGEN set to this tree's binary: 12 of 12.
- The same script against the check's break (the live damping buckets in a what-if): `FAIL in step "1.3 Asking changes nothing": status figures moved: before ... damping_writes=30 ...; after ... damping_writes=330 ...`.
- The same script with the one-at-a-time flag switched off: 1.1 to 1.11 passed, then `FAIL in step "1.12 ...": 1.5 s after four asks, 0 have answered, want 3 (refused at once), one still running`.
- `scripts/hold.sh`: 8 of 8. `scripts/controllers.sh`: PASS, 47 sub-steps.
- The check's `t9-spurious.sh`, copied to a stand of its own (a flapping workload and a crash loop on a, nothing on b), asked 200 times instead of 80: `200 0 differ`. Before this round, 1 of 80 asks differed.
- `scripts/precheck.sh scripts/what-if.sh`, NEXTGEN unset, on the final tree: `PRECHECK PASS (logs removed)`.
- `debug seed --check` and `debug protocol --check` print the hashes above, and the release is 7. `gofmt -l cmd internal` prints nothing. `go vet` passes, and `go test ./internal/controllers/...` is ok.

**New PASS lines:**

- `PASS 1.11 an outcome on a node the hypothesis leaves alone: the answer does not say it fails, and it converges when that node goes on reporting`
- `PASS 1.12 one what-if at a time: of four asked at once three are refused at once, saying why, and an apply meanwhile commits`

The script's order is now 1.1 to 1.7, 1.9 to 1.12, then 1.8.

## Build log: W3

Base `f20e0f5`, release 8. Laptop only, fake nodes, loopback.

### What was built

- **A third form of hypothesis, of a volume** (`internal/controllers/whatif.go`). The hypothesis gains the volume, the node it is fixed on, whether that node is told the contents exist, and the live workloads of the volume's tenant that mount it. Three of the four overlaid accessors read it:
  - `ended`: each instance that `view.Placements.Placed(node)` lists, whose workload mounts the volume and is not retiring, and that has no end counted for its generation, reads as an end the node reported: the execution failed, `VolumeMissing` the volume, `VolumeError` a placeholder (below), session zero. This is what the fake node and the agent report when a start finds the volume gone.
  - `health`: the same instances read not ready, with that execution as a fresh report.
  - `volume`: the node's report of that volume reads `missing`, with the placeholder as its error.
  - `placeableFor` is not changed: no node's session changes.
  - Nothing is laid over anything unless the node is told the contents exist (`view.NodeVolumes`, `Existing`): a node told to make the volume never reports it missing.
- **`Controllers.WhatIfVolume(tenant, name, form)`.** It takes the one-at-a-time flag, reads the clock once and opens one view, as `WhatIf` does. It looks the volume up in the tenant asked and nowhere else, builds the hypothesis from that view, and runs the same evaluation as W1: the loop W1 had inside `WhatIf` is now `evaluateAll`, which both call. W1's path through it is unchanged.
- **One difference in the loop, for the volume form only.** W1 stops evaluating an object's later controllers once one would decide about it. Under the volume form they are still evaluated, in the same view: the end the hypothesis lays over is read by controller:diagnoses as well as by controller:instances, and R0112 is the answer the slice asks for. An answer the hypothesis does not change is counted and gets W1's "not printed" line, worded for this case. One it changes is listed and marked "read before controller:instances's decision about it, which the runtime commits first". A limit says the same.
- **The answer** adds, for the volume form: the volume asked; a `told` fact (the node it is fixed on, whether the node is told the contents exist, what the node last reported in this run, the one command that changes what it is told, and why, in words); the live workloads whose every answer is the same with and without the hypothesis (`unchanged: root/wi/w1, ...`); and `nothing would change: WHY` when no answer differs and none failed. The reasons are: the volume is fixed on no node; the node is told the contents are new; no workload mounts it; or no workload that mounts it has an execution placed on the node now (held, done, waiting or in backoff). The instance line gains the backoff in ms and names the volume in the last end. A diagnosis that opens prints its facts (`(node a, volume db)`) under the volume form; under a node form it prints as W1 built it.
- **Asking.** `GET /v1/what-if?volume=NAME&tenant=T&form=missing` on W1's route, authorized on the root as W1's is. `nextgen what-if volume NAME missing --tenant T [--json]`. Refused with 422 (exit 2): an unknown form, an unknown tenant, a volume not in the tenant asked (the refusal lists that tenant's pinned volumes, or "none", and nothing of any other tenant), a volume that is not pinned. A volume fixed on no node is answered, not refused. `--tenant` with a node, a volume with no `--tenant`, or both a node and a volume in one request are refused as usage.
- **`scripts/what-if.sh`** gains seven sub-steps, 3.1 to 3.7, after 1.12 and before 1.8. j and late are deleted first, so pg and w1 to w4 are the tenant's live workloads.

### Files

- `internal/controllers/whatif.go` (+409 −53, 1,329 lines): the form, the hypothesis's fields and three methods, `WhatIfVolume`, the told fact, `evaluateAll` (moved out of `WhatIf`, with the volume form's difference), the instance and diagnosis verdicts' new fields, the volume form's limits, and one sentence added to the node forms' limit "forms not asked".
- `internal/controllers/runtime.go` (+1 −1): the `volume` accessor passes the volume's identity to the hypothesis, `in.hyp.volume(node, vol, rep)`. It runs only when a hypothesis is set.
- `internal/api/whatif.go` (+34 −10): the volume branch of the route and `Client.WhatIfVolume`.
- `internal/cli/whatif.go` (+125 −17): the command, the volume answer's lines, the told fact.
- `scripts/what-if.sh` (+230 −4): the header, setup for W3, 3.1 to 3.7.

Not touched: the seed, the release, the node protocol, every controller's declaration, `instances.go`, `diagnoses.go`, `explain.go`, `internal/kinds`, `internal/admission`, `internal/nodeproto`, `internal/session`, `internal/evidence`, `internal/fakenode`, every other script, `docs/`.

### Differences from the plan, and why

1. **The command takes `--tenant`.** The plan writes `what-if volume NAME missing`. A volume's name is unique only in its tenant, and `volume replace` and the other commands take `--tenant`; the refusal for another tenant's volume needs it to say nothing of that tenant.
2. **`internal/api` changed.** The plan's package list for W3 leaves it out. The route is W1's, with a second set of parameters.
3. **Later controllers are evaluated after a deciding one, for the volume form** (above). Without it, R0112 is never in the answer, because controller:instances decides first.
4. **The hypothesis is laid over the generation each instance runs now.** A running execution is not ended by its node when its volume goes; the end comes at the next start. So 3.2 starts a new generation with a revision that changes `env`, a restart field. The first run of 3.2 changed `ready_within`, a live field: the fake node reported the volume missing, pg kept running, and no R0112 opened. The match in 3.2 is by failures, backoff, the last end and the diagnosis, not by generation: 3.1 named generation 2, the real end was generation 3.
5. **Four more sub-steps than the plan: 3.3 to 3.7**, as the brief asked: asking changes nothing; the command the answer names, run as printed; a volume fixed on no node and a volume no workload mounts; refusals; a held workload. The order is 3.1, 3.3, 3.2, 3.4 to 3.7: asking must change nothing before the thing is done for real.

### Shortcuts

- **The node's words are a placeholder**, `wi/db (what the node says of it is not known ahead)`, in the end, the report and R0112's error fact. 3.2 compares the last end without its error and its session.
- **The mounters are read from the volume's tenant only.** A workload of another tenant cannot mount it in this build, as far as the mount rule was read; that was not tested.
- **"Unchanged" lists live workloads only**, from the start set. A retiring workload is evaluated but not listed there.

### Pins

`nextgen debug seed --check` prints `ok sha256:76eb7574f16901e4806deece66b2400467ad5de1e86c8944ba152353ac299d22` and `nextgen debug protocol --check` prints `ok sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b`, the pins of `f20e0f5`. Neither pin file changed. Release 8. No diagnosis code was given out.

### Results

One run each unless said, on the laptop, loopback only, from `experiments/first-build`.

- `scripts/what-if.sh`, NEXTGEN set to this tree's binary: 19 of 19. Earlier runs stopped on mistakes of the script: waiting for a deleted workload's instance to go (it stays; the workload goes to retired), the exit of a 409 (2, not 1), the revision with a live field (above), the end of a decision's row (`]`, not a space), and the first rule for "unchanged" (it left out a workload whose outcome was listed but not changed; now every workload whose answers are all the same is listed).
- `scripts/precheck.sh scripts/what-if.sh`, NEXTGEN unset, on the final tree: build, vet, imports, stage1, stage1 with a linked temporary folder, then what-if; `PRECHECK PASS (logs removed)`.
- `go test ./internal/controllers/...`: ok. `go vet ./cmd/... ./internal/...`: ok. `gofmt -l cmd internal`: nothing.
- `scripts/hold.sh`, NEXTGEN set to this tree's binary: 8 of 8.
- `experiments/conformance/run.sh`, NEXTGEN set to this tree's binary: `CONFORMANCE PASS 20/20`.

The figures one run judged:

- 3.1: `backoff   pg/0 of root/wi/pg: backoff on node a, generation 2, failures 1 (was 0), backoff 500 ms, last end volume wi/db missing: pg/0: execution 2 ended (a pinned volume is missing: wi/db (what the node says of it is not known ahead)); failures 1, backoff 0.5 s`, with the last end `{"error":"...","ever_ready":"false","max_ready_for_ms":"0","node":"a","reason":"volume"}`; `opens  R0112 for root/wi/pg (node a, volume db): pg: opens error[R0112] pg is not started: node a reports its pinned volume db missing`, marked as read before controller:instances's decision; `unchanged: root/wi/w1, root/wi/w2, root/wi/w3, root/wi/w4`; `volume wi/db: pinned, 67108864 bytes, active, contents existing, fixed on a`; the told fact ending `node a last reported it attached`; "5 objects, 30 evaluations: 13 answers unchanged, 2 differ, 0 failed". `volume replace db --empty --tenant wi` then exited 2: `error[P0511] node a still reports volume db present (attached)`.
- 3.3: twenty asks; the index stayed at 50, the decisions at 34, one wait before and after, and the 32 figures equal, `damping_writes` 97 before and after in the last run (100 and 103 in two earlier ones: it counts the diagnoses that ran before, which vary with timing).
- 3.2: `pg/0: revision 1.2 needs a new generation; restart as generation 3 on a, failures in a row reset`, then `pg/0: execution 3 ended (a pinned volume is missing: volume wi/db existed on this node and is gone from its volume group; it is not made again, empty); failures 1, backoff 0.5 s [update instance pg/0 backoff generation 3 node a failures 1 backoff_ms 500]`, then `pg: opens error[R0112] pg is not started: node a reports its pinned volume db missing [insert diagnosis pg/0 R0112 open]`, once. No file for db on node a, and no volume_node decision.
- 3.4: the command as 3.1 printed it, `volume replace db --empty --tenant root/wi`, committed; pg read ready as generation 4, node a made the file, and a volume_node decision recorded the contents as existing again.
- 3.5: `spare` fixed on no node: `nothing would change: volume wi/spare is fixed on no node: ...`, every workload unchanged. Mounted by `sp`: `sp/0` alone would go to backoff. With the mount removed: `nothing would change: no workload mounts volume wi/spare, ...`, with the contents still existing on a.
- 3.6: `no volume nosuch in root/wi. The pinned volumes in root/wi: db, spare`; `no volume db in root/wj. The pinned volumes in root/wj: none`, with no `root/wi`, `pg`, `spare` or node in it; `no tenant root/nosuch`; `no form "gone" for a volume`; no `--tenant`, exit 1; a token below the root, exit 2 with W1's words.
- 3.7: pg held: `stays     pg/0 of root/wi/pg: held on node a, generation 4, failures 0 (unchanged) (unchanged): it waits for the hold on pg to be lifted: ...`; no diagnosis; `nothing would change: no workload that mounts volume wi/db (pg) has an execution placed on node a now: ...`. Lifted, pg read ready.

### PASS lines

- `PASS 3.1 what-if volume db missing: pg's instance would end with the volume named, failures 1, a backoff; R0112 would open naming db and a; the four other workloads are unchanged`
- `PASS 3.3 asking about a volume changed nothing: after twenty asks the log's index, the count of decisions, the list of waits and the figures in status (damping_writes among them) are as before`
- `PASS 3.2 the fake node's volume file is removed and pg is restarted: the decisions made are the ones 3.1 named, and no volume was made`
- `PASS 3.4 the command the answer named changes what the node is told: after volume replace db --empty, node a makes db empty and pg runs`
- `PASS 3.5 a volume fixed on no node and a volume no workload mounts: the answer says, in words, that nothing would change and why, and every workload is unchanged`
- `PASS 3.6 a volume that does not exist, another tenant's volume, an unknown tenant or form and a token below the root are each refused, the refusal says what may be asked, and nothing of another tenant is shown`
- `PASS 3.7 a held workload that mounts the volume stays held, and the answer says why nothing would change`

The script's order is now 1.1 to 1.7, 1.9 to 1.12, 3.1, 3.3, 3.2, 3.4 to 3.7, then 1.8: `what-if.sh: 19 of 19 passed`.

### Each new sub-step broken once

Each break was built into a binary of its own, run with NEXTGEN set to it, and taken out before the next build.

- **3.1, the end names no volume**: `VolumeMissing` left out of the hypothesis's failed execution. 1.1 to 1.12 passed. 3.1 failed: `pg's verdict is not an end with the volume named, failures 1 and a backoff: ... last end stopped: pg/0: execution 2 ended (failed); failures 1, backoff 0.5 s`.
- **3.2, the hypothesis lies in one field**: `EverReady: true` in the failed execution. 3.1 and 3.3 passed. 3.2 failed: `pg's last end is {"ever_ready":"false",...,"reason":"volume"} without its session and error; 3.1 named {"ever_ready":"true",...}`.
- **3.3, the live damping buckets under the volume form**: `|| (in.hyp != nil && in.hyp.form == FormMissing)` in `buckets()`, `explain.go`. 3.1 passed. 3.3 failed: `status figures moved`, `damping_writes=112` before and `312` after.
- **3.5, every workload with a mount counts as mounting the volume asked**: `m.Volume != ""` for `m.Volume == name`. 3.1 to 3.4 passed (pg is the only workload with a mount until then). 3.5 failed: `what-if spare, unfixed lacks "  none: no workload mounts the volume, and no other answer differs"`.
- **3.6, a volume not in the tenant asked is looked for through every tenant's mounts**: on not found, take the volume of the same name from any workload that mounts one. 3.1 to 3.5 passed. 3.6 failed: `nextgen what-if volume db missing --tenant wj exited 0, want 2`.
- **3.7, the volume form lists only answers that change**: `show = changed` for `show = changed || h.mounters[w.ID]`. 3.1 to 3.6 passed. 3.7 failed: `what-if volume does not say pg stays held`.

3.4 was not broken on purpose. It runs the command as 3.1's answer printed it, and 3.1 checks that text first, so a wrong command fails 3.1. The token refusal in 3.6 is W1's rule (`authz`), not new code, and was not broken again.

### Limits and assumptions

- One evaluation: what the three controllers decide at once. The restart after the backoff, which meets the same missing volume, is not predicted.
- The hypothesis is laid over the generation each instance runs now. In reality the end comes at the next start, a later generation, and the decision is the same only if the failures in a row are then what they are now. A revision resets them to zero, as in 3.2; a crash loop does not.
- The node is taken to be up and reporting. A silent node reports nothing; that is `what-if node N silent`.
- Held, done, waiting and backoff instances, and those of a retiring workload, get no end. What their next start meets is not predicted.
- controller:diagnoses and controller:outcomes are read in the view before controller:instances's decision, which the runtime commits first. R0112's candidate reads the end of the instance's generation, and the backoff decision keeps the generation, so the answer matched (3.2); only R0115's branch reads the instance's state, and no file is withheld on the script's cluster. A controller whose answer depends on that decision would be answered wrongly here until W4 lays rows over the view.
- The node's words are not known. Session 0.0.0.
- A what-if about a volume was not measured at any size. It evaluates every workload, as W1 does.
- Admission's verdict and a write budget's hold are not asked (W2).

### Decisions, each for the owner to overturn

1. **Under the volume form, the controllers after a deciding one are still evaluated, in the view before its decision, and an answer that changes is marked so.** *New; design.* The other choice, W1's rule, never shows R0112. The right fix is W4's rows laid over the view.
2. **The hypothesis is laid over the generation each instance runs now.** *New; design.* The other choice, waiting for a next start, needs steps (W4).
3. **The node's error reads as a placeholder that names the volume.** *New; code.*
4. **A volume fixed on no node, or whose node is told its contents are new, is answered with "nothing would change" and why, not refused.** *New; design.* It is a true answer: no node can report it missing.
5. **Refusals are 422, as W1's.** A volume in another tenant is refused as one that does not exist, and the refusal lists only the tenant asked. *New; code.*
6. **The script deletes j and late before W3**, so that "the four other workloads" are w1 to w4. *New; code.*

### Sentences for the documents pass

- **ADR 0030**: "A what-if can also take a hypothesis about a volume: the node it is fixed on reports it missing when told it exists. It is laid over the end, readiness and volume report of each execution the node runs with the volume now. The answer states, as a fact of the store, whether the node is told the contents exist, and names `volume replace NAME --empty` as the one command that changes it. Under this form controller:diagnoses and controller:outcomes are read in the view before controller:instances's decision, and the answer says so."
- **CONTEXT.md**, the What-if entry: "... if a node were silent or rebooted, or if the node a volume is fixed on reported it missing, ..."
- **design.md** (Volumes, beside the restore under the hold): "`nextgen what-if volume NAME missing --tenant T` says, before the day it matters, that a lost pinned volume stops its workload with R0112 and is not made again empty, and which command makes it empty."

### Invariants the step proves

- Asking about a volume writes nothing, registers nothing and moves no damping bucket (3.3).
- The prediction for a lost volume equals the decisions controller:instances and controller:diagnoses then make, but the generation, the node's words and the session (3.2).
- A node told that a volume's contents exist does not make it again empty (3.2), and the command the answer names does (3.4).
- The hypothesis touches only the workloads that mount the volume (3.1, 3.5), and never a held one (3.7).
- Nothing of another tenant is shown in a refusal (3.6).

### The feature table

"What-if (W3): `nextgen what-if volume NAME missing --tenant T` says what the controllers would decide at once if the node a pinned volume is fixed on could not find it: the instance's end and backoff and R0112, with the four other workloads unchanged; it states that the node is told the contents exist, and names `volume replace --empty` as the command that changes that; checked against the real thing on a fake node."

### Not verified

- A real node and a real lost volume. The fake node's file was the volume.
- The answer for a workload in a crash loop, or with failures in a row above zero: 3.2 started from zero.
- A volume mounted by two workloads, or by a workload of another tenant.
- A what-if about a volume asked while its node has no session.
- The size of the answer on the standing install.

### Fix round

An independent check found no write caused by asking, and right answers for a running, a held and a done workload, a volume the node is told is new and a volume fixed on no node. It asked for five fixes. Same base, `f20e0f5`. Where this section and the text above disagree, this section holds.

1. **The told gate has a check: new step 3.10.** Before, with the gate taken off (`if h.told {` made `if true {` in `WhatIfVolume`), the script still passed 19 of 19. No step asked about a fixed volume with contents new while a workload that mounts it was placed. Step 3.10 does. Node a is stopped (from 3.9), so `volume replace db --empty` is accepted, and pg stays placed on a. The answer then says `nothing would change: node a is told that volume wi/db's contents are new ...`. pg `stays ... placed on node a, generation 6`, with no backoff and no diagnosis, and the facts say `contents new`. Node a then comes back. It keeps db's file as it was (a line written into the file before the replace is still there), the contents are recorded as existing again, and pg reads ready. With the gate taken off, 1.1 to 3.9 passed and 3.10 failed. That answer laid a failure over pg with contents new: `backoff ... generation 5, failures 1 (was 0), backoff 500 ms, last end volume wi/db missing` and `opens R0112`.
2. **A workload already failing: the instance's line says so; new step 3.11.** The right figures are not computed: they depend on how the running generation ends, and that is the workload's to decide. Instead, each instance the volume form lays an end over gets a `when:` line under it. The line says that the figures are for an end of the generation it runs now, and that the volume's end comes at a later start. With failures in a row above zero it begins "these figures may be one generation behind". It gives the figures two ways, by controller:instances' own rule (the base backoff, doubled for each failure after the first, capped): after a revision, which resets the failures in a row, and after the running generation fails first, as in a crash loop. The check's case is 3.11. `fake exit` makes the workload cr fail twice. The answer at generation 3 with failures 2 names failures 3 on its line, and its when line names generation 4, failures 4 and a backoff of 4,000 ms after a failure first. cv's file is then removed and generation 3 made to fail. The real decisions are `execution 3 ended (exit 1 after ready 0.482 s); failures 3, backoff 2 s`, a restart as generation 4, then `execution 4 ended (a pinned volume is missing: ...); failures 4, backoff 4 s [update instance cr/0 backoff generation 4 node a failures 4 backoff_ms 4000]`. 3.1 now checks pg's when line with failures 0, and 3.2 checks that the real end came at a later generation than the one 3.1's figures were for.
3. **The command is named as not a suggestion.** The answer no longer prints the command alone on a line. The told fact now ends at "No controller changes that". The command is in the next line, which begins `not a suggestion:`. It says that running it tells the node the contents are new, that a node that still holds the volume keeps it and mounts it as it is, and that only a node that cannot find it, or finds a blank device, makes it empty. What a node does is read from the agent's code (`agent/volumes.go`, `volume.LVM.Ensure`, `volume.MountOwned`) and the fake node's (`fakenode.SyncVolumes`); 3.10 shows the fake node keep the file. The reason given when the node is told the contents are new no longer says that the node makes the volume empty. The `volume replace` decision's own words (`its data on a is lost`) are not changed.
4. **A name asked is printed escaped: new step 3.8.** A name or tenant as asked is printed as it is when every character is printable and none is a space, a quote or a backslash. Otherwise it is printed in Go's quotes, with each such character escaped: an escape character as `\x1b`, U+202E as a backslash, `u` and `202e`. This covers the command's three refusals that echo what was asked. In an answer the names are the store's, which the rule for names keeps to lower-case letters, digits and hyphens. The same function is applied to the volume's name in the answer and in the command it names, and changes nothing there. Other commands' refusals were not looked at.
5. **No session, at the top: new step 3.9.** When the volume's node has no session, the line after the hypothesis says so: "node a has no session now: it reports nothing while it is away, so none of this happens until it joins again. ...". Whether the node has a session is read from the registry's memory (the placeable nodes, through the what-if's reading). That reads no store, so no read is nested inside the view. The command's line then says that the API would accept it now.

The JSON answer gains `no_session`, `told.session`, `told.note` and `instances[].when`. No seed, release, node protocol, declaration or diagnosis code changed; the pins are as above.

**Files in this round:** `internal/controllers/whatif.go` (the when line, the backoff rule, the note, the session, the escaped names, two limits reworded; now 1,403 lines), `internal/cli/whatif.go` (the no-session line, the when line, the note in place of the command's line), `scripts/what-if.sh` (3.1's checks of the note and the when line, 3.2's generation check, 3.4 reads the command from the note, and 3.8 to 3.11). The whole slice against `f20e0f5`: `whatif.go` +484 −54, `cli/whatif.go` +133 −17, `api/whatif.go` +34 −10, `runtime.go` +1 −1, `scripts/what-if.sh` +362 −4.

**Results**, one run each, on the laptop, loopback only:

- `scripts/what-if.sh`, NEXTGEN set to this tree's binary: 23 of 23. The first run stopped at 3.8 on a mistake of the script: a check meant to hold the text of the escape had been written with the character itself.
- The same script against the gate taken off: 1.1 to 3.9 passed, then `FAIL in step "3.10 After volume replace --empty and before node a reports the volume made, nothing would change": what-if volume, told new lacks "nothing would change: node a is told that volume wi/db's contents are new ..."`.
- `scripts/controllers.sh`, NEXTGEN set to this tree's binary: 47 PASS lines, then `PASS`.
- `scripts/precheck.sh scripts/what-if.sh`, NEXTGEN unset, on the final tree: build, vet, imports, stage1, stage1 with a linked temporary folder, then what-if; `PRECHECK PASS (logs removed)`.
- `go test ./internal/controllers/...`: ok. `go vet ./cmd/... ./internal/...`: ok. `gofmt -l cmd internal`: nothing. `debug seed --check` and `debug protocol --check` print the pins above; release 8.
- Not run again in this round: `scripts/hold.sh` and the conformance suite.

**New PASS lines:**

- `PASS 3.8 a volume name or tenant with a control or direction character is refused with the name quoted and the character escaped, and no such character reaches the terminal`
- `PASS 3.9 when the volume's node has no session, the answer says so at its top, before what it predicts for when the node is back`
- `PASS 3.10 after volume replace --empty, while pg is placed and before node a reports the volume made, the answer says nothing would change because node a is told the contents are new, and names no backoff and no diagnosis`
- `PASS 3.11 for a workload that has failed twice in a row, the answer says at the instance's line that its figures may be one generation behind, and the figures it gives after a failure first are the ones controller:instances then decides`
- 3.1's line now reads `PASS 3.1 what-if volume db missing: pg's instance would end with the volume named, failures 1, a backoff, at a later start, as its when line says; R0112 would open naming db and a; the four other workloads are unchanged; the one command is named as not a suggestion, with what it tells the node`.

The script's order is now 1.1 to 1.7, 1.9 to 1.12, 3.1, 3.3, 3.2, 3.4 to 3.11, then 1.8: `what-if.sh: 23 of 23 passed`.

**Listed, not fixed:**

- The cost: about 1.5 s and, by the check's inference from the collector's log, about 1 GB allocated per ask at 500 workloads. The limit still says the volume form was not measured.
- Workloads of other tenants are listed under `unchanged` and `outcomes` in a volume's answer. Only a root token may ask.
- A volume on a draining node, and an instance placed and not yet started: neither was run.
- The when line names two ways only. A node restart keeps the failures in a row, and a workload ready for the reset time has them reset, so a third way can give other figures.
- 3.9 checks the top line with node a stopped. The answer was not compared with the real thing after node a came back with db's file gone.
- The real agent was not run. Its keeping of a volume it still holds is read from the code.
