# CUE as the authoring language, and possibly the schema language

Compiled on 2026-12-07. This file assesses CUE for two jobs in [the design sketch](../design.md): the one official authoring language (section "Authoring"), and a replacement for the purpose-built type system chosen in [ADR 0011](../adr/0011-type-system-and-expression-language.md). Terms follow [CONTEXT.md](../../CONTEXT.md).

Sourcing: a plain link was opened on that date. A link marked "(search)" was not opened; the claim rests on what the search result showed for that page. Anything else is under "Not verified" at the end. A paragraph that starts with "Reasoning:" applies sourced facts to this design and is mine. "Three ways to use it" is judgment only.

## Short answer

- CUE meets four of the five authoring requirements on paper: it embeds in a Go binary as a library, its evaluation packages are sealed off from files and network, it can check data against a schema built at runtime, and it reuses by unification, not text templating. "Always terminates" holds only in a weak sense: nothing bounds the time or memory an evaluation takes.
- As the stored schema language it fits poorly today. It has no 1.0, v0.18.0 (November 2026) made two breaking language changes, KubeVela needed a rewriting layer to keep stored CUE working across an engine upgrade, and Grafana archived the one project that used CUE subsumption to classify schema changes.
- No evidence exists, in either direction, on how well language models write CUE.

## 1. State of the language and the Go implementation

