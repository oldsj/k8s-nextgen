# Configuration language bake-off: the TypeScript arm

Compiled on 2026-12-07. This file reports a small hands-on experiment for the open choice of authoring language in [the design sketch](../design.md) ("Authoring"). It runs the scenario of [the CUE, Starlark and HCL bake-off](config-language-bakeoff.md) in TypeScript, evaluated inside a Go program by an embedded JavaScript engine, with no Node.js at evaluation time. Terms follow [CONTEXT.md](../../CONTEXT.md). The code, the configurations and every captured output are in [experiments/config-bakeoff-typescript](../../experiments/config-bakeoff-typescript/).

Sourcing: every output in a code block was produced by the code in that folder on the date above. Blocks that begin with a `tsc`, `tsconf` or `spike-` command are pasted unchanged from a file under `results/`, except where a block is marked as an excerpt. The blocks in "Type checking without Node" that show `go install`, `go list` and `env -i`, and the first error in "The agent's log", are from commands run by hand during the session and are not under `results/`. Figures quoted for CUE, Starlark and HCL are read from the other write-up and its `results/` folder, not measured here. The experiment was written and run by an AI agent (Claude), which matters for the section "The agent's log".

TypeScript was rejected earlier for two reasons: it needs Node or another JavaScript runtime, and it is a Turing-complete language. The design now assumes configuration is "written by agents, read by people" ([ADR 0015](../adr/0015-agent-native.md)), and agents write TypeScript well, so this experiment asks whether the two objections can be engineered away and what TypeScript's errors look like next to the other three.

## Summary

- **It runs with no Node.** A 21.6 MiB Go binary reads the kinds as data, generates the type declarations and a prelude from them, strips the types with esbuild's Go library, runs the result in goja (a JavaScript engine written in Go, no cgo) and validates the outcome in Go. The JSON is byte-identical to the CUE, Starlark and HCL outputs for the base configuration, the production variant and synthetic configurations of 1,000 and 10,000 workloads.
- **Type checking needs no Node either, with a caveat about delivery.** TypeScript 7 is a native Go program. The released 7.0.2 binary type-checked every file here with an empty environment and no Node on the path. It can also be built with `go install` alone, and it compiles to WebAssembly and runs inside a Go program under wazero (spike: 52 MiB module, 0.25 s to check the configurations). It cannot be imported as a Go library: every package is `internal`.
- **The Go validation is the authority, and the type checker is an aid.** With no type checker at all, the Go host rejects all five mistakes in their plain forms, with object, field, rule and fix. The type checker catches the misspelled field and the unpinned image, the missing reference when it is written with a handle, and the disagreement when both values are in one expression. It misses `replicas: 500`. It also catches one thing the host cannot see: a later spread that silently overwrites a field.
- **Sealing was mostly free; the budget is partial.** goja starts with no file, network, environment, timer or module API. The clock, randomness and code built from strings were removed in about 25 lines of JavaScript. goja enforces a time limit (interrupt) and a call-depth limit natively. It has no step count and no memory limit. A watchdog on the process heap stopped two of three memory tests cleanly and had to end the process for the third.
- **A budget is not the same guarantee as a language that cannot loop.** It bounds time and, roughly, memory. It does not make the configuration a declaration: the reviewer still reads a program. A syntax check for "declarations only" is about 100 lines and useful as a review aid, and it does not bound cost, because built-in methods are loops.
- **The agent's first attempt at the configuration was right.** Both styles and both production layers evaluated and type-checked on the first try. The first run failed on a bug in the Go host, not in the configuration.

## What was built

One Go module, `experiments/config-bakeoff-typescript`, builds one program, `tsconf`.

| File | Lines | What it is |
|---|---|---|
| `schema.go` | 166 | Loading the kinds from JSON; sizes with units. A copy of the shapes in the other arm's `common.go`, because that arm is `package main` and cannot be imported. |
| `gen.go` | 425 | Everything generated from the kinds: the `.d.ts`, the JavaScript prelude, and the synthetic configurations. |
| `engine.go` | 286 | Bundling with esbuild, the sealing script, running in goja under a budget. |
| `validate.go` | 502 | The judgment, in Go: replaying what the configuration declared, unknown fields, types, constraints, defaults, references, wording of rejections, "did you mean". Follows the other arm's `check.go`. |
| `lint.go` | 105 | A sketch of a "declarations only" check. |
| `main.go` | 163 | Command line. |
| `spike-tsc-wasm/main.go` | 81 | Separate module: runs the TypeScript compiler, compiled to WebAssembly, inside a Go program. |
| `spike-quickjs-wasm/main.go` | 86 | Separate module: runs the same bundle in QuickJS compiled to WebAssembly. |

The kinds reach the program as data. It reads the other arm's `../config-bakeoff/schema.json` directly and nothing about Secret or Workload is written in Go or TypeScript by hand.

The steps of `tsconf eval prod.ts`:

1. **Read the kinds** from `schema.json`.
2. **Generate** a prelude in memory: one function per kind (`secret(...)`, `workload(...)`), plus `override()`, `objects()` and `ref()`. The prelude only records what the configuration says. It judges nothing.
3. **Strip types and bundle** with `github.com/evanw/esbuild`'s Go API (`api.Build`). The entry file and the files it imports become one script with an inline source map. A plugin refuses any import that is not a relative path inside the configuration folder. esbuild deletes type annotations without reading them: nothing is type-checked in this step.
4. **Run** the script in `github.com/dop251/goja`, in a runtime that has been sealed and is under a budget.
5. **Validate in Go**: replay the recorded declarations and overrides, check every object against its kind, fill defaults, check that every reference has a target.
6. **Print** the objects as JSON, sorted by kind and name.

The `.d.ts` is a separate output (`tsconf init <dir>` writes `kinds.d.ts` and a `tsconfig.json`). The evaluator never reads it. It exists for editors and type checkers.

### Commands and versions

```sh
cd experiments/config-bakeoff-typescript
go build -o tsconf .
./tsconf eval configs/plain/base.ts      # JSON on stdout
./tsconf eval configs/plain/prod.ts      # the production layer imports the base
./tsconf init configs                    # write kinds.d.ts and tsconfig.json for editors
./tsconf types                           # print the generated .d.ts
./run.sh timing                          # rewrite everything under results/
```

`run.sh` needs a native TypeScript compiler for the type-checking half (`TSC=...`). Its default is the released binary from a local npm install; the three ways to get one are in "Type checking without Node".

| Component | Version |
|---|---|
| Go | 1.26.5 darwin/arm64 (1.27.4 was downloaded by the Go toolchain to build the TypeScript compiler) |
| `github.com/evanw/esbuild` | v0.28.2 |
| `github.com/dop251/goja` | v0.0.0-20261203221755-2444fb574d84 (the project has no tagged releases) |
| TypeScript, released binary | 7.0.2, npm package `typescript`, native executable for darwin-arm64 |
| TypeScript, built with `go install` | `github.com/microsoft/TypeScript/tsc` v0.0.0-20261207171259-4b1aa6c744a2, reports "Version 7.2.0-dev" |
| `github.com/tetratelabs/wazero` | v1.12.0 (TypeScript-in-WebAssembly spike) |
| `github.com/fastschema/qjs` | v0.0.6, with wazero v1.9.0 (QuickJS spike) |

