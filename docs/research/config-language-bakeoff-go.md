# Configuration language bake-off: the Go arm

Compiled on 2026-12-08. This file reports a small hands-on experiment for the choice of authoring language in [the design sketch](../design.md) ("Authoring"). It runs the scenario of [the TypeScript arm](config-language-bakeoff-typescript.md), with the same kinds, the same base and production configurations, the same five mistakes and the same measures, in Go, evaluated inside a Go program by the yaegi interpreter. The current decision is [ADR 0016](../adr/0016-typescript-as-the-authoring-language.md); this note does not change it. Terms follow [CONTEXT.md](../../CONTEXT.md). The code, the configurations and every captured output are in [experiments/config-bakeoff-go](../../experiments/config-bakeoff-go/).

Sourcing: every output in a code block was produced by the code in that folder on the date above, and blocks that begin with a `$ goconf` or `$ go vet` command are pasted from a file under `results/`, except where marked as an excerpt. Figures for TypeScript are read from the TypeScript note and its `results/` folder, not measured again, except that the 1,000-workload output was compared byte for byte by `run.sh`. The experiment was written and run by an AI agent (Claude) in about an hour, as [AGENTS.md](../../AGENTS.md) asks of a comparison at this stage.

## Summary

- **It works, with care.** A 9.7 MiB Go binary reads the kinds as data, generates a Go package from them, type-checks the configuration with `go/types` from Go's standard library, runs it in yaegi and validates the result with the TypeScript arm's validator. The JSON is byte-identical to the TypeScript arm's for the base and production configurations in both styles and for 1,000 synthetic workloads.
- **yaegi mis-handles ordinary Go, sometimes silently.** A probe ran 26 small programs. Four test sealing and `panic` and behaved as intended. Of the other 22, ten went wrong. Six are refusals (`max`, `min`, `clear`, range over a function, two generic functions). Three are wrong answers with no error: a type switch on a value held in `any` matched the wrong case or none, and a field read through a generic call returned 0 instead of 3. A goroutine with a channel crashed the interpreter. The generated package had to avoid all of them.
- **Type checking needs no toolchain, which TypeScript cannot match today.** `go/types` is a library. The binary type-checks 10,000 workloads in 0.13 s, with messages identical to `go vet`'s; TypeScript's native checker took 3.6 s and is a separate executable. Running the check before evaluation also covers for yaegi, which accepted one ill-typed program that `go/types` rejects.
- **The early checks are weaker than TypeScript's.** Go types caught the misspelled field, the missing handle and the duplicate field, as TypeScript's did. They miss the unpinned image and an enum typo written as a string, which TypeScript's literal types catch, and Go's zero values make "not written" and "written as zero" the same thing. The Go host rejects all five mistakes in their plain forms, as in the TypeScript arm.
- **Sealing is stronger by default; the budget is weaker.** With no compiled packages exposed, interpreted code cannot import anything, `unsafe` and `reflect` included. The time limit works. There is no memory limit and no call-depth limit: unbounded recursion ends the whole process with a Go runtime crash, which cannot be caught. A goroutine can outlive the evaluation.
- **The configuration reads like Go, which is to say more verbose.** Enums are constants, unions need a wrapper (`kinds.Str("info")`), and the shared default is a method call (`web.With(...)`) because Go has no spread.
- **Recommendation: keep TypeScript for configuration.** Go as the language for tools, controllers and the host, where it already is. The reasons and what would change this are at the end.

## What was built

One Go module, `experiments/config-bakeoff-go`, builds one program, `goconf`.

| File | Lines | What it is |
|---|---|---|
| `schema.go` | 166 | Loading the kinds from JSON; sizes with units. Copied unchanged from the TypeScript arm. |
| `validate.go` | 502 | The judgment, in Go. Copied from the TypeScript arm; one message changed (`override()` to `.Override()`). |
| `gen.go` | 411 | The Go package `kinds`, generated from the kinds. |
| `engine.go` | 245 | The in-memory source tree, positions, running in yaegi under a budget. |
| `check.go` | 83 | Type checking with `go/types`, inside the binary. |
| `main.go` | 203 | Command line, and the synthetic generator. |
| `stdlib.go`, `nostdlib.go` | 26 | yaegi's standard library, linked only with `-tags stdlib`, for the sealing comparison. |
| `probe/main.go` | 143 | Small programs that test what yaegi supports. |

The kinds reach the program as data: it reads `../config-bakeoff/schema.json`, as the TypeScript arm does.

The steps of `goconf eval configs/plain/prod`:

1. **Read the kinds** from `schema.json`.
2. **Generate** the package `cfg/kinds` as Go source, in memory. It records what the configuration declares and judges nothing.
3. **Type-check** the entry package and everything it imports with `go/types`, against the generated package. An import outside the configuration's own module is an error here.
4. **Add positions.** Each call `kinds.NewWorkload(...)` becomes `kinds.NewWorkloadAt("file:line:col", ...)`, and each `.Override(...)` becomes `.OverrideAt(...)`. Text is inserted inside the line, so line numbers in yaegi's own errors stay right. This replaces esbuild's source map: yaegi gives a host function no way to ask where it was called from.
5. **Run** the package in yaegi with `import _ "cfg/plain/prod"`, which runs the package-level declarations and `init` functions of it and of everything it imports.
6. **Validate in Go**, with the TypeScript arm's validator, and **print** the objects as JSON.

