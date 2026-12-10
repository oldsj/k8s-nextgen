# Stage 5: authoring in TypeScript

This piece lets the command-line tool take a TypeScript file wherever it takes a changeset as JSON. `plan`, `apply` and `approve` evaluate the file into a changeset and send it. The server checks it as it checks any changeset. Types for an editor are generated from the kinds the running server holds. A mistake is refused with the file, line and column it was written at, and a diagnosis on a running workload prints the line that declared it.

It is stage 5 of the [build plan](../../../docs/build-plan.md), and it tests [ADR 0015](../../../docs/adr/0015-agent-native.md) and [ADR 0016](../../../docs/adr/0016-typescript-as-the-authoring-language.md). It starts from the experiment in `experiments/config-bakeoff-typescript` ([its write-up](../../../docs/research/config-language-bakeoff-typescript.md)), which is read, not imported.

When the piece is done:

- `nextgen plan -f demo.ts --tenant demo` plans what `demo.ts` declares. `apply` and `approve` take the same file.
- `nextgen types --tenant demo --out DIR` writes `kinds.d.ts` from the server's kinds, so an editor flags a wrong field before anything is sent.
- The seven steps of the first demonstration run from TypeScript files, one of them a layer on a base.
- A workload whose process exits on start gets a diagnosis that prints the file and line that declared it.
- A file that loops for ever, or allocates without bound, is stopped at a budget, in a separate process, with a code, the limit and what enforced it.

