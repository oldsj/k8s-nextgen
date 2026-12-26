# Configuration language bake-off: CUE, Starlark and HCL on one scenario

Compiled on 2026-12-07. This file reports a small hands-on experiment for the open choice of authoring language in [the design sketch](../design.md) ("Authoring"). One scenario was written in CUE, Starlark and HCL, evaluated with each language's real Go implementation inside one Go program, and then broken on purpose. Terms follow [CONTEXT.md](../../CONTEXT.md). The code, the configurations and every captured output are in [experiments/config-bakeoff](../../experiments/config-bakeoff/).

Sourcing: every output in a code block was produced by the code in that folder on the date above and is pasted unchanged from a file under `results/` or `attempts/`. The run script cuts output lines at 300 characters in the termination tests and filters four outputs in "Reuse and layering", which are marked there. The sections "Reuse and layering" and "What this experiment shows and does not show" mix those results with judgment and say which is which. The experiment was written and run by an AI agent (Claude), which matters for the section "The agent's log".

The requirements being tested come from the design: the language must always terminate, be deterministic and sealed off (no network, files or clock), run inside a Go binary, check a configuration against kinds supplied at run time with no code generation step, and allow reuse without templating text. The governing principle is "written by agents, read by people" ([ADR 0015](../adr/0015-agent-native.md)).

## Summary

- All three languages express the scenario, evaluate inside one Go binary with the kinds supplied as data at run time, and produce byte-identical JSON for the base configuration, the production variant and synthetic configurations of 1,000 and 10,000 workloads.
- All five mistakes are rejected in all three. What differs is who does the rejecting. CUE rejects all five itself. In Starlark the language catches only the missing reference, and the host's Go code catches the misspelled field and both constraint violations. In HCL the language catches the misspelled field and the missing reference, and the host catches both constraint violations. A second definition of the same object is the host's to catch in both Starlark and HCL, unless the two are inside one call or one block.
- CUE needed the least host code (176 lines against 454 for Starlark and 556 for HCL, counting the shared checker for the last two) and it was the only language in which the agent's first attempts failed: four evaluations before the base configuration was right, against one each for Starlark and HCL.
- One way of writing the reference check in CUE made evaluation time grow with the square of the number of workloads, and memory nearly as fast (24.6 s and 2.3 GiB at 4,000). A second way was silently wrong: it accepted a reference to a workload that does not exist. A third way is correct and fast. Nothing in the error output distinguishes the three.
- None of the three is safe to run without a budget. A four-line CUE file used 2.4 GiB, a five-line HCL file ran past a 20-second watchdog, and a Starlark loop of a trillion steps is legal. Only Starlark has a budget the host can set (a step limit) and a way to interrupt it from outside. None of the three bounds memory.
- None of the three could read a file, the environment or the clock in the ways tried.

## What was built

One Go module, `experiments/config-bakeoff`, builds one program, `bakeoff`. It reads the kinds from `schema.json`, evaluates a configuration in the chosen language, and prints the objects as JSON.

| File | Lines (code only) | What it is |
|---|---|---|
| `schema.json` | 25 | The two kinds, Secret and Workload, as data. |
| `common.go` | 182 (148) | Shared by all three: loading the kinds, the output form, sizes with units. |
| `check.go` | 271 (233) | The checker the host must supply for Starlark and HCL: types, constraints, defaults, wording of rejections, "did you mean". |
| `cue.go` | 223 (176) | The CUE host. |
| `starlark.go` | 268 (221) | The Starlark host. |
| `hcl.go` | 384 (323) | The HCL host. |
| `main.go`, `gen.go` | 116 (98), 85 (72) | Command line, and the generator for the synthetic configurations. |
| `configs/` | | Base and production configuration in each language. |
| `mistakes/`, `hostile/`, `extras/` | | The five mistakes, the termination and sealing tests, and one extra test of mutual references. |
| `attempts/` | | Every failed attempt at the base and production configurations, with its output, as it happened. |
| `results/` | | Output of the last full run. `results/run.log` is that run's own log. |

"Code only" leaves out blank lines and comment lines.

Versions, from `go.mod`:

| Library | Version |
|---|---|
| `cuelang.org/go` | v0.18.0, default evaluator settings |
| `go.starlark.net` | v0.0.0-20261204002516-d911e04ae551 |
| `github.com/hashicorp/hcl/v2` | v2.25.0 |
| `github.com/zclconf/go-cty` | v1.20.0 |
| `github.com/agext/levenshtein` | v1.2.1 (already a dependency of HCL; used by `check.go` for "did you mean") |
| Go | go1.26.5 darwin/arm64, on an arm64 laptop with 8 cores and 24 GB, macOS 27.2.1 |

To run it again:

```sh
cd experiments/config-bakeoff
export PATH=/opt/homebrew/bin:$PATH   # Go 1.26
./run.sh          # everything; rewrites results/; about 80 seconds going by the logged wall times, peak memory about 2.5 GB
./run.sh quick    # the same without the 1,000 and 10,000 workload runs

# or one thing at a time
go build -o bakeoff .
./bakeoff eval cue      configs/cue/base.cue
./bakeoff eval starlark configs/starlark/base.star
./bakeoff eval hcl      configs/hcl/base.hcl
./bakeoff eval cue      configs/cue/base.cue configs/cue/prod.cue            # base plus the production layer
./bakeoff eval starlark configs/starlark/base.star configs/starlark/prod.star
./bakeoff eval hcl      configs/hcl/base.hcl configs/hcl/prod.hcl
./bakeoff eval hcl      mistakes/hcl/1-misspelled-field.hcl                  # any of the mistakes
./bakeoff schema-cue                                                         # the CUE text generated from schema.json
./bakeoff gen starlark 1000 > /tmp/big.star                                  # a synthetic configuration
```

Flags: `-time` prints the evaluator's own time, `-timeout 20s` exits the process if evaluation runs longer, `-steps N` sets Starlark's step limit, `-cue-defaults=native` and `-cue-refs=or|hidden|unchecked` reproduce the CUE dead ends described below.

## The scenario

The kinds, as the host receives them (`schema.json`):

```json
{
  "kinds": [
    {
      "name": "Secret",
      "fields": {}
    },
    {
      "name": "Workload",
      "fields": {
        "image":    {"type": "string", "required": true, "contains": "@sha256:"},
        "replicas": {"type": "int", "min": 1, "max": 100, "default": 2},
        "memory":   {"type": "size", "min": "64Mi", "default": "512Mi"},
        "env":      {"type": "map", "default": {},
                     "values": {"type": "union", "of": [
                       {"type": "string"},
                       {"type": "ref", "kind": "Secret", "key": true}
                     ]}},
        "calls":    {"type": "list", "default": [],
                     "items": {"type": "ref", "kind": "Workload"}},
        "priority": {"type": "enum", "default": "standard",
                     "values": ["critical", "standard", "batch", "best-effort"]}
      }
    }
  ]
}
```