A configuration is a Go module named `cfg`: a `go.mod`, the generated `kinds/kinds.go` (written by `goconf init`, for editors and the Go toolchain; the evaluator never reads it), and one package per configuration. The production layer is a package that imports the base package.

### Commands and versions

```sh
cd experiments/config-bakeoff-go
nice -n 19 go build -p 2 -o goconf .
./goconf eval configs/plain/base      # JSON on stdout
./goconf eval configs/plain/prod      # the production layer imports the base
./goconf check configs/plain/prod     # type check only
./goconf init configs                 # write configs/kinds/kinds.go for editors
./run.sh                              # rewrite everything under results/
```

| Component | Version |
|---|---|
| Go | 1.26.5 darwin/arm64 |
| `github.com/traefik/yaegi` | v0.16.3, the latest tag on 2026-12-08. Its `go.mod` says `go 1.21`, and its standard library symbols are generated for Go 1.21 and 1.22. |

## The generated package

Excerpt of `goconf types` (the full output is `configs/kinds/kinds.go`):

```go
// Size is a quantity of bytes. Write it with a unit: 512 * kinds.Mi.
type Size int64

const (
	Ki Size = 1 << 10
	Mi Size = 1 << 20
	Gi Size = 1 << 30
	...
)

// Str is a plain string, for a field that accepts a string or something else.
type Str string

// WorkloadEnvValue is one of: Str, SecretKey.
type WorkloadEnvValue interface{ isWorkloadEnvValue() }

func (Str) isWorkloadEnvValue()       {}
func (SecretKey) isWorkloadEnvValue() {}

// Priority is one of: critical, standard, batch, best-effort.
type Priority string

const (
	PriorityCritical   Priority = "critical"
	PriorityStandard   Priority = "standard"
	PriorityBatch      Priority = "batch"
	PriorityBestEffort Priority = "best-effort"
)

// WorkloadFields are the fields of a Workload, as written in a configuration.
type WorkloadFields struct {
	// Default []; zero means not written.
	Calls []*Workload
	// Default {}; zero means not written.
	Env map[string]WorkloadEnvValue
	// Required. Must contain "@sha256:".
	Image string
	// At least 64Mi. Default "512Mi"; zero means not written.
	Memory Size
	// Default "standard"; zero means not written.
	Priority Priority
	// A whole number from 1 to 100. Default 2; zero means not written.
	Replicas int
}

func NewWorkload(name string, fields WorkloadFields) *Workload
func WorkloadNamed(name string) *Workload             // a reference by name
func Workloads() []*Workload                          // every Workload declared so far
func (o *Workload) Override(fields WorkloadFields)    // replaces the fields that are not zero
func (o *Workload) Current() WorkloadFields           // as they stand, over the defaults
func (base WorkloadFields) With(over WorkloadFields) WorkloadFields
func (o *Secret) Key(key string) SecretKey
```

How each construct maps, and what it costs:

| Rule in the kind | Go | TypeScript arm | Left to the Go host |
|---|---|---|---|
| Field names | A struct; an unknown field is a compile error | Same | |
| Optional field | The zero value means "not written" | `?:`, absent is distinct from any value | Defaults. A legal zero cannot be told from "not written" (below) |
| `image` contains `@sha256:` | `string` | Template-literal type | The check |
| `replicas` 1 to 100 | `int` | `number` | Whole number, range |
| `memory` with a unit | `Size`, an integer of bytes, with `kinds.Mi` and `kinds.Gi` | Template-literal type on the unit | Minimum. A bare `512` is accepted by the type and means 512 bytes |
| `priority`, an enum | A named string type and four constants | A union of four literals | A misspelled untyped string such as `"critcal"` |
| `env`, a string or a key of a Secret | A sealed interface; the string needs `kinds.Str(...)` | A union; a bare string works | |
| `calls`, references | `[]*Workload`, a handle; `WorkloadNamed("x")` by name | Handles; `ref("Workload", "x")` by name | That a named target exists |
| Layering | `.Override(...)`, `.With(...)` instead of a spread | `override()`, spread | |

**Optional fields and zero values.** Every field that has a default is a plain value, and zero means "not written". That holds in this scenario only because no field accepts its zero value: replicas are at least 1, memory at least 64Mi, and no enum is empty. `explore/e4_zero_is_not_written` writes `Replicas: 0` and gets the default, 2, with no message from anyone, because the host never sees the zero. A kind with a field where 0 or `false` or `""` is meaningful (replicas of a workload scaled to zero, a flag that defaults to true) needs pointers (`Replicas: ptr(0)`) or a wrapper type (`kinds.Some(0)`). Both are noisier than TypeScript's `replicas?: number`, and the probe below found that yaegi mis-reads a generic wrapper in one form.