Left out, as the build plan says: sources in Git and delivery from Git; evaluation inside the control plane; where tenant code runs ([ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)). Also left out here, with reasons under "Limits left short of the design": deleting what a file no longer declares, a type checker inside the tool, a check for plain style, and packages shared between sources ([ADR 0016, Open](../../../docs/adr/0016-typescript-as-the-authoring-language.md#open)).

**No seed change, no new release and no change to the log entry in any slice.** The piece changes nothing in `internal/controllers`, `internal/admission` or `internal/kinds`, where the controller model is being built beside it.

A word on words. In the glossary a source is a Git repository and ref that the cluster evaluates. This piece evaluates a file on a person's machine. It is called a source file here, and nothing in the store names it except the source position on the rows it wrote.

## What exists today, checked

Checked on the laptop (Apple silicon, macOS, Go 1.26.5) on 9 December 2026, against the tree at commit `d7331b4`.

**The experiment still runs.** Built today, `tsconf` gave the same results as its write-up on its own files:

- the plain production layer evaluates to JSON;
- `imge` is refused at `1-misspelled-field.ts:19:28`, with "did you mean";
- an endless loop stops at 2.00 s, naming its line;
- unbounded recursion stops in 0.01 s at call depth 2,000;
- a doubling array stops at the 256 MiB heap limit after 0.82 s, with the process at 454 MiB resident;
- ten million workloads stop at the same limit after 1.16 s, at 295 MiB resident;
- 2 GiB inside one built-in call cannot be interrupted, and the watchdog ends the process;
- `import "node:fs"` and `Date.now()` are refused.

**What the experiment does not have.** It reads a fixed file of two flat kinds. It validates in its own Go code. It has no server, no tenants, no records inside lists, no quantities with units as this prototype writes them, and its references carry a key. None of its Go is carried as is. Its engine set-up (`engine.go`), its prelude (`gen.go`) and its inputs under `mistakes/` and `hostile/` are the starting text.

**What the prototype already has.**

- **A changeset's position is already stored.** `apply -f FILE` marks each change with the file as typed and the line it starts on (`readSourced` in `internal/cli/write.go`). Admission copies it to the row (`entry.Source`, `path` and `line`). The store keeps it in the `source` column of the kind's table and of its history table, so it is kept per revision. `get --field source` prints it, and `stage1.sh` step 2 fixes it (`two-workloads.json:6`). It is not in the canonical diff, and a change of position alone writes nothing.
- **A client can read every kind in full.** `GET /v1/objects?tenant=T&kind=kind` returns each kind object with its fields: name, type, required, default, effect, and a record's sub-fields. That is enough to generate types. A token scoped below the root cannot read the root's kind objects, though, so it cannot read the seed kinds this way (decision 4).
- **A refusal is data.** A plan returns `kinds.Rejection` values with a code, the object's name, a field path and a message. A refused apply returns the same in `api.StatusError.Rejections`. A rejection names the object by name only, not by kind.
- **A plan's canonical diff is stable.** Two plans of one file against one store print the same `diff sha256:…` line. So "this TypeScript file and that JSON file mean the same changeset" can be checked by comparing one line.
- **A reference is a name on the wire.** `"calls": ["api"]` is what the server takes. The store resolves it, keeps the target's identity, and refuses a delete of the target (P0301). An unresolved `calls` waits; it is not refused.
- **Kind names do not shadow.** A tenant's kind may not take a name a kind above or below it uses (P0207), so the kinds a tenant sees are a plain union up the tenant tree.
- **A view prints a diagnosis** as `error[R0102] crash exits on start: …` with its facts, and `explain` prints it under `diagnosis:`. Neither prints a position today.
- **Evaluation limits under a cgroup have a precedent.** The agent makes cgroups under `/sys/fs/cgroup/nextgen/` on the test VM, as root, and removes any it does not know as an orphan (`internal/agent/sandbox/cgroup.go`, `internal/agent/agent/adopt.go`).

**The two libraries, measured in a scratch copy of the prototype** with one call to each linked in:

| Build | Before | After | Added |
|---|---|---|---|
| macOS arm64, default | 28.3 MiB (29,632,210 bytes) | 42.3 MiB (44,324,178) | 14.0 MiB |
| macOS arm64, stripped (`-ldflags="-s -w"`) | 19.5 MiB (20,470,098) | 29.9 MiB (31,303,938) | 10.3 MiB |
| Linux arm64, default | not built | 41.9 MiB (43,904,861) | |
| Linux amd64, default | not built | 45.2 MiB (47,361,922) | |

Both cross-compile with no C toolchain, and `go vet` passes. The experiment measured 18 MiB for the pair on a small program; less is added here because the prototype already links part of what they need.

**The proposed type surface was checked with a real type checker.** A hand-written `kinds.d.ts` in the shape of "The TypeScript surface" below, the example `demo.ts` and its layer, were checked with the native TypeScript 7.0.2 compiler. The two files pass. `imge` gets `TS2561 … Did you mean to write 'image'?` at its own line and column. A volume's handle in `calls`, a bare name in `calls`, `"1GB"` for a memory size and a handle that was never declared each get an error at their own token. No editor was run.

## The TypeScript surface

This is what carries over if the engine changes. A rewrite may strip types with another tool and run the result in another sandbox. These three things should read the same after it: what a source file may call, what the generated types say, and what a refusal looks like. None of them names goja or esbuild.

### What a source file may call

Everything is global. A source file imports nothing to use it.

| Call | What it does |
|---|---|
| `workload(name, fields)`, and one such function for each declared kind the tenant sees | Declares the object and returns its handle. The function is the kind's name in camel case: `workload`, `route`, `tenant`, `kind`, `identityProvider`. Declaring one kind and name twice is refused. |
| `declare(kind, name, fields)` | The same, for a kind whose name cannot be a function's name: a reserved word, or a name one of the calls in this table has. |
| a handle | The value a declaring call returns. It can stand wherever a reference to its kind is expected. `handle.name` is its name. `handle.fields` is what the file has written for it so far, frozen. It holds no defaults: the server fills those, and the plan shows each one. |
| `ref(kind, name)` | A reference by name to an object this file does not declare. The server decides what an unresolved one means. |
| `override(handle, fields)` | Replaces whole fields of an object already declared. This is how a layer changes a base without editing it. A list or a map is replaced whole, as the store replaces it. A mistake in a field an override wrote is shown at the override, with the declaring call below it (slice 2). |
| `objects(kind)` | The handles of that kind declared so far, in order. |

The rules a source file runs under:

- **It evaluates to puts, in the order declared.** One put for each object, holding what was written after every override. It deletes nothing.
- **It is sealed.** No clock, no randomness, no environment, no network, no timers, no code built from a string. It may import only `.ts` and `.json` files by relative path inside the entry file's folder.
- **It gives the same changeset every time.** Nothing it can read changes between two runs.
- **A value is copied when it is declared.** Changing a shared object afterwards changes nothing already declared.
- **The tool judges three things and no more:** whether the file evaluates, whether an object is declared twice, and whether a reference is written as a handle or `ref()` of the right kind. Every other check is the server's, on the changeset.

### What the generated types say

`nextgen types` writes one file, `kinds.d.ts`, from the kinds a tenant sees. Its first lines name the tenant and a hash of those kinds, and nothing that changes when the kinds do not. An excerpt, for the seed's workload:

```ts
// Generated by `nextgen types --tenant root/demo`. Do not edit: run it again.
// kinds sha256:…

/** A byte count: whole bytes, or digits and a unit, such as "256Mi" or "1G". */
type Bytes = number | `${number}${"k" | "M" | "G" | "T" | "Ki" | "Mi" | "Gi" | "Ti"}`;
/** A duration: whole milliseconds, or digits and a unit, such as "10s" or "500ms". */
type Duration = number | `${number}${"ms" | "s" | "m" | "h"}`;

type KindName = "gateway" | "route" | "secret" | "tenant" | "volume" | "workload" /* and the rest */;

/** A reference to an object of kind K: a handle, or ref(kind, name). */
interface Ref<K extends KindName> {
  readonly ref: { readonly kind: K; readonly name: string };
}

/** The fields of a workload, as a source file writes them. */
interface WorkloadFields {
  /** Required. At most 512 bytes. A change replaces the instance. */
  image: string;
  /** A change replaces the instance. */
  ports?: {
    /** Required. A whole number from 1 to 65535. */
    port: number;
    /** Default "tcp". */
    protocol?: "tcp";
  }[];
  /** References to workloads. Default []. A change applies live. */
  calls?: Ref<"workload">[];
  /** From 32Mi to 64Gi. Default 256Mi. A change restarts the instance. */
  memory?: Bytes;
  /** From 1s to 600s. Default 10s. A change applies live. */
  ready_within?: Duration;
  /** Default {}. A change restarts the instance. */
  env?: { [name: string]: string };
  mounts?: { volume: Ref<"volume">; path: string }[];
  // … every other field of the kind
}

/** A declared workload. It can stand wherever a reference to a workload is expected. */
interface Workload extends Ref<"workload"> {
  readonly name: string;
  readonly fields: Readonly<WorkloadFields>;
}

declare function workload(name: string, fields: WorkloadFields): Workload;
// One signature for every kind (slice 2): a misspelled field is reported against the handle's kind.
declare function override<H extends Handles[keyof Handles]>(
  target: H,
  fields: H extends Ref<infer K extends keyof FieldsOf> ? Partial<FieldsOf[K]> : never,
): void;
declare function objects<K extends keyof Handles>(kind: K): Handles[K][];
declare function ref<K extends KindName>(kind: K, name: string): Ref<K>;
```

How each type of the prototype's type system is written:

| In the kind | In the generated type | Left to the server |
|---|---|---|
| A field's name; required or not | Yes | |
| `string`, with a longest length | `string`; the length in the comment | The length |
| `int`, with a range | `number`; the range in the comment | Whole number, range |
| `bool` | `boolean` | |
| `enum` | A union of its values | |
| `quantity` in bytes or as a duration | `Bytes` or `Duration`: a number, or digits and a known unit | Whole digits, range, a compound duration such as `1m30s` (the type refuses it; the server takes it) |
| `ref` to a kind | `Ref<"kind">` | That the target exists; in which tenant it resolves |
| `list`, `map`, a record in a list | An array, an index signature, an object type with its sub-fields | |
| A default, a change effect | The comment only | Filling the default |
| The kind that describes kinds | Types written into the generator by hand for a field declaration, a type and a migration step, because that kind is checked by compiled code and declares no sub-fields | Everything |

A function is generated for a kind of the declared class only. Every kind is a `KindName`, so `ref("secret", "pgpass")` and `ref("node", "n1")` can be written for objects that only `secret set` or enrolment may write.

### What a refusal looks like

A refusal has a code, the object and field where known, a sentence, a source position, facts, and a fix where the tool or the server knows one. As text:

```
error[P0103] api.imge: the kind workload has no field "imge"
  --> examples/stage5/mistakes/misspelled-field.ts:2:28   export const api = workload("api", {
```

```
error[T0104] api: workload api is declared twice
  --> examples/stage5/mistakes/declared-twice.ts:5:9   workload("api", {
  first declared at examples/stage5/demo.ts:13:28
  help: keep one declaration, or change the first from a layer with override()
```

- The first line is the server's rejection, unchanged, or the tool's in the same form.
- The `-->` line is the file as typed on the command line, the line, the column, and the text of that line. The file and line are exact. The column points inside the declaring call on that line; which character of the call is the engine's choice.
- For a server's rejection the position is the call that declared the object, because the server sees data, not text. For a mistake the engine finds (a name never declared, a syntax error) it is the token itself.
- `nextgen evaluate -f FILE --tenant T --json` prints the same as data: `code`, `message`, `object`, `field`, `file`, `line`, `column`, `facts`, `help`.
- A position never names generated code. A frame inside the prelude is skipped.

## Order of the slices, and why

1. **Slice 1: a file planned and applied, types, and refusals with positions.** It ends with commands the owner types. It carries the whole surface above, so later slices add no call and change no type.
2. **Slice 2: the whole first demonstration from source files, with a layer.** Mostly example files and script. It finds what the surface lacks while it is cheap to change.
3. **Slice 3: the position in a diagnosis.** Small, and the only slice that changes what `view` and `explain` print for everyone.
4. **Slice 4: budgets, in a separate process.** Last, because it changes how the tool runs an evaluation, not what an evaluation means. Its Linux steps need the test VM.

If a slice stops:

- If slice 1 stops on the engine (a construct it cannot run, a position it cannot map), the piece stops and reports. The fallback is in "Not determined".
- If slice 2 stops on one demonstration step, the others still land, and the step is recorded as narrowed.
- Slice 3 does not depend on slice 2's script, only on slice 1's stored position.
- If slice 4's cgroup steps cannot run on the test VM, the process and the engine's own limits still land, and the cgroup is recorded as not shown.

One release covers the piece, and it is the current one, 3: nothing here changes the seed.

## Decisions for the owner

Each is recommended by the planner and taken for the build unless the owner overturns it.

### 1. Who judges a changeset made from a source file

- **Options:**
  - (a) The server alone. The tool evaluates, sends, and adds a position to each rejection that comes back.
  - (b) The tool validates against the kinds first, as the experiment did, and the server validates again.
- **Recommended:** (a), with the three checks listed under "What a source file may call".
- **Why:** ADR 0016 says the server's validation is the authority. A second validator in the tool is a second set of messages to keep the same, and it would differ the day a kind gains a constraint the tool does not know.
- **Cost:** a mistake costs one request to the server, and the tool cannot check a file with no server to ask. A rejection names an object by name, not kind, so when a file declares two objects of different kinds with one name the tool prints both positions. The server's P0103 has no "did you mean"; the experiment's did. Adding one belongs in `internal/kinds/validate.go`, which this piece does not touch.

### 2. Whether a reference is a typed handle

- **Options:**
  - (a) Handles, as in the experiment: a declaring call returns a handle, a field that holds a reference takes a handle or `ref(kind, name)`, and a bare name is refused.
  - (b) Names only, as on the wire: `calls: ["api"]`.
  - (c) Both: a handle or a bare name.
- **Recommended:** (a).
- **Why, now that the store checks references:**
  - The store checks that a target exists and keeps its identity. It does not treat a misspelled name as a mistake: an unresolved `calls` waits, as stage 1's `worker` waits for `queue`. Only a handle turns `calls: [paymnts]` into a refusal, in the editor and at evaluation, before anything is sent.
  - A handle of the wrong kind is a type error with a readable cause, and the tool refuses it too (T0105). On the wire a reference is only a name, so a volume's handle in `calls` would otherwise be sent as a workload's name.
  - A name is written once. Nothing is kept the same by hand.
  - ADR 0015 asks for strict and explicit over terse. `ref("workload", "queue")` says on the page that the object is declared elsewhere.
- **What changes from the experiment:** a handle is sent as its target's name, and the store resolves it. There is no `.key()`: this type system has no reference to part of an object, and a workload's secret is a record with a `secret` reference and a `field`.
- **Cost:** two ways to write a reference. Two objects that refer to each other need `ref()` one way. The tool, not the server, refuses a bare name, so a JSON changeset and a source file differ there. Overturning to (c) is one branch in the tool and one union in the generated type.

### 3. What a source file evaluates to

- **Options:**
  - (a) Puts only. An object removed from the file stays until someone deletes it.
  - (b) Puts, and a `retire(kind, name)` call for deletes.
  - (c) The whole declared state of the tenant: what the file no longer declares is deleted.
- **Recommended:** (a).
- **Why:** (c) is delivery from Git, where one writer per object makes a source the owner of what it declared. The build plan leaves that out of stage 5. (b) adds a call nobody needs while `nextgen delete` exists.
- **Cost:** a file is not yet the whole truth about a tenant. Deleting stays a command.

### 4. How the tool reads the kinds

- **Options:**
  - (a) A new read route, `GET /v1/kinds?tenant=T`: every kind revision the tenant sees, from one view at one index, for any token that may read the tenant.
  - (b) No server change: the tool lists `kind` objects in the tenant and in each tenant above it, with the route that exists.
- **Recommended:** (a).
- **Why:** with (b) a token scoped below the root cannot read the seed kinds at all, and those are every kind most tenants use. The token scoped to one tenant, for an agent, is on the build plan after the scheduler. ADR 0015 says the server describes its own kinds. (a) is also one read at one index; (b) is a read for each level of the tenant tree, at different indexes.
- **Cost:** about 40 lines in `internal/api` (`server.go`, `client.go`, `wire.go`), read-only and additive. It shows a scoped token the names and shapes of kinds declared above it, which it can already use in a changeset. If the supervisor wants no server change in slice 1, (b) works for the demonstration, which uses an admin token, and the route moves to a later slice.

### 5. Where the generated types live

- **Recommended:** `nextgen types --tenant T --out DIR` writes `DIR/kinds.d.ts`, and `DIR/tsconfig.json` when there is none. Neither is committed: `examples/stage5/.gitignore` names both. `plan` and `apply` of a `.ts` file compare the hash in a `kinds.d.ts` beside the entry file with the kinds they just read, and print one note when they differ: `note: examples/stage5/kinds.d.ts was generated from other kinds; run nextgen types`. It is a note, not a refusal.
- **Why:** the design says the tool writes the declarations, never a person. A committed copy would fail this track's script each time the controller model changes a seed kind.
- **Cost:** the owner runs one command before an editor helps. Types for a kind a tenant just declared need the command run again.

### 6. Codes for the tool's refusals

- **Recommended:** a new family, `T`, for what the tool refuses before a plan. They are declared in the tool, in the same form as a kind's diagnoses (`kinds.DiagnosisDecl`: code, title, typed facts, message, help) and rendered by `diag.Render`. They are not in the seed and not stored, because nothing reached the server.
- **Why not the seed:** a refusal at a person's terminal opens and ends nothing. When the control plane evaluates sources, the same declarations move to the kind that describes a source, and a stopped evaluation becomes a diagnosis on that source's outcome ([research/tenant-code-and-secrets.md](../../../docs/research/tenant-code-and-secrets.md), section 2).
- **Proposed numbers,** for the supervisor to allocate:

| Code | Refusal | Slice |
|---|---|---|
| T0101 | the source file does not parse: a syntax error, a key written twice in one object, a file that cannot be read | 1 |
| T0102 | an import it may not make: not a relative path, outside its folder, not `.ts` or `.json`, a symbolic link that leaves the folder | 1 (the link in 4) |
| T0103 | the source file threw while it ran: a name never declared, the clock, randomness, code from a string, a value that cannot be a field | 1 |
| T0104 | an object declared twice | 1 |
| T0105 | a reference written as a bare name, or with a handle of another kind | 1 |
| T0201 | stopped: it ran longer than its time limit | 1 (the engine's own), 4 |
| T0202 | stopped: it used more than its memory limit | 4 |
| T0203 | stopped: its calls went deeper than the limit | 1 |
| T0204 | stopped: it declared more objects, or more bytes, than a changeset may hold | 4 |
| T0205 | stopped: its files are more, or larger, than the limit | 4 |
| T0206 | the evaluating process ended without a result | 4 |

- **Cost:** one more letter to know. `P` is the server's plan, and a reader can tell from the letter who refused.

### 7. What a source position holds, and where

- **Today:** `path` and `line`, on the row, per revision. Already written by release 3.
- **Options for a `.ts` file:**
  - (a) Use what is there. The path is the entry file as typed, or the entry's folder joined with an import's relative path. The line is the line of the declaring call in the file as written. The column is used by the tool when it prints a refusal and is not stored. The text of the line is read from the file when a diagnosis is printed.
  - (b) Add `col` and `text` to `entry.Source`, so a diagnosis prints the declaring line exactly as applied, on any machine, with no file.
- **Recommended:** (a) for this piece. (b) at the next release, if the owner wants it.
- **Why:** (a) is no seed change, no entry change and no release, so slice 3 does not wait for anything. (b) is not a seed change either, since the seed's hash does not cover the row's position. It is a new field in the log entry, and the entry decoder refuses a field it does not know, so an older binary halts on it. By ADR 0020's rule a new entry field is written only after finalize. So (b) belongs to a release, and it can share the controller piece's release 4.
- **Cost of (a):** the text shown is the file as it is now. The tool prints it only when the file is there and the line still holds the object's name in quotes; otherwise it prints the position alone. A file declared through a helper function gives every object the helper's line. An absolute `-f` path stores an absolute path, as it does for JSON today; the examples and the script use relative paths.

### 8. The budget around one evaluation

This is the build plan's "Decides" item for stage 5.

- **Recommended:** one budget for each evaluation, with a limit for each stage, every stop reported against the same evaluation with its stage, its limit, the measured value and what enforced it. The evaluation runs in a child process that the tool starts from its own binary. On Linux with a cgroup it may write, the child starts inside a cgroup of its own.

| Stage | Limit, by default | Enforced by | Code |
|---|---|---|---|
| Read the files and strip the types | 1,000 files; 1 MiB a file; 16 MiB in all; `.ts` and `.json` only; no symbolic link out of the folder | The child, counting as it reads | T0205, T0102 |
| Run | 2 s; call depth 2,000; 256 MiB of heap growth | The engine: its interrupt, its depth limit, and a watchdog on the heap. These name the line that was running | T0201, T0203, T0202 |
| The child as a whole | 10 s on the clock; 512 MiB; 256 tasks | On Linux with a cgroup: `memory.max`, `memory.swap.max` 0, `memory.oom.group`, `pids.max`, and `cgroup.kill` at the deadline. Elsewhere: the tool kills the child at the deadline, and the child ends itself at 512 MiB of heap | T0201, T0202, T0206 |
| The result | 1,000 objects; 8 MiB; 64 KiB of text on the error stream | The tool, reading the child's pipes, then a kill | T0204 |
| Validate and plan | Unchanged: 1,000 changes (P0602), 8 MiB an entry (P0603), the read budget | The server | as today |

- **Why these numbers:** a changeset holds at most 1,000 changes and one entry at most 8 MiB, so the result limits are the server's own, met earlier and with a position. The experiment's 1,000 workloads peaked at 44 to 46 MiB for the whole process, so 256 MiB of heap is about five times the largest file that can be applied, and 512 MiB ten times. The research note warns against a limit near a real size; these are not near.
- **Why a child:** the engine cannot be stopped inside a built-in call, has no memory limit, and has open defects that end the process that hosts it. A child turns each of those into a refusal.
- **Why a cgroup:** only the operating system bounds a process's memory. The cgroup's `oom_kill` count tells a memory kill from a deadline kill, which the exit alone does not.
- **On the laptop the same budget holds in name, with weaker enforcement, and the refusal says so.** `enforced by` reads `the engine`, `the tool's deadline`, `the tool's watchdog (approximate: no cgroup on this machine)` or `the cgroup`. A file that passes on a Mac can stop at the memory limit on Linux, and the refusal says which limit.
- **Cost:** a process for each evaluation. The experiment measured a peak of 20 MiB for a file of two workloads. Time is clock time, so one file can pass on a fast machine and stop on a slow one; the engine has no step count. A cgroup needs root or a delegated subtree; without one the tool says the limit is approximate. Fetch, the queue for many evaluations at once and fairness between tenants are not built: they belong to evaluation inside the control plane.
- **A different parent cgroup from the agent's:** `/sys/fs/cgroup/nextgen-eval/`, never under `/sys/fs/cgroup/nextgen/`, because an agent removes what it does not know there as an orphan.

### 9. Two new Go dependencies

- **`github.com/evanw/esbuild` v0.28.2.** The newest release on 9 December 2026, and the one the experiment ran. Used through `pkg/api`: `api.Build` with `Bundle`, `Write: false`, `Platform: api.PlatformNeutral`, `Format: api.FormatIIFE`, `Target: api.ES2020`, `Sourcemap: api.SourceMapInline`, `TsconfigRaw: "{}"`, and one plugin whose `OnResolve` refuses imports. Checked against its documentation and by building.
- **`github.com/dop251/goja` v0.0.0-20261203221755-2444fb574d84.** The project has no tagged releases. This is the commit the experiment ran and the research note read. A newer commit exists (`59046cd90c27`, 9 December); take it only after slice 4's hostile files give the same results. Used: `Runtime.Interrupt` (which, by its documentation, "does not interrupt native Go functions (which includes all built-ins)"), `SetMaxCallStackSize`, `CaptureCallStack`, `SetTimeSource`, `SetRandSource`, and `parser.WithSourceMapLoader` to refuse maps from files.
- **They bring** `github.com/dlclark/regexp2/v2` v2.11.0, `github.com/go-sourcemap/sourcemap` v2.1.3 and `github.com/google/pprof` (a 2026-10-16 commit) as indirect requirements. `golang.org/x/text` is already required at the same version.
- **Size:** 14.0 MiB more in the binary on macOS arm64, 10.3 MiB stripped, as measured above. Every machine that carries the one binary carries it, nodes included.
- **Import rule, checked by the script:** only `internal/authoring` imports either library. The store, admission, the controllers, the API server and the view do not depend on `internal/authoring`.

### 10. A type checker

- **Recommended:** the tool runs none. `nextgen types` writes what a checker needs. An editor's language service, or a `tsc` the person has, reads it. The script runs a native `tsc` when `TSC` names one and says `SKIP` when it does not.
- **Why:** the checker cannot be linked into a Go binary, and embedding it as WebAssembly is about 52 MiB. The server catches everything the checker catches except one case, a later spread that silently replaces a field, and that case changes only which value is planned, which the plan shows.
- **Cost:** without an editor or `tsc`, a wrong field is found at plan, one request later. The demonstration's "an editor flags a wrong field" is shown by `tsc` in the script and by the owner's own editor, not by the tool.

### 11. Tests

- **Recommended:** one script, `scripts/stage5.sh`, driving the binary from outside. Its inputs are the experiment's `mistakes/` and `hostile/` files, rewritten for the seed's workload kind, under `examples/stage5/`. No Go test.
- **No new case in the store's conformance check,** because the piece adds no invariant to the store. The invariants it does add are listed under each slice, in sentences, for the rewrite.

## Slices

### Slice 1: a file planned and applied, types, and refusals with positions

- **Built:**
  - A new package, `internal/authoring`. It joins the entry file and its imports into one script with the types stripped, runs it sealed, and returns what was declared: kind, name, fields and position for each object, or refusals. It imports `internal/kinds` for its types only, and nothing of the store, admission or the API.
  - The prelude, which defines the calls of "The TypeScript surface". It is given the kinds' names and nothing else about them. It records and judges nothing but a second declaration.
  - The type generator, from `[]kinds.KindRev` to the text of `kinds.d.ts`.
  - The lowering: for each field the kind says holds a reference, a handle or `ref()` becomes the target's name, after the check of decision 2.
  - `plan`, `apply` and `approve` take `-f FILE.ts`. They read the kinds, evaluate, build the changeset, and send it as they send JSON. `apply` and `approve` set each change's position, as `apply` does for JSON today. Each rejection that names a declared object gets its `-->` line.
  - Two new modes, registered from their own file so that `main.go`'s table is not edited: `nextgen types --tenant T --out DIR`, and `nextgen evaluate -f FILE --tenant T [--json]`, which prints the changeset a file evaluates to.
  - The read route of decision 4.
  - The engine's own time limit (2 s) and call depth (2,000), so an endless loop does not hold the owner's terminal. Evaluation is inside the tool's process until slice 4.
  - `scripts/stage5.sh`, with step 1 and a `try` mode for the owner.
- **Left out:** the child process and every hard limit (slice 4); the position in a diagnosis (slice 3); a memory limit of any sort, so until slice 4 a file that allocates without bound can exhaust the tool's memory, though never the server's.
- **Files:**
  - new: `internal/authoring/` (`bundle.go`, `engine.go`, `prelude.go`, `types.go`, `lower.go`, `refusals.go`); `cmd/nextgen/authoring.go`; `scripts/stage5.sh`; `examples/stage5/` (`tenant.ts`, `demo.ts`, `prod.ts`, `.gitignore`, `mistakes/`, `sealed/`)
  - changed, outside `cmd/nextgen` and the new package: `go.mod`, `go.sum`; `internal/cli/write.go` (the three commands branch on `.ts`, and print positions under rejections); `internal/api/server.go`, `internal/api/client.go`, `internal/api/wire.go` (the kinds route)
  - not changed: anything under `internal/controllers`, `internal/admission`, `internal/kinds`, `internal/store`, `internal/entry`, `internal/release`

**The example,** `examples/stage5/demo.ts`. It declares the two workloads of `examples/stage1/two-workloads.json`:

```ts
// The stage 1 demonstration's two workloads: web calls api.
// Plain style: constants, objects and calls.

const busybox = "docker.io/library/busybox:1.37";

// serve returns the command that serves one page on a port.
const serve = (page: string, port: number) => [
  "sh",
  "-c",
  `mkdir -p /www && echo ${page} > /www/index.html && exec httpd -f -p ${port} -h /www`,
];

export const api = workload("api", {
  image: busybox,
  command: serve("api", 8080),
  ports: [{ port: 8080 }],
});

export const web = workload("web", {
  image: busybox,
  command: serve("web", 8081),
  ports: [{ port: 8081 }],
  calls: [api],
  memory: "128Mi",
  env: { LOG_LEVEL: "info" },
});
```

`examples/stage5/tenant.ts` is one line, `export const demo = tenant("demo", { description: "made from examples/stage5/tenant.ts" });`, applied in the root.

**What the owner types,** from a fresh checkout, with Go 1.26 installed. The first build fetches the two libraries from the Go module proxy.

```sh
cd experiments/first-build
scripts/stage5.sh try
```

`try` builds `bin/nextgen`, starts a server on a fresh store in a temporary directory, writes `bin/n` (the binary with that server's directory and a token filled in), prints the commands below, and opens a shell. `exit` stops the server and removes the directory and `bin/n`. Then, in that shell:

```sh
bin/n apply -f examples/stage5/tenant.ts --tenant root
bin/n types --tenant demo --out examples/stage5
bin/n plan -f examples/stage5/demo.ts --tenant demo
bin/n apply -f examples/stage5/demo.ts --tenant demo
bin/n get workload web --tenant demo --field source
bin/n plan -f examples/stage5/mistakes/misspelled-field.ts --tenant demo
bin/n evaluate -f examples/stage5/demo.ts --tenant demo     # optional: the JSON it becomes
code examples/stage5                                         # optional: open mistakes/ and see the editor flag imge
exit
```

**What the owner sees.** Index numbers and identities will differ. The plan's lines are the ones the server prints today for the JSON file.

```
$ bin/n apply -f examples/stage5/tenant.ts --tenant root
committed at index 1.4
changeset 01a2…, 1 outcomes
  insert tenant demo 01a2… rev 1.1

$ bin/n types --tenant demo --out examples/stage5
wrote examples/stage5/kinds.d.ts: 21 kinds as root/demo sees them, read at index 1.4
wrote examples/stage5/tsconfig.json

$ bin/n plan -f examples/stage5/demo.ts --tenant demo
plan for root/demo, read at index 1.4
+ workload api (new)
    derives: instance api/0 (service), placed when a node has a session
    memory 256Mi: about 12Mi of it is the sandbox's own (measured for this release)
    image (field 1) = "docker.io/library/busybox:1.37"
    command (field 2) = ["sh","-c","mkdir -p /www && echo api > /www/index.html && exec httpd -f -p 8080 -h /www"]
    ports (field 3) = [{"port":8080,"protocol":"tcp"}]    (default protocol)
    calls (field 4) = []    (default)
    …
+ workload web (new)
    …
    calls (field 4) = ["api"]
    memory (field 7) = 134217728
    env (field 9) = {"LOG_LEVEL":"info"}
    …
references
  web.calls[0] -> api (new in this changeset)
diff sha256:…

$ bin/n apply -f examples/stage5/demo.ts --tenant demo
committed at index 1.5
changeset 01a2…, 2 outcomes
  insert workload api 01a2… rev 1.1
  insert workload web 01a2… rev 1.1

$ bin/n get workload web --tenant demo --field source
examples/stage5/demo.ts:19

$ bin/n plan -f examples/stage5/mistakes/misspelled-field.ts --tenant demo
plan for root/demo, read at index 1.5
error[P0101] api.image: the field "image" is required
  --> examples/stage5/mistakes/misspelled-field.ts:2:28   export const api = workload("api", {
error[P0103] api.imge: the kind workload has no field "imge"
  --> examples/stage5/mistakes/misspelled-field.ts:2:28   export const api = workload("api", {
$ echo $?
2
```

In an editor that has a TypeScript language service, `mistakes/misspelled-field.ts` shows the checker's own words on `imge` at line 3: `'imge' does not exist in type 'WorkloadFields'. Did you mean to write 'image'?`.

- **Done when (`stage5.sh` step 1),** on a fresh store, with every path relative to `experiments/first-build`:
  1. `apply -f examples/stage5/tenant.ts --tenant root` commits, and `get tenant demo` shows it.
  2. `types --tenant demo --out DIR` writes a `kinds.d.ts` that holds `declare function workload(name: string, fields: WorkloadFields): Workload;`, `image: string;`, `calls?: Ref<"workload">[];` and `memory?: Bytes;`, and no function for a decision kind such as `placement`. Run twice, the two files are the same byte for byte.
  3. `evaluate -f demo.ts` run twice prints the same bytes. `plan` of that JSON, `plan -f demo.ts` and `plan -f examples/stage1/two-workloads.json` print the same `diff sha256:` line.
  4. `plan -f demo.ts` shows both workloads new and `web.calls[0] -> api (new in this changeset)`, with no `error[`.
  5. `apply -f demo.ts` commits. `get workload web --field source` is `examples/stage5/demo.ts:N`, where N is the line `grep -n` finds `workload("web"` on. `web.calls` resolves to `api`'s identity, and `delete workload api` is refused P0301 naming `web`.
  6. **Mistakes.** Each of these exits 2, leaves `status --field last` where it was, and prints a `-->` line with the file, the right line and a column:
     - a misspelled field (the server's P0103 and P0101, at the declaring call);
     - a port of 99999 (P0104, at the declaring call);
     - a handle never declared (T0103, at the name itself);
     - a volume's handle in `calls`, and a bare name in `calls` (T0105);
     - `api` declared again in a file that imports `demo.ts` (T0104, naming both positions);
     - one key twice in an object, and a syntax error (T0101, at the token).

     And one that is not refused: `calls: [ref("workload", "paymnts")]` plans with `(unresolved)` and exits 0, which is the store's answer for a workload it does not have yet.
  7. **Sealed.** Each of these is refused T0103 or T0102, naming its line: `Date.now()`, `new Date()`, `Math.random()`, the environment, `fetch`, a timer, code from a string, `import "node:fs"`, `require`, and a dynamic `import()`. An endless loop is stopped with T0201 within 4 s.
  8. **The type checker,** when `TSC` names a native `tsc`: the folder's `demo.ts` and `prod.ts` have no error; the misspelled field has TS2561 naming `imge`; the volume's handle has TS2322. Without `TSC` the step prints `SKIP 1.8: no type checker (set TSC)`.
  9. **Imports.** `go list -deps` of `internal/store`, `internal/admission`, `internal/controllers`, `internal/api` and `internal/view` names neither library and not `internal/authoring`.
- **Invariants this step proves,** in words that do not depend on the engine:
  - A source file and the JSON changeset for the same objects plan to the same canonical diff.
  - Evaluating one source file twice gives the same changeset, byte for byte.
  - The server judges every value. A changeset from a source file passes the same admission as any other.
  - Every refusal for a source file names a file, a line and a column in what the person wrote, never in generated code.
  - A refused source file writes nothing: the store's last index does not move.
  - The generated types are a function of the kinds the tenant sees, and of nothing else.
  - An apply from a source file stores, on each row, the file and line of the call that declared the object.
  - A reference in a source file is a handle or an explicit `ref()`, of the kind the field refers to. Whether its target exists is the store's answer, not the tool's.
- **What could go wrong:**
  - The source map gives a line in the joined script, not in the `.ts` file, for an imported file. Step 6's layer case catches it.
  - A field value differs from the JSON's by a space or a number's form, and step 3's diff lines differ. That is the step working.
  - The kinds route opens a second read while it holds a view. The scripts' read check (`NEXTGEN_READ_CHECK`) fails on it.
  - A kind's name that is not a legal function name, such as one with a hyphen. Camel case covers it; a reserved word falls to `declare()`.
  - `internal/cli/write.go` reads the file before it has a client, and a `.ts` file needs the client first. The order of two calls changes; the JSON path must not.
- **Fallback:** if the kinds route is not wanted yet, decision 4's option (b).

#### What this means for the ADRs (slice 1)

- **`docs/design.md`, status line, and `docs/build-plan.md`, status:** replace "Stage 5 is not started." with "Stage 5 is being built: the command-line tool plans and applies a TypeScript file, generates types from the server's kinds, and refuses a mistake with its file, line and column; evaluation is still inside the tool's own process, with no memory limit."
- **`docs/design.md`, Authoring, "Types are generated from the kinds":** add "First build: `nextgen types` reads every kind the tenant sees in one read and writes `kinds.d.ts`. The tool runs no type checker; an editor or a `tsc` beside it does."
- **`docs/design.md`, Authoring, a new item:** "**A reference is a handle.** The call that declares an object returns a handle, and a field that holds a reference takes a handle, or `ref(kind, name)` for an object the file does not declare. A bare name is refused. The tool sends the target's name, and the store resolves and checks it."
- **`docs/design.md`, Authoring, a new item:** "**A file evaluates to puts.** It deletes nothing. First-build limit: an object taken out of a file stays in the store until someone deletes it. Cost: a file is not the whole truth about a tenant until delivery from Git is built."
- **`docs/design.md`, Build path, "Authoring.":** replace "Not built: stage 5 has not started." with "Built: `plan`, `apply` and `approve` take a `.ts` file. Not built yet: budgets in a separate process, and the source position in a diagnosis."
- **ADR 0015, Consequences, a new item:** "The server describes its kinds in one read: `GET /v1/kinds?tenant=T` returns every kind revision the tenant sees, to any token that may read the tenant. Cost: a token scoped to a tenant sees the names and shapes of kinds declared above it."
- **ADR 0016, Consequences, "The server's validation is the authority.":** add "In the first build the tool refuses three things itself, each with a code and a source position: a file that does not evaluate, an object declared twice, and a reference written as a bare name or with a handle of another kind. Every other check is the server's, and the tool adds the position of the declaring call to each rejection."
- **ADR 0016, Consequences, "The type checker ships as a separate executable.":** add "The first build ships none. It writes the declarations, and the person's editor or their own `tsc` reads them."
- **ADR 0016, Consequences, a new item:** "The two libraries add 14.0 MiB to the first build's binary on macOS arm64, 10.3 MiB stripped, on every machine that carries it, nodes included."
- **ADR 0017, Consequences, a new item:** "A refusal the command-line tool makes before a plan has a code of its own, T0101 to T0206, declared in the tool in the form a kind declares a diagnosis. It is not stored, because nothing reached the server."
- **`CONTEXT.md`, Source:** add "A TypeScript file the command-line tool evaluates on a person's machine is a source file, not a source."
- **`AGENTS.md`, Layout:** the `experiments/first-build/` line gains stage 5.

### Slice 2: the whole first demonstration, with a layer

This is the build plan's done-when step 1.

- **Built:**
  - `examples/stage5/prod.ts`, a layer on `demo.ts`:

    ```ts
    // A layer on demo.ts: production gives web more memory and a quieter log.
    // The base is not edited.
    import { web } from "./demo";

    override(web, {
      memory: "512Mi",
      env: { ...web.fields.env, LOG_LEVEL: "warn" },
    });
    ```
  - Source files for the other steps: `broken.ts` (five workloads, one for each way to break), `fixed.ts` (a layer on it that gives `api` its `DB_HOST`), `kinds.ts` and `kinds-v2.ts` (a tenant's `team` and `ticket` kinds, then `ticket.size` converted from a string to an int with a migration), `tickets.ts`, `web7.ts` and `web7b.ts`.
  - The generator's hand-written types for the kind that describes kinds, so `kind("ticket", { class: "declared", fields: [...] })` is typed.
  - Whatever the surface turns out to lack. Each addition is listed in the build log and in "The TypeScript surface".
- **Left out:** the second order of demonstration steps 5 and 6. From source files they run in one order, query then kind change. Both orders stay `stage3.sh` step 4's, on JSON, in the gate. The eight diagnoses of `stage2.sh` step 1 beyond the demonstration's five stay there too.
- **Files:** `examples/stage5/` and `scripts/stage5.sh` only, unless the surface needs a change in `internal/authoring`.
- **Done when (`stage5.sh` step 2),** on the store step 1 left, with a fake node at time scale 10:
  1. **A declaration that moves changes nothing.** A copy of `demo.ts` with two comment lines added at the top plans to no change, and `apply` prints `unchanged: nothing to propose`.
  2. **The layer.** `plan -f prod.ts` shows `api` unchanged and `web` updated in `memory` and `env` and in nothing else. After `apply`, `get workload web --field source` still names `demo.ts`.
  3. **Demonstration steps 1 to 3** are step 1's assertions 4 and 5, already run.
  4. **Demonstration step 4, five ways.** `apply -f broken.ts` in a fresh tenant. The view of each workload shows its diagnosis: the image that does not exist (R0101), the process that exits on start (R0102), the declared port that never listens (R0105), running out of memory (R0106), and the dependency that is not ready (R0107), which names its callee. `apply -f fixed.ts` makes `api` ready, and the caller's R0107 ends by itself.
  5. **Demonstration step 5.** `get workload web --tenant demo --at INDEX`, for the index before the layer, shows the earlier memory and the reference to `api`, and names its read point.
  6. **Demonstration step 6.** `apply -f kinds.ts`. `types` run again holds `declare function ticket(`. `apply -f tickets.ts`. `plan -f kinds-v2.ts` lists each ticket with its change and carries the migration, and `apply` commits it. `types` run again holds `size: number;`. `plan -f tickets.ts`, unchanged, is now refused P0102 with the position of the ticket whose size is `"XL"`. A file that changes `route.host` to an int is refused naming its reader, as `stage3.sh` fixes it. With `TSC` set, `tickets.ts` fails the type check at the same line.
  7. **Demonstration step 7.** `approve -f web7.ts`; the server dies before its reply to `apply --approval`; after a restart the retry with the same request ID replays; the controller is lost; `delete workload web`; `apply -f web7b.ts` under the same name; the old node reconnects. `explain --changeset` for the first change names the original object as retired, its name now the new object's, the applied revision, the changeset that superseded it, the controller's decision, what ran, and the missing evidence. These are the lines `stage2.sh` step 7 fixes.
- **Invariants this step proves:**
  - A layer changes a base's objects without editing the base, and the plan of the layer shows exactly the fields it overrides as changes.
  - Moving a declaration in its file changes no object.
  - Each step of the first demonstration gives the same result from source files as from JSON files.
  - The types follow the kinds. A kind a tenant declares has a function after the next `types`, and a migrated field has its new type.
  - An approval of a file's changeset is applied later without the file.
- **What could go wrong:**
  - A kind and an object of it cannot go in one changeset (checked: P0202, "there is no kind"), so `kinds.ts` and `tickets.ts` stay two files and two applies.
  - The kind that describes kinds takes forms the hand-written types refuse. The server is the authority; the types are loosened.
  - The server takes a quoted number for an int field: on a scratch server, `"size": "3"` planned with no rejection and `"size": "XL"` was refused P0102. The generated type says `number`, so the type checker is stricter than the server there. This is a finding for `internal/kinds/validate.go`, which this piece does not touch; step 6 uses `"XL"`.
  - Step 2.1 leaves the old line stored. That is the limit of decision 7, and the step records it.
- **Fallback:** a demonstration step that cannot run from a source file is left on JSON, named in the build log, and the stage's first done-when step is recorded as narrowed.

#### What this means for the ADRs (slice 2)

- **`docs/build-plan.md`, stage 5, done-when step 1:** add "Built: the seven steps run from TypeScript files in `stage5.sh` step 2, one of them a layer that imports its base. Steps 5 and 6 run in one order from files; both orders are stage 3's."
- **`docs/design.md`, Authoring, "Reuse is ordinary code":** add "A layer is a file that imports its base and calls `override` on what it declared. It replaces whole fields, a list or a map included, as the store does."
- **`docs/design.md`, Authoring, "Types are generated from the kinds":** add "A kind a tenant declares has a typed function after the tool is run again, and a migrated field has its new type."
- **ADR 0016, Consequences, "Plain style … is a convention":** add "In the first build's examples a layer is three lines, and a helper function is used once, for a command line that two workloads share."

### Slice 3: the position in a diagnosis

This is the build plan's done-when step 2.

- **Where the position is stored:** on the workload's row, in the `source` system column, per revision, as `path` and `line`. Release 3 already writes it. **This slice makes no seed change and no entry change,** so it needs no release and waits for nothing.
- **Built:**
  - The view of a workload gains `declared`, `path:line`, on its diagnosis. It is read from the revision the diagnosis is about (`target_rev`): the current row when that is the current revision, the history row otherwise. `explain` gains the same on each diagnosis line.
  - `view` and `explain` print it under the diagnosis's first line, as the design sketch draws it:

    ```
      error[R0102] crash exits on start: code 1 after 0.1 s, before it was ever ready
        --> examples/stage5/broken.ts:12   export const crash = workload("crash", {
        failures in a row 3
        next retry in 0.1 s (backoff 2 s)
        help: the process ends before it is ready; its last output says why
    ```
  - The text after the position is read by the tool from the file at that path, cut at 120 bytes. It is printed only when the file is there and that line holds the object's name in quotes. Otherwise the position stands alone.
  - `view --field diagnosis.declared` prints the position alone.
- **Left out:** the column and the stored text (decision 7's option (b)). A position on diagnoses of kinds other than workload, whose views this prototype builds one by one; the stored position is there for all of them.
- **Files,** all outside `cmd/nextgen` and the new package: `internal/view/workload.go`, `internal/view/explain.go` (the field); `internal/cli/nodes.go`, `internal/cli/explain.go` (printing it); a new `internal/cli/position.go` (reading the line).
- **Done when (`stage5.sh` step 3),** with `crash` from `broken.ts` applied and the fake node making it exit on start:
  1. `view workload crash` prints R0102 and, under it, `--> examples/stage5/broken.ts:N` and the text `export const crash = workload("crash", {`, where N is the line `grep -n` finds. `view --field diagnosis.declared` prints `examples/stage5/broken.ts:N`.
  2. Run from another directory, the same command prints the position with no text, and exits 0. The position came from the store.
  3. With two lines added at the top of a copy of the file at that path, the text is not printed, because line N no longer names `crash`.
  4. After a layer overrides one of `crash`'s fields and is applied, the position is still the declaring call in `broken.ts`, not the layer.
  5. `explain workload crash` prints the same `-->` line under its `diagnosis:` line, and `explain --json` holds `declared`.
  6. A workload applied from a JSON file shows its `--> FILE.json:LINE` the same way.
- **Invariants this step proves:**
  - A diagnosis on a workload shows the source position of the revision it is about, read from the store, with no file needed.
  - The position is the call that declared the object, whatever layer changed it later.
  - Text the tool cannot tie to the stored position is not shown.
- **What could go wrong:**
  - A gate script reads the line after a diagnosis's first line and now finds the position. The implementer greps `scripts/` and `verify/` for patterns that span the diagnosis's lines before changing the output, and stage 4 and the home scripts are run by the supervisor.
  - A diagnosis about an older revision reads the current row's position. Step 4 would show it if the layer's apply moved the position; it does not, so the implementer checks the history read by hand once.
- **Can it share release 4?** It does not need to. If the owner takes decision 7's option (b), the two new fields ride with the controller piece's release 4, and this slice's text then comes from the store. Nothing else changes.

#### What this means for the ADRs (slice 3)

- **`docs/design.md`, Outcomes and diagnoses, after the example:** add "First build: `view` and `explain` print the file and line kept on the revision the diagnosis is about. The line's text is read from the file on the reader's machine, and shown only when the file is there and the line still names the object; it is not stored. Cost: an edit that moves a declaration without changing the object leaves the old line stored, because a change of position alone writes nothing."
- **`docs/design.md`, Build path, "Authoring.":** "so diagnoses can point at source lines" stands. Add "A workload's diagnosis prints the file and line that declared it."
- **ADR 0017, Consequences, a new item:** "A diagnosis holds no source position of its own. The view reads it from the revision of the object the diagnosis is about."
- **`CONTEXT.md`, Source position:** no change. "Kept on its revision" is what the store does.
- **`docs/build-plan.md`, stage 5, done-when step 2:** add "Built in `stage5.sh` step 3, on the fake node."

### Slice 4: budgets, in a separate process

This is the build plan's done-when step 3, and its "Decides" item (decision 8).

- **Built:**
  - `nextgen evaluate --child`, the same binary in a mode that reads one request on its standard input (the entry file, its folder, the kinds' names, the limits), evaluates, and writes one result on its standard output: what was declared, or refusals.
  - The tool starts that child for every evaluation, with an empty environment, so it holds no token. It reads the result up to the limit, kills the child at the deadline, and turns each way the child can end into a refusal with a code, the stage, the limit, the measured value and what enforced it.
  - Inside the child: the limits of decision 8's first two rows, and a watchdog that ends the child at the hard memory limit where no cgroup does.
  - On Linux, when `/sys/fs/cgroup/nextgen-eval` can be made or written: a cgroup for each evaluation, with the limits of decision 8's third row, the child started inside it (`SysProcAttr.UseCgroupFD` and `CgroupFD`), `oom_kill` and `memory.peak` read after it ends, and the cgroup removed.
  - Two flags on `plan`, `apply`, `approve` and `evaluate`: `--eval-time` and `--eval-memory`. The script uses small values so each stop takes about a second.
  - A check that no file the evaluation reads is a symbolic link that leaves the folder.
- **Left out:** a network namespace and a read-only view of the folder for the child; CPU time as a limit; a queue, admission by memory and fairness for many evaluations; a cache of results. All belong to evaluation inside the control plane.
- **Files:**
  - new: `internal/authoring/child.go`, `budget.go`, `cgroup_linux.go`, `cgroup_other.go`; `examples/stage5/hostile/`
  - changed, outside `cmd/nextgen` and the new package: `internal/cli/write.go` (the two flags)
- **Done when (`stage5.sh` step 4, on any machine).** Each exits 2 within the deadline, prints one refusal with its code, stage, limit and what enforced it, and leaves the store's last index where it was:
  1. An endless loop: T0201, naming the loop's line.
  2. Unbounded recursion: T0203.
  3. An array that doubles for ever: T0202.
  4. 2 GiB inside one built-in call: T0202, enforced by the child's watchdog or the cgroup. The tool itself lives and reports.
  5. A regular expression that never finishes, which the engine cannot interrupt: T0201, enforced by the tool's deadline.
  6. Ten million objects: T0202 or T0204.
  7. 1,001 objects: T0204, naming the limit of 1,000.
  8. A 2 MiB `.json` import: T0205. An import through a symbolic link that leaves the folder: T0102.
  9. After all of them, no `nextgen evaluate` process is left, and `plan -f demo.ts` still works.
- **Done when (`stage5.sh` step 4L, on Linux as root with cgroup v2; on the laptop the script builds for the test VM and runs the step inside it, as `stage4.sh` does, or prints `SKIP 4L` with the reason):**
  1. The 2 GiB call is refused T0202 with `enforced by the cgroup`, `oom_kill 1`, and a peak no higher than the limit.
  2. The regular expression is refused T0201 with `enforced by the cgroup's kill at the deadline`.
  3. While the endless loop runs, the child's `/proc/PID/environ` holds no token, and the child is in a cgroup under `nextgen-eval`.
  4. Afterwards `/sys/fs/cgroup/nextgen-eval/` holds no child cgroup, and nothing under `/sys/fs/cgroup/nextgen/` was touched.
- **Invariants this step proves:**
  - No source file, whatever it does, keeps the tool past its deadline. With a cgroup, none makes the machine hold more than its memory limit; without one the limit is approximate, and the refusal says so.
  - A stopped evaluation is a refusal with a code, the stage, the limit, the measured value and what enforced it. Its partial result is never sent.
  - The process that evaluates holds no token and is told only the file, its folder and the kinds' names.
  - The tool's own process survives every stop.
  - After a stop nothing is left behind: no process and no cgroup.
- **What could go wrong:**
  - The test VM has no lock. Step 4L is not run while stage 4 runs, and the implementer asks the supervisor before a run there. It makes only `/sys/fs/cgroup/nextgen-eval` and its own directory under `/var/tmp`.
  - `pids.max` counts threads, and a Go process starts many. 256 is a guess to be checked on the VM.
  - The cgroup's root lacks the memory controller in its subtree. The tool then says the limit is approximate and does not fail.
  - The 2 GiB call is lazy in the engine and allocates nothing until it is used. The hostile file uses it.
- **Fallback:** if a cgroup cannot be made on the test VM, the child and its own limits land, step 4L is recorded as not shown, and the build plan's "Decides" keeps the recommendation with "not shown under a cgroup".

#### What this means for the ADRs (slice 4)

- **`docs/build-plan.md`, stage 5, Decides:** replace the item with "The budget around one evaluation. Decided as research recommends: one budget for each evaluation with a limit for each stage (read and strip, run, the process as a whole, the result), in a child process, under a cgroup of its own on Linux. The defaults are 2 s and 256 MiB for the run and 10 s and 512 MiB for the process, with the result held to what a changeset may hold. Elsewhere the same limits are enforced by the tool and the engine, approximately, and the refusal says which."
- **`docs/design.md`, Authoring, "Evaluation runs under a budget of time and memory":** add "First build: the command-line tool evaluates in a child process too, with a limit for each stage. On Linux with a cgroup the limits are the kernel's. On a Mac they are the tool's and the engine's, and approximate, so a file that passes there can stop at the memory limit on Linux."
- **`docs/design.md`, Recommended by research, "Evaluation budgets":** change "Recommended, not decided." to "Decided for one evaluation by the command-line tool, and built. Still recommended, not built: fetch, admission by memory, the fair queue per tenant, and a newer commit replacing a queued one, which come with evaluation inside the control plane."
- **ADR 0016, Consequences, "The control plane evaluates a source in a separate process…":** add "The command-line tool does the same for a file on a person's machine: the engine cannot be stopped inside a built-in call, and a child process turns that, and an engine defect that ends its process, into a refusal."
- **ADR 0016, Consequences, a new item:** "Time is clock time, because the engine counts no steps. One file can pass on a fast machine and stop on a slow one."
- **`docs/design.md`, status line, `docs/build-plan.md`, status, and `AGENTS.md`:** stage 5 is built, with what each slice left out.

## Seed changes, pins and codes

- **Seed changes: none.** `debug seed --check` prints the same hash before and after every slice. `release.Version` stays 3. No pin is rewritten. The node protocol is not touched.
- **Log entry changes: none.** Decision 7's option (b) would add two optional fields to a row's position. It is not in this plan. If taken, it is the one thing here that needs a release, and it can share the controller piece's release 4.
- **Codes asked of the supervisor:** T0101, T0102, T0103, T0104, T0105, T0201, T0202, T0203, T0204, T0205, T0206, as decision 6 lists them. Slice 1 needs T0101 to T0105, T0201 and T0203. Slice 4 needs the rest.
- **A new read route,** `GET /v1/kinds`, which is not a seed change.

## Files changed outside `cmd/nextgen` and `internal/authoring`

| File | Slice | Change |
|---|---|---|
| `go.mod`, `go.sum` | 1 | the two libraries and what they bring |
| `internal/cli/write.go` | 1, 4 | `plan`, `apply` and `approve` branch on `.ts`; positions under rejections; two budget flags |
| `internal/api/server.go`, `client.go`, `wire.go` | 1 | the kinds route, its client call and its type |
| `internal/view/workload.go`, `internal/view/explain.go` | 3 | `declared` on a diagnosis |
| `internal/cli/nodes.go`, `internal/cli/explain.go`, new `internal/cli/position.go` | 3 | printing the position and the line |
| `scripts/stage5.sh`, `examples/stage5/` | 1 to 4 | new |

Nothing under `internal/controllers`, `internal/admission`, `internal/kinds`, `internal/store`, `internal/entry`, `internal/release` or `internal/nodeproto`. `cmd/nextgen/main.go` is not edited: the new modes register themselves from `cmd/nextgen/authoring.go`.

## The gate

- Stages 1 to 4 and `typed-refs.sh` must pass after every slice, unchanged. No line of them is edited by this piece, and no check is weakened.
- The implementer runs `stage1.sh`, `stage2.sh`, `stage3.sh`, `typed-refs.sh`, `debug seed --check` and `stage5.sh` in the worktree, with a binary built fresh. The supervisor runs the whole gate on `main` after the merge, stage 4 on the test VM included.
- Slices 1, 2 and 4 change no output the gate reads: a `.json` file takes the path it takes today.
- Slice 3 adds one line to `view` and `explain` wherever a diagnosis is printed. That is the one place a gate script could be affected.
- `go vet ./...` runs in the stage scripts and must stay clean with the two libraries.

## What an independent verifier should attack

About an hour each, by AGENTS.md. Each names the command that shows a defect.

1. **The same changeset.** Write the same objects three ways (plain, with a helper function, with a loop) and as JSON. The four `diff sha256:` lines must match.
2. **The tool judging what is the server's.** Find a value the tool refuses that the server would take, or changes on its way. Numbers past 2^53, `null`, an empty map, a key named `ref`, a field named `fields`.
3. **A handle that lies.** `as any`, a handle from another evaluation's shape built by hand (`{ ref: { kind: "workload", name: "x" } }`), a handle frozen or not. What reaches the server must be a name the field's kind allows, or a refusal.
4. **Replacing what the prelude uses.** A file that replaces `Array.prototype.map`, `Object.assign`, `JSON.stringify` or `Object.freeze` before it declares. The changeset must be what was written or a refusal, never something else.
5. **Positions.** A declaration in an imported file two folders down; a file with tabs; a file with a multi-byte character before the call; a declaration inside a helper. The file and line must be the `.ts` as written.
6. **Leaving the folder.** `../` imports, an absolute import, a symbolic link to a file outside, a `.json` import of a file that is a link, an import of a `.js`, `.css` or `.txt` file.
7. **Two evaluations, one answer.** Run one file on macOS and on Linux, arm64 and amd64, and compare the bytes of `evaluate`.
8. **The budget.** A file that ends just under each limit must pass; one just over must stop. A file that catches the engine's interrupt in `try`/`finally` and carries on. A file that fills the error stream. A child that is stopped (`SIGSTOP`) from outside.
9. **What is left behind.** Kill the tool in the middle of an evaluation. No child and no cgroup may remain.
10. **Stale types.** Change a kind, do not run `types`, and plan. The note must appear, and the server's answer must be the one shown.
11. **A scoped token.** With a token scoped to a tenant: `types`, `plan` and `apply` work, and the kinds route shows nothing a changeset could not already use.
12. **The position in a diagnosis.** A diagnosis about a revision that is no longer current; an object applied from a file, then from JSON, then from a file again; a workload deleted and declared again under the same name.

## Limits left short of the design

- **A file is not the whole truth about a tenant.** It puts; it deletes nothing (decision 3).
- **No type checker in the tool,** and no editor was run by the build. A later spread that silently replaces a field passes without one, and the plan shows the value that won.
- **Plain style is not checked.** The experiment's sketch of a "declarations only" check is not carried.
- **A rejection's position is the declaring call,** not the field's own token, because the server sees data.
- **A rejection names an object by name only.** Two kinds with one name in one file get both positions.
- **A helper function gives every object it declares the helper's line.**
- **The stored position has no column, and the line's text is not stored.** A moved declaration keeps its old line until the object changes.
- **The view prints a position for a workload's diagnosis only.**
- **Limits are hard only under a Linux cgroup.** Time is clock time.
- **The evaluating process is not confined** beyond its cgroup: no network namespace, no restricted view of the disk. The engine has no file or network call to give a file, and the child runs as the person who ran the tool.
- **No packages.** A file imports only files in its own folder (ADR 0016, Open).
- **Determinism across machines was not tested** beyond what attack 7 asks for.
- **Every machine's binary carries the engine,** though only the command-line tool uses it.
- **The tool cannot evaluate with no server to ask,** because the calls come from the kinds.

## Not determined

- **A cold build's time with the two libraries.** The scratch build reused a warm cache.
- **Whether any construct an agent commonly writes fails in the engine.** The experiment found two it refuses: async generators and dynamic `import()`. If slice 1 or 2 meets one in an ordinary file, the fallback is esbuild's lower target, then a report.
- **Whether the newer goja commit changes any result.** Not run.
- **Whether `/sys/fs/cgroup/nextgen-eval` can be made on the test VM with the memory and pids controllers.** The agent's `nextgen` parent works there, so it should; no command was run on the VM for this plan.
- **Which gate scripts read the line after a diagnosis's first line.** `stage2.sh` and `stage4.sh` were read in part, the home scripts not at all.
- **What `view` builds for kinds other than workload,** and so how far slice 3's one line would reach if it were made general.
- **Whether the kinds route's answer for a tenant many levels deep stays inside the read budget.** One read for each level, each small.
- **The editor's behavior.** `tsc` was run on the proposed surface. No editor was.

## Assumed, for the owner to overturn

Each is a choice the documents do not make. The cost is what changes if the owner chooses otherwise.

1. **Handles for references, and a bare name refused** (decision 2). To allow bare names: one branch in the tool and one union in the generated type, and every example still passes. To drop handles: every example file and the generated types change.
2. **A file evaluates to puts and deletes nothing** (decision 3). To add a `retire()` call: one call in the surface. To make a file own what it declared: that is delivery from Git, and needs a stored link from an object to the file that declared it.
3. **The tool does not validate; the server does** (decision 1). To validate in the tool as well: a second set of messages, and a field-exact position becomes possible.
4. **A new read route for the kinds** (decision 4). Without it: no server change in this piece, and a token scoped to a tenant cannot generate types or evaluate.
5. **The generated types are not committed** (decision 5). To commit them: the script must compare them with the server's kinds, and it then fails when another track changes a seed kind.
6. **A new code family, T, declared in the tool** (decision 6). To put them in the seed now: a seed change and a release, for codes nothing stores yet.
7. **The position stored stays file and line; the line's text is read from the file** (decision 7). To store column and text: two optional fields on the log entry's row, at release 4 with the controller piece, and slice 3's text then needs no file.
8. **The budget's numbers** (decision 8): 2 s and 256 MiB for the run, 10 s and 512 MiB for the process, 1,000 files and 16 MiB read. Each is a default behind a flag or a constant; changing one changes no format.
9. **The function for a kind is its name in camel case, global, with no import.** To make a source file import its calls from a named module instead: every file gains one line, and the generated file becomes a module's declaration.
10. **`handle.fields` holds what the file wrote, without defaults.** To include defaults: the tool must fill them as the server does, a second copy of that rule, and a layer could then compute from a default.
11. **`override` replaces whole fields.** To merge maps and lists instead: a rule the store does not have, since it replaces a list or a map whole.
12. **Steps 5 and 6 of the demonstration run in one order from files.** To run both: a second fresh store in `stage5.sh` step 2, about doubling that sub-step.
13. **`scripts/stage5.sh try` opens a shell for the owner** and writes `bin/n` with a token for a server that lives only while that shell does. To drop it: the owner types the server's start, a token and `--dir` on each command, about four more lines.
14. **The tool runs no type checker, and the script's type-check step is skipped without `TSC`** (decision 10). To require one: the gate needs a native `tsc` on every machine that runs it, fetched from outside the Go module system.
15. **The engine ships in the one binary on every machine.** To leave it out of a node's binary: a build tag and a second build.

## Build log: slice 1

**Built.**
- **`internal/authoring`,** six files as planned. `bundle.go` joins the entry file and its imports with esbuild into one script, with an inline source map. Its one plugin resolves each import: a relative path, inside the entry's folder, `.ts` or `.json` (`.ts` is added to a path with no extension), a regular file. Everything else is T0102 at the import. `engine.go` parses the joined script, runs the seal and the prelude, then the script, under the engine's interrupt at 2 s and a call depth of 2,000. `prelude.go` holds the seal and the calls of "The TypeScript surface". `lower.go` turns handles and `ref()` into names, field by field, by the kind's types. `types.go` writes `kinds.d.ts` and `tsconfig.json`. `refusals.go` declares T0101 to T0105, T0201 and T0203 as `kinds.DiagnosisDecl` values and renders them with `diag.Render`.
- **Handles cannot be forged.** The tool keeps a table of the handle objects the prelude made. A value the file builds to look like a handle, `{ref: {kind, name}}`, is not in the table and is a plain record. The tool reads the declared values itself, from the engine's objects, after the run; nothing the file does to `JSON` or to a prototype changes what is read. The check inside `override()` that its target is a declared handle can be fooled (Limits, `pollute`); the file gains nothing by it that it could not write directly.
- **`GET /v1/kinds?tenant=T`,** in a new file, `internal/api/kinds.go`, with its reply type and `Client.Kinds`. It reads one view. It walks from the tenant up to the root and takes the current revision of each live kind object at each level. Any token that may read the tenant may read it.
- **The command line.** `plan`, `apply` and `approve` take `-f FILE.ts`. `types` and `evaluate` are new modes, registered from `cmd/nextgen/authoring.go`. `plan` prints each server rejection with a `-->` line for each declared object of that name; `apply` and `approve` put the same lines in the error they print, and keep its exit code. `apply` and `approve` store the declaring call's file and line on each row. `plan` sends no position, as it sends none for JSON. `plan`, `apply`, `approve` and `evaluate` print decision 5's note when a `kinds.d.ts` beside the entry file was generated from other kinds.
- **`scripts/stage5.sh`,** step 1 in fourteen sub-steps (1.10 to 1.14 after the independent check), each printing PASS, steps 2 to 4 printing "not built", and `try`.
- **`examples/stage5/`:** `tenant.ts`, `demo.ts` and `prod.ts` as in the plan; `declared-twice.ts`; eight files under `mistakes/`; thirteen under `sealed/`; `imports/` (a base and a file that imports it without using its name); `kind-demo-widget.json`.

**Files outside `cmd/nextgen` and `internal/authoring`,** shared with the other track:
- `internal/api/server.go`: one line in `Handler()`, the route.
- `internal/api/kinds.go`: new.
- `internal/cli/write.go`: `Plan`, `Apply` and `Approve` each gain one branch on a `.ts` file, before the JSON is read; the JSON path is unchanged. `newWriteFlags`'s help text for `-f` names `.ts`.
- `internal/cli/authoring.go`: new.
- `go.mod`, `go.sum`: the two libraries and what they bring. `go mod tidy` also added `go.sum` lines for goja's test requirements.

**Departures from the plan.**
- **`declared-twice.ts` is at `examples/stage5/`, not under `mistakes/`.** A source file imports only files in its own folder, so a file in `mistakes/` cannot import `../demo.ts`. It imports `./demo`.
- **The kinds route's code is in a new file,** not in `client.go` and `wire.go`, to keep the shared files to one line while the other track changes them. The printing of positions is in `internal/cli/authoring.go`, not `write.go`, for the same reason.
- **The example files under `mistakes/` and `sealed/` are new,** written for the seed's workload kind, not rewritten from the experiment's.
- **A dynamic `import()` is refused after esbuild, not by it.** esbuild leaves `import(name)` with a computed name in the output and reports it only at its debug level. The engine's parser cannot read `import(`. The tool parses the joined script before it runs it, maps the parse failure's offset through the source map to the person's file, and refuses it T0102 at the `import`. A literal `import("x")` and a literal `require("x")` reach the plugin and are refused T0102 there.
- **The seal does not reach the async generator function's constructor.** The engine cannot parse `async function*` at all, so the seal cannot name it, and a file cannot make one.
- **A rejection's `-->` line comes after its first line, and its other lines follow.** For P0101 that puts the line under `error[...]`, as the plan's example shows.

**Shortcuts.**
- **A rejection is matched to a declared object by name alone,** as decision 1's cost says: two objects of one name and two kinds both get a `-->` line.
- **The line's text in a refusal is read from the file when it prints.** A file changed between the evaluation and the print shows the new text.
- **A T0201 for an endless loop with an empty body names the statement before the loop.** The engine records a position only for an instruction that can throw, and `while (true) {}` has none. The line is in the person's file, and is the line that ran last before the loop.
- **A column is counted by the engine** in the units its source map gives. For a line with characters outside ASCII it may differ from an editor's column. Not tested.
- **`try` writes the token into `bin/n`,** mode 700, for as long as its shell runs. `bin/` is ignored by Git.
- **No unit test,** as decision 11 says. The script is the test.

**What this means for the ADRs.** The plan's list for slice 1 stands, sentence for sentence, with these changes:
- **ADR 0016, Consequences, "The server's validation is the authority.":** "In the first build the tool refuses four things itself, each with a code and a source position: a file that does not parse or run, an import other than a file in its own folder, an object declared twice, and a reference written as a bare name or with a handle of another kind. Every other check is the server's, and the tool adds the position of the declaring call to each rejection."
- **ADR 0016, the size:** the plan's figures (14.0 MiB, 10.3 MiB stripped) were measured by the planner and not again here.
- **ADR 0017:** "T0101 to T0206" stands; slice 1 uses T0101 to T0105, T0201 and T0203.
- **ADR 0022, Consequences, "A token below the root is all of authorization below the root that the first build has.":** replace "it reads that tenant and those below it, through get, list, history and diff" with "it reads that tenant and those below it, through get, list, history and diff, and reads through `GET /v1/kinds` every kind that tenant sees, those declared in the tenants above it included, with the identities of the kind objects, their tenants and revisions and each kind's count of changes", and after "Every other request made with it is refused (A0101)." add "So it can run `nextgen types` and `nextgen evaluate`, and is refused `plan`, `apply` and `approve` of a source file as of a JSON one."

**Invariants step 1 proves,** in words that do not depend on the engine or the bundler:
- A source file and the JSON changeset for the same objects plan to the same canonical diff.
- Evaluating one source file twice gives the same changeset, byte for byte.
- The server judges every value. A changeset from a source file passes the same admission as any other, and a value the server refuses is refused with the server's code.
- Every refusal for a source file names a file, a line and a column in what the person wrote, never in generated code: for a server rejection, the call that declared the object; for a name never declared, the name; for a parse failure, the token.
- A refused source file writes nothing: the store's last index does not move, for a plan or an apply.
- A source file reads nothing of the machine it is evaluated on but the files in its own folder: no clock, randomness, environment, network, timer, host module, or code made from a string, each refused at its line; no file through a link that leads out of the folder, and no file read whole as text or bytes through an import attribute, each refused T0102; and no file a source-map comment names, since the tool follows no source map but the one it makes. Not yet covered: a built-in call the engine cannot interrupt, which can run and take memory without bound until slice 4 (Limits).
- A loop in the source file's own code that does not end is stopped at the time limit, with a refusal. A built-in call that does not end is not stopped by the tool until slice 4, but Ctrl-C or SIGTERM ends the process at once, before anything is sent.
- Every file a source file imports runs, whether or not its names are used.
- An error in a source file is never lost: a source file waits for nothing (await is refused), and a promise rejected with no handler at the end of the run is refused as a throw is.
- The generated types parse for every kind name the server accepts.
- The generated types are a function of the kinds the tenant sees, and of nothing else: two runs write the same bytes.
- An apply from a source file stores, on each row, the file and line of the call that declared the object.
- A reference in a source file is a handle or an explicit `ref()`, of the kind the field refers to. Whether its target exists is the store's answer, not the tool's.
- The store, admission, the controllers, the API server and the view do not depend on the authoring code or its libraries.

**Runs, on the laptop (macOS arm64, Go 1.26.5).** `TSC=<a native tsc> scripts/stage5.sh` passed: 1.1 to 1.9 each PASS, and steps 2 to 4 print "not built". Then, one at a time, `scripts/stage1.sh`, `stage2.sh`, `stage3.sh`, and `typed-refs.sh` with `NEXTGEN_R2` set, all passed. `go build ./...` and `go vet ./...` pass, and `debug seed --check` prints the same pin, `sha256:6d3591c4…8ea0`. `scripts/stage5.sh try` was run from a copy of the tree without `.git` and `bin/`, with the owner's commands piped into its shell. Each printed what the plan shows, the misspelled field included, and `exit` stopped the server and removed its directory and `bin/n`. By hand: a `kinds.d.ts` with another hash printed decision 5's note; `evaluate --json` printed a refusal as data and exited 2. Not run: `stage4.sh`, and anything on another machine.

## Build log: slice 1, fixes after the independent check

**Fixed,** each with a sub-step of `scripts/stage5.sh` that fails without it:
- **An import whose names are not used runs (1.10).** The bundler keeps every import, as TypeScript's `verbatimModuleSyntax` asks, and the generated `tsconfig.json` sets the same option, so the editor and the tool agree. A type imported by name must now be imported with `import type`; the generated types are global, so a source file has none to import.
- **No error is lost after an `await` (1.11).** `await`, and `for await`, are refused T0101 at the keyword before anything runs. An async function is allowed: without `await` it runs to its end when called. A promise rejected with no handler at the end of the run is refused T0103, at the line its error names. Rule: nothing in a source file can suspend, so nothing is left pending at the end but a promise that never settles, whose callbacks never run, as a function never called does not.
- **A source file's own source-map comment is never followed (1.12).** A `//#` or `/*#` comment naming a source map at the start of a line is made a plain comment (`// `, one byte for one, so no position moves). One anywhere else is refused T0101: it could be inside a string, which the tool does not change. Positions come only from the map the tool makes, and the stored position is the declaring call's.
- **Links and import attributes (1.13).** Each imported path is resolved through its links, and one whose real path is outside the entry file's real folder is refused T0102. An import attribute other than `{ type: "json" }` on a `.json` file is refused T0102. Every file is read by the tool's own loader, as TypeScript or JSON, never as text or bytes.
- **Ctrl-C and SIGTERM end an evaluation at once.** From the moment the kinds are read until the run ends, either signal ends the process with 130 or 143 and "stopped by SIGINT while the source file ran; nothing was sent". Checked by hand on a regular expression that outlives the time limit: it ended within half a second of each signal.
- **Types for any kind name the server accepts (1.14).** A plain name (a letter, then letters and digits, in words joined by `_`) is a type in Pascal case, as before. Any other, such as `demo-widget` or `9lives`, and a plain name whose Pascal case is taken (such as `map`), is `Kind_` and the name with each `-` as `$`: `Kind_demo$widget`, `Kind_9lives`. No two kinds share a type name. Such a kind has no function of its own: a source file writes `declare("demo-widget", name, fields)`, which the types check as for any kind.

**Limits, not fixed, with the verifier's case names.**
- **Built-in calls the engine cannot interrupt** run past the time limit and take memory without bound until slice 4's child process and its budget: a regular expression that backtracks (`regex-signals`; 194 s at a full core until killed), `new Array(1 << 28).join(...)` (3 GiB), `JSON.stringify` of a structure nested a million deep, and `"x".repeat` or `padEnd` to 1 GiB. A string doubled 31 times costs the engine nothing; the tool itself builds its 2 GiB when the object is declared, outside the engine (`rope`). Slice 4's heap watchdog must count that copy too. Ctrl-C ends each of them.
- **The check inside `override()` can be fooled** by accessors on `Object.prototype` (`pollute`): `override(ref("volume", "nope"), ...)` is taken as an override of a declared object. The changeset holds nothing the file could not write directly.
- **Positions (`override-position`, `throw-null`, `dyn-nonascii`, `escape`, `positions`):** a value written by `override()` is reported at the declaring call, not at the override; `throw null` has no position, and `throw Symbol()` no column; a dynamic `import()` after characters outside ASCII is T0101, not T0102, because the column is in UTF-16 units and the tool cut the line in bytes; a thrown message reaches the terminal as written, escape sequences included; a server rejection's column counts UTF-16 units, the engine's another unit on some lines.
- **Two kinds, one name (`samename`):** each rejection prints the positions of both objects, as decision 1's cost says.
- **Case (`case`):** on a file system that ignores case, `import "./BASE"` finds `base.ts`, and the stored position names `BASE.ts`. A case-sensitive file system refuses the same file.
- **The file does not run as a strict module (`sloppy`),** and **a lone surrogate in a string is replaced** by U+FFFD before it is sent, where the same string in JSON is refused P0107 (`lone-surrogate`).
- **The kinds route (`kinds-route-identities`, design):** a token scoped to a tenant reads, for each kind declared above its tenant, the kind object's identity, its tenant's identity, its revision and its count of changes, which no other route shows it. With such a token `types` and `evaluate` work, and `plan` and `apply` are refused A0101, since the token is read only. ADR 0022's sentence for it is above.
- **A source-map comment inside a template literal** that starts a line is made a plain comment too, changing that string by one byte. Not tested.
- **The types offer `secret()`, `node()`, `grant()` and `actor()`,** which the server refuses from a person (finding 13).

**Runs, on the laptop.** The verifier's `verify/attack/stage5-slice1-attacks.sh`: 17 HELD and 22 BROKEN before, 27 HELD and 12 BROKEN after. Every case named for these fixes holds except `regex-signals`, which fails on its first check, a run alive at 5 s, the missing budget of slice 4; it no longer reports the run alive after SIGINT or SIGTERM. No case that held before broke. `TSC=<a native tsc> scripts/stage5.sh` passed, 1.1 to 1.14. `scripts/stage1.sh` passed. `go build ./...` and `go vet ./...` are clean, and the seed pin is unchanged. `stage2.sh`, `stage3.sh` and `typed-refs.sh` were not run again.

**Found at the merge.** With the folder of a source file reached through a link (a temporary folder on macOS is one), every import was refused T0102 as outside the entry file's folder, and positions for a file given by absolute path printed the real path, not the path typed. The bundler names files by real path and the tool compared them with the path as typed. `bundle` now takes the folder's real path as its root from the start. Shown by `scripts/stage5.sh` step 1.12 and the verifier's `unused-import`, `sourcemap-stored` and `determinism` cases, which fail before the change when `TMPDIR` is a link and pass after it, and pass either way when it is not.

## Build log: slice 2

**Built.**
- **`scripts/stage5.sh` step 2,** in eight sub-steps, each printing PASS. It runs on the store step 1 left. It stops step 1's server and starts it again on the same store and address at time scale 10 with a progress deadline of 8 s, as `stage2.sh` runs. It adds node tokens for `fake-a` and `fake-e`. On a store without step 1 (`STEPS=2`) it first applies `tenant.ts` and `demo.ts`.
  - 2.1: a copy of `demo.ts` with two comment lines added at the top plans every object unchanged, `apply` prints `unchanged: nothing to propose`, and web's stored source stays `demo.ts:19`.
  - 2.2: `plan -f prod.ts` shows api unchanged and web changed in `memory` and `env` and in nothing else; the apply writes web only; web's source still names `demo.ts`. `prod-typo.ts`, the same layer with `memroy`, is refused P0103 at the layer's line, with `declared at demo.ts:19:…` below it, and moves no index.
  - 2.3: points at 1.3 to 1.5.
  - 2.4: `tenants.ts` adds tenants `lab` and `replay`. `broken.ts` in `lab`, with `fake-a` playing each part, gives R0101, R0102, R0105, R0106 and R0107, the last naming `orders`. `fixed.ts` changes only `orders`; `orders` becomes ready, `shop`'s R0107 ends by itself, and `shop`'s revision is unchanged.
  - 2.5: `get workload web --tenant demo --at INDEX`, at the index before the layer, prints `as of index INDEX`, memory 134217728 and `calls[0] -> api`.
  - 2.6: `kind-team.ts`, then `kind-ticket.ts`; `types` holds `declare function ticket(` with `size: string;`; `tickets.ts`; `plan -f kind-ticket-v2.ts` lists the three tickets (`"XL" -> 0`) and the migration; apply; `types` holds `size: number;`; `plan -f tickets.ts` is refused P0102 at `tickets.ts:9`. A file that makes `route.host` an int is refused `P0501 route.host (field 1): read by this release (plan's route checks; the node's gateways)`, naming its readers as `stage3.sh` does, at its line, and moves no index. With `TSC`, `tickets.ts` fails the type check at line 9.
  - 2.7: in `replay`, `approve -f web7.ts`; the server dies before its reply to `apply --approval`, which exits 4; after a restart, web runs on `fake-e`; the controller is killed and `fake-e` stopped; the retry with the same request ID prints `replayed`; `delete workload web`; `apply -f web7b.ts`; `fake-e` resumes. `explain --changeset` prints the lines `stage2.sh` step 7 fixes: retired, the name now the new object's, the applied revision, superseded by, the controller's decision on `fake-e`, the late report counted for nothing (E0105), and the reports that are missing, said once. The first change's outcome is not converged; the decisions on the old object after the node reconnects are only its stop, its tombstone and the delete's outcome. After one more restart, with `fake-e` stopped, `explain` of the replacement's changeset tells its convergence from the outcome's decision and does not call that report missing. These are every check `stage2.sh` step 7 makes on `explain` and `decisions`.
  - 2.8: with `TSC`, every new example file but `tickets.ts` passes the type check, and `prod-typo.ts` fails it at line 6 with TS2561, "Did you mean to write 'memory'?".
- **Example files,** all in `examples/stage5/`: `tenants.ts`, `broken.ts`, `fixed.ts`, `kind-team.ts`, `kind-ticket.ts`, `kind-ticket-v2.ts`, `tickets.ts`, `web7.ts`, `web7b.ts` and `prod-typo.ts`. `prod.ts` is unchanged from slice 1.
- **Types for the kind that describes kinds** (`internal/authoring/types.go`): `TypeDecl`, `FieldDecl`, `SubFieldDecl`, `MigrationStep`, `FactDecl` and `DiagnosisDecl`, written by hand. `KindFields` now has `fields: FieldDecl[]`, `diagnoses?: DiagnosisDecl[]` and `migration?: MigrationStep[]`. These names are reserved, so no kind's type can take them.
- **One `override` signature for every kind.** It was one overload for each kind. With overloads, a misspelled field gave TS2769, "No overload matches this call". With one generic signature it gives TS2561 and names the field meant.
- **A mistake in a field an override wrote is shown at the override.** The tool records, for each field, the position of the last `override()` that wrote it. A refusal by the tool (T0105) or a rejection by the server whose field is one of those prints the override's `-->` line, then `  declared at FILE:LINE:COLUMN`. The position stored on the row stays the declaring call's.
- **`scripts/stage5.sh try`** starts its server at time scale 10 with one fake node, `fake-a`, scripted to break `broken.ts` five ways. It prints four groups of commands to copy: declare, plan and apply; the layer and the read before it; five ways to break and the fix; the kinds, the tickets and the migration. `exit` stops the fake node too.

**The three lows from slice 1's independent check,** each now HELD in the verifier's attack script:
- **`throw-null`.** A `throw` that is the last statement the source map covers left a frame the map does not cover, so the refusal had no position. The tool now takes the nearest mapped point on that line of the joined script, forward and then back.
- **`escape`.** Text from a source file is made printable wherever a `.ts` plan, apply or approve prints it: a refusal's facts, its first line's object and field, each file name in a `-->` or `declared at` line, the line of source text, and each line of a server's rejection. A control character other than a tab is written as `\x1b` or, in the C1 range, `\u009b`; a byte that is not part of a character in UTF-8, such as a lone 0x9b, as `\x9b`. A line longer than 120 bytes is cut before a character, never inside one. A line ends at a carriage return as well as a line feed, as the engine and an editor count lines, so the text printed is the line the position names. Shown by the independent check's `esc-twice`, `esc-server`, `esc-file`, `esc-c1`, `esc-utf8cut` and `cr-line`, each BROKEN before and HELD after.
- **A field a layer wrote is found by its whole name.** The override's position is the longest field name it wrote that the rejection's path is, or starts with before a `.`, `[` or space. A field named `a.b` is found whole, and a rejection with no field is never put at an override. Shown by `ovr-dotted` and `ovr-empty-field`.
- **`override-position`.** As above: a value an override wrote is reported at the override.

**Departures from the plan.**
- **`kinds.ts` and `kinds-v2.ts` are three files: `kind-team.ts`, `kind-ticket.ts` and `kind-ticket-v2.ts`.** Two reasons. A kind cannot refer to a kind declared in the same changeset: `ticket.team` is refused P0202, "refers to the kind team, which tenant root/demo cannot see". So `team` is applied on its own first, and `kind-ticket.ts` imports it. And a source file named `kinds.ts` hides the generated `kinds.d.ts`: TypeScript drops `X.d.ts` when `X.ts` is in the same project, so every call was an error. `kind-ticket-v2.ts` is a layer on `kind-ticket.ts`; it maps the field list and changes one field's type.
- **`broken.ts` declares six workloads, `orders` and `shop` in place of `api` and `web`.** The fifth break needs a callee that is not ready, so it takes two workloads. The fake node's script names workloads by name, in every tenant; `api=needenv:DB_HOST` would break `demo`'s `api` on the same node. `fixed.ts` gives `orders` its `DB_HOST`.
- **`tenants.ts` is new.** Steps 4 and 7 each need a fresh tenant; the file declares `lab` and `replay`.
- **`web7b.ts` is a layer on `web7.ts`** that changes the image, so step 7's replacement is visibly a different revision of the same declaration.
- **The `route.host` file is written by the script into its work folder,** not kept in `examples/stage5/`. It is generated from `get kind route --field …`, with `host` made an int and a `convert` step added. A file written by hand would hold the seed's field list, which another track is changing.
- **Step 1.2 no longer hard-codes 21 kinds.** It compares the names `list kind --tenant root` prints with the names in the generated `KindName`, name by name, and matches the `types` output exactly, its count included. Another track is adding a seed kind.
- **Step 2.8 is new:** the type check of the new example files, and of the layer with a typo.
- **The surface changed in two places,** both in "The TypeScript surface": `override`'s one signature, and the override's position in a refusal.

**Changed lines of existing steps in `scripts/stage5.sh`:**
- Step 1.2: `need "21 kinds as root/demo sees them"` became a check that runs `list kind --tenant root` before `types`; that `types` printed exactly `wrote …/kinds.d.ts: N kinds as root/demo sees them, read at index X` and the `tsconfig.json` line, N being the number of kinds listed; and that the kind names listed and the names in `KindName` are one set. It is stronger than the fixed count: a dropped, added or renamed kind fails it.
- `cleanup` also continues and kills the fake nodes step 2 started, and waits for them. A run stopped by SIGINT or SIGHUP removes its work folder, with the tokens and the secrets key; a failed step still keeps it.
- `try`: the server line gains `--time-scale 10 --progress-deadline 8s`; a node token, a fake node and its stop in `finish` are added; the closing message and the list of commands are longer.
- The loop that printed "not built" runs for 3 and 4, not 2, 3 and 4.

**Shortcuts.**
- **2.3 checks nothing of its own.** Demonstration steps 1 to 3 are 1.3 to 1.5.
- **The kinds of step 6 are declared in `demo`,** beside api and web, not in a tenant of their own.
- **`try` prints the index before the layer as an example** ("say 1.8"); a person reads the real one from demo.ts's apply.

**Found wrong, not fixed.**
- **A column from the engine counts from 0 in places where an editor counts from 1.** A name never declared at `6:15` is the 16th character of its line. A token at the start of a line has column 0, which prints as no column (`throw Symbol()`). Fixing it moves step 1.6's expected positions, so it is left for the column work slice 3 or 4 does.
- **The tool's column for a rejection is the declaring call's opening parenthesis; the type checker's is the field.** `prod-typo.ts` is `6:9` from the tool and `(6,17)` from `tsc`. Decision 1's cost: the server sees data, not tokens.
- **The P0202 for a kind referring to a kind in the same changeset was printed twice.** Not looked into.
- **The server takes `"3"` for an int,** as the plan found. `tsc` flags lines 7, 8 and 9 of `tickets.ts` after the migration; the tool refuses line 9 only.

**Limits.**
- **A fake node plays each failure by the workload's name,** in every tenant on it. Step 4 needs names no other tenant uses.
- **The second order of steps 5 and 6** stays `stage3.sh` step 4's, on JSON, as planned.
- **`stage2.sh` step 1's eight further diagnoses** stay there, as planned.
- **SIGKILL leaves processes and secrets behind.** No trap runs on SIGKILL. Killing `stage5.sh` leaves its server and fake nodes running, with the work folder (`timing-kill`). Killing the shell of `try` leaves its server and fake node running, its folder with `tokens` and `secrets.key`, and `bin/n`, which holds an admin token. While `try` is open, `bin/n` holds that admin token (mode 700).
- **The fake node's token is on its command line,** in `try` and step 2 as in `stage2.sh`, so `ps` shows it.
- **Escapes not covered:** a thrown message is printed whole, however long (`esc-long`); a right-to-left override (U+202E) is a format character, not a control one, and is printed as itself (`esc-bidi`); the JSON path prints a server's rejection as it always has.
- **Not run:** an editor; `stage2.sh`, `stage3.sh`, `stage4.sh` and `typed-refs.sh`; any other machine.

**What this means for the ADRs.** The plan's list for slice 2 stands, with these changes:
- **`docs/build-plan.md`, stage 5, done-when step 1:** "Built: the seven steps run from TypeScript files in `stage5.sh` step 2, one of them a layer that imports its base. Steps 5 and 6 run in one order from files; both orders are stage 3's. A kind that refers to another is applied after it, in a second file, because the store finds a referred kind only among kinds already committed."
- **`docs/design.md`, Authoring, "Reuse is ordinary code":** "A layer is a file that imports its base and calls `override` on what it declared. It replaces whole fields, a list or a map included, as the store does. A mistake in a field the layer wrote is shown at the layer's line, with the base's line below it."
- **`docs/design.md`, Authoring, "Types are generated from the kinds":** stands: "A kind a tenant declares has a typed function after the tool is run again, and a migrated field has its new type."
- **ADR 0016, Consequences, "Plain style … is a convention":** "In the first build's examples a layer is an import and one call, and a helper function is used twice: for a command line that two workloads share, and for the fields six workloads share, each written at its call."

**Invariants step 2 proves,** in words that do not depend on the engine or the bundler:
- A layer changes a base's objects without editing the base, and the plan of the layer shows exactly the fields it overrides as changes.
- A mistake in a field a layer wrote is shown at the layer's line, and the declaration's line is shown with it.
- Moving a declaration in its file changes no object, and leaves the stored position as it was.
- Each step of the first demonstration gives the same result from source files as from JSON files.
- The types follow the kinds. A kind a tenant declares has a function after the next `types`, and a migrated field has its new type.
- An approval of a file's changeset is applied later without the file.
- A refused source file writes nothing, in a layer or after a kind changed under it.

**Runs, on the laptop.** The worktree was made from an older commit, before slice 1; it was fast-forwarded to `main` (`git merge --ff-only`) before any file was written. `TSC=<a native tsc> scripts/stage5.sh` passed, 1.1 to 1.14 and 2.1 to 2.8, once with `TMPDIR` as the shell gives it (a path through a link) and once with its real path. `scripts/stage1.sh` passed. `go build ./...` and `go vet ./...` are clean, `gofmt -l` prints nothing, and `debug seed --check` prints the same pin as before, `sha256:6cb99cbf…1fcd1`. The verifier's attack script: 27 HELD and 12 BROKEN before, 30 HELD and 9 BROKEN after, in both forms of `TMPDIR`; no case that held before broke. `scripts/stage5.sh try` was run with a scripted shell that typed each printed command; each printed what the comment beside it says.

**After the independent check of slice 2.** The fixes above for `escape`, `ovr-dotted` and `ovr-empty-field`, and the stronger checks in 1.2, 2.6 and 2.7, came after it. Its attack script, `verify/attack/stage5-slice2-attacks.sh` with `TSC` set: 23 HELD, 8 BROKEN and 2 NOTE before; 31 HELD, 0 BROKEN and 2 NOTE after, in both forms of `TMPDIR`. The two NOTEs are `esc-long` and `esc-bidi`, listed under Limits. The slice 1 attack script still gives 30 HELD and 9 BROKEN. `TSC=<a native tsc> scripts/stage5.sh` passed 1.1 to 1.14 and 2.1 to 2.8 in both forms; `scripts/stage1.sh` passed; build, vet and `gofmt` are clean; the seed pin is unchanged. A run of `STEPS=1 scripts/stage5.sh` sent SIGINT after 2 s exited 130 and left no folder and no server.

## Build log: slice 3

**Built.**
- **The view gains `declared` on a workload's diagnosis** (`internal/view/workload.go`): the source position as `path:line`, read from the revision the diagnosis is about (`target_rev`). The current row answers when that is the current revision, and the object's history otherwise. A diagnosis holds no position of its own. Empty when no revision up to that one was written with a position: the store keeps the last position on an update written with none (Limits).
- **Explain gains `declared` on each story** (`internal/view/explain.go`): a list beside `diagnosis`, one entry for each diagnosis line in the same order, `""` for one with no position, and left out when every entry is empty. The object's history is read once for a story.
- **The tool prints it** (`internal/cli/position.go`, new). `view` prints `--> PATH:LINE   TEXT` on the line under the diagnosis's first line, indented four spaces, as the design sketch draws it. `explain` prints the same under each `diagnosis:` line, indented six. `view --field diagnosis.declared` prints the position alone, and `--field diagnosis.target_rev` the revision the diagnosis is about.
- **The rule for the text, in one sentence:** the text is shown only when the stored path names a `.ts` file that, once links are resolved, is a regular file inside the directory the command runs in, and the stored line holds a call that declares this object, the kind's function (`workload("crash", …`) or `declare("kind", "crash", …`, with the object's name as the call's name argument; any other file, a JSON changeset included, gets the position alone. The same sentence is the comment at the top of `internal/cli/position.go`.
- **How the rule is applied.** The stored path and line are text the writer chose, and the server checks neither. The path is printed with every control character escaped, a line break included, so it stays on one line, and a path longer than 256 bytes is cut before a character and marked `...`; the line number is printed whole. A line below 1, a path that is absolute or does not end in `.ts`, an empty name or kind: the position alone, and nothing is read. Otherwise the tool resolves every link, refuses a path outside the folder or one that is not a regular file, opens without blocking, checks that what it opened is the file it checked, and reads at most 8 MiB. The declaring call is matched exactly: the kind's function in camel case, as slice 1 names it, or `declare` with the kind's name; not a method (no letter, digit, `_`, `$` or `.` before the call); the name in one kind of quotes, followed by `,` or `)`. `broken.ts`'s helper form, `workload("crash", sleeper({ … }))`, is such a call, so it needs nothing of its own. The text is trimmed, cut at 120 bytes before a character, never inside one, and escaped, by the code that prints a refusal's line (`SourceLine`, `ShownLine` and `PrintableLine`, exported from `internal/authoring/refusals.go`; `lineText` now calls them and behaves as before). Otherwise the position stands alone.
- **`scripts/stage5.sh` step 3,** in eight sub-steps, each printing PASS. It runs in a tenant of its own, `pos`, with a fake node of its own, `fake-p`, that makes `crash` and five more names exit on start.
  - 3.1: `broken.ts` applied; `view workload crash` prints R0102 and, on the line under it, `--> examples/stage5/broken.ts:19` and that line's text. `--field diagnosis.declared` prints `examples/stage5/broken.ts:19`.
  - 3.2: the same command run from another folder prints the position with no text, and exits 0.
  - 3.3: in a folder with a copy of `broken.ts` at the same relative path and one line put in above the call, so that line 19 is `const note = { name: "crash" }; // names "crash", declares nothing`: no text. With the file as applied in the same folder, the text: the line, not the folder, left it out.
  - 3.4: `crash-layer.ts`, a layer on `broken.ts`, changes `crash`'s env. The revision moves, the stored source stays `broken.ts:19`, and the diagnosis about the new revision points at `broken.ts:19`, not at the layer. It proves a layer does not move the position. It does not prove the read by revision: both revisions hold `broken.ts:19`, and the diagnosis about revision 1.2 exists that early only because of the defect under Found wrong.
  - 3.5: `explain workload crash` prints the same `-->` line under each of its diagnoses, one for each revision, and `explain --json` holds `declared`. It proves `explain` prints a position under every diagnosis; for the same reason as 3.4, not the read by revision.
  - 3.6: `crash.json` puts `crash` again. The diagnosis about the new revision prints `--> examples/stage5/crash.json:2` with no text: a JSON file's line is never shown. `explain --changeset` of `broken.ts`'s changeset still points the diagnosis about the first revision at `broken.ts:19`, read from the history while the current row says `crash.json`; `explain workload crash` shows `crash.json` once. It is the one sub-step that proves the read by revision from the history: with the view reading the current row only, it fails (tried by the independent check).
  - 3.7: four workloads, each declared by a `.ts` file on its line 2, whose stored paths are `../../far.ts` (applied two folders down), an absolute path, `link.ts` (applied as a file, then moved outside the folder with a link left in its place, because the tool stores a source file's path with its links resolved), and `pipe.ts` inside its folder. Viewed from the folder each was applied in, only `pipe.ts` shows text. Then each file is made a named pipe with no writer: each view prints the position alone and ends at once. A tool that opened one to read would wait for a writer for ever, and the step fails after 10 s.
  - 3.8: a workload applied from a file named `esc`, an escape sequence that clears the screen, a line feed, then `forged.ts`. The view prints `--> esc\x1b[2J\x0aforged.ts:2` and the line's text, no escape character reaches the output, and no line starts with `forged`. `--field diagnosis.declared` prints the same escaped path.
- **`scripts/stage5.sh try`** prints four more commands: the view of `crash` in `lab`, its `diagnosis.declared`, `explain workload crash`, and the view run from another folder.
- **Example files:** `examples/stage5/crash-layer.ts` and `examples/stage5/crash.json`.

**Three questions the plan did not settle.**
- **A position for an object applied through a layer.** The diagnosis names the declaring call, never the override. Slice 2 stores only the declaring call's file and line on the row; the override's position is kept by the tool for its own refusals and is never sent. A diagnosis is about the object, which is declared once, and the diagnosis does not know which field caused the failure, so the line that declared the object is the one place it can point to without guessing. A person who wants the layer's line reads it from `explain`'s changeset, which names the layer's apply. Shown by 3.4.
- **A stored path is text a person wrote.** Escaped, cut at 256 bytes, and read only under the rule above. Shown by 3.3, 3.6, 3.7 and 3.8.
- **An object applied from JSON.** The task said such an object has no position. In this prototype it has one: `apply -f FILE.json` stores the file as typed and the line each change starts on, and `stage1.sh` step 2 fixes `two-workloads.json:6`. So the view of a workload applied from JSON prints its `-->` line, as the plan's done-when 6 asks, with no text. `stage1.sh`, `stage3.sh` and `typed-refs.sh` never call `view` or `explain`, so their output does not change. The views of a diagnosed workload in `stage2.sh`, `stage4.sh`, `controllers.sh`, `node-link.sh` and the home scripts print one more line, `--> /…/FILE.json:N`, always with no text, because those scripts apply by an absolute path. No check in them reads that line: `stage1.sh`, `stage2.sh`, `stage3.sh` and `controllers.sh` pass unchanged (Runs), and the independent check read about 200 checks in the rest. An object written with no position prints nothing extra, because the tool prints the line only when `declared` is not empty. No sub-step shows it: no command of the tool writes a workload without a position.

**Departures from the plan.**
- **The text is the whole line, cut at 120 bytes,** not `export const crash = workload("crash", {`. `broken.ts`, written in slice 2, declares `crash` through a helper on one line; the plan's example had `demo.ts`'s shape.
- **Step 3 runs in a tenant of its own with a fake node of its own,** not on `lab`'s `crash` from step 2.4, which step 2.4 stops. So `STEPS=3` runs alone. When step 2 did not run, step 3 defines the helpers of step 2 it uses, about 50 lines copied, because no line of step 2 may change.
- **3.3's copy is made in another folder at the same relative path,** not by editing the repository's file, and a control run with the file as applied shows that the line, not the folder, decides.
- **The layer of 3.4 is a new example file,** `crash-layer.ts`. **The JSON of 3.6 is a new example file,** `crash.json`, applied over the same `crash`, so that 3.6 also checks a diagnosis about an older revision against the history, which the plan asked the implementer to check by hand.
- **3.7 and 3.8 are new,** for the stored path.
- **`explain`'s `declared` is a list beside `diagnosis`,** not a field on each diagnosis: on the wire `diagnosis` is a list of strings, and making it a list of records would change the form every reader of `explain --json` sees.
- **`view --field diagnosis.target_rev` is new,** so the script can wait for the diagnosis about a given revision.
- **The text has more conditions than the plan named:** a `.ts` file, a relative path, inside the folder the command runs in after links, a regular file, and a line that declares the object. The plan said only "the file is there".

**Changed lines of existing steps in `scripts/stage5.sh`:** none in steps 1 and 2. The comment at the top gains what step 3 relies on, `try` gains four commands, and the loop that printed "not built" runs for 4 only.

**Changed after the independent check,** in step 3 only:
- 3.3: the copy gains one line above the call, not two lines at the top. Line 19 is now `const note = { name: "crash" }; // names "crash", declares nothing`, not a blank line. It proves the line must declare the object: with the old quoted-name test in place of the declaring-call test, 3.3 fails (tried).
- 3.6: the view and `explain` lines expect `--> examples/stage5/crash.json:2` alone, not with the JSON line. It proves a JSON file's line is not shown.
- 3.7: the four files are `.ts` files that declare their workload on line 2, not JSON changesets; `link.ts` is applied as a file and then replaced with a link. With JSON files the `.ts` rule alone would hide the text, so the path rules would go unproved. It proves the same as before: only the file inside the folder is read, and a pipe at the path is not waited on.
- 3.8: the file is `…forged.ts`, not `…forged.json`, so the line's text is still shown and checked after the escaped path.
- The comments at the top of the script and of step 3 say when the text is shown.

**Shortcuts.**
- **No sub-step shows a workload with no position,** as above.
- **Step 3 copies step 2's helpers** for a run without step 2.

**Found wrong, not fixed.**
- **A new revision replaces the open diagnosis before the new revision has run** (`wrong` in the independent check; code, medium, in `internal/controllers/diagnoses.go`, the other track's file, older than this slice: the same order shows from a binary of `2a51058`). In 3.5's output, after `crash-layer.ts` the decisions read: the instance restarts as generation 2 for revision 1.2, then "R0102 replaces R0102", while generation 2 is still pulling. The new diagnosis names revision 1.2, and generation 2, with the facts of generation 1's exit under revision 1.1. Its position is then revision 1.2's. Here both are `broken.ts:19`; when a later revision comes from another file, the diagnosis points at the new file for a failure only the old revision has had. The controller compares the open diagnosis's `target_rev` with the workload's revision, not with the revision of the execution its facts came from. Before this slice the wrong revision was a number nobody printed; now it is a wrong file and line. On a fake node that starts the new generation at once, it lasts 55 to 172 ms; while the node is stopped it lasts until the new generation first reports, so on a real node at least the image pull; and `explain` keeps it for good. Not fixed here.

**Limits.**
- **The text is the file on the reader's machine now,** not as applied. A line that still names the object but was edited since is shown as it is now.
- **A line that declares the object is matched by its text, not parsed.** A comment or a string that holds `workload("crash", …` passes. Only a `.ts` file inside the folder the reader runs in can hold it, so the line shown is still the reader's own source.
- **The `.ts` rule is a second guard.** No line of a JSON file holds a declaring call outside a string, so removing the `.ts` rule alone fails no sub-step.
- **`O_NONBLOCK` alone is proved by no sub-step.** The check that the path is a regular file refuses a pipe that is in place before the view runs, so only a pipe swapped in between that check and the open reaches the open, and no sub-step can time that. 3.7's pipes catch the check removed, and the check and `O_NONBLOCK` removed together.
- **An update written with no position keeps the last one** (code, low, in `internal/store/apply.go`, older than this slice). The view then shows the last position given, and its text if it qualifies. Every command of the tool sends a position.
- **The server bounds no stored position.** A 1 MiB path, a line of 0, below 0 or past the file, and a position with no path are all kept. The tool prints the path cut at 256 bytes, a line below 1 with no text and no read, and a line past the file with no text.
- **U+202E is printed as itself,** in the path and in the line's text, as slice 2 found for a refusal's line.
- **A bare CR ends the shown line,** as slice 2 found for refusals: what follows it on that line is not shown.
- **A path applied as absolute,** as the gate scripts apply files in their work folders, never shows text.
- **A position is printed for a workload's diagnosis only.** The stored position is there for every kind.
- **A diagnosis about an older revision reads every revision of the object,** because the store's view has no read of one revision by its number. It counts against the view's read budget; a workload with very many revisions was not tried.
- **An intermediate folder swapped for a link** between the check and the open can lead the read outside the folder. Only someone who can write in that folder can do it, and they could write the file itself. The independent check swapped 300 times and saw no read outside.
- **The diagnosis's position can be the newer revision's,** as found above.

**What this means for the ADRs.** The plan's list for slice 3 stands, with these changes:
- **`docs/design.md`, Outcomes and diagnoses, after the example:** "First build: `view` and `explain` print the file and line kept on the revision the diagnosis is about, for a workload's diagnoses. A change written through a layer keeps the position of the call that declared the object, so the diagnosis points there. The stored path is printed with control characters escaped. The line's text is read from the file on the reader's machine, and shown only when the path names a `.ts` file, relative, that is a regular file inside the folder the command runs in once links are resolved, and the line holds the call that declares the object; it is not stored, and a JSON changeset's line is never shown. Cost: the text is the file as it is now, not as applied. Limit: the controller can replace a diagnosis before the new revision has run, and the diagnosis then names that revision and its position for a failure of the one before. Cost: an edit that moves a declaration without changing the object leaves the old line stored, because a change of position alone writes nothing."
- **`docs/design.md`, Build path, "Authoring.":** "so diagnoses can point at source lines" stands. Replace "Not built yet: budgets in a separate process, and the source position in a diagnosis." with "A workload's diagnosis prints the file and line that declared it. Not built yet: budgets in a separate process."
- **ADR 0017, Consequences, a new item:** "A diagnosis holds no source position of its own. The view reads it from the revision of the object the diagnosis is about."
- **`CONTEXT.md`, Source position:** no change.
- **`docs/build-plan.md`, stage 5, done-when step 2:** add "Built in `stage5.sh` step 3, on the fake node." The "Not yet shown" line becomes "Not yet shown: step 3. Steps 1 and 2 are shown on the fake node by `stage5.sh` steps 2 and 3."

**Invariants step 3 proves,** in words that do not depend on the engine or the bundler:
- A diagnosis on a workload shows the source position of the revision it is about, read from the store, with no file needed.
- The position is the call that declared the object, whatever layer changed it later.
- A diagnosis about an earlier revision keeps that revision's position after the object is written again from another file.
- Text is shown only from a line of a `.ts` file that declares the object; any other line, a JSON line or a line that only names the object, is not shown.
- A stored path never makes the tool read a file outside the folder it runs in, or wait on one, and it reaches the terminal escaped.

**Runs, on the laptop.** Each of these was run once with `TMPDIR` as the shell gives it (a path through a link) and once with its real path, and passed both times: `TSC=<a native tsc> scripts/stage5.sh` (1.1 to 1.14, 2.1 to 2.8 and 3.1 to 3.8 each PASS; step 4 prints "not built"), `scripts/stage1.sh`, `scripts/stage2.sh`, `scripts/stage3.sh` and `scripts/controllers.sh`. `go build ./...` and `go vet ./...` are clean, `gofmt -l` prints nothing, and `debug seed --check` prints `ok sha256:6cb99cbf…01fcd1` from a binary built from the base commit and from this one. The verifier's attack scripts, with this binary, in both forms: `stage5-slice1-attacks.sh` 30 HELD and 9 BROKEN, the nine listed under slice 1's Limits; `stage5-slice2-attacks.sh` with `TSC` set 31 HELD, 0 BROKEN and 2 NOTE. These are the counts before the slice; no case that held broke. `scripts/stage5.sh try` was run with a scripted shell that applied `tenant.ts`, `tenants.ts` and `broken.ts` and typed the four new commands: each printed what its comment says, and `exit` removed the server's folder and `bin/n`. Not run: `stage4.sh`, `typed-refs.sh`, the home scripts, and anything on another machine.

**Runs after the independent check's fixes.** `TSC=<a native tsc> scripts/stage5.sh` passed in both forms of `TMPDIR`, 1.1 to 1.14, 2.1 to 2.8 and 3.1 to 3.8 each PASS. `scripts/stage1.sh`, `stage2.sh`, `stage3.sh` and `controllers.sh` passed, once, with `TMPDIR` as the shell gives it. `go build ./...` and `go vet ./...` are clean, `gofmt -l` prints nothing, and the seed pin is unchanged. `verify/attack/stage5-slice3-attacks.sh`: 10 HELD, 2 BROKEN, 6 NOTE and 1 NOT RUN before; 11 HELD, 1 BROKEN, 6 NOTE and 1 NOT RUN after. `read-secret` now holds: the view prints `--> .docker/config.json:4` alone. `term-text` moved from NOTE to HELD and `read-dotdot-in` from HELD to NOTE, both because a JSON file's line is no longer shown. `wrong` is still BROKEN, as listed. Some cases now hold in part because the script's files are JSON: `read-swap-file` and `read-swap-dir` saw 0 reads inside as well as 0 outside, so they no longer test the path rules alone; 3.7 does that with `.ts` files. `stage5-slice1-attacks.sh` gave 30 HELD, 9 BROKEN and 1 NOTE, and `stage5-slice2-attacks.sh` 31 HELD, 0 BROKEN and 2 NOTE, case for case as before. A mutation that put the old quoted-name test back in place of the declaring-call test failed 3.3.

## Build log: slice 4

**Built.**
- **`nextgen evaluate --child`** (`internal/authoring/child.go`, new; registered in `internal/cli/authoring.go`'s `Evaluate`, which already serves `nextgen evaluate`). It reads one request, a line of JSON, on standard input: the entry file as typed, its folder, the kinds' names with each one's function name, and the limits. It writes frames on standard output, one JSON line each: `{"stage":"read"}`, `{"stage":"run"}`, `{"stage":"result"}`, then one last frame with what was declared or the refusals, never both. Fields cross as JSON, with a list as an array, a map as `{"m":…}` and a reference as `{"r":…}`, and the tool decodes numbers as they were written, so a changeset made through the child is byte for byte the one made in the tool before (`evaluate -f demo.ts` printed the same bytes from the base binary and this one). Lowering, the kinds' fields and every check of slice 1 against the kinds stay in the tool: the child knows the kinds' names only.
- **The tool starts the child for every evaluation** (`authoring.Evaluate`, now `Evaluate(ctx, entry, kinds, limits)`), from its own binary (`os.Executable`), with an empty environment, its own process group, the three pipes and no other descriptor: before the start it marks every descriptor above 2 that it holds close-on-exec, listed from `/dev/fd`, so one it was started with, as a shell's `exec 9<FILE` leaves one, does not pass. The child holds 0, 1 and 2 and its runtime's own (a kqueue on a Mac; an eventpoll and an eventfd on Linux). It runs in the tool's working directory, because the entry path and every position are as typed, relative to it, and with the tool's umask, because it creates no file. It holds the request pipe open until the child ends. The request is at most 16 MiB, some 150,000 kinds with 50-byte names; past that the tool stops with an error before any child starts. An entry that is not a regular file is refused T0101 before anything opens it. It reads the child's frames up to twice the result limit plus 1 MiB and its error stream up to 64 KiB, kills the child at the deadline, and turns every way the child ends into exactly one result (below).
- **The budget** (`internal/authoring/budget.go`, new): decision 8's defaults. Run: 2 s, call depth 2,000, 256 MiB of heap growth. The child: 10 s, 512 MiB, 256 tasks. Read: 1,000 files, 1 MiB a file, 16 MiB in all. Result: 1,000 objects, 8 MiB, 64 KiB on the error stream.
- **Inside the child:**
  - Read (`bundle.go`): the entry and every import are counted as they are read, by their size after links are resolved, and each file is read through a reader that stops one byte past 1 MiB. Past a limit: T0205, at the import's line, `stage read`, enforced by `the child, as it reads`. A link out of the folder stays T0102, as slice 1 built it.
  - Run (`engine.go`): the engine's interrupt at 2 s (T0201) and depth limit (T0203), now with the measured value. A heap watchdog, one goroutine reading `runtime/metrics` every millisecond, interrupts the engine when the heap has grown past 256 MiB since the run began: T0202 at the line that was running, enforced by `the engine, on the child's heap watchdog`. The figure is the Go heap's count of allocated objects, garbage not yet collected included, and the refusal says so: `measured heap grown by N MiB (the Go heap's count of allocated objects, garbage not yet collected included; not resident memory)`.
  - Where no cgroup holds the child, the same watchdog ends the child at 512 MiB of heap, writing T0202 enforced by `the child's watchdog (approximate: no cgroup on this machine)` as its last frame.
  - The result's limits are counted as the file declares: the 1,001st object is refused at its line (T0204), and the bytes of every name, key and string are counted before the string is built, so a 2 GiB string made by joining others costs nothing to refuse (T0204, `the bytes it declared`).
  - The child watches its parent and its own clock: when the request pipe closes, the tool is gone, and the child exits at once; at its deadline plus 1 s it exits whatever the tool does.
  - The child's Go stack is limited to 16 MiB, so a built-in call that recurses in Go without end crashes the child (T0206) instead of growing memory the heap watchdog does not see.
- **On Linux** (`cgroup_linux.go`, new): when `/sys/fs/cgroup/nextgen-eval` can be made or written, with the memory and pids controllers, each evaluation gets `nextgen-eval/eval-TOOLPID-N` with `memory.max` 512 MiB, `memory.swap.max` 0, `memory.oom.group` 1 and `pids.max` 256. The child starts inside it (`SysProcAttr.UseCgroupFD`, `CgroupFD`). At the deadline the tool writes `cgroup.kill`; after the child ends it reads `memory.events`' `oom_kill` and `memory.peak`, and removes the cgroup. Before making one it removes those of tools that are gone, after killing what is left in them, so a tool killed with SIGKILL leaves nothing for long. When no cgroup can be made the tool goes on without one, and the refusals say the limit is approximate. Elsewhere (`cgroup_other.go`, new) there is no cgroup.
- **Every way the child ends, and its one result,** checked in this order:
  1. The person's signal ended the evaluation: no refusal; the tool prints `stopped by SIGINT while the source file ran; nothing was sent` and exits 130 (143 for SIGTERM), as before.
  2. The cgroup counted an `oom_kill`: T0202, `measured peak N MiB, oom_kill N`, enforced by `the cgroup`.
  3. The run went past its time limit plus 1 s, which only a built-in call the engine cannot interrupt does: T0201, `stage run`, enforced by `the tool's deadline`, or `the cgroup's kill at the deadline` under a cgroup.
  4. The child as a whole went past its deadline: T0201 with the stage it was in, enforced as in 3.
  5. More on standard output than twice the result limit plus 1 MiB: T0204, `the result it wrote`, enforced by `the tool`.
  6. More than 64 KiB on the error stream: T0206 (a departure, below).
  7. Output that breaks the protocol: a line that is not a frame, or any byte after the last frame, ends the child, and so does a child still there 1 s after its last frame. T0206, and nothing it wrote is used. The deadline holds after a result too.
  8. The last frame and exit 0: the refusals the child sent, or its objects. A refusal from the child is used only with one of the tool's own codes (T0101 to T0105, T0201 to T0206), and every text in it is made printable on one line; any other code is T0206. The objects which the tool counts again against 1,000 objects and 8 MiB (T0204, `stage result`, enforced by `the tool`) before it lowers them.
  9. Anything else, a crash, a signal from elsewhere, an exit with no last frame or a last frame with a bad exit: T0206, saying how the child ended and the line of its error stream that says why (`fatal error: stack overflow`). A last frame with a bad exit is not used.
- **No partial result is ever sent.** The tool uses a result only in case 8, after the child has exited 0 with nothing after it, and the child writes its last frame once, with objects only when it has no refusal.
- **Two flags,** `--eval-time` and `--eval-memory`, on `plan`, `apply`, `approve` and `evaluate` (`internal/cli/write.go`, `internal/cli/authoring.go`). `--eval-time D` sets the run's limit to D and the child's deadline to 5 D. `--eval-memory M` sets the run's heap growth to M and the child's memory to 2 M. 0, a negative value, or a value above the default is refused before anything is read, exit 1: "a limit can be lowered, not raised". Why: the defaults are five to ten times the largest file a changeset can hold (decision 8), so no real file needs more; and a limit a person can raise makes a file that passes for one person stop for another, so the same file no longer gives the same changeset everywhere. The result's limits are the server's and have no flag.
- **`NEXTGEN_EVAL_TRACE=FILE`** in the tool's environment writes, before the child starts, its arguments, environment, number of extra descriptors, cgroup and request, as JSON. It is how a Mac shows what 4L.3 reads from `/proc`.
- **Signals.** The tool's SIGINT or SIGTERM handler now ends the child first (process group kill, or `cgroup.kill`), waits up to 2 s for the cgroup to be removed, then prints and exits as before. The child is in its own process group, so a Ctrl-C at the terminal reaches the tool alone. SIGKILL of the tool: the child sees the request pipe close and exits; it also watches its own clock (both, as above).
- **`examples/stage5/hostile/`:** `endless-loop.ts`, `recursion.ts`, `doubling-array.ts`, `one-call.ts` (`"x".repeat(2 ** 31 - 1)`, used), `regex.ts` (`/^(a+)+$/` on 64 `a`s and a `!`), `ten-million.ts`, `one-more.ts` (1,001 objects), `big-import.ts` (its `big.json` of 2 MiB is written by the script), `link-out.ts` (its link is made by the script) and `crash.ts` (an array nested 200,000 deep, flattened by one call to `flat`).
- **`scripts/stage5.sh` step 4** (any machine; each sub-step prints the refusal it saw), **and step 4L** (Linux as root with cgroup v2; on a Mac it builds for the machine `STAGE4_VM` names and runs 4L inside it, or prints `SKIP 4L` with the reason). The loop that printed "not built" is gone; the default `STEPS` gains `4L`; the comment at the top gains what step 4 relies on. No line of steps 1 to 3 changed.
  - 4.1 to 4.9 as the plan lists them, with `--eval-time 500ms --eval-memory 64Mi`, so the run's limits are 0.5 s and 64 MiB and the child's 2.5 s and 128 MiB. Each applies the file, exits 2 within 3 s by the clock's whole seconds, prints one refusal with its code, stage, limit, measured value and what enforced it, and leaves the store's last index and the tenant's workloads as they were. Step 4 runs against a server of its own on a fresh store with no node, so that nothing else writes; it checks that the last index stands still for 2 s before 4.1. 4.3 also plans `half-kept.ts`, which keeps about half the default run limit with garbage beside it. 4.6 shows ten million objects stopped at the 1,001st `workload(` call, at line 4, by the child as the file declares: the stop comes at the declaring call, before the run's 0.5 s or 64 MiB. 4.7 shows where the count stops.
  - 4.10: `crash.ts`: T0206, `it exited with status 2, with no result`, `its error stream says: fatal error: stack overflow`.
  - 4.11: SIGINT, SIGTERM and SIGKILL to the tool while `regex.ts` holds the engine inside one built-in call: the tool exits 130, 143 or 137, and its child is gone within 2 s.
  - 4.12: what the child is told: the trace shows the arguments `evaluate --child`, `"env": []`, `"extra_files": 0`, a request with exactly the fields entry, folder, kinds and limits, and no token anywhere (`grep -F -e`, so a token that starts with `-` is still a pattern). On a Mac, `ps -E` of the running child shows its command and no environment, and the tool is started holding a file on descriptor 9: `lsof` shows the tool holds it and the child holds only its three pipes and its kqueue.
  - 4.13: the flags refuse 0, a negative value and a value above the default, on `plan`, `apply`, `approve` and `evaluate`; the defaults themselves are taken.
  - 4.14: a JSON changeset of 1,001 changes is still refused by the server, P0602.
  - 4L.1 to 4L.3 as the plan lists them; 4L.3 starts the tool holding a file on descriptor 9 and shows the child does not hold it. 4L.4: SIGINT and SIGTERM to the tool remove the child's cgroup before the tool exits. 4L.5: nothing left, as the plan's 4L.4.

**Measured.** One evaluation of `examples/stage5/demo.ts` by `nextgen evaluate`, the median of five runs after one warm-up, on the laptop, against a local server: 18 ms from a binary of the base commit, 34 ms from this one. The difference, about 15 ms, is the second process: its start, the request, and the frames. Neither number includes building the binary.

**Departures from the plan.**
- **The run's time limit is held from outside too.** The tool kills the child 1 s after the run's limit when the engine has not stopped it, not only at the child's 10 s deadline. Without it the regular expression of 4.5 would run 10 s, and the verifier's `regex-signals` waits 5 s. The refusal names the run's limit, the measured time and that the engine could not interrupt it.
- **Too much on the error stream is T0206, not T0204.** Decision 8's table puts the error stream under the result. A source file cannot write to the error stream: only the runtime does, when it crashes. So the text is a crash report, and T0206 says the process failed, not the file.
- **`enforced by` names the child's watchdog, not the tool's.** Decision 8 wrote `the tool's watchdog (approximate: no cgroup on this machine)`; the watchdog runs in the child, which ends itself, as the table's third row says. The heap watchdog during the run reads `the engine, on the child's heap watchdog`, since the engine's interrupt stops the file at its line.
- **The result's limits are met as the file declares,** by the child, with the line of the 1,001st object; the tool counts again when it reads the result. Decision 8 put them in the tool alone.
- **`oom_kill 2`, not `oom_kill 1`.** With `memory.oom.group` set, the kernel counts one process twice: once as the victim and once in the group kill. Shown on the machine with a one-process cgroup: `oom.group 0` gave `oom_kill 1`, `oom.group 1` gave `oom_kill 2` and `oom_group_kill 1`. 4L.1 checks for a count above 0.
- **Step 4 has a server of its own.** The fake nodes of steps 2 and 3 write to the main store by themselves, so its last index moves with nothing applied (it did, in one run). Step 4 starts a second server on a fresh store with no node, checks its last index stands still, and each stop compares the last index and the tenant's workloads.
- **4.10 to 4.14 are new,** for the crash, signals, what the child is told, the flags and the server's own limit.
- **The child's stack is 16 MiB,** a limit decision 8 does not name. A file at the depth limit whose every call goes through a built-in passes with room (tried at about 1,980 frames, a call through `map` at each level); `crash.ts` needs it to crash in Go before the heap watchdog sees 256 MiB of arrays.
- **Decision 8's "256 tasks" is `pids.max` on Linux only.** Elsewhere nothing counts tasks. The child used 11 under the cgroup (4L.3).

**Found wrong, and fixed in this slice.**
- **Comparing a string the engine built by joining others copies it whole.** goja keeps `s + s` as a rope, but `===` and `!==` flatten it first. The prelude's `copy` compared every field with `null` and `undefined`, so a 2 GiB rope was built at declare before any count could see it. The prelude now tests `typeof` first and compares no string, and a name's length is counted before it is read. With that, `rope.ts` is refused T0204 in under half a second (0.03 to 0.43 s over two runs), with at most 31 MiB resident in the tool.
- **The child read its working folder without links,** having no `PWD`, so with `TMPDIR` reached through a link its folder and the tool's differed and the child refused the request (`stage5.sh` 3.7 failed with T0206). The two are compared with links resolved.

**Found wrong, not fixed.**
- **A kind's name made by joining strings is built in full** when the prelude looks it up. Only a 2 GiB name does harm, and the child's memory limit stops it (T0202), not the byte count (T0204).

**The verifier's cases.**
- **`regex-signals` HELD:** the regular expression ends at 3 s with the defaults (T0201, the tool's deadline), within the case's 5 s.
- **`rope` HELD:** T0204 in under half a second; the tool never builds the string.
- **`server-limits` turns BROKEN, by design** (`verify/attack/stage5-slice1-attacks.sh`, line 248). It expects the server's `error[P0602]` for `big-changeset.ts`, 1,001 objects. The tool now stops the 1,001st object itself, T0204 at its line, so the changeset never reaches the server, as decision 8 and done-when 4.7 ask. A correct build cannot print P0602 there, so the case now expects the wrong code. The server's limit is shown by 4.14, for plain JSON, and by the slice 4 case `server-limit`, which sends 1,001 changes by hand in the shape a source file makes, with a source on each.

**Shortcuts.**
- **The timing checks count whole seconds** (`date +%s`): the script has no clock finer than that on both machines. A stop within 3 s may read as 3.

**Limits.**
- **On a Mac the memory limit is approximate.** The watchdog reads the heap every millisecond; one built-in call can allocate past it before it looks. `one-call.ts` reached a heap of 2,050 MiB allocated before the watchdog ended the child, refused with `approximate` in the line; the whole command took 0.03 s. That figure is the Go heap's count of what was allocated, not resident memory: the process peaked at 32 MiB resident, the pages never written (the verifier's `mem-repeat`). The refusal now says so. The cgroup holds the limit on Linux (peak 128 MiB, 4L.1).
- **Time is clock time.** A file can pass on a fast machine and stop on a slow one.
- **The heap watchdog measures the Go heap, not the process:** goroutine stacks and memory the runtime holds are not counted. The child's stack limit and, on Linux, the cgroup cover what it misses.
- **A limit set very low stops every file:** `--eval-memory 1` is taken, and every evaluation then stops at T0202. Not tried under a cgroup, where `memory.max` would be 2 bytes.
- **The trace file is written by the tool for anyone who sets the variable,** with the folder's path and the kinds' names in it; it holds no token.
- **No network namespace and no read-only view of the folder** for the child, as the plan leaves out.

**After the independent check** (its cases in `verify/attack/stage5-slice4-attacks.sh`). Fixed:
- `req-64k`: the child read its request through a 64 KiB buffer, so a tenant that sees about 490 kinds with 55-byte names had every source file refused T0206 (`bufio: buffer full`), a regression from slices 1 to 3. It reads a line of up to 16 MiB; the tool refuses to send a longer one.
- `end-hang`: once a result was read the deadline's kill was skipped, and a child that stayed kept the tool. Now the child has 1 s after its result to exit, then it is ended (T0206), and the deadline holds throughout.
- `end-garbage`, `end-two`: output after the result was ignored and the first result used. Now any byte after the result, or a line that is not a frame, ends the child with T0206, and nothing is sent.
- `end-forged`: a refusal from the child was printed as sent. Now only the tool's own T codes are taken from the child, and every text in a refusal is made printable on one line.
- `proc-entry-fifo`: an entry that is a FIFO held the tool past its deadline, after the child had refused it: the tool opened the file itself to print the line under the position. The tool now refuses an entry that is not a regular file before it starts the child, and the lines it shows are read only from a regular file of at most 1 MiB, opened without waiting.
- `proc-inherit`: the child held a descriptor the tool was started with. Fixed as above, by close-on-exec in the tool.
- The sub-steps: step 4 compares the last index (its own server); 4.3 shows a file at half the limit plans; 4.6 proves its own claim; 4.11 says where the cgroup is shown; 4L.4 is new; 4.12 and 4L.3 start the tool with a descriptor open; 4.12's `grep` takes the token with `-e`.
- The memory figures: every T0202 says what its figure counts. `honest-churn`'s file keeps 230 to 245 MiB, measured by lowering the run's limit until it was refused with the collector run first, not about 150 MiB: its refusal at 256 MiB counts at most about 10% of garbage. `half-kept.ts` keeps about 120 MiB and plans at limits down to 180 MiB. The default stays 256 MiB. Two ways to count less garbage were tried and dropped, because with either the array that doubles in 4.3 reached the child's own limit before the run's: a collection forced before each stop, and collecting at half the heap's growth instead of the whole.

Listed, not fixed:
- **A limit can only be lowered, and time is clock time** (design, low; the verifier's section B): a file that passes on a fast machine and stops on a slow one has no way through there.
- **SIGHUP, SIGQUIT and SIGKILL of the tool leave an empty cgroup** until the next evaluation as root on that machine sweeps it (`tool-HUP`, `tool-QUIT`, `tool-KILL`, `cg-left`). The child is gone at once in each case.
- **A deeply nested expression is T0206 at `stage read`,** with no position, and its help says the source file's own code is not to blame, though it is (`gen-*`, `mem-stringify-deep`). The bundler or a built-in recurses in Go past the child's 16 MiB stack. Deep nesting has no code of its own.
- **`--eval-memory 4Mi` plans `ok.ts` on a Mac and is T0202 on Linux** (`honest-small`): the cgroup counts the whole process, the watchdog the heap. The refusal names the limit and what enforced it, not why the machines differ.
- **A 2 GiB reference name or map key is stopped by memory (T0202), not by the byte count (T0204)** (`low-rope-refname`, `low-rope-key`, and `low-rope-kind` for a kind's name, as before).
- **The flags are not read for a JSON changeset,** and `--eval-memory 1` under a cgroup fails to start the child (`argument list too long`), an error rather than a refusal (`flag-json`, `cg-tiny`).
- **A tool stopped with SIGSTOP reports its own late time and enforcer** for a child that ended itself by its own clock (`tool-stop`).

**What this means for the ADRs.** The plan's list for slice 4 stands, as written there, with these exact sentences:
- **`docs/build-plan.md`, stage 5, Decides:** replace the item with "The budget around one evaluation. Decided as research recommends: one budget for each evaluation with a limit for each stage (read and strip, run, the process as a whole, the result), in a child process, under a cgroup of its own on Linux. The defaults are 2 s and 256 MiB for the run and 10 s and 512 MiB for the process, with the result held to what a changeset may hold. Elsewhere the same limits are enforced by the tool and the engine, approximately, and the refusal says which."
- **`docs/design.md`, Authoring, "Evaluation runs under a budget of time and memory":** add "First build: the command-line tool evaluates in a child process too, with a limit for each stage. On Linux with a cgroup the limits are the kernel's. On a Mac they are the tool's and the engine's, and approximate, so a file that passes there can stop at the memory limit on Linux. A flag may lower a limit, never raise one, so a file gives the same changeset for everyone."
- **`docs/design.md`, Recommended by research, "Evaluation budgets":** change "Recommended, not decided." to "Decided for one evaluation by the command-line tool, and built. Still recommended, not built: fetch, admission by memory, the fair queue per tenant, and a newer commit replacing a queued one, which come with evaluation inside the control plane."
- **`docs/design.md`, Build path, "Authoring.":** replace "Not built yet: budgets in a separate process." with "Each evaluation runs in a child process under a budget, with a cgroup on Linux."
- **ADR 0016, Consequences, "The control plane evaluates a source in a separate process…":** add "The command-line tool does the same for a file on a person's machine: the engine cannot be stopped inside a built-in call, and a child process turns that, and an engine defect that ends its process, into a refusal."
- **ADR 0016, Consequences, a new item:** "Time is clock time, because the engine counts no steps. One file can pass on a fast machine and stop on a slow one."
- **`docs/design.md`, status line, `docs/build-plan.md`, status, and `AGENTS.md`:** stage 5 is built. Left out by slice 4: a network namespace and a read-only view of the folder for the child, CPU time as a limit, the queue and fairness of evaluation in the control plane, and a cache of results.

**Invariants step 4 proves,** in words that do not depend on the engine or the bundler:
- No source file keeps the tool past its deadline, whatever it runs, a built-in call the engine cannot interrupt included (4.5, 4L.2).
- With a cgroup no evaluation holds more than its memory limit (4L.1); without one the limit is approximate, and the refusal says so (4.4).
- A stopped evaluation is one refusal with a code, the stage, the limit, the measured value and what enforced it, and nothing is written (4.1 to 4.8, 4.10).
- The evaluating process holds no token and is told only the file, its folder, the kinds' names and the limits (4.12, 4L.3).
- The tool lives through every stop, its child's crash included (4.4, 4.10).
- After a stop, and after the tool itself is stopped, no process is left (4.9, 4.11). After a stop, SIGINT or SIGTERM, no cgroup is left (4L.4, 4L.5). After SIGHUP, SIGQUIT or SIGKILL of the tool an empty cgroup stays until the next evaluation (listed below).
- The evaluating process holds no descriptor the tool was started with (4.12 on a Mac, 4L.3).
- A limit can be lowered and never raised (4.13).

**Runs.**
- **Laptop, `TSC=<a native tsc> scripts/stage5.sh`,** once with `TMPDIR` as the shell gives it (a path through a link) and once with its real path: PASS both times, 44 sub-steps each (1.1 to 1.14, 2.1 to 2.8, 3.1 to 3.8, 4.1 to 4.14), and `SKIP 4L` because `STAGE4_VM` was not set for those runs. The refusals step 4 printed, with the small limits:
  - 4.1: T0201, `endless-loop.ts:5:2`, `stage run, measured 0.5 s, enforced by the engine`.
  - 4.2: T0203, `recursion.ts:3:14`, `measured deeper than 2000 calls, enforced by the engine`.
  - 4.3: T0202, `doubling-array.ts:4:15`, limit 64 MiB, `measured heap grown by 69.5 MiB (the Go heap's count of allocated objects, garbage not yet collected included; not resident memory), enforced by the engine, on the child's heap watchdog`; `half-kept.ts` planned at the default limits.
  - 4.4: T0202, limit 128 MiB, `measured heap 2050 MiB allocated (the Go heap's count of allocated objects, not resident memory), enforced by the child's watchdog (approximate: no cgroup on this machine)`.
  - 4.5: T0201, limit 0.5 s, `measured 1.5 s; the engine could not interrupt it, enforced by the tool's deadline`.
  - 4.6 and 4.7: T0204 at the 1,001st `workload(` call (`ten-million.ts:4:11`, `one-more.ts:3`), `measured 1,001 objects, enforced by the child, as the file declares`, in under a second.
  - 4.8: T0205, `the size of big.json went past the limit of 1 MiB a file`, `stage read, measured 2 MiB`; and T0102 for the link.
  - 4.10: T0206, `it exited with status 2, with no result`, `its error stream says: fatal error: stack overflow`.
  - 4.11: SIGINT exit 130, SIGTERM 143, SIGKILL 137; the child gone within 0.1 s each time.
  - Every stop took at most 2 s by the clock's whole seconds.
- **Linux, step 4L, inside the OrbStack machine `STAGE4_VM` names** (arm64, kernel 7.2, cgroup v2 with the memory and pids controllers), run from the laptop by `STEPS=4L scripts/stage5.sh`: PASS. 4L.1: T0202, `measured peak 128 MiB, oom_kill 2, enforced by the cgroup`, limit 128 MiB. 4L.2: T0201, `measured 1.5 s; the engine could not interrupt it, enforced by the cgroup's kill at the deadline`. 4L.3: `/proc/PID/environ` empty; `/proc/PID/cgroup` `0::/nextgen-eval/eval-TOOLPID-1`, `memory.max` 536870912, `pids.current` 11; descriptors 0, 1 and 2 pipes, 4 and 5 the Go runtime's `eventpoll` and `eventfd`, nothing else. 4L.4: no child cgroup left, `/sys/fs/cgroup/nextgen/` as it was (50 entries), and `nextgen-eval` removed, since the run made it. Before each run no `nextgen agent`, `nextgen server` or `runsc` process and no stage 4 work folder was in the machine. One run failed at 4L.4 because a stage 4 run started in the machine while it ran and changed `/sys/fs/cgroup/nextgen/`; its own folder and `nextgen-eval` were removed by hand, and 4L passed when the machine was idle again. Nothing of this slice is left in the machine.
- **Laptop, the rest:** `scripts/stage1.sh`, `stage2.sh`, `stage3.sh` and `controllers.sh` PASS, once, with `TMPDIR` as the shell gives it. `go build ./...`, `go vet ./...` and `GOOS=linux go vet ./internal/authoring/...` are clean, `gofmt -l` prints nothing, `shellcheck -S warning scripts/stage5.sh` prints nothing, and `debug seed --check` prints `ok sha256:6cb99cbf…01fcd1`, as before.
- **The verifier's attack scripts, with this binary:** `stage5-slice1-attacks.sh` 31 HELD, 8 BROKEN, 1 NOTE (before: 30 HELD, 9 BROKEN). `regex-signals` and `rope` now hold; `server-limits` breaks, by design, as above; the other seven broken cases are those listed under slice 1. `stage5-slice2-attacks.sh` with `TSC` 31 HELD, 0 BROKEN, 2 NOTE, as before. `stage5-slice3-attacks.sh` with `TSC` 11 HELD, 1 BROKEN (`wrong`, as listed), 6 NOTE, 1 NOT RUN, as before.
- **After the independent check's fixes,** the same binary throughout:
  - Laptop, `TSC=<a native tsc> scripts/stage5.sh` in both forms of `TMPDIR`: PASS, 1.1 to 4.14. `stage1.sh`, `stage2.sh`, `stage3.sh`, `controllers.sh`: PASS. Build, both vets and `gofmt` clean (`gofmt -l` lists only `verify/attack/fairtree.go`, older than this slice). `debug seed --check`: `ok sha256:6cb99cbf…01fcd1`.
  - Step 4L in the test machine, after checking no stage 4 run was under way: PASS, 4L.1 to 4L.5. 4L.3: the tool held descriptor 9 and the child held 0 to 2 (pipes), 4 (`eventpoll`) and 5 (`eventfd`). 4L.4: SIGINT and SIGTERM to the tool, exit 130 and 143, the child's cgroup removed before the tool exited.
  - A mutant with the close-on-exec step removed fails 4.12: `the child holds the descriptor the tool was started with`.
  - `stage5-slice4-attacks.sh`, the whole script on the laptop: 92 HELD, 0 BROKEN, 7 NOTE, and the six `cg-` cases NOT RUN (the verifier's run: 85 HELD, 7 BROKEN, 7 NOTE). In the test machine, 52 cases (`cg-`, `tool-`, `child-stop`, `proc-inherit`, `proc-entry-fifo`, `req-64k`, `end-`, `race`, the memory and time cases the verifier ran there, `honest-`, `low-rope-`): 43 HELD, 0 BROKEN, 9 NOTE (the verifier's 33 cases: 22 HELD, 4 BROKEN, 7 NOTE). The notes are the items listed above.
  - The three earlier attack scripts, unchanged: slice 1 31 HELD and 8 BROKEN, slice 2 31 HELD and 0 BROKEN, slice 3 11 HELD and 1 BROKEN.
  - One evaluation of `demo.ts`, the median of five after a warm-up: 33 ms (18 ms from the base commit's binary).
- **Not run:** `stage4.sh`, `typed-refs.sh`, the home scripts, `cp-shown.sh` and `certs-testbed.sh`; step 4 on Linux outside 4L; anything on another machine.