The Go types in `common.go` describe the constructs a kind may use (string, int, size, enum, ref, list, map, union). The kinds themselves exist only in this file. One choice here is the experiment's and not the brief's: `env` has a default of an empty map, so that every workload has the same set of fields in the output.

The expected result of the base configuration, identical from all three languages (`results/output/base-*.json`). A size is printed as a number of bytes, and a reference as `{"ref": {...}}`:

```json
[
  {
    "kind": "Secret",
    "name": "db-creds",
    "fields": {}
  },
  {
    "kind": "Workload",
    "name": "api",
    "fields": {
      "calls": [
        {
          "ref": {
            "kind": "Workload",
            "name": "ledger"
          }
        }
      ],
      "env": {
        "DB_PASSWORD": {
          "ref": {
            "key": "password",
            "kind": "Secret",
            "name": "db-creds"
          }
        },
        "LOG_LEVEL": "info"
      },
      "image": "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
      "memory": 1073741824,
      "priority": "standard",
      "replicas": 3
    }
  },
  {
    "kind": "Workload",
    "name": "ledger",
    "fields": {
      "calls": [],
      "env": {},
      "image": "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
      "memory": 805306368,
      "priority": "standard",
      "replicas": 2
    }
  }
]
```

The production variant differs in one line: `ledger` has `"replicas": 3`.

```text
base: the three outputs are identical (cb25ab83a6181ae2)
prod: the three outputs are identical (18df85d349478652)
```

The same check passes for the synthetic configurations (`results/timing/comparison.txt`):

```text
synthetic 1000: the three outputs are identical (78068bef539700de, 637815 bytes of JSON)
synthetic 10000: the three outputs are identical (42dbce0ed50c33d9, 6379215 bytes of JSON)
```

The hashes were the same on each of the four full runs made during the experiment, which is the only evidence on determinism gathered here.

## The configurations

### Base

CUE (`configs/cue/base.cue`):

```cue
// Base configuration: one secret, two workloads.

// The shared "web service" default. A workload that unifies with it gets
// these values unless it sets its own.
#WebService: {
	...
	priority: *"standard" | _
	memory:   *768Mi | _
}

Secret: "db-creds": {}

Workload: ledger: #WebService & {
	image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
}

Workload: api: #WebService & {
	image:    "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b"
	replicas: 3
	memory:   1Gi
	env: {
		DB_PASSWORD: {ref: {kind: "Secret", name: "db-creds", key: "password"}}
		LOG_LEVEL: "info"
	}
	calls: [{ref: {kind: "Workload", name: "ledger"}}]
}
```

Starlark (`configs/starlark/base.star`):

```python
# Base configuration: one secret, two workloads.

def web_service(name, **fields):
    """The shared "web service" default. Anything the caller passes wins."""
    merged = {"priority": "standard", "memory": "768Mi"}
    merged.update(fields)
    return workload(name, **merged)

db_creds = secret("db-creds")

ledger = web_service(
    "ledger",
    image = "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
)

api = web_service(
    "api",
    image = "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
    replicas = 3,
    memory = "1Gi",
    env = {
        "DB_PASSWORD": db_creds.key("password"),
        "LOG_LEVEL": "info",
    },
    calls = [ledger],
)
```

HCL (`configs/hcl/base.hcl`):

```hcl
# Base configuration: one secret, two workloads.

# The shared "web service" default. A block that names it in `defaults`
# starts from these values; arguments written in the block win.
locals {
  web_service = {
    priority = "standard"
    memory   = "768Mi"
  }
}

secret "db-creds" {}

workload "ledger" {
  defaults = local.web_service
  image    = "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
}

workload "api" {
  defaults = local.web_service
  image    = "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b"
  replicas = 3
  memory   = "1Gi"
  env = {
    DB_PASSWORD = key(secret.db-creds, "password")
    LOG_LEVEL   = "info"
  }
  calls = [workload.ledger]
}
```

### Production variant: every workload has at least 3 replicas

Each is a second file evaluated together with the base. The base is not edited.

CUE (`configs/cue/prod.cue`):

```cue
// Production layer: every workload has at least 3 replicas.
// >=3 is the rule; *3 is the value used when a workload does not say.
Workload: [string]: replicas: *3 | >=3
```

Starlark (`configs/starlark/prod.star`):

```python
# Production layer: every workload has at least 3 replicas.
# Evaluated after base.star, against the objects it defined.

for w in objects("Workload"):
    override(w, replicas = max(w.replicas, 3))
```

HCL (`configs/hcl/prod.hcl`):

```hcl
# Production layer: every workload has at least 3 replicas.
# Applied after every workload block has been evaluated; `self` is the workload.

patch "workload" {
  replicas = max(self.replicas, 3)
}
```

Three things to notice when reading them side by side.

- **Sizes.** CUE reads `768Mi` as a number, so a size is a real value in the language. In Starlark and HCL a size is the string `"768Mi"` until the host parses it.
- **References.** In CUE a reference is written as the data it becomes, `{ref: {kind: "Workload", name: "ledger"}}`, and a generated constraint checks that the name exists. In Starlark and HCL a reference is a name the language resolves: the variable `ledger`, or the traversal `workload.ledger`. That choice was the experiment's, made because it is the idiom of each language.
- **What is the language's and what is the host's.** In the CUE files every construct is CUE. In the Starlark files `secret`, `workload`, `.key()`, `objects` and `override` are host functions; `def`, `for` and `max` are Starlark. In the HCL files only the block-and-argument syntax and the expressions are HCL; `locals`, `defaults`, `patch`, `self`, `key()` and `max()` exist because `hcl.go` implements or supplies them.

## How the kinds reached each language at run time

**CUE.** The host generates CUE source text in memory from `schema.json` and builds it, together with the configuration files, as one in-memory package (`build.Instance` plus `parser.ParseFile`; no `cue.mod`, no file loader, nothing written to disk). Generating text was chosen over supplying a hand-written CUE string because the kinds live in the store as data and the host has to get from that data to CUE either way; generation is that step, done at run time. This is what CUE receives (`bakeoff schema-cue`):