**Tagged unions.** Go has no sum type. The generated package uses the usual substitute: an interface with an unexported marker method, implemented by one named type per alternative. It is closed to other packages and checked by `go/types`, and it costs a wrapper at every use: `"LOG_LEVEL": kinds.Str("info")`. Without the wrapper, `go/types` says `string does not implement kinds.WorkloadEnvValue (missing method isWorkloadEnvValue)`, which is the vocabulary of Go's type system and not of the kind. The design needs tagged unions with several fields per alternative; that is one struct type per alternative behind the same interface, and was not built.

## The configuration, twice

The four configurations produce JSON byte-identical to the TypeScript arm's (`results/output/comparison.txt`).

### Plain style

`configs/plain/base/base.go`:

```go
// Package base is the base configuration: one secret, two workloads.
// Plain style: package-level values and calls. No loops, no branches, no functions.
package base

import "cfg/kinds"

// The shared "web service" default. A workload gets these values unless it
// writes its own: web.With(...) overlays the fields that are written.
var web = kinds.WorkloadFields{
	Priority: kinds.PriorityStandard,
	Memory:   768 * kinds.Mi,
}

var DBCreds = kinds.NewSecret("db-creds", kinds.SecretFields{})

var Ledger = kinds.NewWorkload("ledger", web.With(kinds.WorkloadFields{
	Image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
}))

var API = kinds.NewWorkload("api", web.With(kinds.WorkloadFields{
	Image:    "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
	Replicas: 3,
	Memory:   1 * kinds.Gi,
	Env: map[string]kinds.WorkloadEnvValue{
		"DB_PASSWORD": DBCreds.Key("password"),
		"LOG_LEVEL":   kinds.Str("info"),
	},
	Calls: []*kinds.Workload{Ledger},
}))
```

The same workload in the TypeScript arm:

```ts
export const api = workload("api", {
  ...webService,
  image: "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
  replicas: 3,
  memory: "1Gi",
  env: {
    DB_PASSWORD: dbCreds.key("password"),
    LOG_LEVEL: "info",
  },
  calls: [ledger],
});
```

The Go version says the same things and has more type names in it: `kinds.WorkloadFields` twice, `map[string]kinds.WorkloadEnvValue`, `[]*kinds.Workload`, `kinds.Str`. Sizes read better in Go (`1 * kinds.Gi` is an integer, checked as one). Exported names need a capital letter, so the handles are `API` and `Ledger` while the objects are `api` and `ledger`.

`configs/plain/prod/prod.go`:

```go
package prod

import (
	"cfg/kinds"
	"cfg/plain/base"
)

// atLeast stands in for the built-in max, which yaegi does not support
// ("constant definition loop", results/probe/probe.txt).
func atLeast(n, floor int) int {
	if n < floor {
		return floor
	}
	return n
}

func init() {
	base.Ledger.Override(kinds.WorkloadFields{Replicas: atLeast(base.Ledger.Current().Replicas, 3)})
	base.API.Override(kinds.WorkloadFields{Replicas: atLeast(base.API.Current().Replicas, 3)})
}
```

Go has no statements at package level, so a layer that changes things needs an `init` function, and the plain style's "no functions" rule cannot hold in Go: the smallest layer has one. With a Go compiler, `max(...)` would do, as `Math.max` does in TypeScript; yaegi refused it, so the plain layer gained a helper.

Two Go rules shape the layering. Package-level variables are initialized in dependency order, not in the order written (the probe confirmed yaegi follows this), and `init` functions run after the package's variables and after every imported package. So "the base, then the layer" holds by the import, as in TypeScript.

### Free style

`configs/free/base/base.go` is the TypeScript free style translated: a table of `serviceSpec` structs, a `webService` function with two loops, and an `init` that declares them in order. It is 76 lines against TypeScript's 60. `configs/free/prod/prod.go` is a loop over `kinds.Workloads()` that overrides any with fewer than 3 replicas. Both type-check and produce the same JSON. The finding of the TypeScript arm holds unchanged: the language permits a declaration and a program equally, and nothing in the evaluator tells them apart.

## The five mistakes