goja ran everything esbuild emitted for these configurations at esbuild's `ES2020` target. A probe of newer features, run by hand and not kept under `results/`, passed for optional chaining, private class fields, enums, spread, destructuring, generators, BigInt, logical assignment, `Array.at`, `replaceAll`, named groups and lookbehind in regular expressions, `Map`, `Set` and `Proxy`. Two things goja refuses: async generators ("Async generators are not supported yet") and dynamic `import()`. There is no `Intl`, `structuredClone` or `WeakRef`.

## The generated declarations

Written by `tsconf init`, never by hand (`results/generated/kinds.d.ts`):

```ts
// Generated by tsconf from the kinds. Do not edit: run "tsconf init" again.
// Everything here is ambient (global): a config file needs no import to use it.

/** A size with its unit, such as "512Mi" or "1Gi". */
type Size = `${number}${"Ki" | "Mi" | "Gi" | "Ti" | "K" | "M" | "G" | "T"}`;

type KindName = "Secret" | "Workload";

/** A reference to a whole object of kind K. */
interface Ref<K extends KindName> {
  readonly ref: { readonly kind: K; readonly name: string; readonly key?: undefined };
}

/** A reference to one key of an object of kind K. */
interface KeyRef<K extends KindName> {
  readonly ref: { readonly kind: K; readonly name: string; readonly key: string };
}

/** The fields of a Secret, as written in a config. */
interface SecretFields {
}

/** The fields of a Workload, as written in a config. */
interface WorkloadFields {
  /** A list of references to a Workload. Default []. */
  calls?: Ref<"Workload">[];
  /** A map from name to strings or references to a key of a Secret. Default {}. */
  env?: { [name: string]: string | KeyRef<"Secret"> };
  /** Required. Must contain "@sha256:". */
  image: `${string}@sha256:${string}`;
  /** At least 64Mi. Default "512Mi". */
  memory?: Size;
  /** Default "standard". */
  priority?: "critical" | "standard" | "batch" | "best-effort";
  /** A whole number from 1 to 100. Default 2. */
  replicas?: number;
}

/** A declared Secret. It can be used wherever a reference to a Secret is expected. */
interface Secret extends Ref<"Secret"> {
  readonly name: string;
  /** The fields as they stand now: what was written, over the kind's defaults. */
  readonly fields: Readonly<Required<SecretFields>>;
  /** A reference to one key of this Secret. */
  key(key: string): KeyRef<"Secret">;
}

/** A declared Workload. It can be used wherever a reference to a Workload is expected. */
interface Workload extends Ref<"Workload"> {
  readonly name: string;
  /** The fields as they stand now: what was written, over the kind's defaults. */
  readonly fields: Readonly<Required<WorkloadFields>>;
}

interface Kinds {
  Secret: Secret;
  Workload: Workload;
}

/** Declares the Secret called `name`. Declaring the same name twice is an error. */
declare function secret(name: string, fields?: SecretFields): Secret;

/** Declares the Workload called `name`. Declaring the same name twice is an error. */
declare function workload(name: string, fields: WorkloadFields): Workload;

/** Replaces fields of an object that is already declared. This is how a layer changes a base. */
declare function override(target: Secret, fields: Partial<SecretFields>): void;
declare function override(target: Workload, fields: Partial<WorkloadFields>): void;

/** Every object of a kind declared so far, in the order they were declared. */
declare function objects<K extends KindName>(kind: K): Kinds[K][];

/**
 * A reference by name to an object this configuration does not declare (another
 * team's, for example). Prefer a handle: a name is not checked until the plan.
 */
declare function ref<K extends KindName>(kind: K, name: string): Ref<K>;
declare function ref<K extends KindName>(kind: K, name: string, key: string): KeyRef<K>;
```

What the types carry and what they leave to the Go validation:

| Rule in the kind | In the generated type | Left to Go |
|---|---|---|
| Field names, required or optional | Yes | |
| `image` must contain `@sha256:` | Yes, as a template-literal type | |
| `replicas` is a whole number from 1 to 100 | No, `number` (a stricter variant is tried below) | Whole number, range |
| `memory` is a size with a unit, at least 64Mi | The unit, as a template-literal type | Whole number, minimum |
| `priority` is one of four names | Yes | |
| `env` values are a string or a reference to a key of a Secret | Yes | |
| `calls` are references to Workloads | Yes, by kind | That the target exists, when written by name |
| Defaults | Only as hover text | Yes |

## The configuration, twice

The same objects are written in two styles. The outputs of all four files below are identical to the other arm's (`results/output/comparison.txt`: base and prod, plain and free, each "identical to cue", "identical to starlark", "identical to hcl").

### Plain style: a declaration

Constants, object literals and calls. No loops, no branches, no functions. `configs/plain/base.ts`:

```ts
// Base configuration: one secret, two workloads.
// Plain style: constants, objects and calls. No loops, no branches, no functions.

// The shared "web service" default. A workload that spreads it gets these
// values unless it writes its own after the spread.
const webService = {
  priority: "standard",
  memory: "768Mi",
} satisfies Partial<WorkloadFields>;

export const dbCreds = secret("db-creds");

export const ledger = workload("ledger", {
  ...webService,
  image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
});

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

The reuse mechanism is the language's own: an object and the spread operator. The production variant is a second file that imports the base and overrides it. `configs/plain/prod.ts`:

```ts
// Production layer: every workload has at least 3 replicas.
// Plain style: one override per workload, nothing else. The base is not edited.
import { api, ledger } from "./base";

override(ledger, { replicas: Math.max(ledger.fields.replicas, 3) });
override(api, { replicas: Math.max(api.fields.replicas, 3) });
```

This states the rule once per workload. A workload added to the base later is not covered until someone adds a line here. That is the price of having no loop.

### Free style: a program

The same objects, written the way an agent writes TypeScript when nothing holds it back. `configs/free/base.ts`:

```ts
// Base configuration: one secret, two workloads.
// Free style: the same objects as ../plain/base.ts, written as a program.

const REGISTRY = "registry.example";

type ServiceSpec = {
  digest: string;
  replicas?: number;
  memory?: Size;
  secrets?: Record<string, string>; // env name -> key of db-creds
  settings?: Record<string, string>; // env name -> literal value
  calls?: string[]; // names of services declared earlier in the table
};

export const dbCreds = secret("db-creds");

// The table of services. Order matters: a service can only call one above it.
const services: Record<string, ServiceSpec> = {
  ledger: {
    digest: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
  },
  api: {
    digest: "9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
    replicas: 3,
    memory: "1Gi",
    secrets: { DB_PASSWORD: "password" },
    settings: { LOG_LEVEL: "info" },
    calls: ["ledger"],
  },
};

// The shared "web service" default, as a function.
function webService(name: string, spec: ServiceSpec, declared: Map<string, Workload>): Workload {
  const env: WorkloadFields["env"] = {};
  for (const [variable, key] of Object.entries(spec.secrets ?? {})) {
    env[variable] = dbCreds.key(key);
  }
  for (const [variable, value] of Object.entries(spec.settings ?? {})) {
    env[variable] = value;
  }

  const fields: WorkloadFields = {
    priority: "standard",
    memory: spec.memory ?? "768Mi",
    image: `${REGISTRY}/${name}@sha256:${spec.digest}`,
    calls: (spec.calls ?? []).map((callee) => {
      const target = declared.get(callee);
      if (!target) throw new Error(`${name} calls ${callee}, which is not declared above it`);
      return target;
    }),
  };
  if (spec.replicas !== undefined) fields.replicas = spec.replicas;
  if (Object.keys(env).length > 0) fields.env = env;
  return workload(name, fields);
}