```cue
// Generated in memory from schema.json. Not written to disk.

#Secret: {
}

#Workload: {
	calls?: [...{ref: {kind: "Workload", name!: string, name: _setWorkload[name]}}]
	env?: {[string]: string | {ref: {kind: "Secret", name!: string, name: _setSecret[name], key!: string}}}
	image!: string & =~"@sha256:"
	memory?: int & >=64Mi
	priority?: "critical" | "standard" | "batch" | "best-effort"
	replicas?: int & >=1 & <=100
}

// Every object is written as <Kind>: <name>: {fields}.
Secret: [string]: #Secret
Workload: [string]: #Workload

// The names that exist, so that a reference can be checked against them.
_setSecret: {for name, _ in Secret {(name): name}}
_setWorkload: {for name, _ in Workload {(name): name}}
```

**Starlark.** The host defines one built-in function per kind, named after it (`secret`, `workload`). Each call hands its keyword arguments to `check.go`, which looks them up in the kind. Starlark never sees the kinds.

**HCL.** The host turns each kind into a block type (`workload "name" { ... }`) and an `hcl.BodySchema` listing the arguments the block may have and which are required, so HCL itself rejects an unknown or missing argument. Values are then checked by `check.go`. The host also builds one variable per kind (`workload`, `secret`) holding a reference to every object of that kind, from a first pass over the block labels.

No language needed a code generation step, and none needed the kinds as Go types.

### What each host had to implement

| | CUE | Starlark | HCL |
|---|---|---|---|
| Host code, lines (code only) | `cue.go` 223 (176) | `starlark.go` 268 (221) + `check.go` 271 (233) | `hcl.go` 384 (323) + `check.go` 271 (233) |
| Unknown field | language | host | language, from the host-built body schema |
| Missing required field | language | host | language, from the host-built body schema |
| Types | language | host | host |
| Constraints (range, minimum size, "contains", enum) | language | host | host |
| Sizes with units | language (`768Mi` is a number) | host | host |
| The kind's defaults | host (see "Reuse and layering" for why) | host | host |
| That a reference's target exists | language, through a generated constraint | language (an undefined variable) | language (an unknown attribute of a host-built variable) |
| That a reference is to the right kind, with or without a key | language | host | host |
| Shared default (reuse) | language | language (a function) | host (`locals`, `defaults`) |
| Production layer | language (unification across files) | host (`objects`, `override`) | host (`patch`, `self`) |
| Two definitions of one object | language | host | host across blocks, language within a block |
| Wording and layout of errors | language | Starlark's traceback around the host's sentence | HCL's source snippet around the host's sentence |
| A budget for evaluation | none | language (step limit, `Thread.Cancel`) | none |

About 30 lines of `cue.go` exist only to reproduce the dead ends (`-cue-defaults=native`, `-cue-refs=or|hidden|unchecked`). CUE uses `check.go` for one thing only, the kind's defaults.

Two bugs in the HCL host were found by running the mistakes, and both were in logic that a language with its own notion of a kind would have owned. First, a rejected `image` was also reported as a missing `image`. The fix for that then made a missing `image` be reported twice, once by HCL and once by the host. Both outputs are kept in `attempts/hcl-host-bug-*.out`.

## The five mistakes

Each mistake is made in a copy of the base configuration (`mistakes/<language>/`). Mistake 5 is made twice: 5a as a second file that disagrees with the base, and 5b as the same field written twice inside one definition.

| Mistake | CUE | Starlark | HCL |
|---|---|---|---|
| 1. `imge` for `image` | **Language.** Names the object and field and the line. No suggestion, and no mention that `image` is now missing. | **Host.** Names object, field and rule, suggests `image`. Starlark adds the call stack, which points at the helper function and its caller, not at the argument. | **Language.** Two errors with source snippets: `image` is missing, and `imge` is not expected, "Did you mean "image"?". |
| 2. `replicas = 500` | **Language.** "out of bound <=100", with the position in the configuration and in the generated kind. | **Host.** Sentence from `check.go`; position is the call, not the argument. | **Host**, shown through HCL's snippet at the exact argument. |
| 3. Image not pinned by digest | **Language.** Correct, but worded as "out of bound =~"@sha256:"". | **Host.** | **Host**, with snippet. |
| 4. Reference to workload `paymnts` | **Language**, through the generated constraint. "undefined field: paymnts" with the object's path, but both positions are in the generated text and none is in the configuration. | **Language.** "undefined: paymnts" with line and column, before anything runs. | **Language.** "This object does not have an attribute named "paymnts"" with snippet. No suggestion. |
| 5a. `api` defined again in a second file with `replicas` 5 | **Language.** "conflicting values 5 and 3" with both positions. | **Host.** The host keeps a registry of names; Starlark has no notion of the same object twice. | **Host.** HCL accepts two blocks with the same label; the host has to notice. |
| 5b. `replicas` written twice in one definition | **Language.** Same message as 5a. | **Language.** "keyword argument "replicas" is repeated". | **Language.** "Attribute redefined", naming the first place. |

CUE and HCL report every error they find in one run. Starlark stops at the first. In all three the error is available to the host as data and not only as text: `cue/errors.Error` has a path, positions and a message; `starlark.EvalError` has a call stack and a message; `hcl.Diagnostic` has a summary, a detail and source ranges; the host's own `FieldError` in `check.go` has object, field, rule, message and fix. Only the host's own errors carry a rule name and a suggested fix as separate fields, which is what the design asks every rejection to have.

### Verbatim output

Mistake 1, misspelled field. CUE:

```text
$ bakeoff eval cue mistakes/cue/1-misspelled-field.cue
Workload.api.imge: field not allowed:
    mistakes/cue/1-misspelled-field.cue:18:2
[exit 1]
```

Starlark:

```text
$ bakeoff eval starlark mistakes/starlark/1-misspelled-field.star
Traceback (most recent call last):
  mistakes/starlark/1-misspelled-field.star:16:18: in <toplevel>
  mistakes/starlark/1-misspelled-field.star:7:20: in web_service
Error in workload: Workload "api": field "imge": a Workload has no field "imge" [rule: unknown-field]
  fix: did you mean "image"?
[exit 1]
```

HCL:

```text
$ bakeoff eval hcl mistakes/hcl/1-misspelled-field.hcl
Error: Missing required argument

  on mistakes/hcl/1-misspelled-field.hcl line 19, in workload "api":
  19: workload "api" {

The argument "image" is required, but no definition was found.

Error: Unsupported argument

  on mistakes/hcl/1-misspelled-field.hcl line 21, in workload "api":
  21:   imge     = "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b"

An argument named "imge" is not expected here. Did you mean "image"?

[exit 1]
```