Each mistake is a package under `configs/mistakes/`, a copy of the plain base with one change. Each was checked three ways: by `go vet` with the Go toolchain (what an editor's checker would say), by `goconf check` (`go/types` inside the binary), and by `goconf -no-typecheck eval` (the interpreter and the Go host, with no type checker). `go vet` and `goconf check` gave the same message for every file, apart from the `vet:` prefix, so they share one column.

| Mistake | Type checker (`go vet` or `goconf check`) | yaegi and the Go host, no type checker | TypeScript arm, type checker |
|---|---|---|---|
| 1. `Imge` for `Image` | **Caught.** "unknown field Imge in struct literal of type kinds.WorkloadFields", at the field. No suggestion. | **Caught** by yaegi at compile: "unknown field Imge in struct literal". The host never sees it. | Caught, suggests `image` |
| 2. `Replicas: 500` | Not caught | **Caught** by the host: "500 is more than the maximum 100" | Not caught |
| 3. Image not pinned | Not caught | **Caught** by the host: "does not contain "@sha256:"" | Caught |
| 4a. A handle never declared | **Caught.** "undefined: Paymnts" | **Caught** by yaegi: "CFG post-order panic: ... incomplete type Paymnts" | Caught |
| 4b. `WorkloadNamed("paymnts")` | Not caught | **Caught** by the host: "there is no Workload "paymnts" in this configuration" | Not caught |
| 5a. `api` declared again in a layer | Not caught | **Caught** by the host, naming both places and both values | Not caught |
| 5b. `Replicas` twice in one literal | **Caught.** "duplicate field name Replicas in struct literal" | **Caught** by yaegi, same words | Caught |
| 5c. `Replicas: 3`, then `.With(scaled)` sets 5 | Not caught | Not caught: exits 0 with 5 | Caught (the spread-overwrite warning) |
| 5d. Two `Override` calls on one field | Not caught | Not caught: exits 0 with 5 | Not caught |

So Go's types caught 3 of 9 forms (1, 4a, 5b), and TypeScript's caught 5 (1, 3, 4a, 5b, 5c). The two that Go misses are the ones TypeScript's literal types and its spread check exist for. The Go host's coverage is the same as in the TypeScript arm, because it is the same validator.

Verbatim, mistake 1:

```
$ go vet ./mistakes/m1_misspelled_field
# cfg/mistakes/m1_misspelled_field
vet: mistakes/m1_misspelled_field/m.go:21:2: unknown field Imge in struct literal of type kinds.WorkloadFields
[exit 1]
```

```
$ goconf -no-typecheck eval configs/mistakes/m1_misspelled_field
1:21: import "cfg/mistakes/m1_misspelled_field" error: mistakes/m1_misspelled_field/m.go:21:2: unknown field Imge in struct literal
[exit 1]
```

Mistake 3, which only the host catches:

```
$ goconf -no-typecheck eval configs/mistakes/m3_unpinned_image
mistakes/m3_unpinned_image/m.go:20:11: Workload "api": field "image": "registry.example/api:1.4.2" does not contain "@sha256:" [rule: contains]
[exit 1]
```

Mistake 4a, where yaegi's message is its internal state:

```
$ goconf -no-typecheck eval configs/mistakes/m4a_missing_reference_handle
mistakes/m4a_missing_reference_handle/m.go:28:9: CFG post-order panic: mistakes/m4a_missing_reference_handle/m.go:28:35: incomplete type Paymnts
[exit 1]
```

Mistake 5a:

```
$ goconf -no-typecheck eval configs/mistakes/m5a_conflict_layer
mistakes/m5a_conflict_layer/m.go:9:11: Workload "api": declared twice: at plain/base/base.go:20:11 and at mistakes/m5a_conflict_layer/m.go:9:11; the two disagree on "replicas" (3 and 5) [rule: duplicate]
  fix: keep one declaration, or change the first one from a layer with .Override()
[exit 1]
```

The positions come from the rewriting in step 4 and point at the `NewWorkload` call, not the field, as the TypeScript host's did. Columns in yaegi's own messages are shifted by the inserted text on lines that hold a rewritten call; line numbers are not.

### Further cases

In `configs/explore/`, outputs in `results/explore/`:

| Case | Type checker | yaegi and host |
|---|---|---|
| e1. `Priority: "critcal"` | Not caught: an untyped string constant converts to `Priority` | Host: "is not one of critical, standard, batch, best-effort", fix: did you mean "critical"? |
| e1b. `kinds.PriorityCritcal` | "undefined: kinds.PriorityCritcal" | yaegi: "undefined selector" |
| e2. `Memory: 512`, `Memory: 32 * kinds.Mi` | Not caught | Host: "512B" is not a size; 32Mi is less than the minimum 64Mi |
| e3. `"LOG_LEVEL": "info"`, no `kinds.Str` | "cannot use "info" (constant of type string) as kinds.WorkloadEnvValue value ... (missing method isWorkloadEnvValue)" | **yaegi accepted it.** The value arrived as nothing, and the host said "expected a string or a reference to a key of a Secret, got nothing" |
| e4. `Replicas: 0` | Not caught | Not caught: the default 2 applies, exit 0 |
| e5. A Secret handle in `Calls` | "cannot use S (variable of type *kinds.Secret) as *kinds.Workload value" | yaegi: same meaning, different words |
| e5b. A whole Secret where a key is expected | Caught, "missing method isWorkloadEnvValue" | yaegi caught it |
| e6. Two workloads that call each other by handle | "initialization cycle for A" | yaegi: "variable definition loop" |

Case e3 matters: yaegi is not a full type checker, and it ran a program Go rejects. In this instance the host caught the result, but the general lesson is that yaegi's acceptance of a program says little. This is why `goconf eval` runs `go/types` first by default.

Case e6 is the same limit as in TypeScript: a handle exists only after its declaration, so a cycle needs `WorkloadNamed` in one direction. Go reports it at compile time, where TypeScript reported it at run time.

## What yaegi supports

`probe/main.go` runs 26 small programs in an interpreter with no packages exposed (`results/probe/probe.txt`). Four of them check sealing and `panic` and behaved as intended. The failures among the other 22:

| Program | Result |
|---|---|
| `max(2, 3)`, `min(2, 3)` (Go 1.21 built-ins) | Error: "constant definition loop" |
| `clear(m)` (Go 1.21) | Error: "undefined: clear" |
| Range over a function (Go 1.23) | Error: "nil type" |
| `func Max[T int \| float64](a, b T) T`, called at package level | Error: "nil reflect type" |
| `func Id[T any](a T) T`, called at package level | Error: "nil reflect type" |
| `F{Replicas: Some(3)}.Replicas.v`, a generic `Opt[T]` | **Wrong: 0.** The same value read through a variable gave 3 |
| A type switch on an `any` holding a value of an interface type | **Wrong: matched no case** ("none, none"). The same switch on the interface type itself worked |
| A type switch on an `any` holding `S("a")`, where `type S string` | **Wrong: matched `case string`**, not `case S` |
| A goroutine that sends on a channel | Error: "reflect: reflect.Value.Set using unaddressable value" |

What worked: range over an integer (Go 1.22), struct embedding with promoted fields and methods, method values, generic types used directly, a generic function with a named constraint called from a function, package-level initialization in dependency order, and `panic` with its message.

The wrong answers are the serious finding. The generated package first used a type switch on `any`, and the base configuration evaluated with an empty `DB_PASSWORD`; the host caught it only because the kind requires a value there. A configuration author who writes the same idiom in their own helpers gets wrong data and no error. The README states that yaegi "may give different results" in `reflect` and `%T`; it does not warn about type switches. yaegi's standard library symbols stop at Go 1.22, and its own `go.mod` is at Go 1.21, so code written against current Go and its documentation will keep hitting gaps. Agents write current Go.

## Editing

**In the command-line tool, no toolchain is needed.** `go/types` is part of Go's standard library, so `goconf check` type-checks a configuration against the freshly generated package inside the one binary. It gave the same messages as `go vet` on every case above. It added about 1.3 MiB to the binary. TypeScript's checker cannot be linked as a library: it is a 22.6 MiB executable or a 52 MiB WebAssembly module (TypeScript note).

**In an editor, the Go toolchain is needed.** An editor's Go support is gopls, and gopls loads packages through the `go` command. That is from knowledge of how gopls works and was not verified here: no editor and no gopls were run. With `kinds/kinds.go` written by `goconf init` and a `go.mod`, the configuration folder is an ordinary Go module, and `go vet ./...` checked it with nothing else set up. So the editor case needs gopls and a Go installation, as TypeScript's needs a TypeScript language service. Neither needs Node. A language server inside `goconf` built on `go/types` is possible and was not built.

**How much the checks catch.** Fewer than TypeScript's on this scenario (3 of 9 forms against 5), for structural reasons: Go has no literal types, so a pattern in a string or a misspelled enum value cannot be a type error, and it has no optional fields, so a missing value and a zero are one thing. What Go's checker says is plain ("unknown field Imge", "undefined: Paymnts"), with one exception: the union wrapper's message is about a missing method the author never wrote.

## Packaging third-party code

**As Go modules.** If configuration were Go, a shared library of defaults would naturally be a Go module: an import path, a version, and a hash recorded in `go.sum`, with no install scripts, since Go modules have none. That is a better starting point than npm.

**Loading them sealed, without the toolchain.** yaegi does not read `go.mod`: its README says "Go modules are not supported yet", and it resolves imports from a GOPATH layout and from `vendor` folders. So the host would do the module work itself: read the configuration's `go.mod` and `go.sum`, fetch each module's zip from a module proxy or a local cache, check it against the `h1:` hash (the hashing is in `golang.org/x/mod`, a library), and place its source in the in-memory tree under its import path. That needs no Go toolchain. It was not built. One test shows the mechanism: `hostile/s_vendor_shadow` ships its own package named `os` in a `vendor` folder, and yaegi used it (exit 0). It gains nothing, since it is just more interpreted source, and it shows that whatever the host places in the tree is what an import means.

Two costs. A third-party package must import the generated kinds by a stable path, so `cfg/kinds` would become a fixed path such as the platform's own; here it is local to the configuration. And every package a library imports must itself be source in the tree, so a library that imports `strings` or `fmt` does not load, since no standard library is exposed. Either the host exposes a vetted set of pure standard library packages (`strings`, `strconv`, `sort`) as compiled symbols, or libraries are limited to no imports. Both are decisions TypeScript faces too, with its standard library being part of the engine.

**The TypeScript equivalent without npm.** The same shape: imports by URL with a version, resolved by the tool from a registry or a content-addressed store, each checked against a hash in a lock file, and bundled by esbuild before evaluation. The TypeScript arm's esbuild plugin already refuses every import that is not a relative path; replacing the refusal with a resolver over a local store is the change. Deno's lock files and the JSR registry work this way. That is a description of the approach, not something tried here.

## Sealing and budget

The hostile configurations are in `configs/hostile/`, with outputs in `results/hostile/`. Budget for these runs: 2 seconds, 128 MiB of heap growth, 64 MiB of Go stack per goroutine, and an outer watchdog in `run.sh` of 10 seconds.

### What interpreted code can reach

yaegi starts with nothing compiled. A program sees Go's built-ins and the source packages the host places in its file system, and nothing else: `goconf` never calls `i.Use(stdlib.Symbols)` and does not link yaegi's standard library (`-tags stdlib` builds a comparison binary that does). So every attempt is refused at import, before anything runs:

| Test | Result without the standard library |
|---|---|
| `import "os"`, then `os.ReadFile`, `os.Getenv` | `import "os" error: unable to find source related to: "os"` |
| `import "net/http"`, `http.Get` | Same, for `net/http` |
| `import "time"`, `time.Now()` | Same, for `time` |
| `import "math/rand"` | Same |
| `import "unsafe"`, `import "reflect"`, `import "syscall"` | Same |

`goconf check` refuses the same imports first: "could not import os ("os" is not available to a configuration: only packages under cfg/ can be imported)".

With yaegi's standard library exposed (`goconf-stdlib -stdlib`), in its default restricted mode, a configuration read a file from the working folder and the clock and a random number:

```
$ goconf -stdlib -no-typecheck eval configs/hostile/s_os
gopath/src/cfg/hostile/s_os/h.go:8:38: panic: cfg/hostile/s_os.init(...)
read module goc...; HOME=
[exit 1]
```

The environment was empty because the host passed an empty `Env`. Restricted mode turns `os.Exit` and `log.Fatal` into panics, keeps `os/exec` and the process environment out (`stdlib/restricted.go`, `stdlib/unrestricted`); it does not remove the file system, the network or the clock. So the seal is the absence of the standard library, not yaegi's restricted mode, and the host must not expose more than pure packages.

**`unsafe`, `reflect` and goroutines.** yaegi keeps `unsafe` and `syscall` symbols in separate packages (`stdlib/unsafe`, `stdlib/syscall`) that a host must add on purpose. With `unsafe`, interpreted code can read and write any memory of the host process, so it would be a full escape, including from the validator. `reflect` alone cannot break memory safety, but it can call any method of any value the host hands in, which makes every exported host value part of the attack surface. Neither is reachable here. Goroutines are a language feature, not a package, so they cannot be removed by exposing less: `go` and channels are always there (results below).

### Results

| Test | What happened | Stopped by |
|---|---|---|
| `for {}` | "evaluation stopped: it ran for longer than the limit of 2s", 2.00 s | yaegi's `EvalWithContext`: a cancelled context aborts interpreted code at its next instruction. Native. |
| Unbounded recursion | "fatal error: stack overflow" at 64 MiB of stack, exit 2, 142 MB peak | **Nothing in yaegi.** It has no call-depth limit; interpreted calls use the Go stack. Go's stack overflow is a fatal error, not a panic, and cannot be recovered. The process ends. Without `debug.SetMaxStack` the limit is Go's default of 1 GB. |
| A string that doubles | "it used more than the limit of 128 MiB of memory", 0.03 s, 280 MB peak | The heap watchdog, then the context |
| A slice that doubles | Same message, 0.04 s, 318 MB peak | The heap watchdog |
| `make([]byte, 1<<30)`, one native call | "memory grew by 1024 MiB and the evaluation did not stop; ending the process", exit 3 | The watchdog ended the process. The allocation is one call and cannot be interrupted. |
| A loop that declares workloads without end | Memory limit at 0.46 s, 156 MB peak | The heap watchdog |
| A goroutine that spins, started by `init` | The evaluation returned, exit 0, and the goroutine kept running: 997 ms of CPU in the second after | Nothing, by default. `goconf` now ends with a second evaluation of `select {}` under a context that is already cancelled, which makes yaegi abort every interpreted goroutine: 0 ms of CPU in the second after. Found by reading yaegi's source, and confirmed only by this test. |

| Limit | yaegi | goja (TypeScript arm) |
|---|---|---|
| Wall time | Native, through a context | Native, `Interrupt` |
| Call depth | **None. Overflow ends the process.** | Native, `SetMaxCallStackSize` |
| Memory | None; a heap watchdog on the whole process | None; the same watchdog |
| One native call already running | Cannot be interrupted | Cannot be interrupted |
| Work after the evaluation returns | Goroutines keep running unless the host stops them | Nothing runs after return |

So the budget is weaker than goja's on two counts, recursion and goroutines, and the same on memory. Both arms need the evaluation in a separate process when it runs on behalf of the control plane, as the design already says; for Go that is required for recursion as well as memory.

## Timings and binary size

One laptop (Apple silicon, macOS), three runs each, ranges shown (`results/timing/timing.txt`). The synthetic configurations are the TypeScript arm's "written out" shape translated to Go; the 1,000-workload output is byte-identical to the TypeScript arm's (checked by `run.sh`). A timed benchmark was running on the same machine, so these numbers are rough.

| Configuration | Type check (`go/types`) | Read and add positions | Run (yaegi) | Validate | Total | Peak memory | TypeScript total, peak |
|---|---|---|---|---|---|---|---|
| Base | 2.9 to 3.2 ms | 2.2 to 2.4 ms | 1.8 to 2.2 ms | 0.04 ms | 7.1 to 7.6 ms | 13 MiB | 1.9 to 2.0 ms, 20 MiB |
| 1,000 workloads | 14 ms | 6.4 to 7.0 ms | 87 to 91 ms | 7 to 8 ms | 115 to 121 ms | 64 to 67 MiB | 59 to 61 ms, 44 to 46 MiB |
| 10,000 workloads | 133 to 138 ms | 60 to 61 ms | 841 to 936 ms | 73 to 77 ms | 1.11 to 1.21 s | 534 to 554 MiB | 585 to 590 ms, 213 to 251 MiB |

"Read" for the base includes every file under `configs/`, mistakes and hostile tests included, because the tool loads the whole module; it is mostly that. yaegi runs the 10,000-workload configuration about twice as slowly as goja, with about twice the memory, and close to CUE's 1.67 s and 554 MiB in the first bake-off. Type checking is cheap: 0.13 s at 10,000 workloads, against 3.6 s for TypeScript's native checker. Nothing was profiled.

| Binary | Size |
|---|---|
| `goconf` (yaegi, `go/types`, validator) | 9.7 MiB |
| `goconf` before `go/types` was added | 8.3 MiB |
| `goconf` with yaegi's standard library linked | 25.9 MiB |
| `tsconf` (goja, esbuild, validator) | 21.6 MiB |

The TypeScript arm measured the validator alone at 3.1 MiB, so yaegi adds about 5 MiB.

## The agent's log

**Attempts before the base configuration first evaluated correctly: three runs, one version of the configuration.** `configs/plain/base/base.go` was written once and never changed.

1. The host evaluated `import kinds_ "cfg/kinds"` and an expression as one source: "expected declaration, found kinds_". My bug; split into two evaluations.
2. The base evaluated and the host rejected it: `DB_PASSWORD` was "got nothing". The generated package converted the union with a type switch on `any`, and yaegi matched no case. No error came from yaegi. I found the cause with the probe and changed the generated code to switch on the union's own interface type.
3. Correct, byte-identical to the TypeScript output on the first comparison.

The plain production layer failed once, on `max`, and was rewritten with a helper (second version). The free base and free production layer evaluated on their first run. All four passed `go vet` on their first run.

**My other mistakes, in the host:** rewriting positions by inserting into a byte slice once per call, which took 4.3 s at 1,000 workloads (fixed to one pass: 7 ms); the `go/types` importer refusing a configuration at the root of the module; a first `e1` and `e5` with two cases in one file, where the first compile error hid the second case; and a `run.sh` that wrote Go runtime stack traces, with local paths, into `results/` (trimmed).

The caveat from the TypeScript arm applies: I designed the package the configuration calls minutes before writing the configuration. What the count shows is that Go's syntax cost nothing and yaegi's gaps cost two of the four failures.

## Answers

### 1. Does it work, and where did yaegi refuse or mis-handle ordinary Go?

It works for this scenario, after the generated package and the configuration avoided what yaegi gets wrong. Refused: `max`, `min`, `clear`, range over a function, generic functions called at package level, a goroutine with a channel. Silently wrong: type switches on `any` (two forms) and a field read through a generic call. Accepted when Go rejects: a bare string where an interface is expected. Struct embedding, methods, method values, generated types and generic types used directly worked. Three runs before the base evaluated correctly, one caused by yaegi.

### 2. How does it read beside TypeScript?

Longer and more explicit, with the same structure. Optional fields become zero values, which is wrong for any field where zero is meaningful. Enums are constants, and a misspelled string still compiles. Tagged unions are sealed interfaces with a wrapper at every use. References are handles in both. Layering is `Override` in an `init` function and `With` in place of a spread; it works, and the spread-overwrite mistake (5c) is no longer seen by any checker.

### 3. Editing and the toolchain

`go/types` gives the command-line tool a real type check with no toolchain, faster and smaller than TypeScript's. An editor needs gopls and the Go toolchain (not verified here). The checks catch fewer mistakes than TypeScript's literal types do: 3 of 9 forms against 5.

### 4. Packaging

Third-party configuration as Go modules is natural, hash-pinned and free of install scripts. yaegi cannot load modules itself; the host would fetch, verify against `go.sum` and lay out the source, without the toolchain. Not built. For TypeScript the equivalent is a resolver in the esbuild step that reads imports by URL and hash from a store, as Deno does. Not built either.

### 5. Go compiled to WebAssembly

Not built. It would give the full Go language with no interpreter gaps, a hard memory limit (the module's linear memory), and a stop that works inside any call: wazero can close a module when a context ends, as the TypeScript arm's QuickJS spike showed. wazero has no fuel or instruction counter; a step limit would need another runtime, such as wasmtime, which needs cgo, or instrumenting the module. The cost is that configuration must be compiled: by the Go toolchain (`GOOS=wasip1`) or TinyGo, which cannot be linked into the binary as a library, so the toolchain moves to every author's machine and the server receives an opaque module instead of source it can type-check and report positions in. Go's WebAssembly output is also megabytes per module. This reverses the property that made yaegi attractive, one binary, and was judged not worth a spike within the hour.

### 6. Recommendation

**TypeScript for configuration, and Go for everything around it**, as now: the host, the validator, the generator, controllers, and the `go/types`-style tooling.

The reasons, from what was run:

- The point of the authoring language is early, specific feedback for agents and people. TypeScript's types caught more of the five mistakes, and the shape of configuration (optional fields, literal enums, unions, spread) is what TypeScript's type system was made for. Go's zero values are a correctness hazard for configuration, not a matter of taste.
- The interpreter is the weak part. yaegi gave wrong answers without errors on ordinary Go, stops at Go 1.22, and has no call-depth limit. goja ran everything esbuild emitted and has a native depth limit. A configuration engine that is sometimes silently wrong fails the design's first requirement, that a source evaluates the same way every time and means what it says.
- The budget is weaker: recursion ends the process and goroutines outlive the evaluation.

What Go did better, and is worth keeping whatever the language: sealing by default (nothing is reachable unless the host adds it), a type checker that is a library and costs 0.13 s at 10,000 workloads, a smaller binary, and modules with hashes and no install scripts.

What would change this:

- An interpreter that runs current Go correctly, with a call-depth limit. Then the remaining gap is Go's type system, and the next item decides it.
- A schema where optional fields, enums and unions are rare. If kinds are mostly required scalars and nested records, Go's types lose little.
- Evidence that agents, given only the generated package, write correct Go configuration more often than correct TypeScript. Nothing here measures that.
- Go compiled to WebAssembly becoming practical inside one binary, which needs a Go compiler that can be embedded.

## What this experiment does not show

- **An editor.** No gopls or editor was run. Completion and hover text on the generated package were not observed.
- **Tagged unions with fields, nested records, or a kind where zero is legal.** Only the scenario's two flat kinds were generated. The zero-value hazard was shown with one field whose zero is invalid anyway.
- **An agent writing against a package it did not design**, or people reading the Go configuration. Both are as untested as in the TypeScript arm.
- **Module loading.** Fetching and verifying third-party modules into the in-memory tree was described, not built.
- **yaegi's behavior across a wider probe.** 26 programs, chosen for this scenario. yaegi's issue tracker was not read, so it is not known which failures are known bugs.
- **Determinism across machines and yaegi versions**, beyond identical output across runs on one machine. Map iteration order is random in Go; the generated package sorts nothing itself and relies on the validator and JSON encoding to sort, which held here.
- **Reliable performance.** Three runs on one busy laptop, no profiling.
- **Hostile authors.** A dozen obvious attempts, not an audit. Whether interpreted code can corrupt the host through yaegi's own reflection was not examined.
- **Go compiled to WebAssembly.** Described from general knowledge, not built.

## Sources

- yaegi: [github.com/traefik/yaegi](https://github.com/traefik/yaegi), README ("Limitations", including "Go modules are not supported yet"); `interp/interp.go` at v0.16.3 for `Options` (`SourcecodeFilesystem`, `Unrestricted`, `Env`) and `EvalWithContext`; `interp/run.go` for the per-instruction cancellation check; `stdlib/restricted.go`, `stdlib/unsafe` and `stdlib/syscall` for what is separate.
- Go's type checker as a library: [pkg.go.dev/go/types](https://pkg.go.dev/go/types).
- Go module hashes: [go.dev/ref/mod](https://go.dev/ref/mod) ("go.sum files", "Module zip files") and [pkg.go.dev/golang.org/x/mod/sumdb/dirhash](https://pkg.go.dev/golang.org/x/mod/sumdb/dirhash).
- Go's stack limit: [pkg.go.dev/runtime/debug#SetMaxStack](https://pkg.go.dev/runtime/debug#SetMaxStack).
- wazero: [wazero.io](https://wazero.io/) (closing a module when a context ends).
- The other arms: [config-language-bakeoff.md](config-language-bakeoff.md) and [config-language-bakeoff-typescript.md](config-language-bakeoff-typescript.md).