**Latest release.** v0.18.0 is marked Latest on GitHub, released on 24 November ([releases](https://github.com/cue-lang/cue/releases)); pkg.go.dev dates the Go module version 20 November 2026 ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)). Before it came v0.17.0 on 29 June and v0.17.1 on 16 July. GitHub's page omits the year; 2026 comes from pkg.go.dev and from a cuelang.org page modified on 29 June 2026 that names v0.17.0 as the latest ([evalv3 FAQ](https://cuelang.org/docs/concept/faq/upgrading-from-evalv2-to-evalv3/)).

**1.0.** It has not shipped, and I found no schedule. The v0.18.0 notes do not mention it ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)). The Go package docs still describe clean-up to finish "before v1.0.0", and pkg.go.dev does not mark the module as a stable version ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)). The plan stated with v0.3.0 was a stability guarantee for the language first, then the API and tooling, with minor releases allowed to break compatibility until then ([v0.3.0 notes](https://newreleases.io/project/github/cuelang/cue/release/v0.3.0), search).

**Long-term support.** The v0.18.0 notes call it "our first long-term support release" and say CUE Labs now builds, signs and publishes CUE on cue.dev, alongside a paid CUE Enterprise ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)). The Enterprise page promises "fixes for the long-term support versions you stay on" and names no versions, period or compatibility guarantee ([CUE for enterprises](https://cue.dev/products/cue-for-enterprises/)). CUE Labs is a venture-backed company that came out of stealth on 30 October 2025 ([press release](https://www.prnewswire.com/de/news-releases/sequoia-backed-cue-labs-the-company-behind-widely-adopted-cue-open-source-project-emerges-from-stealth-to-tackle-multi-billion-dollar-configuration-challenge-302599637.html), search).

**The language is still changing.** v0.18.0 makes two experiments standard and breaking: embedding a closed value now closes the enclosing struct, with a new postfix `...` to reopen it, and the old alias syntax is rejected. Integer arithmetic also changed. Experiments in the same release add function literals and calls, and make lists open by default. Each module declares a language version and its files are parsed at that version; `cue mod upgrade` rewrites a module, and "a file at `v0.18.0` or later has no way back" ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)). v0.11 removed `+` and `*` on lists ([FAQ](https://cuelang.org/docs/concept/faq/removing-list-arithmetic-operators-v0.11/), search).

**Go API (`cuelang.org/go`).** There is no written stability promise; deprecated functions stay "for at least some time" ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)). v0.13.0 removed long-deprecated `cue.Runtime` methods ([v0.13.0](https://github.com/cue-lang/cue/releases/tag/v0.13.0)). v0.18.0 changes what `cue.IsIncomplete` and `Value.Equals` report and schedules a package for removal in v0.19 ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)). Building from source needs Go 1.26 or later ([README](https://github.com/cue-lang/cue), search).

**Evaluator.** The new evaluator, evalv3, is the default from v0.13.0 (22 May; the page shows no year), which reports gains "of between 5% and 80% for a variety of projects" and up to 5x for some ([v0.13.0](https://github.com/cue-lang/cue/releases/tag/v0.13.0)). The old evaluator was deleted in the v0.15 cycle ([v0.15.0-alpha.1](https://newreleases.io/project/github/cue-lang/cue/release/v0.15.0-alpha.1), search), and a maintainer called evalv3 "the only evaluator" in October 2026 ([issue 2853](https://github.com/cue-lang/cue/issues/2853)).

**Language server and editors.** `cue lsp` first shipped in v0.15.0 with go-to-definition, references, rename, completion, hover and formatting ([v0.15.0](https://newreleases.io/project/github/cue-lang/cue/release/v0.15.0), search). There is an official VS Code extension and setup notes for Neovim, Helix and Emacs ([LSP wiki](https://github.com/cue-lang/cue/wiki/LSP:-Getting-started), search). v0.18.0 fixes a v0.17.0 regression in it and adds hover that shows a field's unified value ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)).

**Modules and registry.** Modules are OCI artifacts, and the Central Registry at registry.cue.works is the default source ([cue help modules](https://cuelang.org/docs/reference/command/cue-help-modules/), search). cue.dev presents the registry and a library of curated schemas as products ([cue.dev](https://cue.dev/)). A cuelang.org tutorial still describes the registry as in alpha testing ([tutorial](https://cuelang.org/docs/tutorial/working-with-the-central-registry), search), and the Go client package says its API "may change at any time" ([modregistry](https://pkg.go.dev/cuelang.org/go/mod/modregistry), search).

## 2. The model in brief

All statements here are from [the language specification](https://cuelang.org/docs/reference/spec/) (page modified 29 June 2026) unless another link is given.

- **One lattice.** Types, constraints and concrete data are all values in one ordered set. `int`, `>=1 & <=10` and `7` are the same sort of thing at different levels of precision. A schema is a value that is not yet concrete.
- **Unification.** `a & b` is the most general value that satisfies both. It is "commutative, associative, and idempotent", so the order of files and declarations does not matter. Two different concrete values for one field are an error, never an override.
- **Disjunctions and defaults.** `a | b` means either. One arm can be marked with `*` as the default, for example `*"tcp" | "udp"`.
- **Definitions and closedness.** Structs are open by default. A definition (`#Name`) is closed when referenced: fields it does not declare are rejected. `...` reopens a struct. Fields are regular, optional (`?`) or required (`!`); `[pattern]: T` constrains every matching field, which is how a map keyed by name is written.
- **Comprehensions.** `for`, `if` and `let` clauses build lists and structs from other values.
- **No functions in the stable language.** The specification defines only built-in functions. v0.18.0 adds function literals as an experiment; "recursion via closures, such as with a fixed-point combinator, is detected as a structural cycle" ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)).
- **Attributes.** `@name(args)` on a field or struct. "Attributes do not influence the evaluation of CUE"; they pile up through unification and it is up to the consuming program to read them. The Go API exposes them through `Value.Attribute` and `Value.Attributes` ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)).
- **Number suffixes.** `K`, `M`, `G`, `T`, `P`, each optionally with `i`, multiply a literal: `1.5G` is `1_500_000_000`. The result is a plain number. There are no unit types.

**What "not Turing complete" guarantees.** The specification makes no statement about Turing completeness, termination or complexity. It says a structural cycle "can result in infinite structure or evaluation loops" and that implementations "should be able to detect such structural cycles dynamically". So termination rests on the evaluator's cycle detection, not on the grammar. It says nothing about cost: see the reports in section 5. v0.17.1 added a limit on expression nesting depth and a bound on YAML alias expansion ([dependency update quoting the notes](https://gitlab.com/yaook/operator/-/merge_requests/3195), search), which shows input blow-ups are handled one case at a time.

## 3. Fit for authoring

Against the five requirements in the design sketch:

- **Always terminate.** Met in the weak sense above. Reasoning: because the control plane evaluates a source itself, it needs its own limit on time and memory around every evaluation, and I found no documented budget option in the Go API.
- **Deterministic and sealed off.** "All packages except those defined in the tool subdirectory are hermetic": no file contents, no file system queries, no network, no information about the environment, "only reproducible random generators". File, HTTP, exec and OS access live in `tool/` packages used through `cue cmd` ([standard library](https://pkg.go.dev/cuelang.org/go/pkg)). Loading is separate from evaluation: `Context.CompileString` "parses and builds a Value from the given source string", while modules and dependencies go through the `cue/load` package ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)), and `@embed` directives read files at load time ([v0.13.0](https://github.com/cue-lang/cue/releases/tag/v0.13.0)). Reasoning: the evaluator is sealed; the loader is where the control plane must confine a source to its own Git tree.
- **Run inside the Go binary.** CUE is a Go library, and "values are immutable and all methods can be invoked concurrently" ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)).
- **Check against kinds directly.** `Context.CompileString`, `Context.BuildExpr` and `Context.Encode` build values at runtime from text, syntax trees or Go values; `Value.Unify` combines data with a schema and `Value.Validate` reports errors, with the `Concrete` option to demand finished data ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)). Reasoning: the tool can fetch kinds from the server and turn each into a CUE value in memory, with no generated files.
- **Reuse without templating text.** Reuse is by referencing and unifying values, comprehensions, and importing modules.

**Typed references.** Reasoning: a CUE reference points at a field in the same evaluation, not at an object in the store. A reference in this design's sense would be written as data, for example a struct with a kind and a name, which CUE checks for shape only. This matches [ADR 0008](../adr/0008-identity-references-and-deletion.md): an unresolved reference is legal, so the authoring tool must not fail on a target it cannot see, and resolution stays in the plan. Inside one source, an author can still point at another declared object by CUE reference and get a misspelling caught locally.

**Tagged unions.** Reasoning: a disjunction of closed definitions that each fix a discriminator field to a different literal. This is a convention; CUE does not require the tag.

**Defaults.** The `*` marker. Reasoning: with the purpose-built type system kept on the server, defaults are stated in the kind and applied by the server, so the authoring side must either omit them or mirror them exactly.

**Secret and change effect.** Reasoning: attributes such as `@secret()` or `@effect(restart)` can carry both, and the Go API can read them. CUE gives them no meaning, so it will not catch a misspelled attribute or a field with none; a separate check has to.

**Multi-file and multi-team composition.** Reasoning: order independence means files from several teams unify into one result or fail with a conflict; there is no "last one wins". That agrees with one writer per object. Shared schemas and building blocks travel as modules.

**Errors with file and line.** `Value.Err` and `Value.Validate` return errors that "may contain several errors", and `Value.Pos` gives a position ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)). The documentation shows `cue vet` naming the field and the file location for a "field not allowed" error ([example guide](https://tip.cuelang.org/docs/draft/cldd/spotting-errors-earlier-docker-compose-files), search). Quality of the messages is a separate matter: see section 5.

## 4. Fit as the schema language in the store

**Loading and applying at runtime.** Yes, with the same calls as in section 3. Two cautions from the package docs: a `Context` "may grow in size as more values are created or loaded", and combining values from different contexts leaves `Value.Context` undefined ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)). Reasoning: a long-running server needs a deliberate plan for context lifetime. I found no published figures for the cost of validating many small objects against one schema.

**Tenant-written schemas.** Reasoning: kinds can be added by tenants at runtime and are evaluated on every plan. With no bound on evaluation cost (section 2), a kind written in CUE is a way for one tenant to consume the control plane's CPU and memory. The closed construct set in ADR 0011 does not have this problem.

**Classifying a kind change (ADR 0002).** `Value.Subsume` "tests whether v is a backwards compatible (newer) API version of w" ([cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue)). Its meaning of compatible is lattice order, which is stricter than this design's. In [issue 1470](https://github.com/cue-lang/cue/issues/1470) (14 January 2022) the author of Grafana's Thema found that adding a field with a default is not subsumed: the answer was "required field is optional in subsumed value", a maintainer confirmed that the old schema "is more broad" than the new one, and Thema changed its own rules. [ADR 0002](../adr/0002-one-revision-per-kind.md) gives exactly that case, a new optional field with a default, as its example of a compatible change. A later Thema fix dropped the `Schema()` and `Final()` options because they did not behave as its author expected ([Thema PR 193](https://github.com/grafana/thema/pull/193), search). Reasoning: subsumption is a starting point, not the classifier; the design would write its own rules on top, as Thema did.

**Export.** `cue def` and the `encoding/jsonschema` package emit JSON Schema; a closed definition becomes `additionalProperties: false` ([JSON Schema guide](https://cuelang.org/docs/concept/how-cue-works-with-json-schema), search). OpenAPI export targets 3.0 schema components and is lossy by admission: CUE is more expressive, so an exact equivalent does not exist for every constraint ([OpenAPI guide](https://cuelang.org/docs/concept/how-cue-works-with-openapi/), search).

**Construct by construct.** Reasoning from the specification:

| ADR 0011 construct | Closest CUE form | Gap |
|---|---|---|
| Scalars with units | Literal suffixes | The suffix is gone after parsing; `512Mi` and `536870912` are the same integer. A real unit type would be a string plus a convention. |
| Enums | Disjunction of literals | None. |
| Records | Closed definitions | Closedness rules changed in v0.18.0. |
| Lists; maps keyed by name | Lists; pattern constraints | The open-lists experiment may change list defaults. |
| Tagged unions | Disjunction of closed structs with a fixed tag field | By convention only. A failure reports every arm. |
| References | A struct convention plus an attribute | No notion of a stored object; nothing first-class to turn into a join or a deletion guard. |
| Labels | Pattern constraint on a string map | Keys are declared on a tenant, which a static schema cannot see. |
| Optional fields with defaults | `?` and `*` | The compatibility question above. |
| Secret; change effect | Attributes | Uninterpreted; "every field has a change effect" cannot be enforced by CUE. |
| CEL constraints | Constraints are part of the value | Covers one object. Policy across objects needs data from the store. |

**What CUE expresses that the constructs cannot.** Reasoning: bounds and patterns written inline as types, fields whose shape depends on another field's value, and schemas assembled by unifying fragments from several authors. ADR 0011 handles the first two with CEL and does not offer the third.

**Storing a schema forever.** The store keeps every revision, so a kind written today must be readable for the life of the cluster. KubeVela is the closest precedent: it stores CUE definitions in the cluster and evaluates them in its controller. Its v1.11.0 moved the engine from CUE v0.9.2 to v0.14.1, and stored definitions "can fail to render after the upgrade": list arithmetic and unquoted `error` labels became hard errors, and the new evaluator "can silently break" some default handling. KubeVela now rewrites stored CUE in memory at render time behind a flag, ships `vela def upgrade` and two compatibility scanners, and sets `CUE_EXPERIMENT=evalv3=0` as a temporary bridge that it says will stop working in a later CUE release ([CUE 0.14 compatibility layer](https://kubevela.io/docs/next/upgrade-guides/v1.11/cue-compatibility-layer/), page updated 28 November 2026). CUE's per-module language version helps, but v0.18.0 shows the direction is one-way and I found no statement on how long old language versions stay readable.

## 5. Known pain

- **Performance and memory.** An early report: emitting five Kubernetes objects took at least five minutes, about four CPUs and about 9 GB ([issue 391](https://github.com/cue-lang/cue/issues/391), search). A maintainer's umbrella issue of 22 February 2024 says closedness "has resulted in significant memory pressure (and as a result CPU pressure)" in larger configurations; it was closed on 16 October 2026 with closedness bookkeeping down about 44% and some embedding-heavy configurations down "a factor of two to three" ([issue 2853](https://github.com/cue-lang/cue/issues/2853)). During the v0.18 cycle, nested disjunctions got "up to 9% faster" with "up to 16% less memory", and `cue cmd` peak memory for 40 tasks fell "from about 500MB to about 125MB" ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)). Dagger's founder lists "crippling memory leaks" reported upstream and never fixed among the reasons it left ([Hacker News](https://hn.svelte.dev/item/46202624)); that experience predates evalv3.
- **Error messages.** A user who likes CUE: "CUE error messages can also be very verbose and unhelpful" ([Hacker News](https://hn.svelte.dev/item/46202624)). Failed disjunctions print nested "conflicting values" lines that are hard to trace ([issue 2209](https://github.com/cue-lang/cue/issues/2209), search). Since v0.14.0 a built-in `error` function lets a schema author attach a message to a disjunction arm ([how-to](https://cuelang.org/docs/howto/use-the-built-in-function-error/), search).
- **Learning curve.** Dagger: "the number one complaint from our early users was having to learn CUE" ([Hacker News](https://hn.svelte.dev/item/46202624)). Grafana's own contributor guide lists getting comfortable with Thema and CUE as a common obstacle ([kinds maturity guide](https://grafana.com/docs/grafana/latest/developers/kinds/maturity/), search).
- **Closedness surprises.** Until v0.18.0, embedding a closed value set its closedness aside ([specification](https://cuelang.org/docs/reference/spec/)); the fix is a breaking change with a migration tool. Selecting through a regular field that holds a definition now keeps its closedness, which it did not before ([v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0)).
- **Tooling gaps.** The language server first shipped in v0.15.0 and the v0.18 pre-release notes still describe it as under active development ([v0.18.0-alpha.2](https://newreleases.io/project/github/cue-lang/cue/release/v0.18.0-alpha.2), search). A user of Dagger's CUE SDK found "the API was clunky and incomplete" ([Hacker News](https://hn.svelte.dev/item/46202624)).

## 6. Experience reports

- **Dagger, adopted 2021, dropped 14 December 2023.** The first prototype was "essentially a CUE frontend to Buildkit". The announcement gives "a steep decline in usage", "not enough interest", and that developers want "to write code in a language they already know" ([Ending support for the Dagger CUE SDK](https://dagger.io/blog/ending-cue-support), 18 December 2023). The founder later named two causes: users having to learn CUE, and upstream bugs "that we diligently escalated upstream, but would never get fixed" ([Hacker News](https://hn.svelte.dev/item/46202624), about December 2025; the page shows only "11 months ago").
- **Grafana Thema and kindsys, archived.** Thema used CUE to keep a lineage of schema versions and to check mechanically that each change is backwards compatible or has a translation. The repository "was archived by the owner on Oct 23, 2026" and its README says it "is no longer actively maintained or supported" ([grafana/thema](https://github.com/grafana/thema)). Before that, Grafana's app SDK had noted that further development on Thema was on hold ([kindsys package](https://pkg.go.dev/github.com/grafana/grafana-app-sdk/kindsys), search). I found no written explanation from Grafana.
- **KubeVela, in use, with a recurring upgrade cost.** The only project found that evaluates stored CUE on the server side. See "Storing a schema forever" above ([compatibility layer](https://kubevela.io/docs/next/upgrade-guides/v1.11/cue-compatibility-layer/), 28 November 2026).
- **Timoni, in use, pre-stable.** A Kubernetes package manager that relies on "cuelang's type safety, code generation, and data validation features". Its README still says it "is still in its infancy" and that its APIs "may change in a backwards incompatible manner". Not archived as of 2026-12-07 ([stefanprodan/timoni](https://github.com/stefanprodan/timoni)).
- **Holos, positive.** The founder chose CUE because it "provides both strong type checking and validation of constraints", "unifies all configuration data" and shows where values come from; templated YAML "didn't catch errors early enough". The post names no drawbacks and gives no numbers ([Announcing Holos](https://holos.run/blog/announcing-holos), 28 October 2024).
- **Individual users.** One team generates "a couple thousand lines of k8s YAML from ~0.1x of that in CUE"; another user says CUE "absolutely does not make sense at a small scale" ([Hacker News](https://hn.svelte.dev/item/46202624)).
- **A team that chose KCL over CUE.** A draft, undated decision record prefers KCL because CUE's "unification model requires different thinking" and has no lambdas, while crediting CUE with better tooling. It reports no hands-on trial ([VSHN ADR 0044](https://kb.vshn.ch/app-catalog/adr/0044-configuration-language-kcl-vs-cue.html)).
- **Large companies.** cue.dev shows logos for Salesforce, Namespace, SafetyCulture, docomo and Loft Orbital, with no case studies ([cue.dev](https://cue.dev/)). I found no first-hand report from a large company.
- **Server-side schema language.** Apart from KubeVela, I found no orchestrator or control plane that stores CUE as its schema language. CUE's own Kubernetes page says Kubernetes has no direct support for CUE and that projects such as Istio use it to generate OpenAPI for CRDs ([Kubernetes integration](https://cuelang.org/docs/integration/kubernetes/), search).

## 7. AI agents and CUE

**No evidence exists that I could find.** Five searches returned no benchmark, measurement or first-hand report on how well current models write CUE, whether compared with HCL, Starlark, YAML or TypeScript or on its own, and none on whether a validate-and-retry loop closes a gap.

What is nearby: CUE Labs positions CUE as a check on configuration that AI wrote, not as something AI writes well: "CUE gives you a check: the same answer every time, against the schemas and policies you wrote" ([cue.dev](https://cue.dev/)). One study feeds linter errors back to a model that generates CloudFormation ([paper](https://huggingface.co/papers/2411.19043.md), search); it does not cover CUE.

Reasoning: one sourced fact cuts against CUE here: the syntax has changed under the models (list arithmetic removed in v0.11; embedding and aliases changed in v0.18.0), so part of what a model has seen is out of date. A second point is likely but unsourced: far less public CUE exists than HCL or YAML. One sourced fact cuts for it: evaluation is deterministic and errors carry positions, which is what a retry loop needs. Which effect wins is a measurement nobody has published. A two-day test with this design's own kinds would settle it.

## 8. Starlark, KCL and Pkl

**Starlark.** A Python dialect with a native Go implementation, so it embeds as easily as CUE. Its specification says "Execution is finite. The language does not allow recursion or unbounded loops" ([spec](https://github.com/bazelbuild/starlark/blob/c63d43647e651381fde7fbe004b0ac1a726a4240/spec.md), search). The Go implementation checks for recursion at runtime and lets the host cap execution steps and cancel a thread ([go.starlark.net/starlark](https://pkg.go.dev/go.starlark.net/starlark), search). It has no user-defined types, and I found no static type checker in the Go implementation, so checking against kinds happens only on the data it produces. It beats CUE on bounded execution and loses on checking while evaluating. It is also an imperative language with functions, which sits badly with "not a general-purpose programming language".

**KCL.** Statically typed with schemas, implemented in Rust; the Go SDK wraps a C API through cgo ([KCL bindings](https://github.com/kcl-lang/lib), search; [KCL's comparison with Pkl](https://www.kcl-lang.io/blog/2024-03-22-pkl-kcl-comparison), search). That fails "run inside the Go binary" as a pure-Go build.

**Pkl.** Typed, with constraints on types, implemented in Java and Kotlin ([KCL's comparison](https://www.kcl-lang.io/blog/2024-03-22-pkl-kcl-comparison), search). The Go binding works "by spawning the pkl cli as a child process" ([pkl-go evaluator](https://pkl-lang.org/go/0.8.0/evaluation.html), search). That fails "no separate runtime".

Neither KCL nor Pkl beats CUE on the stated requirements. Starlark beats it on termination and loses on checking against kinds.

## What CUE would give this design

- Authoring that checks against kinds while it evaluates, in-process, with no generated code.
- Composition across files and teams with no ordering rules and no overrides, which matches one writer per object.
- A sealed evaluator and a library that is safe to call from many goroutines.
- Editor support and a module system that the project would otherwise build itself.
- If also used for kinds: one language for schema, constraints and configuration, and constraints written inline with no second expression language.

## What it would cost

- A dependency with no 1.0, breaking language changes as recent as November 2026, and no written promise for the Go API.
- No bound on evaluation time or memory, in a control plane that evaluates sources itself and, if CUE is the schema language, evaluates tenant-written kinds on every plan.
- Error messages that users of CUE themselves call verbose, against a design goal of explaining failures clearly.
- If also used for kinds: units, references, the secret marker and change effect become conventions the server must police; the compatibility classifier is still the project's to write; and every stored kind is tied to the evolution of the CUE language.

## Three ways to use it

Everything in this section is judgment.

**(a) CUE for authoring only; the purpose-built type system stays on the server.** The best of the three if CUE is wanted. The tool translates each kind into a CUE value at runtime for early checking, and the server's plan remains the only authority. CUE's instability is then contained in sources, which live in Git, declare a language version and can be migrated with `cue mod upgrade`. Main risk: two type systems that disagree at the edges (defaults, unions, closedness), so that something passes locally and fails in the plan, or the reverse. Second risk: the control plane still runs the CUE evaluator on sources and needs a hard limit on time and memory around it.

**(b) CUE for both authoring and kinds, CEL only for policy across objects.** Not now. The evidence against is direct: KubeVela's compatibility layer, Thema's archive, and subsumption not matching ADR 0002's own example. Main risk: every kind ever stored depends on a language that still changes its core rules, and tenants gain a way to make the server do unbounded work. Revisit if CUE ships a 1.0 with a stated compatibility promise and an evaluation budget.

**(c) Not using CUE.** A sound fallback, because the server takes plain JSON and people review the plan. The realistic alternative among the candidates is Starlark with a step limit, with all type checking done by the server. Main risk: the tool cannot say what is wrong until the server has seen the data, and the official language ends up being a small programming language, which the requirement tried to exclude.

My recommendation is (a), conditional on a short spike that measures three things with this design's seed kinds: evaluation time and memory for a realistic source, how readable the errors are after translation from kinds, and how often an agent produces valid CUE at the first and third attempt.

## Not verified

- The year of v0.13.0 (the page shows "22 May"); 2025 is my recollection.
- Whether `cue/load` can be confined to an in-memory or read-only tree with registry access switched off, and whether any non-tool built-in reads the clock. The hermetic statement implies not; I did not check the `time` package.
- Whether the Go API offers any step, time or memory budget for one evaluation. I found none documented.
- The cost of validating many objects against one CUE schema. No benchmark found.
- How long CUE will keep parsing older language versions, and what "long-term support" covers and for how long.
- That all files of one package unify into one value, the basis of multi-file composition. This is from prior knowledge of CUE; the specification's package section was not checked in this pass.
- That CUE evaluation can be exponential in the number of disjunctions. Widely said; I did not find a primary statement.
- Whether Grafana's current app platform still defines kinds in CUE. Search results suggest it does, with code generation at build time, but the [app SDK README](https://github.com/grafana/grafana-app-sdk) I opened does not mention CUE.
- Why Grafana archived Thema. No statement found.
- The date and content of issue 391 beyond the search snippet, and the dates of v0.15.0 and v0.16.0.
- Figures from the IaC-Eval benchmark on Terraform generation appeared in a search summary; I did not open the paper and cannot attach the right link with confidence, so they are left out.
- CEL's cost limits, which matter for comparing options (a) and (b), were not checked in this pass.
- Pkl's internals beyond "Java and Kotlin", and whether its newer native library changes the Go embedding story.
- First-hand reports from Salesforce or other large companies. Only logos on cue.dev.