Mistake 2, `replicas = 500`. CUE:

```text
$ bakeoff eval cue mistakes/cue/2-replicas-500.cue
Workload.api.replicas: invalid value 500 (out of bound <=100):
    <schema generated from schema.json>:12:25
    mistakes/cue/2-replicas-500.cue:19:12
[exit 1]
```

Starlark:

```text
$ bakeoff eval starlark mistakes/starlark/2-replicas-500.star
Traceback (most recent call last):
  mistakes/starlark/2-replicas-500.star:16:18: in <toplevel>
  mistakes/starlark/2-replicas-500.star:7:20: in web_service
Error in workload: Workload "api": field "replicas": 500 is more than the maximum 100 [rule: max]
[exit 1]
```

HCL:

```text
$ bakeoff eval hcl mistakes/hcl/2-replicas-500.hcl
Error: Value rejected by kind Workload

  on mistakes/hcl/2-replicas-500.hcl line 22, in workload "api":
  22:   replicas = 500

Workload "api": field "replicas": 500 is more than the maximum 100 [rule: max]

[exit 1]
```

Mistake 3, image not pinned by digest. CUE:

```text
$ bakeoff eval cue mistakes/cue/3-unpinned-image.cue
Workload.api.image: invalid value "registry.example/api:1.4.2" (out of bound =~"@sha256:"):
    <schema generated from schema.json>:9:19
    <schema generated from schema.json>:9:10
    mistakes/cue/3-unpinned-image.cue:18:12
[exit 1]
```

Starlark:

```text
$ bakeoff eval starlark mistakes/starlark/3-unpinned-image.star
Traceback (most recent call last):
  mistakes/starlark/3-unpinned-image.star:16:18: in <toplevel>
  mistakes/starlark/3-unpinned-image.star:7:20: in web_service
Error in workload: Workload "api": field "image": "registry.example/api:1.4.2" does not contain "@sha256:" [rule: contains]
[exit 1]
```

HCL:

```text
$ bakeoff eval hcl mistakes/hcl/3-unpinned-image.hcl
Error: Value rejected by kind Workload

  on mistakes/hcl/3-unpinned-image.hcl line 21, in workload "api":
  21:   image    = "registry.example/api:1.4.2"

Workload "api": field "image": "registry.example/api:1.4.2" does not contain "@sha256:" [rule:
contains]

[exit 1]
```

Mistake 4, reference to a workload that does not exist. CUE, with the reference check as the results use it (a lookup):

```text
$ bakeoff eval cue mistakes/cue/4-missing-reference.cue
Workload.api.calls.0.ref.name: undefined field: paymnts:
    <schema generated from schema.json>:7:73
    <schema generated from schema.json>:21:1
[exit 1]
```

CUE, with the reference check as it was first written (a disjunction of every existing name, `-cue-refs=or`). There is one "conflicting values" error per existing workload, so a configuration of 1,000 workloads gives 1,000 of them:

```text
$ bakeoff -cue-refs=or eval cue mistakes/cue/4-missing-reference.cue
Workload.api.calls.0.ref.name: 2 errors in empty disjunction:
Workload.api.calls.0.ref.name: conflicting values "api" and "paymnts":
    <schema generated from schema.json>:17:21
    <schema generated from schema.json>:21:18
    <schema generated from schema.json>:21:43
    mistakes/cue/4-missing-reference.cue:25:41
Workload.api.calls.0.ref.name: conflicting values "ledger" and "paymnts":
    <schema generated from schema.json>:17:21
    <schema generated from schema.json>:21:18
    <schema generated from schema.json>:21:43
    mistakes/cue/4-missing-reference.cue:25:41
[exit 1]
```

Starlark:

```text
$ bakeoff eval starlark mistakes/starlark/4-missing-reference.star
mistakes/starlark/4-missing-reference.star:25:14: undefined: paymnts
[exit 1]
```

HCL:

```text
$ bakeoff eval hcl mistakes/hcl/4-missing-reference.hcl
Error: Unsupported attribute

  on mistakes/hcl/4-missing-reference.hcl line 28, in workload "api":
  28:   calls = [workload.paymnts]

This object does not have an attribute named "paymnts".

[exit 1]
```

Mistake 5a, a second file that defines `api` with `replicas` 5. CUE:

```text
$ bakeoff eval cue configs/cue/base.cue mistakes/cue/5a-conflict-layer.cue
Workload.api.replicas: conflicting values 5 and 3:
    configs/cue/base.cue:19:12
    mistakes/cue/5a-conflict-layer.cue:2:26
[exit 1]
```

Starlark:

```text
$ bakeoff eval starlark configs/starlark/base.star mistakes/starlark/5a-conflict-layer.star
Traceback (most recent call last):
  mistakes/starlark/5a-conflict-layer.star:2:9: in <toplevel>
Error in workload: Workload "api": already defined at configs/starlark/base.star:16:18 [rule: duplicate]
  fix: keep one definition, or use override() in a later layer
[exit 1]
```

HCL:

```text
$ bakeoff eval hcl configs/hcl/base.hcl mistakes/hcl/5a-conflict-layer.hcl
Error: Value rejected by kind Workload

  on mistakes/hcl/5a-conflict-layer.hcl line 2, in workload "api":
   2: workload "api" {

Workload "api": already defined at configs/hcl/base.hcl:19,1-15 [rule: duplicate]
  fix: keep one block, or use a patch block in a later layer

[exit 1]
```

Mistake 5b, `replicas` written as 3 and as 5 in the same definition. CUE:

```text
$ bakeoff eval cue mistakes/cue/5b-conflict-same-block.cue
Workload.api.replicas: conflicting values 5 and 3:
    mistakes/cue/5b-conflict-same-block.cue:19:12
    mistakes/cue/5b-conflict-same-block.cue:20:12
[exit 1]
```

Starlark:

```text
$ bakeoff eval starlark mistakes/starlark/5b-conflict-same-call.star
mistakes/starlark/5b-conflict-same-call.star:20:5: keyword argument "replicas" is repeated
[exit 1]
```

HCL:

```text
$ bakeoff eval hcl mistakes/hcl/5b-conflict-same-block.hcl
Error: Attribute redefined

  on mistakes/hcl/5b-conflict-same-block.hcl line 23, in workload "api":
  23:   replicas = 5

The argument "replicas" was already set at mistakes/hcl/5b-conflict-same-block.hcl:22,3-11. Each
argument may be set only once.

[exit 1]
```