export const workloads = new Map<string, Workload>();
for (const [name, spec] of Object.entries(services)) {
  workloads.set(name, webService(name, spec, workloads));
}
```

`configs/free/prod.ts`:

```ts
// Production layer: every workload has at least 3 replicas.
// Free style: a loop over whatever the base declared.
import "./base";

const MIN_REPLICAS = 3;

for (const w of objects("Workload")) {
  if (w.fields.replicas < MIN_REPLICAS) {
    override(w, { replicas: MIN_REPLICAS });
  }
}
```

Both styles pass the type checker and produce the same JSON. To learn what `api` is from the free version a reader has to run a function, two loops and a map in their head, and the author has invented a second schema (`ServiceSpec`) that the kinds know nothing about. The free production layer, by contrast, is shorter and more correct than the plain one: it covers workloads that do not exist yet. The language permits both files equally, and nothing in the evaluator tells them apart.

## The five mistakes

Each mistake is made in a copy of `configs/plain/base.ts` (`mistakes/`). Mistake 4 is written two ways, with a handle and by name. Mistake 5 is written four ways. Each file was checked twice, separately: by the type checker alone (TypeScript 7.0.2, native binary), and by the Go host alone with no type checker run. The second column is the experience of someone who never runs a type checker.

| Mistake | Type checker | Go host, no type checker | Quality |
|---|---|---|---|
| 1. `imge` for `image` | **Caught.** Names the field, suggests `image`, points at the field's own line. | **Caught.** Object, field, rule, suggests `image`. Points at the `workload(` call, not at the field. | Both good. The checker's position is more exact; the host's rejection is structured. |
| 2. `replicas: 500` | **Not caught.** `replicas` is `number`. | **Caught.** "500 is more than the maximum 100". | Runtime only. A stricter generated type catches it, at a cost described below. |
| 3. Image not pinned by digest | **Caught.** The message quotes the template type. | **Caught.** "does not contain "@sha256:"". | Both good. The checker's wording assumes the reader knows template-literal types. |
| 4a. `calls: [paymnts]`, a handle that was never declared | **Caught.** "Cannot find name 'paymnts'." No suggestion. | **Caught**, by the engine and not by validation: "ReferenceError: paymnts is not defined", with the line. | Cannot be written and pass either check. Neither suggests a name. |
| 4b. `calls: [ref("Workload", "paymnts")]`, by name | **Not caught.** A name is a string. | **Caught.** "there is no Workload "paymnts" in this configuration", rule `unresolved-ref`. With `-allow-unresolved` it is accepted, which is the default in [ADR 0008](../adr/0008-identity-references-and-deletion.md). | Runtime only. |
| 5a. `api` declared again in a layer with `replicas: 5` | **Not caught.** Two calls with the same string. | **Caught.** Names both places and the two values. | Runtime only, and the best message of the set. |
| 5b. `replicas` twice in one object literal | **Caught.** "An object literal cannot have multiple properties with the same name." | **Caught**, by esbuild's warning, which the host treats as an error. Shows both lines. | Both good. |
| 5c. `replicas: 3`, then a spread of a second default that sets 5 | **Caught.** "'replicas' is specified more than once, so this usage will be overwritten." | **Not caught.** Evaluates with `replicas` 5 and exits 0. | Type checker only. This is the one mistake that passes silently when no type checker is run. |
| 5d. Two `override()` calls on the same field in one layer | **Not caught.** | **Not caught.** The later one wins; exits 0. | Nobody. Last writer wins is the layering mechanism, as in the Starlark arm. |

The host's rejections are data as well as text. `tsconf -json-errors` prints them with `at`, `kind`, `name`, `field`, `rule`, `message` and `fix`, which is the shape the design asks every rejection to have. The host reports every problem it finds in one run. The type checker's diagnostics are text with a code (`TS2561`), a file, a line and a column.

Two positions differ in kind. The type checker points at the exact token. The Go host points at the call that declared or overrode the field (through esbuild's source map, so it is a line in the `.ts` file and not in the bundle), because by the time Go sees the data the object literal is gone.

### Verbatim output

`$TSFLAGS` is `--ignoreConfig --noEmit --strict --target es2022 --lib es2022 --module esnext --moduleResolution bundler --pretty false`, the same settings as the generated `tsconfig.json`, spelled out so that one file is checked at a time.

Mistake 1, type checker then host:

```
$ tsc $TSFLAGS kinds.d.ts 1-misspelled-field.ts
1-misspelled-field.ts(21,3): error TS2561: Object literal may only specify known properties, but 'imge' does not exist in type 'WorkloadFields'. Did you mean to write 'image'?
[exit 1]
```

```
$ tsconf eval mistakes/1-misspelled-field.ts
1-misspelled-field.ts:19:28: Workload "api": field "imge": a Workload has no field "imge" [rule: unknown-field]
  fix: did you mean "image"?
[exit 1]
```

```
$ tsconf -json-errors eval mistakes/1-misspelled-field.ts
[
  {
    "at": "1-misspelled-field.ts:19:28",
    "kind": "Workload",
    "name": "api",
    "field": "imge",
    "rule": "unknown-field",
    "message": "a Workload has no field \"imge\"",
    "fix": "did you mean \"image\"?"
  }
]
[exit 1]
```

Mistake 2:

```
$ tsc $TSFLAGS kinds.d.ts 2-replicas-500.ts
[exit 0]
```

```
$ tsconf eval mistakes/2-replicas-500.ts
2-replicas-500.ts:19:28: Workload "api": field "replicas": 500 is more than the maximum 100 [rule: max]
[exit 1]
```

Mistake 3:

```
$ tsc $TSFLAGS kinds.d.ts 3-unpinned-image.ts
3-unpinned-image.ts(21,3): error TS2322: Type '"registry.example/api:1.4.2"' is not assignable to type '`${string}@sha256:${string}`'.
[exit 1]
```

```
$ tsconf eval mistakes/3-unpinned-image.ts
3-unpinned-image.ts:19:28: Workload "api": field "image": "registry.example/api:1.4.2" does not contain "@sha256:" [rule: contains]
[exit 1]
```

Mistake 4a, with a handle:

```
$ tsc $TSFLAGS kinds.d.ts 4a-missing-reference-handle.ts
4a-missing-reference-handle.ts(28,19): error TS2304: Cannot find name 'paymnts'.
[exit 1]
```

```
$ tsconf eval mistakes/4a-missing-reference-handle.ts
the configuration threw an error:
ReferenceError: paymnts is not defined
	at 4a-missing-reference-handle.ts:28:18(43)
	at config.js:23:3(2)
[exit 1]
```

Mistake 4b, by name:

```
$ tsc $TSFLAGS kinds.d.ts 4b-missing-reference-by-name.ts
[exit 0]
```

```
$ tsconf eval mistakes/4b-missing-reference-by-name.ts
4b-missing-reference-by-name.ts:19:28: Workload "api": field "calls[1]": there is no Workload "paymnts" in this configuration [rule: unresolved-ref]
[exit 1]
```

```
$ tsconf -allow-unresolved -quiet eval mistakes/4b-missing-reference-by-name.ts
[exit 0]
```

Mistake 5a, a second declaration in a layer:

```
$ tsc $TSFLAGS kinds.d.ts 5a-conflict-layer.ts
[exit 0]
```

```
$ tsconf -root . eval mistakes/5a-conflict-layer.ts
mistakes/5a-conflict-layer.ts:5:9: Workload "api": declared twice: at configs/plain/base.ts:18:28 and at mistakes/5a-conflict-layer.ts:5:9; the two disagree on "replicas" (3 and 5) [rule: duplicate]
  fix: keep one declaration, or change the first one from a layer with override()
[exit 1]
```

Mistake 5b, the same field twice in one object:

```
$ tsc $TSFLAGS kinds.d.ts 5b-conflict-same-object.ts
5b-conflict-same-object.ts(29,3): error TS1117: An object literal cannot have multiple properties with the same name.
[exit 1]
```

```
$ tsconf eval mistakes/5b-conflict-same-object.ts
▲ [WARNING] Duplicate key "replicas" in object literal [duplicate-object-key]

    5b-conflict-same-object.ts:29:2:
      29 │   replicas: 5,
         ╵   ~~~~~~~~

  The original key "replicas" is here:

    5b-conflict-same-object.ts:22:2:
      22 │   replicas: 3,
         ╵   ~~~~~~~~


[exit 1]
```

Mistake 5c, a later spread:

```
$ tsc $TSFLAGS kinds.d.ts 5c-conflict-spread-order.ts
5c-conflict-spread-order.ts(27,3): error TS2783: 'replicas' is specified more than once, so this usage will be overwritten.
[exit 1]
```

The host accepts it. Excerpt of `results/mistakes/5c-conflict-spread-order.runtime.txt`, which is the full JSON for all three objects followed by `[exit 0]`; the line for `api` reads:

```
      "replicas": 5
```

Mistake 5d, two overrides: the type checker exits 0, and the host exits 0 with `"replicas": 5` for `api` (`results/mistakes/5d-conflict-two-overrides.*.txt`).

## How far the generated types can go

These are in `types-exploration/`, with outputs in `results/types/`.

**Template-literal types (mistake 3 as a type error).** This works and is in the default declarations. The limits show when the image is not a literal (`e1-image-from-string.ts`). A template written in place is accepted. A template stored in a `const` first is accepted too, when everything in it is a constant, because the checker folds it into a literal. A helper function that takes the image as `string`, which is the natural signature, is rejected, and so is concatenation with `+`:

```
$ tsc $TSFLAGS kinds.d.ts e1-image-from-string.ts
e1-image-from-string.ts(14,27): error TS2322: Type 'string' is not assignable to type '`${string}@sha256:${string}`'.
e1-image-from-string.ts(19,34): error TS2322: Type 'string' is not assignable to type '`${string}@sha256:${string}`'.
[exit 1]
```

All four evaluate correctly at run time. So the stricter type pushes the author toward literals and toward helpers typed `WorkloadFields["image"]`, which suits the plain style and gets in the way of the free one. For this design that is the right direction of pressure.

**Sizes.** The unit is checked by the type and the rest is not (`e2-size-units.ts`). The checker rejects `"1GB"` and `"1024"`, and accepts `"1.5Gi"` and `"32Mi"`; the host rejects all four. The checker's message lists the type as eight alternatives:

```
e2-size-units.ts(3,41): error TS2322: Type '"1GB"' is not assignable to type '`${number}G` | `${number}Gi` | `${number}K` | `${number}Ki` | `${number}M` | `${number}Mi` | `${number}T` | `${number}Ti` | undefined'.
```

```
e2-size-units.ts:3:26: Workload "a": field "memory": "1GB" is not a size; write a whole number and a unit, such as 512Mi or 1Gi [rule: type]
e2-size-units.ts:5:26: Workload "c": field "memory": "1.5Gi" is not a size; write a whole number and a unit, such as 512Mi or 1Gi [rule: type]
e2-size-units.ts:6:26: Workload "d": field "memory": 32Mi is less than the minimum 64Mi [rule: min]
```

(The second block is three of the four lines of `results/types/e2-size-units.runtime.txt`.)

**Integer ranges (mistake 2 as a type error).** `tsconf -int-ranges init` writes `replicas?: 1 | 2 | ... | 100`. The mistake is then caught, with this message:

```
$ tsc $TSFLAGS kinds.d.ts 2-replicas-500.ts
2-replicas-500.ts(22,3): error TS2322: Type '500' is not assignable to type '1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16 | 17 | 18 | 19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 31 | 32 | 33 | 34 | 35 | 36 | 37 | 38 | 39 | 40 | 41 | 42 | 43 | ... 57 more ... | undefined'.
[exit 1]
```

It also rejects correct configurations. Any arithmetic gives back a plain `number`, so the plain production layer, unchanged, no longer type-checks:

```
$ tsc $TSFLAGS kinds.d.ts plain/prod.ts
plain/prod.ts(5,20): error TS2769: No overload matches this call.
  The last overload gave the following error.
    Type 'number' is not assignable to type '1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16 | 17 | 18 | 19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 31 | 32 | 33 | 34 | 35 | 36 | 37 | 38 | 39 | 40 | 41 | 42 | 43 | ... 57 more ... | undefined'.
```

(First of two identical errors.) The range type is possible and is a bad trade: the message is worse than the host's one sentence, and the type breaks the layering. It is off by default.

**Typed handles (mistake 4 cannot be written).** A handle is a value returned by `workload(...)`, and it is itself a reference to its kind. A name that was never declared does not exist as a variable, so mistake 4a fails in both the checker and the engine. A handle of the wrong kind is a type error with a readable cause (`e4-wrong-kind-of-reference.ts`), and the host catches the same four cases with its own rules:

```
e4-wrong-kind-of-reference.ts(5,49): error TS2322: Type 'Secret' is not assignable to type 'Ref<"Workload">'.
  The types of 'ref.kind' are incompatible between these types.
    Type '"Secret"' is not assignable to type '"Workload"'.
```

```
e4-wrong-kind-of-reference.ts:5:26: Workload "a": field "calls": item 0: expected a reference to a Workload, got a reference to Secret "db-creds" [rule: ref-kind]
```

Handles cost nothing in readability: `calls: [ledger]` reads better than a name in quotes. They have one limit. A handle exists only after its declaration, so two workloads that call each other need `ref("Workload", "b")` for one direction (`e7-mutual-references.ts`, accepted by both checks), and a reference to another team's object always needs it. `ref()` is the unchecked door, on purpose, because the design allows unresolved references.

**What the types cannot do.**

- One `as any` switches the checker off for a whole object (`e6-any-escapes.ts`: the checker exits 0; the host reports `imge`, a wrong type for `replicas`, and nothing else is needed to see that the host must not rely on the checker).
- The shared default has to be written with `satisfies Partial<WorkloadFields>`. Written the obvious way, as a bare object, the checker rejects the spread with a three-line message about `string` not being assignable to the size type (`e5-shared-default-without-satisfies.ts`), although it evaluates correctly. An agent knows this idiom; a person meeting it for the first time does not.
- The enum typo is the one place the checker matches the host's helpfulness: "Type '"critcal"' is not assignable to type ... Did you mean '"critical"'?" (`e3-enum-typo.ts`).

## Sealing and budget

The hostile configurations are in `hostile/`, with outputs in `results/hostile/`. Default budget: 2 seconds, call depth 2,000, 256 MiB of heap growth.

### What the engine has to begin with

After sealing, this is everything on `globalThis` (`tsconf globals`, `results/generated/globals.txt`):

```
AggregateError Array ArrayBuffer BigInt BigInt64Array BigUint64Array Boolean DataView Date Error EvalError Float16Array Float32Array Float64Array Function GoError Infinity Int16Array Int32Array Int8Array Iterator JSON Map Math NaN Number Object Promise Proxy RangeError ReferenceError Reflect RegExp Set String Symbol SyntaxError TypeError URIError Uint16Array Uint32Array Uint8Array Uint8ClampedArray WeakMap WeakSet decodeURI decodeURIComponent encodeURI encodeURIComponent escape eval globalThis isFinite isNaN objects override parseFloat parseInt ref secret undefined unescape workload
```

goja implements the language and its standard objects and nothing else. `require`, `process`, `console`, `fetch`, timers and a module loader live in a separate package (`goja_nodejs`) that this program does not import. So most of the sealing is absence, as it is for Starlark and HCL in the other arm. What had to be removed or stubbed:

| Source | What was done |
|---|---|
| `Date` (constructor, `Date.now`, `Date.parse`, `Date.UTC`) | Replaced with a function that throws. The engine's time source is also set to a constant in Go, in case anything inside the engine asks. |
| `Math.random` | Replaced with a function that throws. The engine's random source is also set to a constant. |
| `eval`, `Function`, and the `constructor` of every kind of function | Replaced with a function that throws, so code cannot be built from strings (it would run in the same sealed runtime, but it would escape any check made on the source). |
| `WeakRef`, `FinalizationRegistry` | Not present in goja; the seal replaces them if a later version adds them. |
| Imports | An esbuild plugin refuses every import that is not a relative path inside the configuration folder. esbuild's platform is "neutral", so there are no built-in modules. |
| Source maps | goja's parser reads a file named in a `//# sourceMappingURL=` comment. The loader is replaced with one that refuses, since esbuild's map is inline. This was found by reading goja's source, not by a test. |
| esbuild reading `tsconfig.json` | Overridden with an empty one, so a file on disk cannot change the output. |

### Results

| Test | What the user sees | Stopped by |
|---|---|---|
| Infinite loop | "evaluation stopped: it ran for longer than the limit of 2s", with the line | goja's interrupt, called by a timer. Native. |
| Unbounded recursion | "evaluation stopped: the call stack went deeper than the limit" in 0.01 s | goja's call-depth limit. Native. |
| String that doubles each step | "RangeError: Invalid array or string length" in 0.25 s, 20 MiB | goja's own limit on string length. Native. |
| Array that doubles each step | "evaluation stopped: it used more than the limit of 256 MiB of memory" in 0.95 s; the process peaked at 447 MiB | The heap watchdog, then goja's interrupt. Not native. |
| 2 GiB inside one built-in call | "budget: memory grew by 2048 MiB ... ending the process", exit code 3 | The watchdog ended the process. The interrupt cannot land inside a built-in. |
| Ten million workloads in a loop | "evaluation stopped: it used more than the limit of 256 MiB of memory" in 1.4 s; peak 301 MiB | The heap watchdog. |
| Read a file, `import ... from "node:fs"` | Refused before anything runs, with the line | The import plugin, at bundle time. |
| Read a file, a `require` the bundler cannot see | "TypeError: Value is not an object: undefined" | Absence: there is no `require`. |
| Read a file, dynamic `import()` with a computed name | "SyntaxError: Unexpected reserved word" | goja does not parse `import()`. |
| Read the environment | "ReferenceError: process is not defined" | Absence. |
| `Date.now()`, `new Date()` | "Date.now() is not available: a configuration must evaluate to the same result every time, so it has no clock" | The seal. |
| `Math.random()` | "Math.random() is not available: ... so it has no randomness" | The seal. |
| `fetch`, `setTimeout` | "ReferenceError: fetch is not defined", "... setTimeout is not defined" | Absence. |
| Code from a string through `(() => {}).constructor` | "eval / new Function is not available: configuration cannot build code from strings" | The seal. |

Wall time and peak memory for the memory tests were read by hand from `/usr/bin/time -l` and are not in `results/`.

The type checker stops none of these except the `node:fs` import (the hostile files declare `process`, `fetch` and `setTimeout` themselves so that the checker does not stop them first). `Date.now()` and `Math.random()` pass the type checker, because the standard library's declarations still describe them. Removing them from the types would mean shipping a trimmed copy of the standard library declarations; that was not built.

### Which limits are native and which are not

| Limit | goja | How it is enforced here |
|---|---|---|
| Wall time | Native: `Runtime.Interrupt`, checked between instructions | A timer calls it. |
| Call depth | Native: `SetMaxCallStackSize` | Set to 2,000. |
| String length | Native, fixed | Nothing to do. |
| Step count | **None.** No instruction counter is exposed. | Not enforced. Time is the only measure, so the same configuration can pass on a fast machine and fail on a slow one. |
| Memory | **None.** No accounting, no limit. | A goroutine reads the Go heap of the whole process every millisecond and interrupts past the limit. It measures the process, not the script; it overshoots (447 MiB against a limit of 256); and it cannot stop one built-in call that allocates everything at once. |
| A built-in call that is already running | **Cannot be interrupted.** | The watchdog ends the process after a grace period, or at four times the memory limit. A command-line tool can do that. A control plane evaluating a source inside its own process cannot, and would need a child process or a different engine. |
| Output size, number of objects | None | Not enforced, except indirectly through memory. |

### The other engine: QuickJS in WebAssembly

goja ran everything, so the fallback was not needed to evaluate. It was tried briefly anyway, because a WebAssembly sandbox is the usual answer to the two things goja lacks: a hard memory limit, and a stop that works inside built-ins. `spike-quickjs-wasm` runs the same prelude and the same esbuild output through `github.com/fastschema/qjs` (QuickJS compiled to WebAssembly, run by wazero, no cgo). Results are in `results/quickjs/`.

| Test | Result |
|---|---|
| Production configuration | Correct log, first try. Engine start 0.35 s, run 3 ms. |
| Infinite loop | Stopped at 2.2 s by wazero closing the module at a context deadline. The package then panics instead of returning an error. Its own `MaxExecutionTime` option did nothing: with it set, the loop ran for three minutes until I ended the process, and the interrupt handler behind it is commented out in the package's C source. |
| Unbounded recursion | "InternalError: invalid opcode: pc=9 opcode=0x00" in 3 ms. Stopped, with a message that says nothing. |
| String that doubles | "InternalError: out of memory" in 0.18 s. The limit was set to 256 MiB; the process peaked at 621 MiB. |
| Array that doubles | Not stopped by the memory limit. Stopped by the deadline at 2.1 s, at 528 MiB. |
| 2 GiB in one built-in call | "RangeError: invalid string length" in 2 ms. |
| `Date.now()`, `Math.random()` | Both worked. The spike does no sealing, and the package hands the module the wall clock. Sealing is work that has to be redone per engine. |
| 1,000 workloads | Correct, run 0.20 s (goja: 0.04 s). |
| 10,000 workloads | Crashed: "wasm error: out of bounds memory access". |

The principle holds: a deadline enforced by the WebAssembly runtime stops anything, including a built-in. This particular package is not ready to carry it (version 0.0.6: a limit that is not wired up, panics, a crash at 10,000 workloads, about five times slower than goja). A serious attempt would embed QuickJS under wazero directly, with a cap on the module's linear memory. That was not built.

## Type checking without Node

There are two moments: while editing, and in the command-line tool. Both need a TypeScript type checker and the generated `kinds.d.ts`. Neither needs Node, as of today. What was tried, in order:

**1. The typescript-go project ("tsgo").** `github.com/microsoft/typescript-go` is archived. Its last commit, on 2026-08-20, is "Add closure notice and link to original repo". It still installs with the Go toolchain alone:

```
$ go install github.com/microsoft/typescript-go/cmd/tsgo@latest     # 83 s
$ tsgo --version
Version 7.1.0-dev
```

**2. The compiler in its new home.** The Go code now lives in `github.com/microsoft/TypeScript`, in the folder `tsc`, as the module `github.com/microsoft/TypeScript/tsc`. It installs with the Go toolchain alone. The module needs Go 1.27, and Go 1.26.5 fetched 1.27.4 by itself:

```
$ go install github.com/microsoft/TypeScript/tsc/cmd/tsc@latest
go: downloading github.com/microsoft/TypeScript/tsc v0.0.0-20261207171259-4b1aa6c744a2
go: github.com/microsoft/TypeScript/tsc@v0.0.0-20261207171259-4b1aa6c744a2 requires go >= 1.27; switching to go1.27.4
go: downloading go1.27.4 (darwin/arm64)
...
$ tsc --version
Version 7.2.0-dev
```

That took 127 seconds and gave a 40.1 MiB binary. It builds the tip of the main branch, not a release. A release cannot be named: `go list -m github.com/microsoft/TypeScript/tsc@v7.0.2` answers "invalid version: unknown revision tsc/v7.0.2", because the release tags are on the repository and not on the module in the subfolder. The commit behind the tag does resolve (to `v0.0.0-20260708042240-1e4744d68260`), so a release can be pinned by commit. That pinned build was resolved and not built.

**3. As a Go library.** No. The module contains `cmd/tsc` and `internal/` and nothing else, so no package can be imported:

```
package tsprobe
	main.go:6:2: use of internal package github.com/microsoft/TypeScript/tsc/internal/parser not allowed
```

**4. Release status as of 2026-12-07.** TypeScript 7 is released. The npm package `typescript` has these tags: `latest` 7.0.2, `rc` 7.1.1-rc, `beta` 7.1.0-beta, `next` 7.2.0-dev.20261207.1. The newest GitHub release is "TypeScript 7.0.2", published 2026-08-20. The preview package `@typescript/native-preview` stops at 7.0.0-dev.20260707.2.

**5. The released binary, without Node.** `npm install typescript@7.0.2` in `npm-typescript/` brings two packages: a small JavaScript launcher, and `@typescript/typescript-darwin-arm64`, which holds a 22.6 MiB native executable and the standard library declarations. The executable runs by itself:

```
$ env -i PATH=/nonexistent npm-typescript/node_modules/@typescript/typescript-darwin-arm64/lib/tsc --version
Version 7.0.2
```

With an empty environment and no Node on the path it type-checked the configurations and exited 0. This binary produced every type-checker output in this file. Node and npm were used once, to download it; any tool that can fetch a tarball from the npm registry could do the same, which was not tried. The 7.2.0-dev build from `go install` gave identical output on all 34 files under `mistakes/`, `types-exploration/` and `hostile/` (compared by hand, file by file).

**6. Inside a Go program.** The compiler cross-compiles to WebAssembly with the Go toolchain (`GOOS=wasip1 GOARCH=wasm go build`, 104 seconds, 51.8 MiB), and its source has its own entry points for that target. `spike-tsc-wasm` loads the module with wazero and runs it on a folder mounted read-only:

```
$ spike-tsc-wasm tsc.wasm mistakes --pretty false
1-misspelled-field.ts(21,3): error TS2561: Object literal may only specify known properties, but 'imge' does not exist in type 'WorkloadFields'. Did you mean to write 'image'?
3-unpinned-image.ts(21,3): error TS2322: Type '"registry.example/api:1.4.2"' is not assignable to type '`${string}@sha256:${string}`'.
4a-missing-reference-handle.ts(28,19): error TS2304: Cannot find name 'paymnts'.
5a-conflict-layer.ts(3,24): error TS2307: Cannot find module '../configs/plain/base' or its corresponding type declarations.
5b-conflict-same-object.ts(29,3): error TS1117: An object literal cannot have multiple properties with the same name.
5c-conflict-spread-order.ts(27,3): error TS2783: 'replicas' is specified more than once, so this usage will be overwritten.
[spike] load module 320ms, type check 268ms, tsc exit code 2
[exit 2]
```

The diagnostics match the native binary's (the `5a` line is new because only `mistakes/` was mounted, so the base it imports is out of sight). The first load took 10.6 seconds, while wazero compiled the module to machine code, and 0.3 to 0.4 seconds after that with wazero's compilation cache, which is 178 MiB on disk. Peak memory was 777 MiB on the first run and 408 MiB on a cached one (read by hand from `/usr/bin/time -l`). So "type checking inside the Go binary, no Node, no second executable" is possible today at the price of about 52 MiB of embedded module plus wazero, a cache, and that much memory.

**What this means for the two moments.**

- **In the command-line tool** there are three workable shapes: ship or fetch the native `tsc` beside the tool and run it as a child process; embed the WebAssembly module; or do not type-check in the tool at all and rely on the Go validation, which the mistake table shows is the stronger check for everything except a silent overwrite by spread. `tsconf` does the third. It does not call a type checker.
- **While editing**, an editor needs a TypeScript language service and `kinds.d.ts`. The repository has tags named `vscode-typescript/v1.0.x` and the compiler's command has a source file named `lsp.go`, which suggests an editor extension and a language-server mode; neither was looked at further. No editor was run in this experiment, so the editing experience is not shown here.

## Could a restricted subset be enforced by the tool

**What can be walked.** esbuild's Go API does not expose its syntax tree; the parser is in `internal` packages. The TypeScript compiler's tree is `internal` too. What a Go program can walk today is goja's parser output (`goja/parser`, `goja/ast`, public) on the JavaScript that esbuild emits. `tsconf lint` does that in 105 lines: it walks the tree by reflection and reports loops, `if` and `switch`, functions, classes, assignments, `++` and `--`, `try` and `throw`, mapped back to the `.ts` line through the source map.

It separates the two styles. The plain configuration passes, and the free one gets fifteen findings:

```
$ tsconf lint configs/plain/prod.ts
[exit 0]
```

```
$ tsconf lint configs/free/prod.ts
base.ts:33:0: a function is not allowed in a declarations-only configuration
base.ts:35:2: a for-of loop is not allowed in a declarations-only configuration
base.ts:36:4: an assignment to something that already exists is not allowed in a declarations-only configuration
base.ts:38:2: a for-of loop is not allowed in a declarations-only configuration
base.ts:39:4: an assignment to something that already exists is not allowed in a declarations-only configuration
base.ts:46:35: an arrow function is not allowed in a declarations-only configuration
base.ts:48:19: a throw statement is not allowed in a declarations-only configuration
base.ts:48:6: an if statement is not allowed in a declarations-only configuration
base.ts:52:2: an if statement is not allowed in a declarations-only configuration
base.ts:52:35: an assignment to something that already exists is not allowed in a declarations-only configuration
base.ts:53:2: an if statement is not allowed in a declarations-only configuration
base.ts:53:35: an assignment to something that already exists is not allowed in a declarations-only configuration
base.ts:58:0: a for-of loop is not allowed in a declarations-only configuration
prod.ts:7:0: a for-of loop is not allowed in a declarations-only configuration
prod.ts:8:2: an if statement is not allowed in a declarations-only configuration
[exit 1]
```

**What it cannot see.** Three things, each observed:

- **It reads esbuild's output, not the source.** In the bundle every top-level `const` has become `var` (visible in `results/generated/prod-plain.bundle.js`), so "no `let`" cannot be checked there, and type annotations are gone. A real check needs the TypeScript tree, which means the compiler as a child process or as WebAssembly, or a second TypeScript parser in Go.
- **Built-in methods are loops and mutation.** `hostile/l1-lint-blind-spots.ts` has no loop, function or assignment in it and passes the lint. It contains `names.forEach(String)`, `"x".repeat(1e6).split("").map(Number).join("").padEnd(2 ** 28)`, `names.push("d")` and `Object.assign(names, ...)`.
- **So a syntax subset does not bound cost.** Forbidding loops does not forbid `repeat`. Bounding cost by syntax needs an allow-list of what may be called as well: the kind functions, `override`, `ref`, `.key()`, spread, and perhaps `Math.max`. At that point the language is object literals, constants, spread and a dozen named calls. That is a small configuration language with TypeScript's syntax and tooling, and it is close to what the plain style already is.

**How much work.** The sketch is 105 lines. A dependable version looks like days, not weeks, on top of a real TypeScript tree: an allow-list of syntax, an allow-list of callable names resolved through imports, a rule for `as any`, and tests. That is an estimate. The harder cost is keeping pace with the language.

**What it would cost in usefulness.** Under "declarations only", the production rule "every workload has at least 3 replicas" cannot be written as a rule, only as one line per workload, and reuse is limited to spreading objects. Both can be given back as host-provided calls (an `override` that takes a kind and applies to all of its objects, for example). The HCL arm's reuse and layering are host-defined constructs of that sort. Each such call is a piece of dialect that the project invents and agents have not seen before.

**Opinion.** As a guarantee, the subset is weak: it cannot replace the budget, and the budget is needed regardless. As a review aid it is cheap and useful. A tool that says "this file is declarations only" or "this file contains a program: 15 constructs, listed" tells a reviewer how carefully to read, and a policy could require the first for some tenants. The stronger answer to the reviewer's worry is already in the design: people review the plan, which is the evaluated data, and the plan is the same whichever style produced it.

## Timings and binary size

One laptop (Apple silicon, macOS), three runs each, ranges shown (`results/timing/timing.txt`). The synthetic configurations describe exactly the objects of the other arm's generator: n workloads on the shared default, n/10 secrets, every third workload with its own memory, each calling the one before. "Written out" is one `workload(...)` call per workload (3.05 MB of TypeScript at 10,000). "A loop" is a 15-line program that declares the same workloads with one fixed image digest. The output for "written out" is byte-identical to the Starlark output of the other arm at 1,000 and at 10,000 (checked by hand with `cmp`).

| Configuration | Strip types and bundle (esbuild) | Run (goja) | Validate (Go) | Total | Peak memory of the process |
|---|---|---|---|---|---|
| Base, 2 workloads | 1.2 to 1.4 ms | 0.6 to 0.7 ms | 0.04 ms | 1.9 to 2.0 ms | 20 MiB |
| Production layer | 1.2 to 1.4 ms | 0.6 to 1.1 ms | 0.04 ms | 1.9 to 2.3 ms | 20 to 22 MiB |
| 1,000 workloads, written out | 12 ms | 40 to 41 ms | 8 ms | 59 to 61 ms | 44 to 46 MiB |
| 1,000 workloads, a loop | 1.5 to 1.7 ms | 33 to 34 ms | 8 ms | 42 to 44 ms | 34 to 35 MiB |
| 10,000 workloads, written out | 97 to 102 ms | 405 to 409 ms | 78 to 83 ms | 585 to 590 ms | 213 to 251 MiB |
| 10,000 workloads, a loop | 1.5 to 1.9 ms | 338 to 350 ms | 76 to 84 ms | 418 to 435 ms | 138 to 148 MiB |

For comparison, the other write-up reports for 10,000 workloads: Starlark 0.12 s and 77 MiB, HCL 0.45 s and 264 MiB, CUE 1.67 s and 554 MiB. TypeScript through goja lands near HCL and about five times behind Starlark. For the base configuration it is the slowest of the four (about 1.9 ms against 0.12 to 0.48 ms), and most of that is esbuild starting up. Nothing here was profiled or tuned. Recording the source position of each declaration was checked and is not the cost: with it switched off the 10,000 run took the same time.

The 10,000-workload configuration peaks close to the default 256 MiB memory budget. It passed under the default in three runs out of three; a budget that near a legitimate size is a flaky budget, which is a consequence of measuring the process heap and not the script.

Type checking is a separate cost and grows faster than evaluation. The native 7.0.2 binary checked the 1,000-workload file in 0.13 s and the 10,000-workload file in 3.6 s (between 0.08 and 0.21 s, and between 3.6 and 3.9 s, across the runs made during the experiment).

**What the engine adds to the binary.** Small programs with the same validator were built with and without each library (default build, and stripped with `-ldflags="-s -w"`):

| Program | Default build | Stripped |
|---|---|---|
| Validator only, no engine | 3.1 MiB | 2.1 MiB |
| With goja | 13.8 MiB | 9.9 MiB |
| With esbuild | 10.7 MiB | 7.6 MiB |
| With both | 21.1 MiB | 15.1 MiB |
| `tsconf` itself | 21.6 MiB | 15.5 MiB |

So goja adds about 10.7 MiB, esbuild about 7.6 MiB, and the two together 18 MiB (13 MiB stripped). The other arm's binary, which holds CUE, Starlark and HCL together, is 25.5 MiB. Embedding the type checker as WebAssembly would add about 52 MiB for the module, plus wazero (the spike binary, which is little more than wazero, is 7.3 MiB).

## The agent's log

This is reported as it happened. One agent, one session.

**Attempts before the base configuration first evaluated correctly: two runs, one version of the configuration.** `configs/plain/base.ts` was written once, before anything had been run. The first run failed before reaching it, on a bug in my own Go host:

```
the configuration threw an error:
SyntaxError: SyntaxError: Async generators are not supported yet at <seal>:15:79
```

My sealing script used `async function* () {}` to reach a prototype, and goja does not parse async generators. The message named the file and the column and the fix took one edit. The second run, with the configuration unchanged, printed the JSON, and it was byte-identical to the CUE, Starlark and HCL outputs on the first comparison. The type checker accepted it on its first run. The plain production layer, the free base and the free production layer each evaluated correctly and type-checked on their first run.

That result needs its caveat stated plainly. I designed the functions the configuration calls, in the same session, minutes before writing the configuration. The count shows that TypeScript's own syntax and typing rules cost me nothing; it does not show how an agent does against a prelude it has never seen.

**Where knowing TypeScript mattered.** I wrote the shared default with `satisfies Partial<WorkloadFields>` without thinking about it. Written without it, the configuration is rejected by the type checker with a message about `string` and a union of eight template types (`e5`), though it evaluates. An author who does not know the idiom meets that message on the first shared default they write.

**My mistakes, all in the host or in my predictions, none in a configuration:**

- The async generator above.
- A Go API that does not exist (`file.NewFileSet`). I guessed it from the shape of Go's own `go/token`. The compiler said "undefined: file.NewFileSet" and reading goja's source gave the answer.
- The first version of the validator reported a misspelled required field twice: `imge` is unknown, and `image` is missing. The second line is a consequence of the first, and I removed it. The other arm records the same mistake in its HCL host.
- The first duplicate-declaration message said the object's name twice.
- Running `tsc` on a single file next to a `tsconfig.json` failed with "error TS5112: tsconfig.json is present but will not be loaded if files are specified on commandline. Use '--ignoreConfig' to skip this error." That behavior is new in TypeScript 7 and I did not know it. The message gave the flag.
- I predicted that a template string stored in a `const` would be widened to `string` and rejected as an image. It was accepted: the checker folds a template made of constants. The file `e1` keeps the wrong prediction's test case and the write-up reports what happened.
- The QuickJS spike hung for three minutes on the infinite loop because I trusted an option named `MaxExecutionTime`. Nothing reported that the option does nothing. I found the commented-out handler by searching the package's C source.
- My first synthetic generator described different objects from the other arm's. I rewrote it to match after reading theirs.

**How useful the error messages were.** goja's and Go's were exact and short. esbuild's were the best to read (a snippet with the two places marked). The type checker's were exact about position and, for the template-literal and union types, long and written in the vocabulary of the type system. The Go host's rejections are the only ones in the design's shape, and they exist because the host had to write them, which is the same finding as the other arm's. Using the validator as an author, I never needed more than its one sentence.

## What this shows about the two objections

### 1. Can TypeScript configuration be evaluated with no Node or other separate runtime, and what still needs one?

**Yes.** Evaluation needs nothing outside the Go binary: esbuild strips the types and goja runs the result, both as Go libraries with no cgo, and together they add about 18 MiB. The kinds arrive as data at run time, and the declarations and the prelude are generated from them by the tool.

**Type checking no longer needs Node either.** TypeScript 7 is a native program. What it needs is a second executable or a large embedded module, because it cannot be linked as a Go library:

| Moment | What is needed today | Node |
|---|---|---|
| Evaluating a source | The Go binary | No |
| Validating against kinds | The Go binary | No |
| Type checking in the command-line tool | Optional. Either the native `tsc` beside the tool, or about 52 MiB of module plus wazero embedded | No. npm is the usual way to get the released binary; `go install` builds the main branch only |
| Type checking in an editor | A TypeScript language service and the generated `kinds.d.ts` | Not tested here |

What remains is delivery and coupling. The project would depend on a compiler it cannot import, whose releases cannot be named through the Go module system, and whose language service the editor brings. The generated declarations have to be on disk and current for the editor to be right. None of that touches the control plane, which only evaluates and validates.

### 2. How far do a budget and a sealed engine go toward the guarantees of a non-Turing-complete language, and what remains different?

**Sealing goes all the way, for what was tested.** No configuration here reached a file, the environment, the network, the clock or randomness, and the reason is the strong kind: the engine does not have those abilities unless the host adds them. This is the same footing as Starlark and HCL in the other arm.

**The budget goes most of the way on time and part of the way on memory.**

- Time: a hard limit that worked every time for script code, natively. It is wall time, not steps, so the limit means different things on different machines. goja has no step counter. Starlark does.
- Call depth: native and exact.
- Memory: not native. The watchdog is approximate and overshoots, and one built-in call can outrun it, at which point only ending the process helps. For a command-line tool that is acceptable. For a control plane that evaluates sources inside its own process it is not, and the answer there is a child process per evaluation or an engine inside a WebAssembly sandbox, which this experiment tried only as an unsuccessful spike.

The other write-up's finding applies here unchanged: CUE, Starlark and HCL all terminate by design, and all three still needed a budget for time and memory that only the host can impose. Only Starlark could be stopped from outside without ending the process. On that measure goja is in Starlark's position, not behind the others: it can be interrupted, and CUE and HCL could not.

**What remains different, after the budget:**

- **A budget turns "runs forever" into "fails at the limit". It does not say in advance that a configuration will finish.** A language that cannot loop gives that answer for free; here the answer is only known by running.
- **The failure is less explainable.** "Stopped after 2 seconds" names a line, and nothing about why.
- **The configuration is a program whenever the author wants it to be.** The free style above is legal, typed and correct, and a person cannot review it by reading. Nothing in the engine prevents it. The lint sketch detects it by syntax, and cannot bound what built-in methods do.
- **Disagreement is not an error.** Spread and `override` are last-writer-wins, as in Starlark. Only a second declaration of the same object is rejected, and that is the host's doing. CUE alone treats two different values for one field as a conflict.
- **There is more to seal as the engine grows.** The list of removed globals is short today. Each engine upgrade can add to it, and each new built-in is a new way to spend time or memory in one call.
- **Determinism rests on the engine's implementation**, not on the language's definition. It was not tested beyond identical output across runs on one machine.

So the two objections come apart. The runtime objection is answered: no Node, no separate runtime for evaluation. The Turing-completeness objection is answered for safety (it stops, it is sealed, and CUE and HCL needed the same watchdog) and not for reviewability, which is the half the design cares about most. Whether that matters depends on how much weight the plan carries as the review surface. If people review the plan, the source's style matters less. If people are expected to review the source, plain style has to be enforced, and enforcing it means building and maintaining a subset that agents then have to learn.

## What this experiment does not show

- **Anything beyond two flat kinds.** No nested records, tagged unions, labels, change effects, secrets as a type, CEL constraints, tenants or exports. Generated types for nested or recursive kinds could be much harder to read than the ones above.
- **An agent writing against a prelude it did not design.** The attempt count is one agent using functions it invented minutes earlier. A fair test gives several agents only the generated `kinds.d.ts` and counts attempts.
- **Readability for people.** Nobody but the agent that wrote these configurations has read them. Both styles are printed above so that people can judge.
- **The editing experience.** No editor or language server was run. Completion, hover text and how quickly a stale `kinds.d.ts` misleads were not observed.
- **A hard memory limit.** None was achieved. The watchdog is approximate, and the QuickJS spike was not a working alternative.
- **Evaluation inside a control plane.** Nothing ran concurrently, in a long-lived process, or with a budget shared across evaluations. The last-resort stop in this program is ending the process.
- **Determinism across machines and versions.** Not tested: floating-point results of `Math` functions on different CPU architectures, Unicode tables changing between versions of the engine's dependencies, or a goja upgrade changing behavior. `Intl` is absent, which removes locale as a source, and that was observed, not designed.
- **Hostile authors.** The sealing tests are a dozen obvious attempts, not an audit. A configuration can replace built-in methods the prelude uses (`Array.prototype.map`, `Object.assign`) and so change what is recorded; the result still goes through the Go validation, so this was judged not to be an escape, and it was not tested. Symbolic links out of the configuration folder and esbuild's non-code loaders were not tested.
- **Pinned, reproducible type checking.** The release was pinned by commit in the Go module system but that build was not made. Fetching the released binary without npm was not tried.
- **Type-checker cost at scale beyond one shape.** One synthetic shape, one machine. The step from 0.13 s at 1,000 workloads to 3.6 s at 10,000 was observed and not explained.
- **Performance that can be relied on.** Three runs on one laptop, no profiling, default settings. goja and the prelude were not tuned.
- **Unresolved references in a plan.** `-allow-unresolved` accepts them; nothing downstream consumes the result.
- **A ranking against CUE, Starlark and HCL.** This arm was run separately, by a different session, with its own host. The outputs are comparable because they are byte-identical. The hosts, the error wording and the attempt counts are not controlled comparisons.
