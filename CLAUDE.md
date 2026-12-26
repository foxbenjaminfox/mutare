# CLAUDE.md

Guidance for Claude Code working in this repo.

**This file is a map, not a manual.** It exists to tell you *where* things are and
*which* gotchas to internalize before touching anything. The detail lives elsewhere,
and that's deliberate — duplicating it here is how four copies drift:

- **Per-module mechanics** → that module's `@moduledoc` (read it when you're in the file).
- **The *why* behind non-obvious decisions** → `NOTES.md`, the implementation logbook
  (deferred work, sharp edges, dead ends). Cross-referenced below as *NOTES "title"*.
- **How the project thinks** → `PHILOSOPHY.md`.
- **User-facing overview** → `README.md`.
- **Guidance for agents *using* Mutare on other projects** → `usage-rules/skills/mutare/`,
  shipped in the Hex package. Update it when user-visible behaviour it describes changes.

When you find yourself explaining *how a single module works* in this file, stop — that
belongs in its moduledoc. Keep this navigational.

## What this is

Mutare is a **mutation testing tool for Elixir**, built on one bet: **compile once**.
It rewrites a target project's source into a single *metamutant* program that embeds every
mutant behind a `:persistent_term` runtime switch, compiles it once, then runs the suite once
per mutant by setting `MUTARE_MUTANT_NAMESPACE` (the mutant's file) and `MUTARE_ACTIVE_MUTANT`
(its id within that file). Read `PHILOSOPHY.md` and `NOTES.md` before substantial changes —
they are unusually load-bearing and will save you re-deriving things.

## Commands

```
mix test                                        # full suite (subprocess + property soaks included)
mix test --exclude runner --exclude property    # fast loop: skips subprocesses and property soaks
mix test --only property                        # generated property soaks
mix test test/mutare/transform_test.exs          # a single file
mix test test/mutare/transform_test.exs:42       # a single test (by line)
mix format
mix compile --warnings-as-errors      # CI-style; the project is kept warnings-clean
mix mutare examples/auth              # run the tool against a bundled demo project
mix run script.exs                    # ad-hoc exploration in the lib context (uses MIX_ENV=dev)
bench/transform_diff.sh HEAD          # did a refactor move any transform output? (bench/README.md)
bench/replay_fix.sh /tmp/r <fix-sha>  # would the generated suites have caught that fix's defect?
```

`:runner`-tagged tests shell out to real `mix` subprocesses. Most live in dedicated
`*_runner_test` files (plus `runner_test` and `timeout_test`); `mix_task_test` also retains
pure tests with the subprocess cases tagged individually (NOTES "Test suite: async-safe
compile helpers and the sync split"). Most are themselves async, one module at a time in each
of three `:subprocess_N` groups (`test_helper.exs` says which stay sync) — a new one joins the
lightest group, NOTES "The suite runs concurrently". `:property`-tagged tests are generated
soaks over the transform and its contracts. The transform program generators use
`Gen.transform_opts/1`, which carries the call routes their routed pipes need. Both
are slow — exclude them while iterating, run the full suite before committing. `mix run` uses `:dev`, where
`test/support/*.ex` fixtures (the custom-mutator examples) are **not** compiled — they exist only
under `MIX_ENV=test`. Test-side helpers live there too: `Mutare.Test.Compile` (warning-swallowing
compile — never `capture_io(:stderr, …)` around one — that claims each module name it defines for
one test module, `Compile.Names`: two modules compiling one fixture name fail every run), `Mutare.Test.Metamutant`
(assertions and pins over emitted code, plus `family_sites/4` for one family's internal `%Site{}`s),
`Mutare.Test.SourcePatch` (`assert_patches/4`: every site's source patch must behave as the
metamutant does under that mutant — the way to test a delivery shape or a range, since string
equality on `mutated_code` cannot see a wrong span; `SourcePatchGenerators` /
`CleanSourcePatchGenerators` are its generated vocabularies, where a new construct or routing
word is added as an operand so the pairwise recipes cross it with everything;
`ClauseLayoutGenerators` is the vocabulary of how a clause is written among its neighbours,
which is all a dropped clause's range depends on),
`Mutare.Test.BindingOracleGenerators` + `BindingOracle` (programs and callees for checking the
binding readers against the compiler itself — `bindings_oracle_property_test`, NOTES "The
binding readers are checked against the compiler"),
and the shipped `Mutare.Test` for diff-level checks; each says when it is safe under `async: true`.
A test that selects a mutant does so on a **selector key private to its module's execution**
(`Mutare.Test.isolate_selector/0`, taken by every helper before it transforms; under ExUnit a
process the key cannot be found for raises rather than share the VM-wide one), so it may be
async — but a module that transforms through `Mutare.Transform` itself must take the key in a
`setup` first. The coverage track flag follows the same key (`Recorder.track_key/0` derives a
private one from it), so a module that sets the flag takes the key first too, and never writes
a scope's shared key (`Recorder.runtime/1`); `selector_isolation_test` enforces all three, and
`selector_isolation_execution_test` holds two `:parameterize` executions in one selected
interval — NOTES "Selection is private to the test module", "Selection is private to the
module *execution*", "Coverage tracking is private with selection".

## Architecture

The pipeline, in dependency order. A change usually touches one stage; the contracts *between*
stages are the whole game. Each entry is a one-line role + the moduledoc to read for detail.

- **`Mutare.Transform`** — the heart. `source → {metamutant_source, [%Site{}], next_id}` via an
  explicit staged pipeline (resolve → analyze/classify → plan → assign → emit → render) over a
  small IR. Context is classified *positively* and routed; mutators run **once**. Its sub-modules:
  - **Name resolution pre-passes** (`Resolve` is the driver; `Aliases`, `Imports`, `Uses`,
    `Behaviours`) — one walk that stamps every call/construct with what it resolves to, so the
    call-matching families recognise aliased / imported / Erlang-atom / `use`-injected forms, and
    behaviour-gated mutators see the enclosing `@behaviour` set. `Uses` expands `use` (in-process,
    or via an extension override) to recover the `import`/`alias` idiomatic Phoenix/Ecto hide.
    After resolution, `UnitReturns` stamps the leaf tails of a **unit-returning** function (every path
    literally `:ok`/`nil`, and not a behaviour callback — a callback's `:ok` may be a contract
    outcome its runtime inspects) so no family is offered them — NOTES "Unit-returning functions
    are not return-value positions".
    `Bindings` follows it: it stamps each binding-bearing node with the names bound on entry
    and the names read after it, which is what decides a selector's export (a name bound on
    entry, by every branch; a fresh one, by the branches that bind it) and which
    binding-dropping mutants have no compiling patch (`Candidate.Eligibility.gate/2` withholds
    them) — NOTES "What a selector exports is the scope's to say". `BindingFacts` owns the
    expression-local binding readers used by that pre-pass, candidate analysis, and emission;
    `Bindings` owns their surrounding scope and the one reading of it, `escape/2`, that the
    gate and both exporters take — NOTES "Binding facts belong to analysis, not emission",
    "How a name leaves a selector is read once".
  - **`Calls` / `Analyze.Captures`** — the single `resolved_call/1` reader every call family uses
    (returns `{module, fun, args, rebuild}`), plus `&Mod.fun/N` capture mutation. `Mutare.Calls`
    is the published facade re-exporting the author-facing readers.
  - **`Analyze`** — the context-threaded recursive descent that names each position's context
    (`:runtime` / `:pattern` / `:scaffold` / `:compile_time` / …) and attaches a typed candidate to
    each mutatable node's own metadata. This is where most routing subtlety lives (patterns, pipes,
    conditions with escaping bindings, keyword keys, macros) — read the moduledoc before editing it.
    Positions a mutator asked to leave alone (e.g. timeout literals) are stamped in the resolve
    pre-pass by `Resolve.ArgumentMarks` and read back as `context.marks` — a general facility, NOTES
    "Argument marks".
  - **`KeywordRouting` / `QuoteStructure`** — two readings every pass shares, *decoders that
    walk nothing*: which treatment each key and value of a keyword argument gets, and which
    parts of a `quote` run (checked against Elixir itself in `quote_structure_test.exs`). A
    pass that meets a keyword route or a quote asks them; it never re-derives either. The
    walkers stay separate on purpose — NOTES "Keyword routes choose treatments once, without
    sharing a walker", "Which parts of a quote run is one reading, checked against Elixir".
    What a routing *word* means is shared the same way, by `Mutare.CallRouting.Spec`'s table
    (`expression?/1`, `evaluation/1`, `syntax?/1`, `binds?/1`, `adapter?/1`): a pass names a
    word only for what it alone does with it, and asks `Spec` about the rest — never a list
    of words, never a catch-all clause. NOTES "What a routing word means has one owner".
  - **`ModulePlan` / `FunctionPlan` / `Candidate.*`** — the IR: statements classified into items,
    liftable clause groups, and one typed struct per legal mutation kind, each holding what
    it executes beside the `Candidate.Report` built with it (what its Site records).
    `Candidate.Eligibility` decides which candidates exist; `Candidate.Delivery` routes them
    and records their Sites.
  - **Emit** (`emit/2`, plus pure helpers `ClauseAST` / `GuardBuild` / `LiftedEmit` /
    `CaseClauseEmit` / `Tag` / `Overlap` / `Super`) — assigns ids bottom-up and delivers each
    candidate by one of two mechanisms: an **in-place `case` selector** (body expressions) or
    **function lifting + a dispatcher** (guards, head patterns, clause structure — where a `case`
    is illegal). Placement is positional; mutators never choose. A lifted clause's guard-only
    mutants share one clause as `when` alternatives — NOTES "Guard-only variants share a
    clause". `Overlap` drops a leaf mutant a call rewrite already covers. `CleanRegion` keeps a
    function's uninstrumented source beside either delivery and sends a mutation elsewhere to it
    with one decision. Any source is copied — nothing classifies its calls — because a copy
    that fails to compile is blamed on its region and dropped (`skip_regions`); `SelfCalls`
    keeps a relocated copy's recursion inside it — NOTES "Clean regions are attributable".
- **`Mutare.Schema`** — runs `Transform` across discovered files, assigning globally-unique
  report ids via a two-phase parallel build (count → prefix-sum → render). `Mutare.RuntimeId`
  separates those numbers from stable per-file runtime identities; see NOTES "Stable per-file
  runtime identities". Honors
  the two selections, which add up — `:paths` (whole files) and `:lines` (`--line`) — narrowed by
  the filters `:exclude`/`:within_lines` (`--since`)/`:max_mutants`, resolved into one
  `Mutare.Selection` the count pass and the site filter share (NOTES "Selections add up; filters
  narrow"); and `:skip_ids`
  (poison recovery; the id counter advances even for skipped ids, so ids stay stable across rebuilds).
- **`Mutare.Rerun` / `Mutare.Rerun.Fragments`** — the Mix task's kept-sandbox progress.
  The count pass groups planned clauses and matches edits before the cap. The CLI commits
  observations under the sandbox lock after writing the reports, coordinated with
  `CLI.PartialReport`. NOTES "Reruns match edits within a source fragment".
- **`Mutare.Manifest` / `Mutare.Metamutant`** — the lazily-built map from a metamutant line range
  back to the local mutant id(s) living there, so **Poison** can attribute a compile error and
  translate to report ids. Keyed by id;
  no metamutant↔original line mapping. The same walk lists every generated mention of an id,
  which `Transform.Invariants` checks against the recorded Sites under `verify_invariants`
  (`--verify-invariants`; on by default in `Mutare.Test`) — NOTES "Verify mode: the transform
  reads its own output back".
- **`Mutare.Sandbox`** (+ `Mirror`, `Ownership`, `Lock`, `Seed`, `Command`,
  `Command.Invocation`/`Output`, `CompilerOptions`) — materializes a temp copy of the target,
  overwrites the metamutant sources,
  injects a dependency-free bootstrap (selector reader + timeout/owner-death watchers + coverage
  helper — the owner-death watcher also prefixes `config/config.exs`, covering the one compile), and
  seeds the deps'/app's compiled `_build` so the one compile is minimal. `Ownership` is the
  safety guard — the one place that may `rm_rf!` a sandbox — deciding whether a path is adopted,
  wiped, or refused untouched (it never touches a non-directory or an unmarked non-empty dir).
  `Mirror` is the kept-mode in-place re-materialisation (byte-aware, symlink-safe,
  mtime-preserving) and the one writer every sandbox file goes through, the ownership marker
  included. `prepare/4` fires no hooks: it returns what it found out (the app-build seed
  outcome, declined inference wraps) and `Runner.Compile` narrates it. `Command` is the
  **decoding side of the exit-code contract**: it runs a mutant `mix test` and reads exit code +
  output into a typed outcome
  (`:passed`/`:failed`/`:timeout`/`:sigkilled`/`:harness_error`, refined by the failure witness
  into `:failed_then_crashed` and from output into
  `:suite_compile_error`/`:atom_exhausted`/`:app_start_failure`/`:boot_failure`); the codes
  themselves are the leaf
  `Command.Exit`, which the watcher ASTs in `Command.Invocation` also read. `Invocation.environment/2`
  is the one env builder every sandbox `mix` goes through (named run options, no raw env passthrough),
  and `reserved_env_names/0` is *derived* from it.
- **`Mutare.Runner`** (+ `Compile`, `Setup`, `Baseline`, `CoverageProbe`, `Stream`, `MutantRun`,
  `StageCheck`, `Caps`, `OutcomePolicy`, `Partitions`, `PartitionCheck`, `RunCtx`) — the orchestrator, now thin: it sequences the phases and owns sandbox
  lifecycle + the run-level harness-error abort guard, delegating the heavy concerns to submodules.
  `Compile` is the one compile + poison-recovery loop, whose every round `Compile.Recovery` decides
  as a pure function (abort, or a plan of what to drop); `Baseline` checks the suite is green;
  `CoverageProbe` builds test selection; `Project.app_test_scopes/5` turns an umbrella's
  **declared** inter-app graph into the per-app narrowing of broad runs — the compiled `.app` lists
  omit `runtime: false` siblings, NOTES "Umbrella narrowing must follow the declared graph". The
  graph comes from `Project.MixEval` in the configured sandbox when the selection has broad
  umbrella runs. The runner reads `Project.TestLayout` from the original project once there
  are sites and passes the paths to the sandbox, the narrowing and the decoder —
  NOTES "Test paths are read from Mix". The layout also carries the project's `test` alias,
  which is **read, not run per mutant**: `Project.TestAlias` takes it apart, the sandbox's
  `project/0` hook (`Sandbox.CompilerOptions`) leaves only its `test` entry, and `Setup` runs
  the tasks before it once per partition. An alias that cannot be taken apart stays, and then
  there is no probe and no selection — don't add detection for what such an alias might do,
  NOTES "The `test` alias is read, not run"; `Stream` streams `:workers` mutants concurrently with the
  early-stop caps (`:max_survivors`/`:time_budget`) and the `:confirm_timeouts` sequential re-run;
  `MutantRun` runs one mutant with the retry policy (`:harness_retries`, the dedicated
  `:boot_failure` budget, the never-retried `:sigkilled` OOM-kill case + `:max_heap_mb` containment,
  `:kill_runs` unanimous reruns), taking each outcome's retry budget, kill-ness, warning and
  result status from the one table in `OutcomePolicy` (outcomes and statuses stay two vocabularies);
  `MutantRun.Attempts` decides retries and confirmations as pure transitions; `StageCheck` answers,
  once per stage, whether a staged selection's first stage passes alone with no mutant, without
  which its kill does not stand (NOTES "A first stage's kill rests on the stage alone"); `PartitionCheck`, after
  the stream, reruns one kill per partition there with no mutant and warns where it fails
  (NOTES "A partition's kills are checked by rerunning one with no mutant"). `Caps` gives a
  run that names test files a cap scaled from what the probe timed those files at, believed
  only where the selection fits it with no mutant (NOTES "A run's cap is its selection's").
  `RunCtx` is the per-run invariant bundle threaded to `Stream`/`MutantRun`.
- **`Mutare.Coverage` / `Mutare.Coverage.Recorder`** (+ `Transform.CoverageEmit`) — coverage is **self-recorded** by the
  metamutant at runtime (not `:cover`), keyed by mutant id and attributed per test process. Drives
  `:no_coverage` and test selection at three granularities (`:test_selection` — `:tests` (default,
  per-test-case, by name) ⊃ `:coverage` (per-file) ⊃ `:full` (whole
  suite)). `CoverageEmit` owns scope-aware gate emission; `Recorder` owns the payload and
  lifecycle ASTs. Run mode initializes in project prefixes, recording starts in test helpers;
  `HelperTemplate.runtime/1` isolates fixture capture from the outer probe. The `{module, name}` label is kept at both file (module→file) and test-case (the
  runnable `name`) granularity; `setup_all`/`on_exit`-covered ids can't be pinned to a runnable
  test, so `:tests` runs their whole file. A process no lineage links to a test (a browser
  test's request) can declare its owner (`Mutare.CoverageAttribution.attribute_to/1`), from
  hooks an extension installs in the probe only — NOTES "A process no lineage links to a test
  can declare its owner".
- **`Mutare.Poison`** (+ `Hint`) — on a failed compile, maps the error's `file:line` to mutant
  id(s), drops them via `:skip_ids`, and rebuilds (bounded). For an *inline* DSL macro like
  `Ecto.Query.from/2` that rejects the spliced selector, `macro_poison/4` attributes by the
  compiler's `expanding macro:` name through `Manifest.ids_in_named_calls/2`, and drops the
  macro's argument mutants wholesale. That attribution takes priority over line attribution:
  the macro-call line may belong to an innocent enclosing selector. The runner takes both
  attributions from one `Poison.attribution/2` (one manifest per file per round), and the `expanding macro:` frames are
  read once, by `Sandbox.Command.Output.macro_expansion_stacks/1`, for `Hint` and `Poison` alike.
  Recovery stops when no new mutant or clean region can be dropped, or the retry bound is
  reached — `Hint` then renders a copy-pasteable `call_routes:` snippet for named macros.
- **`Mutare.Report`** (+ `Live`, `Json`/`Html`/`Sarif`, `Events`, `Columns`) — the default human reporter
  diffs each surviving mutant against the **original** source. `Live` is the live stderr
  progress — the `GenServer`, the output modes, and the terminal writes; every line's text is the
  pure `Live.Lines` — and the machine reporters are pure renderers selected via `:reporters`.
  `Events` builds the `--events` JSON lines, which `Mutare.CLI.EventLog` writes as the run goes
  (NOTES "The event log follows a run; the reports record it"). The score
  `killed / (total − no_coverage − ignored − poisoned − harness_error)` and the CI gates are
  **`Mutare.Score`** — consumed by the runner's harness-error abort and the CLI's gate check, so
  they are not a reporter's concern.
- **Config surface** — `Mutare.Transform.Inputs` (the per-pass transform option boundary) +
  `Mutare.Options` (validated user config) + `Options.Registry` (the single
  source of every option's default/CLI-switch/validator) + `Options.Parallelism` (how `:workers` ×
  `:schedulers` divide the machine — NOTES "Parallel workers" — and when the runner tries a
  wider default against the timed suite, NOTES "The default division is tried against a wider
  one") + `Mutare.Run.Context` (runtime wiring:
  the resolved project + the four live-progress hooks). `Mutare.Config`/`Changes` +
  `Mix.Tasks.Mutare` resolve `.mutare.exs` + CLI flags + `git diff` for `--since`.
- **Extension surface** — `Mutare.Mutator` (+ capability behaviours `Mutator.Structural` /
  `Mutator.MacroHost`) and `Mutare.Mutators.*` (the built-in families); `Mutare.Mutators` (the one
  ordered registry + resolver); `Mutare.Mutator.Spec` (the resolved unit of "a mutator to run");
  `Mutare.CallRouting` + its internal registry (call routes: skip a call outright, or route its
  arguments — static and shape-aware; functions and macros alike);
  `Mutare.UseExpansion` (a `use` override); `Mutare.CoverageAttribution` (probe-time hooks
  that name a process's test); `Mutare.Extension` (the non-mutating `:extensions` boundary); `Mutare.Analyze` (the expression-collect facade a host uses to sub-contract Elixir
  islands inside its fragment back to core's generation). See "Extending it".

The built-in mutator families are **all on by default**. Don't catalogue them here — the
`Mutare.Mutators` `@registry` is the source of truth for *which* exist, and each family's swap
table/exclusions/rationale live in its own `@moduledoc`. Two cross-cutting facts to know going in:
core *categorizes* families by how it routes them (in-place operator/value swaps, literal swaps,
call-matching, structural, behaviour-gated, configurable — which producing callback a family
implements tells you which), and families have **ownership splits** so two don't emit the same
mutant (e.g. `true`/`false`/`nil` belong to `Literal`/`Conditional` not `AtomLiteral`; commutative
operators and boolean ops are excluded from `OperandSwap`; `Relational` owns equality *polarity*
while `StrictEquality` owns *relaxation*). No single moduledoc lists all the splits, but each is
documented in the **owning** family's moduledoc — check there before adding a swap that might overlap
another family's.

## Cross-cutting things that bite

These span modules, so no single moduledoc holds them. Internalize them before substantial changes.

- **The selection/coverage/timeout/owner-death contracts are split across modules and baked into
  generated code.** The `:persistent_term` selection key, `MUTARE_ACTIVE_MUTANT`, and
  `MUTARE_MUTANT_NAMESPACE` live in
  `Mutare.Selector`, as do the two values a baseline is stored as (`0` where coverage may be
  recorded, `-1` in every other unmutated sandbox run — NOTES "Whether a run is the probe is
  part of its selection"); the timeout and owner-death env vars + watchers in
  `Mutare.Sandbox.Command.Invocation` and their exit codes in `Mutare.Sandbox.Command.Exit`; the
  coverage contract (`MUTARE_COVERAGE`, immutable probe mode, recording readiness, the ETS tables, `:mutare_cov`, the dump
  file) in `Mutare.Coverage.Recorder`. The failure witness (`MUTARE_FAILURE_WITNESS`, the formatter and
  after-suite callback the test helper appends) lives in `Mutare.Sandbox.Command.FailureWitness`; `Command.outcome/6` reads
  it to refine a harness error into a kill — NOTES "A test that failed before the run
  crashed is a kill" — a clean exit in which no test ran into `:no_test_ran`, and one that, by the witness's census of the
  test modules the run started and the tests whose bodies ran, left out a module of a selected file or a selected test into `:selection_unrun`. Probe and witness are joined on module and test name alone, never on a path (NOTES "What a run ran is its census, not its arguments"). A `:tests` selection's names reach the run the same way, as a file
  (`MUTARE_TEST_NAMES`) the Mix launcher reads inside the VM, in `Mutare.Sandbox.Command.TestNames`. A name is one
  filter over every file of the run and beats an excluded tag, so the coverage helper notes the tests each suite excluded
  (`HelperTemplate.suite_finished/2`, from ExUnit's own filter decision) and `CoverageProbe` names a mutant's tests only
  where no covering file excludes a test of one of those names (NOTES "A name runs every test that bears it"). `Mutare.Transform` emits the selectors/coverage into the
  metamutant; `Mutare.Sandbox` emits the reader/watchers/helper into the bootstrap (and the
  owner-death watcher into `config/config.exs`, so it guards the one compile too — NOTES
  "Owner-death reaping"). Change one half in isolation and the metamutant stops responding. (The selection key is
  resolved at *runtime* by `Selector.key/0` so Mutare can dogfood itself without clobbering its own
  active mutant — NOTES "Self-hosting".)
- **The count pass is the scan's only parse.** Every scan-time diagnostic — ineffective/unknown
  `# mutare:` directives and their misplacement hint, ineffective `:skip_lifting` /
  `call_routes:` / `argument_marks:` entries, degraded `use`s for `--check` — reads *facts* the
  count worker returned through `Transform.count_report/2` (the `Ignore.Directives` container,
  the match sets, `degraded_uses`), never a source or an AST after the scan. The workers' ASTs
  die with them on purpose (heap isolation), so a new diagnostic adds a field there rather than
  re-parsing in `Schema` or the Mix task — NOTES "The count pass is the scan's only parse".
- **Generated code never resolves through the target's imports.** Every operator Mutare
  *generates* is an explicit `:erlang` call built by `Mutare.AST.erlang_call/2` and recognised
  *only* through `AST.erlang_call_args/2` (`Manifest.gate_id/2` for the gate).
  `Recorder.record?/1` recognises the coverage record's outer `case` and helper payload
  independently of its gate — builder and reader must move together.
  The two conjunction forms differ by position, and that is not negotiable: in a *guard*
  (`Mutare.Transform.GuardBuild`) they are `:erlang.andalso`/`orelse`, what `and`/`or` compile
  to there; in a *body* (the coverage record, `Mutare.Coverage.Recorder.record_ast/3`) they are
  nested `case`s, because Elixir ≥ 1.21 accepts `:erlang.andalso` only in a guard — NOTES
  "Factor compiler input before rendering" and NOTES "`:erlang.andalso` is guard-only".
- **A pipe stage is the call it is sugar for; only `Kernel`'s `|>` is the pipe.**
  `Resolve` turns ordinary Elixir `left |> stage(args)` into `stage(left, args)`, so later
  mutators see complete calls. It resolves the enclosing call before classifying its **written
  arguments**, then descends according to their routes. `:raw`/`:hosted` regions and skipped
  calls are syntax boundaries: no nested resolution, routing, or pipe desugaring. A host hands
  an Elixir island back through `Mutare.Analyze.expression_mutations/3` with its context,
  retaining the lexical environment and configured routes/marks. NOTES "Routing precedes
  interpretation of arguments". That a resolved call was written as a pipe is the `|>`'s meta,
  stamped on the call
  (`Meta.written_pipe_meta/1`); `WrittenPipe.written/1` is the one inverse, and three modules
  read the spelling through it: `Mutare.Transform.WrittenPipe` keeps a Site in the user's
  spelling and footprint, `Mutare.Transform.SelectorDelivery` binds the piped value, and
  `Mutare.Transform.Render` spells every such call as a pipe again, including in clean copies
  (foreign syntax already keeps its written pipes). So **an
  emitter that builds a generated node on the user's meta must drop the stamp**
  (`Meta.drop_written_pipe/1`), or its node is rendered as their pipe (a node `|>` cannot
  pipe into — an operator, a literal — is never spelled as one, so a *mutator* reusing the
  offered call's meta is safe; NOTES "Who inherits the written-pipe stamp"). A route reads no
  spelling either: `:skip` on a stage covers the piped value as the call's argument 0, and the
  one `:skip` `Resolve` reads off the operator is a skipped `|>` itself, which withholds the
  whole pipe before desugaring. In an ordinary expression, a surviving `|>` is skipped, one
  `Kernel` could not expand, or a displaced operator: ask `Mutare.Transform.Calls.kernel_call?/1`. NOTES "A pipe
  stage is the call it is sugar for", "The rewrite is Resolve's", "A skipped stage is a
  withheld call; spelling is render's", "`:skip` reads no spelling", "Only `Kernel`'s `|>` is
  the pipe".
- **A call is ordinary in every respect its route does not address — evaluation included.**
  Routes are for functions and macros alike, and core never derives which a call is, nor holds
  a mutant back because a callee might be a macro. A call that seems to need special handling
  gets a route (built in, for a standard-library form) or a new routing word — never a
  heuristic in a walk, and never a default chosen because a macro is "likelier": PHILOSOPHY
  "Every call is ordinary until a route says otherwise", NOTES "Calls are ordinary; routes are
  the only exception". Evaluation is the instance that bites: the closure that binds a piped
  value (`SelectorDelivery.delivery/2`) evaluates it ahead of any stage whose position 0 is a value —
  unrouted, `:expression` or `:interior`. The one way to say otherwise is the position word
  `:lazy_expression`; anything that binds a user expression ahead of a call must honour it —
  NOTES "Evaluation is a route's to declare: `:lazy_expression`". A mutant is **resolved as
  source** where it enters core (`Resolve.reroute/2`, from `Attach.build_candidates/2`): the
  resolution walk itself, run over the mutant in the environment the offered node retained,
  with the offered node's *resolved* calls named — a call the mutator left in place, in an
  environment that resolves it as before, keeps its stamp and is not entered, but a `:raw`
  child made executable was never resolved and a call moved beneath a fresh `alias` is
  resolved by it, NOTES "A reused call is one resolved in the environment now in force";
  everything else takes the clause a written node takes, *as written* — the direct call
  `Kernel`'s pipe made of a written `|>` goes back as that pipe (`Resolve.as_written/1`),
  since what a mutant's `import` may have changed is the operator, and the direct call
  has none to reconsider, NOTES "A desugared pipe is re-resolved as the pipe" —
  so a changed call is routed for the call it now is whether or not the written call had a
  route, a fresh `|>` is desugared before its stage is looked up, a fresh block folds its
  directives, and a route found bounds the walk beneath it (a call in the replacement's
  `:raw`, skipped or quoted region is syntax; no classifier is asked about it, and what a
  route keeps comes back as the source it spells — stamps dropped, pipes restored — NOTES "What a replacement's
  boundary keeps is returned as written"). A classifier
  sees arguments as written, which `RouteStamp` guarantees where it invokes one. So the
  offered call's stamp never describes a different call, and the replacement's own route
  governs its delivery too: `SelectorDelivery` lets a mutant ride the piped-value closure only where
  *its* route reads position 0 as a value. NOTES "A rebuilt call is routed as the call it
  is", "A rebuilt call's route governs its delivery, and its classifier sees written
  syntax", "A rebuilt call is routed whether or not the written call was", "A replacement's
  route bounds its rerouting, and a released environment is a meta's", "A replacement is
  resolved by the walk", "A desugared pipe is re-resolved as the pipe".
- **The metamutant is not invisible to reflection, and nothing should try to make it so.**
  Callers, captures, `@spec` and `@behaviour`/`@impl` see the module unchanged; a stacktrace,
  `__ENV__.function` or an `@on_definition` callback sees generated names. Don't add machinery
  (or withhold mutants) to disguise that — a suite that depends on it fails the baseline, and
  the user's remedies (`skip_lifting`, asserting behaviour) are documented in the `mix mutare`
  task docs. NOTES "The metamutant is not invisible to reflection".
- **Every delivery shape must be readable back.** `Mutare.Manifest` recognises what emission
  writes: selector clauses, `===` gates, `=/=` and range exclusions, coverage records, and
  clean regions (`CleanRegion.read/2`, whose copy belongs to no mutant and is blamed by its
  id interval). A new
  shape needs its reader in the same change: `verify_invariants` (the transform property soak,
  every `Mutare.Test` helper) reports an unrecognised branch as a mutant with no branch.
- **Two renderers, on purpose.** The metamutant is a build artifact (AST rewrite via
  `Sourceror.to_string`, only needs to compile); the report patches the original source. Don't try
  to make one serve both. Both hand their tree to `Mutare.AST.Formatter.prepare/2` first, the one
  place a tree is adapted to what Elixir's formatter would otherwise reread or re-spell (pair
  keys, `do:`-led options, a unary operator over a block, a fresh literal's escapes) — NOTES
  "Keyword-`do:` normalization", "A unary operator over a selector".
- **A Site's text is patched into the source, so it must read there as it reads alone.**
  `mutated_code` is rendered from the node by itself and spliced over `site.range`. Both halves
  have to hold: the range is the node's exact footprint (`Mutare.Transform.NodeRange` corrects
  Sourceror where it is not), and the text is parenthesized where its position would reread it
  (`Mutare.Site.Parenthesize`, from the operator position `Resolve.OperandPositions` stamps,
  and from the user's own parentheses around a call the renderer writes bare).
  Check either with `SourcePatch.assert_patches/4`, never by string equality — NOTES "A
  replacement is rendered without its context". A mutant inside `&(…)` whose patch would change
  which placeholders the capture mentions has no such text in capture syntax, and is reported
  over the whole capture as a `fn` (`Mutare.Transform.Analyze.CaptureForm`, which drops no
  mutant — NOTES "A capture that loses a placeholder is reported as the `fn` it stands
  for"). A delivery that runs part of the replaced node outside the selector — the bindings an
  `if` condition's hoist lifts — writes it into the text too (`Candidate.Report.preceded_by/2`,
  NOTES "A hoisted condition's patch keeps what the hoist lifted"). Patch through
  `Report.patch_range/3`, never
  `Sourceror.patch_string/2` itself, which misplaces a range in a CRLF source, indents the
  lines of a string inside a multi-line replacement, and slices a line by graphemes. A
  range's columns are not graphemes, nor one count: anything that reads source at a range
  asks `Mutare.Report.Columns` for bytes (or its UTF-16 columns, for a reader that counts
  those) — NOTES "A range's columns are two counts, and a report reads them as bytes".
- **Two line spaces, decoupled.** Poison works in metamutant-line space (via `Manifest`); the report
  works in original-line space. They never need relating — don't reintroduce a mapping. (Coverage
  uses neither; it keys by mutant id.)
- **Two "leave it alone" facilities, deliberately split.** *Routes* (`call_routes:`,
  `Mutare.CallRouting`) are transform-enforced and positional — `:skip` a call, `:raw`/`:interior`
  an argument — and no mutator is consulted; a structural head (`if`, `case`, the boolean ops —
  `Mutare.Transform.StructuralForms`) takes `:skip` only, honoured by every walk at its entry.
  *Marks* (`argument_marks:`, `argument_marks/1`) label a
  position and let each mutator decide (the timeout table's value-aware reaction). They share
  neither a namespace nor a grammar on purpose; NOTES "Call routing: `:skip`, `:raw`, `:interior`,
  keyed refinements". A configured `:skip` withholds mutation, not what the declaration it
  displaced or shadowed says the arguments *mean*: `Registry.meaning/4` answers with the route
  that would govern the call were no skip configured, `RouteStamp.declared_routing/4` is the one
  reading of it for a stamped skip and for a call preserved beneath one, and both binding
  readers read every call through `Resolve.effective_routing/2` — NOTES "A configured skip
  displaces a route, not what the arguments mean", "A skip's meaning is one registry lookup".
- **Compile-safety is layered.** Built-in mutators are compile-safe by construction (swaps reuse
  operands); dangerous/inert positions are excluded *positively* by the context classifier, not a
  blacklist; the poison pre-filter is the backstop for the unknown (custom mutators, DSLs). A single
  mutation that won't compile would sink the whole single build.

## Extending it

Implement `Mutare.Mutator`: `name/0` plus at least one producing callback. **Placement is
positional** — you never decide in-place vs lifted. Build literal replacements with
**`Mutare.AST.literal/1`** (it encodes the Sourceror clean-meta rule; building them by hand silently
re-renders the original) and render one with `Mutare.AST.to_string/1`, which escapes a fresh
string where `Sourceror.to_string/1` prints it raw. Register a built-in by adding one
`family: Module` entry to the `Mutare.Mutators` `@registry`; users add custom modules under
`:mutators` in `.mutare.exs`.

Pick the callback by what you're mutating — each has a working fixture under `test/support/` and full
contract docs on the behaviour. Capability behaviours are declared alongside `Mutare.Mutator`:

| Kind | Implement | Example fixture |
| --- | --- | --- |
| Node-level swap | `mutate/1` | `and_or_mutator.ex` |
| Arity-changing call (a pipe stage arrives as the direct call — nothing pipe-specific to do) | `mutate/1` | — (`CollectionArity`) |
| Configurable (`{Module, opts}`) | `mutate/2` (reads `context.opts`) | `configurable_mutator.ex` |
| Rich option surface, parsed once per run | `init/1` → `context.config` (+ `use Mutare.Mutator.Families` for a `families:` catalog) | `init_mutator.ex` |
| One tag → filter → enrich funnel over everything produced | `finalize/2` (core runs it on both delivery paths) | `finalize_mutator.ex` |
| Divide a mutator's mutants between its entries when it is listed more than once | read the earlier entries' `config` from `context.earlier_instances` (in `mutate/2`, `host/2` or `finalize/2`) and yield what one of them takes | `earlier_instances_test.exs` |
| Structural return tail / condition | `return_replacements` / `condition_replacements` | `structural_mutator.ex` |
| Structural head pattern | `pattern_mutations/2` | (`PatternSwap`/`PatternWildcard`) |
| Behaviour-gated | read `context.behaviours` (or the `+1`-arity structural callbacks) | `behaviour_mutator.ex` |
| Call-matching (stdlib/remote) | resolve via `Mutare.Calls.resolved_call_to/3` | `resolved_call_mutator.ex` |
| Call routing (static or shape-aware) | `Mutare.CallRouting.call_routes/0` + optional `route_arguments/1` (a piped call is shown as the direct call — its piped operand is argument 0) | `macro_mutator.ex` / `host_mutator.ex` / `piped_call_probe.ex` |
| Selector-hosting (mutate inside a DSL fragment) | subscribe via `Mutator.MacroHost.hosted_macros/0` + implement `host/2` | `host_mutator.ex` |
| Sub-contract an Elixir island (pin interior) to core | `Mutare.Analyze.expression_mutations/3` over `context.mutators` (in `host/2`, or in `mutate/2` at a registered macro's whole-call offer), relayed with `producer:` | `host_mutator.ex` (`SubcontractHostMutator`) / `macro_mutator.ex` (`SubcontractNodeMutator`) |
| Identify the calls a DSL region embeds (a nested query, a registered macro) — the region is the host's syntax, so the host asks | `Mutare.Analyze.resolve/2` with the callback context, then `Mutare.Calls`' readers; shallow — a nested routed call's own regions need asking again | `analyze_test.exs` (`ResolvingHost`) |
| Deployment requirement (routed library must be loadable) | `required_modules/0` (checked once at startup, on mutators and extensions) | `environment_fixtures.ex` |
| Leave a call-argument position alone *value-aware* (mark it, then decide) | `argument_marks/1` (declare `{mod, fun, arity, positions, label}`, config-aware) + read `Mutare.Mutator.marked?/2` in `mutate/2`; users extend any declared label's table with the `argument_marks:` option. To hold a position back from **every** family whatever its value, route it `:raw` (`call_routes/0`) instead — no mark needed | `IntegerLiteral` timeout table (`transform_duration_test.exs`) |
| Mutate a literal only where a call gives it a meaning (a format string) | `argument_marks/1` + `marked?/2` again, with the reaction inverted: `mutate/2` offers only at the marked position, and users add their own functions' positions with `argument_marks:` | `StrftimeFormat` (`strftime_format_test.exs`) |
| Per-kind `# mutare:ignore` qualifier | `variants/0` (opt-in) + tag via `Mutation.tagged/2` *or* `variant/2` | (value & operator families) |

`Mutare.Test`'s source helpers run the `verify_invariants` checks by default;
`test/support/invariant_fixtures.ex` holds one fixture per way a mutator or host breaks them.

An **extension** is a non-mutating module implementing `Mutare.CallRouting`,
`Mutare.UseExpansion`, `Mutare.CoverageAttribution`, or several. It has no `name/0`, never appears
in a report, and is listed under `:extensions`; enabled mutators are inspected for routing
capabilities separately. The motivating cases are Gettext (NOTES "Extension `use`-expansion
override") and phoenix_ecto's browser tests (NOTES "A process no lineage links to a test can
declare its owner"); see `test/support/extension_fixtures.ex`. An attribution extension runs in
the *target's* test VM, not Mutare's: `Recorder.attribution_ast/1` writes the call into the
probe's test helper, so its options must be plain data (`Extension.validate!/1` checks).

The contract details (notes, `:as` renaming, the call-routing vocabulary — `:skip` for a whole
call; `:expression`/`:lazy_expression`/`:raw`/`:interior`/`:pattern`/`:binding_pattern`/keyed `[key: …]` refinements
per position; the adapter-grade `:hosted`/`:interpolated`/`{:keyword, …}` — the variant-label
rules, the `families:` grammar) are in the
`Mutare.Mutator` / `Mutare.CallRouting` / `Mutare.Mutator.MacroHost` /
`Mutare.UseExpansion` / `Mutare.Mutator.Families` moduledocs — read those when implementing.

## Result statuses & `# mutare:ignore`

`:killed` / `:survived` are the verdict (the product is the survivor diffs, not the headline score).
Four are excluded from the score denominator: `:no_coverage`, `:ignored`, `:poisoned`,
`:harness_error` (a run that never reached a verdict — infra failure, **not** charged as a kill).
`:timeout` and `:atom_exhausted` count as kills, and so does a mutation that stops the target's
application from booting — selection precedes runtime configuration and `app.start`, so
`Command`'s `:app_start_failure` records as `:killed` once the boot-contention retries
rule out a startup stampede (NOTES
"Coverage emission and startup boundaries"). Every per-status fact (classification, JSON name,
labels, styling) lives once in the `Mutare.Result.Status` descriptor registry — add a status by
adding a row plus the type union.

The `# mutare:ignore` directive (`Mutare.Ignore`) is parsed from Sourceror comment metadata:

```
# mutare:ignore                              suppress every mutant on the line
# mutare:ignore <free text>                  suppress all; the text is recorded as the reason
# mutare:ignore[arithmetic, relational]      suppress only those mutator families
# mutare:ignore[relational:>]                suppress only the `i < j → i > j` reflection; `<=` runs
# mutare:ignore[return_value:empty]          suppress one mutation kind by its declared label
# mutare:ignore[integer] off-by-one is fine  filter + reason together
# mutare:ignore-start … # mutare:ignore-end  suppress a span (delimiter lines inclusive); same filter/reason grammar, carried on the -start
# mutare:ignore-file                         suppress the whole file (lookup tables, generated code)
```

The `[...]` filter matches a site's `mutator` name, optionally `:`-qualified with a **variant label**
the mutator *declares* (`variants/0`, then tags each mutation via `Mutation.tagged/2` or derives it
with `variant/2`) — not a token derived from the rendered AST.
Qualifiers are strict where the mistake is certain (a `[family:label]` on an active family that
doesn't declare that label is a hard `Mutare.Ignore.SpecError`, as is a broken `-start`/`-end`
region pairing); an unknown *family* stays lenient
(indistinguishable from a `--mutators`-excluded one). A directive that suppresses nothing is surfaced
as `ineffective` (warned at scan time; `--strict-ignores` escalates to a non-zero abort), and the
whole `# mutare:` comment namespace is reserved — an unrecognized verb gets the same warning/abort
treatment, so a typo'd or future directive is never silently inert (NOTES "The `mutare:` comment
namespace is reserved"). Details in the `Mutare.Ignore` moduledoc.