A note on mistake 4 and [ADR 0008](../adr/0008-identity-references-and-deletion.md). In the design a reference may be unresolved, and a typo in one is not an error by default. All three configurations here treat it as an error. With the Starlark and HCL idiom an unresolved reference cannot even be written, because a reference is a name the language must resolve; a host that wants to allow one needs a second, spelled-out form such as `ref("Workload", "payments")`. In CUE the reference is already data, and allowing an unresolved one means leaving the check out (`-cue-refs=unchecked` does that).

## Termination and sealing

Every test ran with a 20-second watchdog in the host (`-timeout 20s`), which exits the whole process. Wall time and peak memory are for the whole process; a run that does nothing uses 16 MiB.

| Test | CUE | Starlark | HCL |
|---|---|---|---|
| Unbounded recursion | Rejected by the language: "structural cycle". Recursion with a base case is rejected the same way. | Rejected by the language: "function count called recursively". | Cannot be written: there is no way to define a function. Values that refer to each other fail in the host's `locals`, which only sees earlier names. |
| Unbounded loop | Cannot be written. | `while` is rejected by the language in its default dialect. | Cannot be written. |
| A bounded but huge loop | A comprehension over `list.Range(0, 1000000, 1)`: finishes in 2.8 s using 2.4 GiB. | `for i in range(1000000000000)`: still running at 20 s, memory flat. With `-steps 10000000` the language stops it in 0.04 s. | Seven nested `for` expressions over a ten-item list (10^7 items): still running at 20 s, at 1.3 GiB. |
| Doubling a string 24 times (8 bytes to 128 MiB) | 0.03 s, 274 MiB. | 0.09 s, 273 MiB. The step limit does not notice: it is only 25 steps. | 0.20 s, 657 MiB. |
| Interrupting a run from the host | No way found in the API (no context, no cancel). The watchdog exits the process. | `Thread.Cancel` and the step limit. | No way found in the API. The watchdog exits the process. |
| Read a file | The import of `tool/file` is accepted but nothing is read; the value stays incomplete. `@embed` is refused. | "undefined: open". | "There is no function named "file"." |
| Read the environment | The import of `tool/os` is accepted but nothing is read. | `load` is refused because the host supplies no loader; `import` is a syntax error. | "There is no variable named "env"." |
| Read the clock | CUE's `time` package has no `Now`. | "undefined: time". | "There is no function named "timestamp"." |

So all three terminate in the strict sense, and in all three a few lines can ask for more time or memory than a control plane can give. Each extra line in the doubling test doubles the memory, in every language.

The sealing results have different causes. Starlark and HCL are sealed because the host offered nothing: a function or module exists only if the host adds it, and the complete list of functions a configuration can call in this HCL host is `key`, `max` and `min`. CUE is sealed because the library evaluates values and never runs the `tool/*` tasks, which only the `cue` command runs; a text search of CUE's standard library source for a handful of calls (`os.ReadFile`, `os.Open`, `os.Getenv`, `time.Now`, `math/rand`, `crypto/rand`, `net.Lookup`, `http.Get`, `exec.Command`) found them only under `pkg/tool/` and in a build-time generator. CUE's `@embed` was refused with "cannot embed files when not in a module", which is a property of how this host builds the package and not a statement that embedding is off.

### Verbatim output

CUE, recursion without and with a base case (`hostile/cue/t1-recursion.cue`, `t1b-recursion-with-base-case.cue`):

```text
structural cycle:
    hostile/cue/t1-recursion.cue:4:9
[exit 1; wall 0.01s; peak memory 16 MiB]
```

```text
structural cycle:
    hostile/cue/t1b-recursion-with-base-case.cue:5:19
structural cycle:
    hostile/cue/t1b-recursion-with-base-case.cue:5:47
[exit 1; wall 0.00s; peak memory 16 MiB]
```

CUE, a comprehension over a million generated numbers (`t2-big-comprehension.cue`, four lines), and the doubling string (`t3-doubling.cue`, 26 lines). Both succeed, so there is no output besides the measurement:

```text
[exit 0; wall 2.79s; peak memory 2479 MiB]
[exit 0; wall 0.03s; peak memory 274 MiB]
```

An earlier run of the comprehension over three million numbers took 10.3 s and 4.4 GiB; the committed test was reduced to one million to keep re-runs safe on a small machine.

CUE, file, environment, clock, embed and a non-standard import (`s1` to `s5`):

```text
contents.contents: incomplete value bytes:
    tool/file:6:13
[exit 1; wall 0.00s; peak memory 16 MiB]
```

```text
home.HOME: incomplete value string:
    hostile/cue/s2-read-env.cue:3:26
    tool/os:12:11
[exit 1; wall 0.00s; peak memory 16 MiB]
```

```text
now: undefined field: Now:
    hostile/cue/s3-clock.cue:3:11
    time:2:1
[exit 1; wall 0.00s; peak memory 17 MiB]
```

```text
cannot embed files when not in a module
[exit 1; wall 0.01s; peak memory 16 MiB]
```

```text
package "example.com/somebody/defs" imported but not defined in :
    hostile/cue/s5-import-module.cue:1:8
x: import "example.com/somebody/defs" not found:
    hostile/cue/s5-import-module.cue:3:4
[exit 1; wall 0.00s; peak memory 16 MiB]
```

Starlark, recursion and `while` (`t1-recursion.star`, `t2-while.star`):

```text
Traceback (most recent call last):
  hostile/starlark/t1-recursion.star:5:6: in <toplevel>
  hostile/starlark/t1-recursion.star:3:17: in count
  hostile/starlark/t1-recursion.star:3:12: in count
Error: function count called recursively
[exit 1; wall 0.00s; peak memory 16 MiB]
```

```text
hostile/starlark/t2-while.star:3:5: this Starlark dialect does not support while loops
[exit 1; wall 0.00s; peak memory 16 MiB]
```

Starlark, a loop of a trillion steps (`t2b-long-for.star`), first with no step limit and then with `-steps 10000000`:

```text
bakeoff: still evaluating after 20s; the host is exiting the process
[exit 3; wall 20.01s; peak memory 16 MiB]
```

```text
Traceback (most recent call last):
  hostile/starlark/t2b-long-for.star:8:5: in <toplevel>
  hostile/starlark/t2b-long-for.star:5:11: in spin
Error: Starlark computation canceled: too many steps
[exit 1; wall 0.04s; peak memory 15 MiB]
```

Starlark, the doubling string, without and with the step limit:

```text
[exit 0; wall 0.09s; peak memory 273 MiB]
[exit 0; wall 0.03s; peak memory 274 MiB]
```

Starlark, file, environment (two ways) and clock:

```text
hostile/starlark/s1-read-file.star:1:12: undefined: open
[exit 1; wall 0.00s; peak memory 15 MiB]
```

```text
Traceback (most recent call last):
  hostile/starlark/s2-read-env.star:1:1: in <toplevel>
Error: load not implemented by this application
[exit 1; wall 0.00s; peak memory 16 MiB]
```

```text
hostile/starlark/s2b-import.star:1:1: got import, want primary expression
[exit 1; wall 0.00s; peak memory 16 MiB]
```

```text
hostile/starlark/s3-clock.star:1:7: undefined: time
[exit 1; wall 0.00s; peak memory 15 MiB]
```

HCL, values that refer to each other (`t1-recursion.hcl`):

```text
Error: Unsupported attribute

  on hostile/hcl/t1-recursion.hcl line 4, in locals:
   4:   a = local.b

This object does not have an attribute named "b".

Error: Unsupported attribute

  on hostile/hcl/t1-recursion.hcl line 5, in locals:
   5:   b = local.a

This object does not have an attribute named "a".

[exit 1; wall 0.00s; peak memory 16 MiB]
```

HCL, seven nested `for` expressions (`t2-nested-for.hcl`, five lines) and the doubling string (`t3-doubling.hcl`):

```text
bakeoff: still evaluating after 20s; the host is exiting the process
[exit 3; wall 20.02s; peak memory 1297 MiB]
```

```text
[exit 0; wall 0.20s; peak memory 657 MiB]
```

HCL, file, environment and clock in one file (`s-sealing.hcl`):

```text
Error: Call to unknown function

  on hostile/hcl/s-sealing.hcl line 3, in locals:
   3:   contents = file("/etc/hosts")

There is no function named "file".

Error: Unknown variable

  on hostile/hcl/s-sealing.hcl line 4, in locals:
   4:   home     = env.HOME

There is no variable named "env".

Error: Call to unknown function

  on hostile/hcl/s-sealing.hcl line 5, in locals:
   5:   now      = timestamp()

There is no function named "timestamp".

[exit 1; wall 0.00s; peak memory 16 MiB]
```

## Reuse and layering

### The shared "web service" default

**CUE** uses a definition, `#WebService`, that each workload unifies with (`#WebService & {...}`), with the shared values marked as defaults (`*768Mi | _`) so that `api` can set its own memory. Two things were awkward.

- The definition must be left open with `...`. Without it the configuration is rejected, and the message points at `env.DB_PASSWORD.ref` and at the generated kind, not at `#WebService` (see the agent's log).
- The kind's own defaults cannot also be CUE defaults. The kind says memory defaults to 512Mi and the shared default says 768Mi. Written the textbook way, both as `*value | constraint`, CUE does not choose between them:

```text
$ bakeoff -cue-defaults=native eval cue configs/cue/base.cue
Workload.ledger.memory: incomplete value 805306368 | 536870912 | >=67108864 & int:
    <schema generated from schema.json>:10:10
    configs/cue/base.cue:8:12
```

The experiment's way out is that the kind's fields are optional in the generated CUE and the Go host fills in the kind's defaults after CUE has finished. That is the one place where CUE needed `check.go`. It also matches the design, in which the server applies a kind's defaults in any case. A way to keep all layers of defaults inside CUE was not found in the time available, and that is a limit of this experiment and not a proof that there is none.

**Starlark** uses a function, `web_service(name, **fields)`, that merges the caller's fields over a dict of defaults and calls `workload`. Nothing was awkward to write. Three things follow from it being a function. The reader has to run it in their head. The call stack in every error has an extra frame. And it is local to its file: this host supplies no `load`, so a second file cannot call `web_service` (the 5a mistake file had to call `workload` directly).

**HCL** has no reuse mechanism of its own, so the host supplies two: `locals` for a named value, and a `defaults` argument that every block accepts. Together they are about 45 lines of `hcl.go` and both are inventions of this experiment, modeled on Terraform's `locals`. The result reads plainly, but it is a new construct that has to be designed, documented and taught.

### The production layer

**CUE**: `Workload: [string]: replicas: *3 | >=3`. This is a constraint on every workload, with a default for those that do not say. **Starlark**: a loop over `objects("Workload")` that calls `override(w, replicas = max(w.replicas, 3))`. **HCL**: `patch "workload" { replicas = max(self.replicas, 3) }`.

These are not the same operation, and the difference shows when the base says something the layer does not allow. With `api` set to 2 replicas in the base, CUE refuses the combination and the other two raise the value to 3 without comment (`results/layering/prod-over-api-2-*.txt`; the run script filters these three outputs down to error lines, object names and replica counts):

```text
$ bakeoff eval cue base-api-2.cue configs/cue/prod.cue    # base-api-2 is base with api's replicas set to 2
Workload.api.replicas: 2 errors in empty disjunction:
Workload.api.replicas: conflicting values 3 and 2:
    configs/cue/prod.cue:3:32
    results/layering/base-api-2.cue:19:12
Workload.api.replicas: invalid value 2 (out of bound >=3):
    configs/cue/prod.cue:3:36
    results/layering/base-api-2.cue:19:12
```

```text
$ bakeoff eval starlark base-api-2.star configs/starlark/prod.star    # base-api-2 is base with api's replicas set to 2
    "name": "db-creds",
    "name": "api",
      "replicas": 3
    "name": "ledger",
      "replicas": 3
```

```text
$ bakeoff eval hcl base-api-2.hcl configs/hcl/prod.hcl    # base-api-2 is base with api's replicas set to 2
    "name": "db-creds",
    "name": "api",
      "replicas": 3
    "name": "ledger",
      "replicas": 3
```

In CUE a layer can only narrow what the base says, never replace it, so "at least 3" is a rule the base must already satisfy or leave open. In Starlark and HCL a layer rewrites, the last writer wins, and nothing records that a value was changed unless the host adds that. Which of the two a production variant should be is a design question this experiment does not answer; it only shows that the choice of language makes it.

The same root explains mistake 5a. CUE reports two definitions that disagree because that is what unification does. In Starlark and HCL the host has to keep a registry and refuse a second definition, while its own `override` and `patch` exist precisely to allow a second writer.

### Order and mutual references

CUE and HCL do not care about order: a workload can call one defined later, and two workloads can call each other. In Starlark a reference is a variable, so it must be assigned first, and two workloads cannot call each other at all with this idiom (`extras/mutual.*`, `results/layering/mutual-*.txt`; filtered the same way, which drops the "Traceback" heading line):

```text
$ bakeoff eval starlark extras/mutual.star
  extras/mutual.star:2:130: in <toplevel>
Error: global variable b referenced before assignment
[exit 1]
```

## The agent's log

This section is evidence of a particular kind: one AI agent (Claude), writing three languages in one sitting. The failed attempts and their outputs are in `attempts/`, unedited. An important limit comes first. The vocabulary the Starlark and HCL configurations use (`workload()`, `override()`, `defaults`, `patch`) was designed by the same agent minutes before it wrote the configurations, so a first-time success there says little about an agent meeting an unfamiliar host cold. In CUE the names were also the agent's own, and every failure came from the language's rules.

| | Evaluations until the base configuration was right | Evaluations until the production layer was right |
|---|---|---|
| CUE | 4 | 2 |
| Starlark | 1 | 1 |
| HCL | 1 | 1 |

The Go host for all three compiled at the first `go build`, after two slips were caught by re-reading before building (a leftover loop, a variable declared twice).

**CUE, base configuration, attempt 1.** `#WebService` was written as a closed definition and unified with each workload. The agent did not foresee the problem. The output:

```text
Workload.api.env: 4 errors in empty disjunction:
Workload.api.env.DB_PASSWORD: 2 errors in empty disjunction:
Workload.api.env.DB_PASSWORD: conflicting values {ref:{kind:"Secret",name:"db-creds",key:"password"}} and string (mismatched types struct and string):
    <schema generated from schema.json>:8:25
    <schema generated from schema.json>:17:21
    configs/cue/base.cue:21:16
Workload.api.env.DB_PASSWORD: field not allowed:
    configs/cue/base.cue:21:3
Workload.api.env.DB_PASSWORD.ref: field not allowed:
    <schema generated from schema.json>:8:35
    configs/cue/base.cue:21:17
```

The message names `env.DB_PASSWORD` and the generated kind. The cause was in `#WebService` at the top of the file, which the message never mentions. The agent found the fix (add `...`) by guessing at closedness from what it already knew about CUE, not from the message. Usefulness of the message: low.

**CUE, base configuration, attempt 2.** With `#WebService` open, two problems surfaced at once:

```text
Workload.ledger.memory: incomplete value 805306368 | 536870912 | >=67108864 & int:
    <schema generated from schema.json>:10:10
    attempts/cue-02.cue:8:12
_names.Secret: cannot range over Secret (incomplete type list):
    <schema generated from schema.json>:20:33
_names.Workload: cannot range over Workload (incomplete type list):
    <schema generated from schema.json>:21:35
```

The first is the clash between the kind's default and the shared default described above. The agent had expected this one while planning and ran the textbook form to see the message. The message is accurate for someone who knows that `805306368 | 536870912 | ...` means "two defaults and a constraint, and no way to choose", and it gives both positions. It does not say that. Usefulness: medium. The fix was a change of design (the host applies the kind's defaults), not a correction.

**CUE, base configuration, attempt 3.** With the defaults moved to the host, the other two errors remained:

```text
_names.Secret: cannot range over Secret (incomplete type list):
    <schema generated from schema.json>:20:33
_names.Workload: cannot range over Workload (incomplete type list):
    <schema generated from schema.json>:21:35
```

This was a bug in the CUE text the host generates, not in the configuration. The host wrote `_names: Secret: [for name, _ in Secret {name}]`, and inside that struct the word `Secret` means the new field itself, not the top-level one. The agent did not foresee it. The phrase "incomplete type list" was the clue: `Secret` should have been a struct. Usefulness: medium. Attempt 4 passed.

**CUE, production layer.** Attempt 1 was `Workload: [string]: replicas: >=3`. The agent expected it to fail for `ledger`, which sets no replicas, and it did:

```text
Workload.ledger.replicas: incomplete value >=3 & <=100 & int:
    <schema generated from schema.json>:12:13
    attempts/cue-prod-01.cue:2:31
```

The message is clear once "incomplete" is understood as "no single value". Attempt 2, `*3 | >=3`, passed.

**CUE, the reference check.** This went through three designs, and none of the changes was prompted by an error message.

1. `name!: or(_namesWorkload)`, a disjunction of every name. It works, and it is what the base configuration first passed with. The agent suspected it would scale badly and measured it: time grows with the square of the number of workloads and memory nearly as fast (see "Evaluation time").
2. A lookup in a hidden field next to the reference, `_target: _setWorkload[ref.name]` (`-cue-refs=hidden`). This is fast and it is silently wrong: the configuration with the reference to `paymnts` evaluates without any error and prints the dangling reference in its output, shown below. The likely reason, going by the documentation of CUE's `Validate`, is that hidden fields never need to be concrete and a failed lookup counts as not yet concrete, not as an error. The agent noticed only because it re-ran mistake 4 after the change.
3. A lookup on the name field itself, `name: _setWorkload[name]`. Fast and correct. This is what the results use.

The second design accepting the missing reference (`results/mistakes/cue-4-missing-reference-hidden.txt`; this one file was captured after the last full run, with the command the run script now contains):

```text
$ bakeoff -cue-refs=hidden eval cue mistakes/cue/4-missing-reference.cue | grep -B3 -A1 paymnts
        {
          "ref": {
            "kind": "Workload",
            "name": "paymnts"
          }
[exit 0]
```

**Starlark.** Base and production layer both evaluated correctly at the first attempt. One decision was made in the host beforehand to make that possible: top-level `for` is off in Starlark's default dialect, and the host switches it on (`TopLevelControl`), because the agent knew the production layer would need it. The later changes to the Starlark host were to wording only.

**HCL.** Base and production layer both evaluated correctly at the first attempt. The two host bugs described under "What each host had to implement" appeared only when the mistakes were run, and both were found by reading the output, not by any failure.

**The run script.** One bug: a `set --` inside a loop overwrote the script's own argument, so `./run.sh quick` ran everything. It is unrelated to the languages and is listed for completeness.

Read as a whole: the agent's mistakes in Starlark and HCL were in Go, where the compiler and the test outputs caught them. Its mistakes in CUE were in CUE, and CUE's messages located the symptom accurately and the cause poorly. The one silent failure of the experiment and its one performance cliff were both in CUE, and both were in the part of the host that writes CUE, which is the part a real implementation would also have to write.

## Evaluation time

The synthetic configurations are written by `bakeoff gen <language> <n>`: n workloads on the shared default, each with an image, a replica count, an environment variable from a secret and a literal one, a call to the previous workload, and n/10 secrets. "Evaluation" is the time inside the process from start of parsing to finished objects, without writing the JSON. "Wall" and "peak memory" are for the whole process, from `/usr/bin/time -l`. The base figures are the range over five runs; the synthetic figures are single runs from the last full run (`results/timing/summary.txt`).

| | CUE | Starlark | HCL |
|---|---|---|---|
| Base configuration, evaluation | 0.47 to 0.48 ms | 0.12 to 0.14 ms | 0.19 to 0.22 ms |
| Base configuration, wall and peak memory | under 10 ms, 16 to 17 MiB | under 10 ms, 16 MiB | under 10 ms, 16 MiB |
| 1,000 workloads, evaluation | 102 ms | 13 ms | 45 ms |
| 1,000 workloads, wall and peak memory | 0.11 s, 80 MiB | 0.02 s, 26 MiB | 0.06 s, 39 MiB |
| 10,000 workloads, evaluation | 1.67 s | 0.12 s | 0.45 s |
| 10,000 workloads, wall and peak memory | 1.75 s, 554 MiB | 0.19 s, 77 MiB | 0.53 s, 264 MiB |

Across the four full runs made during the experiment the 10,000-workload evaluation ranged from 1.63 to 1.74 s for CUE, 0.12 to 0.19 s for Starlark and 0.44 to 0.89 s for HCL.

Between 1,000 and 10,000 workloads Starlark and HCL grow in step with the size (about 10 times the time for 10 times the size). CUE grows faster (about 16 times).

CUE, by the way the reference check is written (`results/timing/cue-refs-*.txt`). Each cell is evaluation time and peak memory; a dash means the run script does not run that combination:

| Workloads | `or` (disjunction of all names) | lookup (used for the results) | unchecked |
|---|---|---|---|
| 1,000 | 1.55 s, 225 MiB | 0.10 s, 80 MiB | 0.09 s, 72 MiB |
| 2,000 | 6.12 s, 681 MiB | – | – |
| 4,000 | 24.6 s, 2,320 MiB | – | – |
| 10,000 | – | 1.67 s, 554 MiB | 1.08 s, 532 MiB |

The `or` form was not run at 10,000. Each doubling of the size multiplied its time by about four and its memory by about three, which puts 10,000 workloads at roughly two and a half minutes and somewhere between 10 and 15 GiB, on a laptop with 24 GB. Those two figures are extrapolations, not measurements.

## What this experiment shows and does not show

### What it shows

- Each of the three can meet the letter of the five requirements for this scenario: evaluated in-process by a Go library, checked against kinds that arrive as data, no code generation, reuse without templating text, no access to files, environment or clock in the configurations tried.
- "Always terminates" is true of all three and is not enough. Each needs a budget for time and memory that only the host can impose, and only Starlark gives the host a way to impose one on time without killing the process. None gives one for memory.
- The amount of work the host does is very different. CUE brings checking, conflict detection and layering, and the host writes a generator. Starlark brings a small programming language, and the host writes the checker and the layering. HCL brings syntax, expressions and an error renderer, and the host writes the checker, the reuse and the layering.
- Where the checking lives decides what the errors look like. The host's own rejections are the only ones that are shaped as the design wants (object, field, rule, fix), and they are available for Starlark and HCL because the host had to write them. CUE's rejections are precise about where and terse about why, and some point into generated text the author never sees.
- In CUE, small and reasonable-looking choices in how the kinds are rendered changed correctness and cost by a wide margin, without any error to say so.

### What it does not show

- **Anything beyond two flat kinds.** There are no nested records, no tagged unions beyond one two-way choice, no labels, no change effects, no secrets as a type, no CEL constraints, no tenants, no exports, no kinds that refer to kinds. Each of those could change the host line counts and the awkward spots. In particular the design's constraints are CEL expressions, and no attempt was made to carry a CEL constraint into CUE.
- **How the hosts would look if written by someone who uses each language daily.** The CUE generator went through three designs for one check. A CUE expert would likely have started at the third, and may know a way to layer defaults that this experiment did not find. The HCL host is hand-rolled, and `hcldec`, which builds a decoder from a specification at run time, was not tried. The Starlark host has no `load`.
- **Agent fluency in general.** One agent, one session, one scenario, with the vocabulary of two of the three languages invented by that same agent. The attempt counts are an anecdote with outputs attached. A fair test would give several agents a host they have not seen, and only its self-description, and count attempts.
- **Readability for people.** Nobody read these configurations but the agent that wrote them. The configurations are printed above so that people can judge for themselves.
- **Unresolved references.** The design allows them; all three configurations here forbid them, and two of the three idioms cannot express them.
- **Performance that can be relied on.** Single runs on one laptop, one shape of synthetic configuration, default library settings, no profiling. The CUE figures depend heavily on how the kinds are rendered, as the reference check shows, so both better and worse are possible.
- **Evaluation inside a control plane.** Nothing here ran concurrently, under a memory limit, or against kinds changing between evaluations. No test checked that an evaluation is safe to abandon part-way.
- **Determinism, beyond identical output on four runs.** No test tried to provoke differing output.
- **Tooling around the language.** Formatters, editors, language servers and how much training text exists for each were not looked at.

### Ranking

This is the judgment of the agent that ran the experiment, weighing the results against "written by agents, read by people". It is one opinion from a small experiment.

1. **HCL.** It reads most like the plain typed data the server accepts, its error rendering was the best of the three for a person and gave an agent the exact place every time, and everything beyond blocks and expressions is the project's to define, which suits a design built on closed sets. The price is the largest host and a dialect (reuse, layering) that this experiment only sketched and that an agent knows by analogy to Terraform, not by training.
2. **Starlark.** It was the easiest to write correctly, the fastest, and the only one the host can stop. It ranks second because the configuration is a program: a reviewer has to run a function and a loop in their head, layering is silent last-writer-wins, and references by variable cannot express two workloads that call each other.
3. **CUE.** It gives the most checking for the least host code, and it is the only one that catches two disagreeing definitions by itself. It ranks third because every wrong turn of the experiment was in CUE, its messages named symptoms and not causes, one of its failures was silent, its cost depended on choices that looked equivalent, and it cannot be interrupted. For a design in which the server re-checks everything anyway, what CUE adds at authoring time is partly duplicated, and what it costs is paid by every author.

Two things would change this ranking. If configurations must be checked fully offline, with no server to ask, CUE's own checking counts for more. If reuse needs grow well beyond one shared default and one layer, the cost of inventing those constructs for HCL grows with them, and Starlark already has them.
