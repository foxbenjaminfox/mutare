# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- Mutare no longer prints Elixir's deprecation warnings about the code it generates (a
  `'charlist'` in your source, reported at a `nofile` line) when it reads that code back:
  under `--verify-invariants`, in `Mutare.Test`, and while recovering from a mutant that
  does not compile.

## [0.6.4] - 2026-12-28

### Changed

- A whole-module call route (`{Mod, :*, …}`) no longer reaches a bare call under
  `import Mod` when `Mod` cannot be loaded in the Mutare process, as with a project
  targeted by path or a dependency the current project lacks. Mutare cannot ask such a
  module which calls are its own, and the route used to take every bare call that nothing
  else resolved: another unloadable import's functions lost their mutants, and a `<-` or a
  guard's `when` was taken for a routed call, which left what followed it unrouted. Name
  the functions instead (`{Mod, [:field, :index], :skip}`); a route that names a function
  still reaches its bare calls. Mutare prints a warning with that advice and the files
  concerned, until a configured route names one of the module's functions. Qualified calls,
  selective imports and modules that load are unaffected. A name-only route
  (`{:*, :name, …}`) still routes such a call, and now reports its module as unknown
  instead of the first unloadable import in scope.
- `Mutare.EnvironmentError` names a second way a plugin's required module goes missing:
  the library is a dependency, in a version that does not define the module. The message
  used to speak only of a library absent from the project `mix mutare` runs in.

### Fixed

- A call route no longer takes bare calls that are not its module's. Under a whole `import`
  of a routed module, a bare call that no import resolved was taken for that module's
  whenever a route matched its name, and a whole-module route matches every name
  (`{Gettext.Macros, :*, :raw}`, which `mutare_gettext` declares, did this in every module
  that uses Gettext). A local function's arguments were then left unmutated. The `->` of a
  `case`, `cond` or `fn` clause was taken for a routed call too, which left the calls in the
  clause's body unrouted: a `gettext` message id there was mutated and failed to compile.
  Mutare now asks a route about an unresolved bare call only when the imported module cannot
  be loaded, and never for `->` or for a name the calling module defines at that arity. A
  module that can be loaded says which calls are its own. `argument_marks` entries follow
  the same rule.

## [0.6.3] - 2026-12-26

### Added

- `context.earlier_instances` tells a mutator listed more than once which entries of its
  own module come before the one being called. Each entry of a mutator records what it
  produces, so two entries that produce the same mutant record and run it twice. A mutator
  can now read the earlier entries' `config` in `mutate/2`, `host/2` or `finalize/2` and
  yield a mutant one of them takes, so that its entries divide its mutants between them.
  The list is empty for a mutator listed once.

### Changed

- `Mutare.Run` has `:stopped` in place of the boolean `:stopped_early`. It is `:complete`,
  `:max_survivors` or `:time_budget`, the condition that ended the per-mutant phase. Code
  that read `run.stopped_early` reads `run.stopped != :complete` instead.
- `mix igniter.install mutare` lists `Mutare.Phoenix.LiveView` under `:extensions` for a
  project depending on `phoenix_live_view`, beside its families under `:mutators`. As an
  extension it keeps Mutare out of LiveView's compile-time declarations (`live`,
  `on_mount`, `attr`, `slot`, `~H`). This needs `mutare_phoenix_live_view` 0.3.0 or later, the
  first whose front module is an extension; with 0.2.2 or earlier, `mix mutare` refuses
  the entry.

### Fixed

- A run with both `--max-survivors` and `--time-budget` names the one that stopped it. The
  note on stderr and the `stopped` field of the `--events` `finish` line were worked out
  from the survivor count, so a budget that ran out during timeout confirmation was
  reported as `max_survivors` once a confirmed timeout had brought the count to the cap,
  and a cap reached at the last mutant was noted as leaving unconfirmed timeouts.
- A guard mutant that renames a bare imported call (`is_even(n)` to `is_odd(n)` under
  `import Integer`) now carries its import witness in a `case` clause and in the guard of a
  `with` or `for` generator, a `with` or `try` `else` clause, a `try` `catch` clause and a
  `for … reduce:` clause. Where a macro Mutare cannot see had replaced the imported
  function, these mutants ran against the replacement and were reported as a swap of the
  function Mutare believed it was. They are now dropped as `:poisoned`, as the same mutant
  already was in a function head, an `fn` or a `receive`.
- On a module-level block macro (`my_dsl do … end` outside any function), a position an
  adapter routes `:hosted`, `:interpolated` or through `{:keyword, …}` is no longer mutated
  as if the macro were unrouted. A `:hosted` or `:interpolated` position is left as
  written, and a `{:keyword, …}` route gives each block its own treatment. Only `:raw`,
  `:skip` and keyed refinements were honoured there, so core put a selector where the
  adapter had said one does not belong. No host is consulted at module level, as before.
- A `:hosted` position of a call in a guard is left as written. Core used to mutate the
  fragment as ordinary guard code, though a `:hosted` route says it is the DSL's syntax.
  Such a mutant was dropped as poison when it failed to compile; one that compiled ran and
  was reported. No host is consulted in a guard. Only an adapter that hosts a macro used in
  a guard sees fewer mutants.
- A positional keyword route (`{:keyword, [...]}`) on a call in a guard gives each value its
  treatment. Core used to read the whole list as guard code: a value routed `:raw` or
  `:hosted` was mutated, and so was an argument that is no keyword list, which such a route
  leaves as written. Only an adapter whose macro is used in a guard sees fewer mutants.

## [0.6.2] - 2026-12-25

### Added

- A `strftime` mutator family for the format string of `Calendar.strftime/2,3`. It
  exchanges `%H` with `%I`, `%m` with `%d` and `%M` with `%S`, and adds or removes the
  `-` padding flag on `%d`, `%m`, `%H`, `%I` and `%j`. Each of these prints what the
  original prints for some values (an hour from 1 to 12, the first of January, a day from
  the 10th), so a survivor says that no test formats a value that tells the two apart.
  Only a format written as a string literal in the call is mutated. The `argument_marks:`
  option names a format argument of your own functions with the label
  `:strftime_format`, and `# mutare:ignore[strftime:padding]` suppresses one kind. On by
  default, so a run over code that formats dates has more mutants than before.

### Changed

- `temporal_order` gives `before?/2` and `after?/2` of `Date`, `Time`, `DateTime` and
  `NaiveDateTime` a second mutant, the boundary neighbour: `Date.before?(a, b)` becomes
  `not Date.after?(a, b)`, as `a < b` becomes `a <= b`. It differs from the original only
  when the two values are equal, so it survives where no test compares equal values. The
  direction flip (`Date.after?(a, b)`) agrees with the original on a tie and could not
  show that gap, so a project that calls these predicates has one more mutant per call and
  may see new survivors. The two are the variants `direction` and `boundary`:
  `# mutare:ignore[temporal_order:boundary]` suppresses the new one alone. A capture
  (`&Date.before?/2`) keeps only the flip.
- The `position` of a collected `Mutare.Mutator.Mutation.Attribution` is a nonempty
  `Sourceror.Range`, the span the mutant is at, where it was a `[line:, column:]` point: a
  SARIF finding marks the whole of it. A mutator that relays a collected mutation's
  attribution unchanged, as documented, is unaffected. One that set the field itself to a
  point gets a warning, and its site is reported at the offered node.
- `pattern_swap` exchanges two variables only when they sit at most ten places apart among
  the swappable variables of their tuple, list, map, keyword list or binary. Every pair
  used to be swapped, so the mutants of one pattern grew with the square of its width: 496
  for the 32 bytes of a UUID head, 35,245 for a 266-variable one, each a test run and a
  copy of the clause. A pattern of up to eleven variables keeps every pair; a wider one
  gets ten swaps per added variable (265 for the UUID head). The pairs left out are not
  tested, and the scan names each pattern that has any. `{:pattern_swap, max_distance: n}`
  sets another distance and `max_distance: :infinity` brings every pair back.
- On a machine of two to seven schedulers, a suite that spends most of its time outside
  its tests gets more workers. The default division is half the schedulers as workers,
  each with the other half's worth of scheduler threads, which a run that is mostly boot
  leaves idle. Where the coverage probe's times predict at least a quarter more
  throughput, Mutare probes the suite once more with no mutant under the narrower trim, and
  if that is green and fast enough takes up to a worker per scheduler (still at most 4),
  selecting each mutant's tests from that probe.
  Setting `--workers`, `--schedulers` or `--partition-env` keeps the division as given.
  From eight schedulers the default already has four workers and nothing changes. The
  event log (`--events`) records the extra probe as a `worker_trial` phase.
- A mutant that runs only its covering test files is capped by what those files take, not
  by the whole suite. The cap was three times the baseline for every mutant, so in a suite
  of a minute a mutant that hangs in a one-second selection waited three minutes, and three
  more to be confirmed. Its cap is now scaled the same way from an estimate of its own run,
  from times the coverage probe records, and is never above the old one. `--min-timeout`
  still sets the least any cap can be, and `--timeout` still sets one cap for every run.
  A timeout under the tighter cap counts only if the same tests finish under it with no
  mutant active; otherwise the mutant is decided under the old cap.
- A run with no mutant active that is not the coverage probe no longer reads the coverage
  flag at every mutation site it executes. That is a plain baseline and each later run
  that checks a selection with no mutant. A plain baseline runs under `--baseline-runs`
  above 1, where some mutant will run the whole suite, after a probe that was not green,
  and under a `test` alias kept whole; a run whose probe serves as its baseline has none
  to gain from. Only the coverage probe can record, and the sandbox now says which run it
  is in the selection it stores at boot, so every other unmutated run stops where a mutant
  run already stopped. Measured on generated arithmetic, a call through 10 mutation sites
  costs a third of what it did at baseline and one through 100 a seventh; a suite gains by
  the share of its baseline spent at mutation sites. Per-mutant timeouts scaled from the
  baseline shorten with it. Recording coverage still costs as much as before, so a probe
  that follows a plain baseline now gets 240 times that baseline's duration, at least 100
  seconds, independent of the mutant timeout settings. `--probe-timeout` still sets an
  explicit cap, and a probe that runs first still has none without it.
- A scanned file that does not parse as Elixir stops the run at the scan. The error names
  every such file with the parser's diagnostic, and the `exclude:` entry that leaves it
  out.
  Such a file used to be left out with a `skipped <file>` line on stdout that no report
  carried, and where Mix compiles the file the run then failed at the sandbox compile, as
  "compile-poisoning". `Mutare.Schema.build/2` raises
  `Mutare.Schema.UnparseableSourceError`, and the schema's `:skipped` field is gone. A
  file that is not UTF-8 is reported the same way, in place of a stacktrace.
- `Mutare.Analyze.collect_expression/3`, called on a standalone tree, attributes a mutation
  only where the tree fixes both ends of the edit. The parser keeps no width for a
  placeholder, so an edit that ends in one, such as `&1 + &2` in `&(&1 + &2)`, now has `nil`
  attribution where it had a range that was wrong for a spelling like `&02`; so does one
  that starts or ends at a parenthesized `!` or `not`, as in `&(!&1)`. Pass the complete
  source as `%{source: source}` to have those positions recovered and every such mutation
  attributed. A host's callback is unaffected: its subtree comes from the file's own pass.

### Fixed

- A literal atom such as `:"Elixir.Post"` stays an atom in a pair. Rendering it as
  `Post` could let a local alias change the value or cause Ecto to reject a named
  binding. Fresh strings and atoms built by mutators also keep literal backslashes
  and interpolation markers, including inside a list or pair given to
  `Mutare.AST.literal/1`, and a character Elixir cannot read back unescaped is
  written as an escape. A fresh string node is now marked `unescaped: true`.
- A unary operator over a selector keeps its operand. With just the integer family
  enabled, the baseline for `-3 + a` used to compute `-(3 + a)`. A replacement of
  `-0.0` under another minus also keeps its sign and renders as valid code.
- Calls keep the order of options following `do:`, including repeated keys and
  quoted comprehensions. Anonymous calls with a block keep their arguments.
- Single-quoted charlists keep their literal form, even in `use` arguments and
  the sandbox's `mix.exs`. Rendering non-ASCII charlists could raise, while
  converting a literal to `~c` could invoke a custom sigil.
- A survivor diff that replaces a quoted keyword key preserves the space after
  the colon. Counting the colon twice could make the patched source invalid.
- A parser exception that a mutator, or Mutare itself, raises while analyzing a file
  that parsed is raised as the bug it is. It used to be taken for a file that does not
  parse, so the file was left unmutated and the run went on without its mutants.
- An `--exclude` (or `exclude:`) entry that spells one path with every glob character
  escaped excludes that path where it contains a backslash. OTP 27's `:filelib` reads an
  escaped backslash (`\\`) as `@e`, so `lib/a\\b.ex` left `lib/a\b.ex` in the scan and
  excluded a `lib/a@eb.ex` instead. An entry that has a wildcard beside the escaped
  backslash is still read by `:filelib`.
- A SARIF finding for a mutant that removes or transposes a pipe stage marks the stage. Its
  region was the whole span the mutation rewrites, which starts at the pipe's first line,
  so a `# mutare:ignore` placed at the annotation suppressed nothing and a
  `--line FILE:LINE:COLUMN` copied from it selected nothing.
- A survivor's diff, and its `original` and `replacement` in the event log, are placed
  correctly on a line that holds a grapheme of several code points: a name in a script
  with combining signs (`{किताब, 1}`), a name written with a combining mark, or a string
  in which a combining mark follows the opening quote, an interpolation, an escaped quote
  or a heredoc's indentation. The patch landed a column or more to the right of the
  mutant, so the diff showed source the mutant never was (`{é, 1}2end`).
- SARIF regions and the `location` of the JSON and HTML reports count their columns in
  UTF-16 code units, which is how their readers count: the SARIF run declares
  `columnKind: utf16CodeUnits`, and the report viewer walks its source as a JavaScript
  string. A character outside the Basic Multilingual Plane, or a grapheme of several code
  points in a string, used to move the annotation or the highlight of every mutant after
  it on the line: three columns to the left after `"👍🏽"`. The human report, `--line`,
  the JSON `position` and the event log keep Elixir's source columns.
- A file that holds an empty single-quoted charlist (`''`) is mutated. A mutant on
  the charlist, or on an expression that begins or ends with it (`x == ''`), made the
  scan of that file raise.
- A survivor inside a capture is shown as a patch that compiles to the mutant that ran. A
  mutant that removes a capture's last mention of a placeholder (`&(&1 > 3)` with the
  comparison forced to `true`, `&{&1, 5}` emptied to `{}`) was shown as `&(true)` or `&{}`,
  which do not compile; one that removed only the highest (`&foo(&1, bar(&2) > 3)` to
  `&foo(&1, true)`) was shown as a capture of fewer arguments than the mutant took. Such
  a mutant is now shown over the whole capture, as the function it stands for:
  `fn _ -> true end`, `fn arg1, _ -> foo(arg1, true) end`. Its line, its `# mutare:ignore`
  labels and its verdict are unchanged. The function takes as many arguments as the compiled
  capture, including any placeholders a custom mutator introduces in another live branch.
  A mutant keeps its narrow diff if it preserves both the written placeholders and the
  compiled arity. For hosts, a rebuild from `Mutare.Analyze.collect_expression/3` holds
  the same function where it held the capture (`&{}` for `&{&1, 5}` with the tuple
  emptied), even if a host supplies a synthetic fragment that Mutare cannot locate in the
  source. Collection applies a nested host's wrap and splice to the rebuilt function body
  and preserves the host's source attribution in the patch.
- A survivor's diff is whole where a parenthesized `not in` begins at a parenthesized
  receiver (`((m || %{})[:k] not in xs) == y`). Elixir's parser records no position for
  the outer parentheses there, so the patch started inside them and did not compile.
- A forced `if` or `unless` condition that binds a variable is reported with the binding.
  `if v = f(x), do: v, else: 1` was shown as `v = f(x)` → `true`, a change that does not
  compile (`v` is unbound) and is not the mutant that ran, which still evaluates
  `v = f(x)`. The site now reads `v = f(x)` → `(v = f(x); true)`, in the terminal diff and
  in the JSON, HTML and SARIF reports.
- A replacement that is a statement sequence on one line is written with `;` between its
  statements, not one statement a line.
- A `with`, `for`, `try` or `receive` with a mutated clause guard (or a narrowed `rescue`)
  written directly under `&`, as in `&with({:ok, v} when v > &2 <- &1, do: v)`, no longer
  stops the run. Mutare emitted a block under the capture operator, which Elixir rejects,
  and the run ended with "the metamutant failed to compile".
- A survivor's patch keeps the parentheses written around a call that Elixir's formatter
  prints without them. `f(a > -(if c, do: 10, else: 20), b)` with the `>` changed was
  shown as `a >= -if c, do: 10, else: 20`, whose `do:` and `else:` the argument list
  after it takes, so the patch did not compile. The same held for `with` and `for` in
  keyword form, and for a pinned one in an Ecto query (`^(if …, do: …)`). The mutant that
  ran was right; its text was not. Both the original and the changed code now keep those
  parentheses where they were written. A parenthesized `do … end` call keeps its own as
  well: `0 - (if … end)`, where the whole replacement used to be parenthesized instead.

## [0.6.1] - 2026-12-21

### Fixed

- `mix igniter.install mutare` works with igniter 0.8.6 and later. Those versions wrote
  Mutare's `only: [:dev, :test]` into `mix.exs` without its brackets, which does not parse,
  so the install failed. The installer now writes the whole dependency line itself.
- Mutare resolves beside sourceror 1.13. It required `~> 1.12.3`, which also excluded 1.13,
  so a project already locking a newer sourceror (any project with igniter, for one) could
  not add Mutare. It now requires `~> 1.12 and >= 1.12.3`.
- `Mutare.Test.compile_metamutant/3` no longer prints the compiler's warnings into another
  test's capture. It silenced them by capturing `:stderr`, which captures the whole VM's,
  so under `async: true` a test capturing `:stderr` at the same time received them too. It
  now collects them with `Code.with_diagnostics/2`, for the calling process alone.

## [0.6.0] - 2026-12-21

### Changed

- **Breaking: `Mutare.Sandbox.prepare/3` is now `prepare/4`.** Its new third argument is
  the project's `Mutare.Project.TestLayout`, which names the test directories whose helpers
  it wraps. `Mutare.Project.TestLayout.read/3` builds one from the `:test_paths` option,
  and `settle_alias/4` settles its `test` alias from `:test_alias`, as a run does.
- **Breaking: the functions that need the test paths now take them.**
  - `Mutare.Runner.AppGraph` is gone. `Mutare.Project.MixEval.read_graph/3` reads the
    umbrella's declared graph, and `app_test_scopes/3` is now
    `Mutare.Project.app_test_scopes/5`: the project, its test layout, the apps the probe
    found it cannot narrow, the graph, and the sandbox.
  - `Mutare.Sandbox.Command.timed_test/5` now requires a map of app directories to
    test paths as its fourth argument. Pass run options fifth. A four-argument call
    with options in place of the map raises before launching Mix. `outcome/3` is now
    `outcome/4` and takes the same map, as does
    `Mutare.Sandbox.Command.Output.suite_compile_error?/3` (was `/1`).
  - `Mutare.Runner.CoverageProbe.run/4` and `run_green/4` return the selection beside what
    the probe saw of the suite, `{selection, tests_ran}`. A suite outcome with
    known covering files is now `{:suite, files}` until app narrowing resolves it
    to `:suite` or `{:app, dirs}`. A run-all selection has a new
    cause, `:unrecorded_tests`, and the `{:coverage_done, summary}` phase event carries
    `umbrella?`, a new count, `unroutable`, and `unscoped_ids` for the mutants that an
    `app_scoped?` umbrella could not narrow. The live display marks those `whole suite`.
  - `Mutare.Coverage.t` now also requires `suites` and `unnarrowable`, and its
    `loaded_files` maps each test file the probe saw Mix load to the directory of the app
    whose suite loaded it.
  - `Mutare.Project.TestLayout` carries the project's `test` alias (`:test_alias`, a
    `Mutare.Project.TestAlias` or `{:opaque, reason}`), `Mutare.Sandbox.prepare/4`
    returns the alias as the sandbox holds it, and `Mutare.Runner.Compile.run/3` returns
    it as a fifth element. `:on_phase` gains `:test_setup`, and a run-all selection the
    cause `:test_alias`.
  - `project_file/1` is now `Mutare.Project.project_file/2`, taking the project first.
- **Breaking:** the `.mutare.exs` key `only_lines:` is now `lines:`, because it adds to
  `paths:` rather than narrowing it. `lines:` without `paths:` selects only those lines;
  the default `paths: ["lib"]` applies only when neither key is set. An `only_lines:` key
  fails, and its error names `lines:`. `lines: []` names no line, so `paths:` keeps its
  default; `paths: []` is refused unless `lines:` names a line, because the run would
  select nothing. `--since` no longer writes `only_lines`: it sets `within_lines`, a
  filter, which `--show-config` lists and `.mutare.exs` may not set.
- **Breaking:** the `only_files:` option is removed. It narrowed the selection to an exact
  file list, which `paths:` can name directly, and in `.mutare.exs` it also silently
  narrowed every `--only` and `--line`. Nothing sets it since `--since` moved to
  `within_lines`. An `only_files:` key fails, and its error says to list the files in
  `paths:`.
- Mutare reads `MIX_EXS` itself, for the project it is pointed at, and hands it to every
  `mix` it runs in the sandbox; those runs inherited it before, while Mutare's own reading
  of the project used `mix.exs` whatever it said: under `MIX_EXS=mix.ci.exs mix mutare`, an
  umbrella with no `mix.exs` was taken for a single app, and the selection bootstrap was
  left out of the project file. A relative path is read from the target, an absolute one
  must lie inside it, and an umbrella app cannot be the target with another file, since its
  umbrella's Mix reads every app's `mix.exs`. `Mutare.Project.resolve/2` takes
  `:project_file` to name the file without the variable.
- A project that chooses a Mix target for `mix test` or `mix compile` (`def cli`'s
  `:default_target` or `:preferred_targets`, or the deprecated `:preferred_cli_target`)
  must name it: without `MIX_TARGET`, the run stops before the sandbox is built and
  prints the command to use, `MIX_TARGET=<target> mix mutare`. Mutare reads the project
  outside Mix's CLI and compiles once for every `mix test`, so it cannot follow a target
  chosen per task. With the variable set, every `mix` it runs gets that target.
- Logging calls are skipped by default: `Logger`'s level macros (`debug` … `emergency`, and
  the deprecated `warn`), `Logger.log`, `Logger.bare_log`, and `:logger`'s level functions
  and `log`. Nothing inside one is mutated; a skipped call in tail position still gets the
  enclosing function's return-value mutants. A `call_routes:` entry at the same name
  replaces the default, so `{Logger, [:info, :error], :expression}` mutates those
  calls again. A mutator or extension that routes one of these calls at the same name
  replaces the default in the same way, without a conflict.
- A call route's module can no longer be written as an atom path (`[:Ecto, :Query]` for
  `Ecto.Query`). That spelling was never documented, and a list in the module slot now
  means a list of modules; write the module itself.
- `--only` and `--line` now add up instead of intersecting:
  `mix mutare --only lib/web --line lib/billing/invoice.ex:42` tests all of `lib/web` and
  that line, so you can recheck survivors while moving on to the next module. Before, a
  `--line` outside every `--only` path selected nothing. `--line` also works in a project
  file outside the configured `paths:`; a missing file selects nothing, and the no-sites
  abort names it. The score line names a `.mutare.exs` `lines:` as the `--line`
  flags it stands for, with any `paths:` beside it as `--only`, as it names `max_mutants:`.
  `--exclude`, `--since`, `--mutators`, `--max-mutants` and an umbrella's chosen apps
  still filter whatever is selected. Given either flag, the
  command line replaces the configured `paths:` and `lines:` together.
- A run makes one whole-suite run before its mutants instead of two when it can: the
  coverage probe, which runs no mutant, now also serves as the green baseline check and
  times the per-mutant cap. The plain baseline still runs when the probe fails, when
  `--baseline-runs` is above 1 (first, as a flakiness check), and when a mutant's test
  selection is the whole suite. A scoped run (`--only`, `--line`, `--since`) of a Phoenix app
  with a two-minute suite saves those two minutes. The `--events` phases follow: `baseline`
  comes after `coverage_probe`, or not at all.
- OperandSwap no longer produces a swap that the expression around it cannot observe:
  a calendar or `Version` `compare/2` tested against `:eq` (or any atom except `:lt`/`:gt`),
  or `Date.diff/2` or `a - b` tested for equality with zero, never changes its result when
  the operands are swapped. It also drops a swap that runs the same program as another
  family's mutant: `compare(a, b) == :lt` swapped is ConventionAtom's `== :gt`, and
  `Date.diff(a, b) > 0` swapped is Relational's `< 0`. A swap that would reorder two
  operands with side effects is kept. The `OperandSwap` docs list every case.
- OperandSwap no longer swaps the operands of `before?/2` and `after?/2`. The swapped call
  is the one TemporalOrder already produces (`before?(b, a)` is `after?(a, b)`), just as
  OperandSwap leaves `<`/`>` to Relational.
- A `# mutare:ignore[operand_swap]` written for one of the swaps above now suppresses
  nothing. It is reported as ineffective, and `--strict-ignores` stops the run until the
  directive is removed.
- The `{:macro_poison, …}` phase event counts, for each macro, only the mutants that round
  newly drops; it used to include mutants an earlier round had already dropped.
- A mutant that runs the whole suite because a process no test owns runs its line now
  tries its covering test files first, whole, so the suite's test exclusions still hold.
  It does so when those files make up at most a quarter of the suite (in an umbrella, of
  its app's suite). The whole suite follows if the first stage passes, or if another run
  could resolve an inconclusive result; a run the OS killed is not run again. Most such
  mutants die in the covering files, in a fraction of a whole-suite run. The result (and
  the JSON `testSelection`) records the run that decided it, its duration covers both
  runs, and the `↺` notice says how many of the whole-suite mutants try their covering
  tests first.
- A mutant's run in which no test ran is no longer a survivor: it reached no verdict, and
  is a harness error with its own warning. This is what `mix test --only` calls "no test was
  executed" — every selected test excluded, or a test name recorded by the coverage probe
  that no longer matches. The same goes for a run in which only some of the recorded names
  matched a test: the tests that ran passed, but the one that would have killed may be the
  test whose name changed.

### Added

- `mix mutare --rerun` continues work in the kept sandbox. It skips individual mutants
  killed earlier in unchanged functions or module statements, applies today's ignore
  directives and tests the rest, including mutants a previous run never reached.
  The score covers only the new run, so a rerun that skipped earlier kills applies no
  CI gate.
- `Mutare.Run` has `:uncertain_kills`: the report ids of kills that a stage check, a
  partition check or an unconfirmed timeout left in doubt. The results are unchanged.
- Mutare finds tests that live outside `test/`. It reads each app's `test_paths:` from its
  `mix.exs` with one `mix eval`. A project can name its directories in `.mutare.exs`
  instead, for a `mix.exs` Mutare cannot evaluate or misreads: a single app with a list
  (`test_paths: ["test", "spec"]`), an umbrella with a list per app, keyed by the name of
  the app's directory under `apps/` and each relative to that directory
  (`test_paths: [web: ["spec"]]`; an app left out gets Mix's default, `test/` when it has
  one). Mutare then does not ask Mix for them, and the errors and warnings that come of
  a failed or misread evaluation name the option. Mutare wraps the
  `test_helper.exs` in each of these directories with the selector and coverage bootstrap,
  so such a project gets coverage-based test selection instead of running the whole suite
  for every mutant. A mutation that breaks the compile of a test script in one of them
  counts as a kill, as it does under `test/`. Every test directory must stay inside the
  project, symlinks included, and inside what the sandbox copies: one that lies in, or
  is linked through, a directory the sandbox leaves out (`_build`, a tagged cache, a
  linked worktree) is refused. A `mix.exs` that Mix cannot evaluate, or a test directory
  Mutare cannot use, stops the run before the sandbox is built, and `--compile-timeout`
  bounds the evaluation. A project in which Mix finds no test directory at all (no
  `test_paths:`, no `test/`) also stops there: it has no suite to run a mutant against.
  One whose `test` alias writes the suite as it runs names the directory in `.mutare.exs`
  (`test_paths: ["test"]`), as the message says. If a helper or test ran before recording
  began, Mutare names the file and runs every mutant against the whole suite.

  In an umbrella:
  - Mutare keeps the whole umbrella for an app whose suite runs under ExUnit filters
    an earlier app left: an `include:` or `exclude:` list that neither the command line
    nor one of the app's own test helpers assigns. Selecting files or directories could
    skip the helper that set or cleared those filters. An app whose helper assigns the
    list itself (`ExUnit.start(exclude: [...])`) is selected and narrowed as usual, and
    the warning for one that does not says so.
  - A mutant whose covering tests sit in a test directory outside their app runs the whole
    suite, since `mix test` cannot run them by path from the root. So does one whose
    covering tests the probe saw run under an app other than the one whose directory holds
    them, whose path repeats the app prefix that Mix strips, or whose test script Mix
    loaded only because a helper or another test file required it.
  - Whole-suite runs are narrowed to each app's test directories only once the probe has
    seen every test file run by an app whose directories hold it, and every app's suite
    use the directories Mutare read. A narrowed run must also include every file
    the probe saw cover the mutant, even in a sibling that declares no dependency.
    Otherwise the whole umbrella runs. An app whose suite a narrowed run could not
    reproduce (it sets `test_load_filters:` and spells a test path otherwise than relative
    to the app, so a narrowed run would ask the filters about other names) keeps the whole
    suite for its own mutants and for those of the apps it depends on; the rest are
    narrowed. The run warns once for each such app, with the reason and what would restore
    the narrowing.
- Mutare reads a project's `test` alias instead of running it for every mutant. An alias
  written as task strings that end in `test` (`["ecto.create --quiet", "ecto.migrate
  --quiet", "test"]`) is taken apart: the tasks before `test` run once, before the
  baseline (once per partition under `--partition-db`), and every later `mix test` runs
  the `test` task with the arguments the alias gave it (but for `--warnings-as-errors`
  and `--color`, which a sandbox run is better off without). An umbrella app's alias is
  read the same way, and the setup runs as `mix test` ran it: a recursive task in its
  app, any other at the root and once, the apps in the order Mix reaches them. Any other
  alias (a function, tasks after `test`, several `test` entries, an argument to `test`
  that Mutare does not let through, such as `--partitions`, `--formatter` or a path)
  stays in place:
  Mutare takes no coverage, runs each mutant against the whole suite through the alias as
  the baseline ran it, keeps one worker under `MIX_TEST_PARTITION`, and says why and how
  to get selection back. `test_alias:` in `.mutare.exs` states an alias for Mutare to use
  in place of the project's, in the same form. A project that names `test_paths:` there
  is still asked for its alias; where its `mix.exs` cannot be evaluated, it states the
  alias too (`test_alias: ["test"]` when it has none), and with both stated Mutare
  evaluates no `mix.exs` before the sandbox. A setup task that fails stops the run
  (`:test_setup_failed`).
  **This changes runs of projects with a `test` alias.** Where the alias has setup, a
  setup task no longer runs before each mutant, so a suite that relied on the alias to
  reset state between runs resets it in `test_helper.exs` instead. The setup also runs
  in a `mix` of its own, not in the VM of the tests: a suite that needs what a setup task
  leaves in that VM (application env, a started process) fails the baseline, whose
  message says so, and either does that work in `test_helper.exs` or keeps the alias
  whole with `test_alias: :keep`, which costs test selection. Where Mutare cannot
  take the alias apart, or keeps it whole, the run has no coverage to file a mutant
  under `no_coverage` with: a mutant no test reaches counts as a survivor, and the score
  falls by as much until the alias is readable or stated. See "The `test` alias" in `mix help mutare`.
- A call route may name a list of functions, a list of modules, or both, one route per
  module × name pair with the same arity and treatment:
  `{MyApp.Metrics, [:increment, :gauge], :skip}`, `{[Mixpanel, Segment], :track, :skip}`.
  The matched-no-call warning treats such an entry as one, as it treats `:*`: it warns only
  when none of the calls it names matched. A `--skip-call` for one of those calls takes it
  out of the entry and leaves the rest.
- `--min-timeout MS` (`min_timeout:` in `.mutare.exs`) sets the least per-mutant time cap
  that `baseline × --timeout-multiplier` can give. It was fixed at 10 seconds, which stays
  the default; a fast suite can lower it so a hanging mutant is called sooner. The coverage
  probe's default cap, ten times the per-mutant one, follows it down. An explicit
  `--timeout` is not affected.

### Fixed

- A test module compiled without source information (`@compile :deterministic`, or a
  build under `ERL_COMPILER_OPTIONS=deterministic`) no longer loses its coverage. Its tests
  were left out of the selection of every mutant they cover, so a mutant another test file
  also covered could survive though one of them kills it.
- A function with clauses inside parentheses (`(def f(1), do: 1; def f(2), do: 2)` beside
  `def f(x), do: x`) no longer fails the baseline. Mutare gave the clauses inside a
  dispatcher that shadowed those outside. They now stay where they are and mutate only
  their bodies, and a warning says to remove the parentheses to get guard, head-pattern
  and clause-drop mutants. A definition written as a pipe (`f(x) |> def(do: x)`) is
  treated the same way. It used to fail the invariant check.
- An `alias`, `import` or `require` written inside parentheses applies to the statements
  after the parentheses, as it does when Elixir compiles them. Mutare resolved those
  statements without it, so a call through such an alias went unrecognized.
- A `def` whose head splices its arguments (`def f(unquote_splicing(args))`) written
  directly in a module body is no longer read as `f/1`. It could be lifted with the
  `f/1` clauses beside it, behind a dispatcher of the wrong arity.
- A clause that declares default arguments beside other clauses of its function is no
  longer offered as a clause drop. Deleting it in the source would also delete the
  shorter arities, which the running mutant kept.
- Diffs and `--events` patches are correct in a file with CRLF line endings. The patch
  landed on the wrong line.
- Dropping a clause that shares its line with a following statement
  (`def f(1), do: 1; def f(x), do: x`) removes the `;` after it, and the report's diff
  shows the rest of the line.
- A mutant of a call written with a space before its parenthesized last argument
  (`abs (x)`, `max a, (b)`) is reported over the whole call. Its range stopped inside the
  argument's parentheses, so the patched source kept a stray `)`.
- A mutant of a call written in parentheses as a statement of its own (`(abs(x))`), and
  a dropped clause written that way (`(def f(1), do: 1)`), keep both parentheses in the
  report. The range took the closing one and left the opening one.
- A mutant of a string, charlist, quoted atom or sigil that spans lines (`"a⏎b"`), or of
  an expression that ends with one, is reported over exactly its text. Its range ended at
  a column counted from where the literal started, so the patched source lost whatever
  followed the literal on its last line, or the line break. An interpolated heredoc's
  range now reaches its indented closing fence.
- A mutant whose replacement holds a string or sigil that spans lines is shown with that
  literal's text as the mutant had it. The report indented the literal's own lines along
  with the rest of the replacement.
- `--only` with a glob (`--only 'lib/*.ex'`) no longer aborts when `--since` leaves
  nothing to test. The pattern was looked up as a file name, so it read as missing.
- A `--sandbox` path that names a symlink is refused when it ends in `/` or `/.` too.
  The trailing component made the lookup follow the link.
- A mutant is no longer reported killed by a test the suite's configuration excludes.
  Under the default per-test selection, running a covering test by name also ran any test
  of the same name that a tag excluded (`ExUnit.start(exclude: [:integration])`), in the
  same file or another covering file, and that test's failure counted as a kill though
  no run had shown it passing. Such a mutant now runs its covering files whole, under the
  suite's own filters, as `--per-file` does. Where Mutare cannot establish which tests a
  suite excludes, every mutant its test files cover runs them whole, and `--verbose` says
  so.
- A suite that explicitly includes `:skip` (`ExUnit.start(include: [:skip])`) keeps its
  covering files whole under per-test selection. Replacing that inclusion with the
  covering names could skip the only test that kills a mutant.
- A mutator's renamed sibling of a bare imported call is written `Elixir.Mod.fun(…)`
  instead of bare when a bare call would not compile: when the module defines a function,
  macro or guard with a name/arity the import also provides (anywhere in the module,
  including inside `if` or `for`), or when `Kernel` also provides the sibling
  (`import Float; ceil(x, 2)` → `Elixir.Float.round(x)`). Such a mutant used to fail to
  compile, cost a recovery rebuild, and be reported as poisoned.
- `--line ./lib/a.ex:42` (and a `lines:` entry spelled with `.` segments or doubled
  slashes) selects that line. It used to select nothing, silently: the report spells the
  file `lib/a.ex`, and an entry matched only that exact spelling. A `--line` file given as
  an absolute path or through a `..` segment is now refused with an error that says to
  spell it as the report does, rather than selecting nothing, and so is an absolute or
  `..` entry in `--only`/`paths:`, which named nothing or wrote outside the sandbox.
- A `--line` file that the scan also reads under another spelling (`--line LIB/a.ex:3`
  beside a discovered `lib/a.ex`, on a case-insensitive filesystem) aborts the run with an
  error naming both. It used to be scanned twice, and one metamutant overwrote the other
  in the sandbox, so the overwritten one's mutants ran unmutated and survived.
- A project whose path holds glob metacharacters (a checkout at `app[old]`) is scanned.
  Discovery used to read the project's own path as a pattern and find nothing.
- `--only` no longer makes a configured `skip_lifting:`, `call_routes:` or
  `argument_marks:` entry that matches only outside the `--only` paths warn as matching
  nothing.
- A mutant covered by thousands of tests no longer spends up to half a minute before its
  tests start. Their names reached `mix test` on its command line, which Elixir's `elixir`
  launcher script walks in time quadratic in its length; they now reach it in a file.
- A mutant covered from a `setup` inside a `describe` ran the whole suite whenever the test
  process carried no ExUnit label: on Elixir 1.18 always, and on 1.19 once an Oban job had
  run inline in the test (Oban's executor relabels the process that performs a job). It now
  runs its test file, as a mutant covered from a module-level `setup` does.
- The sandbox no longer copies other git worktrees nested in the project (an agent's under
  `.claude/worktrees`, say) or directories tagged as caches with a `CACHEDIR.TAG` (a Rust
  `target/`, say). Neither is part of the project, and a nested worktree can be many times
  its size. A git submodule is still copied, including when the project is itself a linked
  worktree. A kept sandbox also stops re-reading every project file on each run: a file whose
  size, modification time and inode are as the last run left them, outside the second that
  run began in, is skipped. On a
  Phoenix app with a Rust CLI and `node_modules` beside it, a run that found nothing changed
  spent 3.6 s copying into a 1.5 GB sandbox; it now spends about 1.3 s, and the sandbox is
  521 MB.
- A run stopped early by `--time-budget` or `--max-survivors` no longer spends minutes
  before it finishes. Each mutant's run used to receive a copy of every mutant's test
  selection, which on a large suite is over a hundred megabytes; after an early stop the
  copies for the untested mutants continued, one after another (about ten minutes for
  6,550 mutants on a 6,777-test suite). Every mutant's run also waited for its copy
  before starting.
- On Elixir 1.18 and 1.19, a kept sandbox rebuilds a dependency whose `mix.lock` entry
  changed. It used to keep its old build: after an upgrade that moved the version
  requirement, the compile failed with `does not match the requirement`, and after one
  within the requirement, the suite ran against the old dependency's code. The first
  run after this upgrade reseeds every dependency build once. Elixir 1.20 and later
  rebuild such a dependency themselves.
- A file containing a map, tuple or binary literal with more than 255 elements no longer
  crashes the scan with a `FunctionClauseError` in `Kernel.macro_exported?/3`.
- When a dependency check, the baseline, or too many harness errors abort a run in a
  kept sandbox, the error message names the sandbox directory and says to delete it.
  The dependency message used to point only at the original project, and the other
  two suggested `--no-keep-sandbox`, which runs in a different directory and leaves
  the kept one unchanged.
- On Elixir's development branch (`main`), a dropped clause's live-progress summary no
  longer includes the comment written above the clause.
- A mutant whose test failed is counted as killed even when the run then crashed before
  `mix test` could exit with the failure code. A formatter that raises while printing the
  failure does this: ExUnit's own CLI formatter does it for an assertion message that is not
  valid UTF-8. Such a run used to be recorded as a harness error. The test bootstrap now
  adds a formatter that records the first failed test. Mutare counts a run as killed when
  that record exists, and logs a warning naming the crash.

## [0.5.1] - 2026-10-04

### Added

- `--events FILE` (`events:` in `.mutare.exs`) writes a JSON-lines record of a run as it
  goes: a `start`, the `scanned` mutant count, each `phase`, one `mutant` line per verdict
  (location, family, variant labels, status, timing, the patch as `original` and
  `replacement` over a source `range`, and the count of verdicts so far), and a closing
  `finish` that says why the run stopped and carries its counts and score, or the error and
  its message. The `finish` line comes after the reports are written.
  `Mutare.Report.Events` documents the format.
- `Mutare.Run.Context.listen/3` adds a listener to a run hook beside the one already bound,
  and `Mutare.Score.score_counts/1` scores a tally of statuses rather than a result list.
- The human report's score line names the flags that scoped the run — `--since`,
  `--only`, `--exclude`, `--line`, `--max-mutants` — as `— scoped by --since main`, so a
  score over part of the project does not read as the project's.
- `Mutare.CallRouting.Call.resolved_module/2` reads `__MODULE__` as the module a routed
  call is written in, and `__MODULE__.Comment` as a name beneath it, so a classifier can
  tell what `from(p in __MODULE__, …)` names inside a schema module. At a file's top level
  `__MODULE__` is `:error` and `__MODULE__.Comment` is `Comment`, as the compiler reads
  them; in a module whose name is computed (`defmodule Module.concat(…)`) both are
  `:error`. `Call.new/5` takes `enclosing_module:` for tests.
- With `--partition-db`/`--partition-env`, a run warns about a partition whose
  environment is broken — a missing or unmigrated database, say. Only partition 1 is
  checked before the mutants run, so such a partition's failures used to count as kills
  without a word. After the run, each other partition's fastest kill has its tests rerun
  there with no mutant active, announced on the live display. The warning fires if they
  fail (on every `--kill-runs` attempt) or the application won't start, while the same
  tests pass on partition 1. If they fail on partition 1 too, a different warning says
  they fail when run on their own. The partitions found are `Mutare.Run`'s
  `:broken_partitions`; the human report lists them, the JSON report gives each kill on
  one a `statusReason`, the SARIF report adds a tool execution notification, and a
  `--min-score` gate fails. `Mutare.Result` records the partition each run used, and the
  JSON report gives each mutant its `partition`.
- Every sandbox `mix` has `MUTARE_PROJECT_ROOT` set to the absolute path of the project
  it copies. A config that derives something from where the project lives — a test
  database per git worktree, named from the checkout's path or branch — can read it
  instead of the sandbox's own path, which lies under the system temp directory and has
  no `.git`.

### Fixed

- An `--exclude` (or `exclude:`) entry naming a directory excluded nothing, since only a
  file the glob matched itself was dropped; `--exclude lib/legacy` now excludes every file
  under `lib/legacy`, as `--only lib/legacy` includes them.
- A `defimpl P do … end` written inside a module, with no `for:`, implements `P` for that
  module, as the compiler infers it. Mutare now does the same: a `use` in its body is
  expanded, `:skip_lifting` names its functions under `P.Module`, and `__MODULE__` in a
  routed call's arguments reads as `P.Module`. Before, the impl module was left unknown.
- `alias __MODULE__.Sub` (and `alias __MODULE__`, `alias __MODULE__.{A, B}`, the `as:`
  forms, `require __MODULE__.Sub, as: S`) now binds its name to the module beneath the one
  it is written in. Before, it was ignored and the short name read as written: under
  `alias __MODULE__.Enum`, `Enum.filter` was mutated as the standard library's, and a call
  route, argument mark, `@behaviour` or `use` reached through such an alias, or a module a
  routed call's argument names through one, was read as the wrong module. In a module
  whose name is computed, the alias still binds nothing.
- `__MODULE__` now names the module it is written in everywhere Mutare reads a module
  name: a call's receiver (`__MODULE__.go(x)`, `__MODULE__.Sub.run(x)`, and their
  captures), an `import`, `use` or `@behaviour` target, and a `defprotocol` or `defimpl`
  head or `for:`. Before, each was left unresolved, so a call route or argument mark
  keyed on that module did not apply, an import through it stamped no calls, and its
  `use` was not expanded.
- `defmodule __MODULE__.Sub` names `Parent.Sub`, as the compiler reads it. Before, Mutare
  treated the head as computed, so it left every `use` in the module unexpanded and
  resolved no `__MODULE__` or nested module name inside it.
- An `@behaviour` in a module nested inside a `defimpl` body now resolves a sibling's short
  name beneath the impl module (`P.T.Cb`), as the compiler does. Before, it resolved beneath
  the module around the `defimpl` (`Outer.Cb`), so a behaviour-gated mutator could miss it.
- A `use` in an inline `defimpl P, for: T, do: (use M)` is now expanded with `P.T` as its
  caller, as in the `do … end` form. Before, it was left unexpanded.

## [0.5.0] - 2026-10-03

### Added

- The JSON report gives each mutant a `position` (`{line, column}`) beside the schema's
  `location`: where the mutant is keyed, as the human report prints it and `--line`
  selects it; its line is the one `# mutare:ignore` reads. `location` is the span its `replacement` patches, and the
  two differ for a mutant that must patch more than it changes — removing a pipe stage
  rewrites the whole pipe but is positioned at the stage.
- Coverage-attribution extensions. An extension implementing the new
  `Mutare.CoverageAttribution` behaviour is called in the coverage probe's test VM, and only
  there, to install hooks that call `Mutare.CoverageAttribution.attribute_to/1`. That call
  names the process a process works for when nothing links it to a test — a web server's
  request process in a browser-driven test, say — so the mutants it reaches run that
  process's test instead of the whole suite.
- `mix igniter.install mutare` adds `mutare_phoenix_ecto` for a project depending on
  `phoenix_ecto`, and lists `Mutare.Phoenix.Ecto` under `:extensions`. It attributes each
  request and LiveView carrying the SQL sandbox metadata of a browser-driven test to that
  test, with no change to the endpoint or LiveViews.

### Changed

- `mix igniter.install mutare` now writes the installed version (`~> 0.5.0`) for `:mutare`
  in place of igniter's default `~> 0.5`, which admits the next 0.x minor, where breaking
  changes land. `mix mutare.install` makes the rewrite, so it also applies to a hand-written
  `~> 0.4` (what this README used to suggest); any other requirement is left alone.
- Human-readable output names a mutant's location as `file:line:column` rather than
  `file:line`: survivor headers, ignored and harness-error lines, live progress, and the
  `--dry-run` listing (`line:column`). Two mutants on one line whose change reads the
  same — the two `"id"` literals of `{"id", stored["id"]}`, each emptied to `""` — are
  no longer indistinguishable. `--line` accepts the `FILE:LINE:COLUMN` form, which
  selects the mutants positioned there, so a location pasted from the report reruns that
  mutant; `FILE:LINE` still selects the whole line. A column narrows rather than names:
  nested expressions that start at one character share it (`x + 1 >= y` puts the `+`
  and the `>=` mutants at the column of `x`).

### Fixed

- A function whose clauses Mutare lifts (to mutate a guard, a head pattern, or the clause
  list) no longer compiles with `warning: variable "mutare_active" is unused` when one of
  its clauses has no mutants of its own. In a project that sets `warnings_as_errors` in
  `elixirc_options`, that warning failed the compile.
- Poison recovery rebuilds from the scan's captured sources and count facts. Editing
  or deleting a source file during compilation no longer changes the mutations named
  by IDs already marked as poisoned. Deferred diffs keep using the same snapshot.
- Without igniter, `mix mutare.install` suggested adding `{:mutare, "~> 0.1", …}`; it now
  suggests the requirement for the installed version.
- A process label that names no ExUnit test module, such as the one ecto_sql 3.14 gives
  a SQL sandbox owner, is no longer taken for a test's. Coverage recorded under one was
  dropped where it should have run the whole suite, so a mutant also covered by a real
  test ran only that test's file, and was reported as a survivor if only a test in
  another file would have killed it.

## [0.4.3] - 2026-09-28

### Added

- `Mutare.CallRouting.Call.resolved_module/2` reads a module name in a routed call's
  arguments through the aliases in force at the call site, so a classifier can tell what
  `from(p in Post, …)` names under `alias MyApp.Post`. `Call.new/5` builds a call with given
  aliases for tests.
- The package ships an agent skill, `usage-rules/skills/mutare`, for coding agents that
  drive Mutare: choosing a scope for the job, running within an agent harness, and
  triaging survivors. `mix usage_rules.sync` installs it when the project lists `:mutare`
  under `usage_rules: [skills: [package_skills: …]]`; the README shows how to copy it
  by hand instead.
- `mix igniter.install mutare` adds `:mutare` to `usage_rules: [skills: [package_skills: …]]`
  in `project/0` when the project depends on usage_rules, creating any missing keys, and
  warns instead when that config is not a keyword list it can edit.
- When stderr is not a terminal, live progress writes a `PROGRESS` line with the counts
  and ETA at each tenth of the mutants, and at least every two minutes in every phase
  (the compile included), so a CI system that kills jobs after a stretch without output
  no longer kills a healthy run, and the latest line tells a log reader where the run stands.
- A JSON or HTML report bound for a file is rewritten as the run progresses — at each tenth
  of the mutants and within two minutes of any new result — with the mutants not yet tested
  marked `Pending`, so a run that is killed, even by SIGKILL, keeps its results.
- On SIGTERM, a run writes every report except SARIF from the results so far (untested
  mutants `Pending` in JSON and HTML), says on stderr how far it got, and exits with status 143.
- The human report lists uncovered lines by file, collapsing consecutive lines into ranges,
  so a failing `--max-no-coverage` gate points to the code that needs tests.

### Changed

- A JSON or HTML report of a run that stopped early (`--max-survivors`, `--time-budget`)
  lists the mutants it did not test as `Pending` rather than leaving them out.
- Reports are written to a temporary file beside their path and renamed into place, so a
  kill mid-write leaves the previous report whole.
- `Mutare.Test.compile_metamutant/3` and `Mutare.Test.assert_metamutant_compiles/2` leave the
  modules they compile loaded, instead of unloading them at test exit (or, for
  `assert_metamutant_compiles/2`, before returning). Their names are unique per compile, and
  unloading a module stalls the VM's code server while it checks every process, which slowed
  `async: true` suites far more than the few kilobytes per compile are worth. A
  `uniquify: false` compile is still unloaded at test exit.

### Fixed

- A run stopped by SIGTERM exited with status 0, as if it had succeeded.
- `--since REF` compares the working tree with the merge base of `REF` and `HEAD`, so
  commits added to `REF` after the branch forked no longer widen the mutation scope. It
  also includes untracked, unignored `.ex` files. A shallow clone missing the merge base
  reports an error with guidance about fetch depth.
- A `--since` scope with no mutation sites reports "nothing to test", writes empty reports,
  and passes the gates. Configured paths that do not exist still fail; their check now
  resolves paths under each mutated umbrella app.
- Coverage recording follows the private selection key installed by
  `Mutare.Test.isolate_selector/0`, so concurrent test modules can turn recording on without
  affecting each other's metamutants.

## [0.4.2] - 2026-09-27

### Added

- `Mutare.Analyze.collect_expression/3` returns mutations with their original source
  attribution, producer, note and resolved variants. `Mutation.map_node/2` embeds their
  replacements while preserving that metadata; `expression_mutations/3` remains available
  as the tuple-returning compatibility API, which discards attribution. Adapters must use
  `collect_expression/3` and preserve its mutation metadata to retain origins through relays.

### Fixed

- Hosted delivery now honors replacement and deletion attribution, including through nested
  expression collection. Reports, line selection and ignores retain the original change's
  location even when delivery rebuilds an enclosing call.
- The source range of infix `not in` includes its left operand.
- Attribution records replacement or deletion explicitly: a literal `:drop` replacement stays
  a replacement through collection and nested hosts. Untagged deletions keep no variant labels
  across those boundaries; only replacements derive labels from `variant/2`.

## [0.4.1] - 2026-09-26

### Added

- **`Mutare.Analyze.resolve/2`: a host resolves a region of its call that Mutare left as
  written.** A `:raw` or `:hosted` argument reaches `host/2` and `mutate/2` as syntax — no
  call inside it identified, no registered macro routed, no pipe desugared. A DSL that
  embeds calls the host must recognise (a nested query, a macro the user registered) hands
  the region here with the callback context, and `Mutare.Calls`' readers then answer for
  it, exactly as they do for an island `expression_mutations/3` resolves. Nothing is
  mutated. Adapters that reached for `Mutare.Transform.Resolve.expression/2` should call
  this instead.

### Fixed

- **A registered macro nested in a `:raw` or `:hosted` region no longer withholds every
  mutant around it.** Since 0.4.0 the analysis that decides what an enclosing mutant must
  preserve read such a macro as a call whose bindings it could not vouch for — the answer
  meant for a classifier inside a `:skip`ped call's argument, where the argument is
  ordinary Elixir that runs — and withheld every whole-call mutant on the node around it:
  a `from` whose `having:` carried `subquery(from(…))` lost its comparison and aggregate
  mutants. The region is the enclosing route's syntax; the macro is read as that syntax,
  its names counted as possible writes and nothing more.
- **A call a mutator rebuilt is routed as the call it is.** `rebuild` reuses the offered
  call's meta, routing stamp included, and since 0.4.0 that stamp — the route's answer for
  the *written* call — was what the analysis deciding a mutant's delivery read on the
  rebuilt one. A mutant that dropped a pair from a `{:keyword, …}`-routed list aborted the
  transform with the classifier's contract error; one that renamed a keyword key or the
  callee at the same shape was read by the stale stamp, so a mutant that stopped a macro
  from evaluating an expression was still credited with that expression's bindings and
  delivered unfaithfully — a false survivor its own source patch would have killed. Every
  stamped call in a mutant is now routed again where the mutant enters core, in the
  environment the call retained: the registry's answer for the rebuilt head and arity, a
  `:routing` classifier invoked on the rebuilt arguments, no route where nothing matches.
  A mutator need not strip or restamp what it rebuilds; a classifier classifies a rebuilt
  call to its macro as it classifies any call to it — over the arguments as written, and
  only for a call the mutator changed. The written call needs no route of its own: an
  ordinary function rebuilt into a routed macro is routed as that macro, and a replacement
  a mutator built without the offered call's meta is resolved where it is patched. The
  route found bounds what is routed beneath it: a call inside a `:raw` position, a skipped
  call or quoted data of the replacement is that route's syntax, and its classifier is not
  asked. A module written as a bare atom (`unquote(mod).f()` in a mutator's `quote`) is
  routed as the module it names; it found no route before. A bare imported operator a
  mutator swaps on the offered call's meta (`&&&` → `|||`) now carries the import witness
  for the name it emits, which the single compile checks.
- **A replacement a mutator writes is resolved as the source it is.** A pipe a mutator
  writes (`quote do: unquote(x) |> DSL.ignored()`) is the direct call it is sugar for, so
  its stage is routed at the arity the piped operand gives it — not left standing as a
  `|>` whose stage was looked up one argument short and then handed the operand as a value
  — and a statement sequence a mutator writes folds its own `alias`/`import` directives
  for the statements after them, so `alias DSL, as: Local; Local.ignored(p = 6)` is the
  routed call the qualified spelling is.
- **What a mutator leaves in place is reused only where it was resolved, in an environment
  that still resolves it the same way.** Anything else is resolved again where the mutant
  is patched, as the compiler resolves it there. Three cases, each a false survivor its
  own source patch would have killed: a `:raw` argument a mutant makes executable
  (`keep(first, second)` → `second`) was that route's syntax, never resolved, and is
  resolved there for the first time — before, it came back unrouted and a macro that
  discards its argument was credited with the write; a call a mutant moves beneath a fresh
  `alias` that changes its callee is resolved by that alias — before, its stale callee
  decided its delivery; and a piped call a mutant moves beneath an `import` of another
  `|>` is resolved again as the pipe it was written, by that operator — before, the direct
  call `Kernel`'s pipe had made of it was resolved again, with no operator left to
  reconsider, while the patch compiled under the new one. The last two hold beneath a
  boundary too: a call or pipe a mutant moves beneath a fresh `alias` or `import` *and* a
  skipped call is not resolved there, but the analysis that decides its delivery still reads
  it, since a skipped call's arguments run — and it now reads the source the patch spells,
  not the offered call's stale callee or desugaring.
- **An `if`/`unless` condition no longer has a binding hoisted out of a routed call's lazy
  or syntax position.** To deliver its `true`/`false` mutants, a condition that binds a
  variable is rewritten with the binding lifted ahead of the `if`, which is sound only for
  bindings the condition evaluates unconditionally. The lift read every call argument as
  such, routes included, so `if (s = true; pick(s = 0, on?); s and 0)` with `pick/2`
  routed `[:lazy_expression, :expression]` ran `s = 0` first and leaked it: the baseline
  raised where the original returned. A binding in any position but an `:expression` or
  `:interior` one now leaves the condition unhoisted — its decision mutants withheld, as
  for a binding under `&&`. The same holds for a binding in a branch of a qualified
  `Kernel.if`/`Kernel.unless` or the right operand of a qualified `Kernel.and`/`Kernel.or`,
  which the lift took for ordinary calls: `Kernel.if(false, do: y = send(…))` in a
  condition sent the message on the baseline.
- **An `if`/`unless` condition's binding is no longer hoisted where the move changes what
  the condition reads or runs.** The same rewrite moved `x = 1` in `if x == (x = 1)` ahead of
  the `if`, so the left operand read 1 where the original reads the incoming `x` — Elixir
  gives an expression's operands the bindings from before it. `(x = 1) == x`, `(x = 1) ==
  (y = x)` and `(x = 1) == (x = 2)` changed value the same way. And a binding in a call's
  arguments was moved ahead of the call's receiver or anonymous function, which the
  original runs first: `receiver().accept?(x = record())` ran `record()` before
  `receiver()`. A function imported as `and/2` was read as `Kernel`'s short circuit, so
  `(x = 1) and x` compared 1 with 1 where the original passes it the incoming `x`. And a
  directive inside a moved binding came to precede names the original resolved without it:
  under `alias List, as: Local`, `Local == (v = (alias Enum, as: Local; Enum))` compared
  `Enum` with `Enum`, and a receiver `Local.f(v = (alias New, as: Local; x))` called
  `New.f`. Such a condition now keeps its bindings in place, and its decision mutants
  are withheld. A binding read only after it — in an `and`'s right operand or a later
  statement of a block — still hoists.
- **A refutable `if`/`unless` condition keeps what its pins read.** A condition such as
  `if {:ok, v} = fetch()` is hoisted by moving the match ahead of the `if`, and the match
  was split in two — its right side bound first, then the pattern matched against that. A
  pin reads the value from before the right side ran, so `{^x, y} = {1, x = v}` compared
  the pin with the rebound `x`: the baseline raised `MatchError` where the original matched,
  and matched where it raised. The match now moves whole.
- **A pipe stage rebuilt into a callee that does not evaluate the piped value is no longer
  handed that value ahead of it.** A stage written as a pipe is delivered in a closure that
  binds the piped value once for every mutant of the stage; whether a mutant could ride it
  was decided by the *written* call's route, so `input() |> value()` rebuilt as
  `ignored(input())` — a macro that discards its argument, routed `:lazy_expression` — ran
  `input()` in the metamutant where its source patch never does: a false survivor. A mutant
  rides the closure only when its own route reads the piped position as a value; otherwise
  it takes the selector around the closure, evaluating its operand as its patch does.

## [0.4.0] - 2026-09-24

### Changed

- **A pipe stage is the call it is sugar for, everywhere Mutare reads code.**
  `left |> stage(args)` is resolved, routed, marked, offered to mutators and delivered as
  `stage(left, args)` — `Kernel.|>/2`'s own desugaring — whether or not the call has a
  route. No mutator is shown a call one argument short, so a custom `mutate/1` that matches
  `Enum.map(enum, fun)` matches the piped spelling too, and no family needs to know about
  pipes. Piped and direct spellings now yield the same mutants: a piped bare `a |> div(b)`
  is transposed like `div(a, b)`, a pipe of identical operands is no longer transposed, a
  piped `bnot` is stripped, the explicit `Kernel.++(a, b)` call form is transposed when
  written directly as well, a route's position 0 governs the piped operand in a guard as it
  does in a body, and a function tail written `… |> case do … end` gets the return-value
  mutants of its clauses, as the same `case` written directly always has, in place of
  `nil`/`:mutare` over the whole pipe. Reports keep the spelling the user wrote: a mutant
  that leaves the piped value alone is located at, and diffed as, the stage; one that
  moves or drops it is diffed over the whole pipe, and still located at the stage's line,
  so a `# mutare:ignore` over the stage and a `--line` naming it keep working in a
  multi-line chain. Two diffs read differently:
  - A removed stage reads `xs |> Enum.sort()` → `xs` (was `Enum.sort()` →
    `Elixir.Function.identity()`).
  - A transposed stage reads `foo |> Kernel.++(bar)` → `bar |> Kernel.++(foo)` (was
    `(&Kernel.++(bar, &1)).()`), and evaluates its operands in that order.

  A stage whose first position is a value — unrouted, or routed `:expression` or
  `:interior` — has its piped value evaluated once, ahead of the stage, as before; one
  routed `:lazy_expression` (below), or as syntax, never does. A pipe in code Mutare leaves
  as written — a `:raw` argument, the inside of a `:skip`ped call — is left exactly as
  written; through 0.3.1 a pinned operand there (`^x |> f()`) was rewritten, and a macro
  reading that syntax saw a different program at the baseline.

  **Breaking for mutator and extension authors.** The call handed to `route_arguments/1`,
  `host/2`, `mutate/2` and `variant/2` is the direct call: its identity, and its complete
  argument list with the piped operand at position 0. A classifier routes that operand by
  shape, `call.rebuild` can rewrite it, and it may be routed `:hosted` (previously a
  `ContractError`). A classifier's arguments are still the written syntax, since Mutare
  interprets only the regions the classifier's routes say are Elixir: a `|>` *inside* an
  argument is still a `|>` there, and an aliased call inside one still carries the alias.
  A classifier that matches argument shapes is unaffected; one that read a piped call one
  argument short must count the piped operand. After routing, a whole-call `mutate/2` or
  `host/2` sees the Elixir regions resolved and the `:raw`/`:hosted` regions as written;
  an island a host hands back through `Mutare.Analyze.expression_mutations/3` is resolved
  in the enclosing lexical environment the host's context carries. The operands of the
  node a mutator is offered are resolved code too: `Mutare.Calls.resolved_call/1` answers
  `Enum.count/1` for `xs |> Enum.count()` found as an operand, where it answered `nil` for
  the pipe. Removed, with no deprecation period:
  - The `mutate/2` context's `:pipe_mode`, and `Mutare.Mutator`'s `pipe_mode` type,
    `effective_arity/2` and `visible_index/2`. A clause matching `%{pipe_mode: mode}` no
    longer matches anything; read `length(args)` and index the arguments directly.
  - `Mutare.Test.node_mutations/2` replaces the three-argument form, which took a pipe
    mode. Test a pipe stage by writing the direct call.
  - `Mutare.CallRouting.Call`'s `pipe_left`, `pipe_mode` and `effective_arity`; its
    five-argument `new` becomes `new/4` (`node, module, name, rebuild`).
  - `Mutare.CallRouting.ArgumentRoutes`' `from_effective` and `from_visible`, replaced by
    `new/2` (one treatment per argument), and its `visible`/`piped` readers, replaced by
    `treatments/1`.
  - `c:Mutare.CallRouting.route_arguments/1` replaces `route_arguments/2`: its context
    argument carried only `:pipe_mode`.

- **The call-level `:skip` covers a value piped into the call.** A piped value is the
  call's first argument, so `a |> f(b)` under `:skip` is now the inert leaf `f(a, b)`
  always was; through 0.3.1 the piped value kept its mutants, in that spelling alone. A
  skipped stage in the middle of a chain therefore takes everything upstream of it along.
  To leave a call alone and still mutate what flows into it, route it by position, which
  reads both spellings alike: `{Mixpanel, :track, 3, [:expression, :raw, :raw]}`.

- **The concurrent mutant runs share the machine instead of each taking all of it.**
  Every worker is a whole `mix test` BEAM, and a BEAM starts a scheduler thread per core,
  so `--workers 4` used to ask a 16-core machine for 64 busy threads — slower runs, and
  slow-but-finite mutants pushed past their timeout. Each worker is now trimmed with `+S`
  to the new **`:schedulers`** option (`--schedulers N`), and the two divide the machine:
  give `--workers` and each gets your schedulers divided by it; give `--schedulers` and
  workers are your schedulers divided by it, capped at 4 as the default is (pass both to
  run more BEAMs); give neither and you get the old worker default (half your schedulers,
  capped at 4) with the schedulers split among them — 4 × 4 on 16 cores, 4 × 2 on 8.
  `schedulers: :all` (`--schedulers all`) restores untrimmed workers. What to expect: a
  trimmed run sees fewer `System.schedulers_online/0`, so ExUnit's default `max_cases`
  shrinks with it; the baseline and the coverage probe run under the same trim (the
  baseline validates the suite at that concurrency, and an async-heavy suite's baseline is
  slower for it; the probe records what a mutant run will execute, which a branch on the
  scheduler count can change), while the one compile keeps every core. If you were
  passing `ELIXIR_ERL_OPTIONS="+S …"` to get this effect, drop it — it also throttled
  Mutare's own scan and compile.
- **The derived per-mutant timeout is `baseline × :timeout_multiplier`**, no longer
  scaled by half the worker count: the baseline is now timed under the mutants' scheduler
  trim, so it already measures what a mutant run takes. The scaling remains only for a
  configuration that oversubscribes the CPU (`schedulers: :all`, or explicit counts whose
  product exceeds the machine).

- **Every function with two or more mutation sites keeps its uninstrumented source
  beside the instrumented code, whatever it calls.** A mutant elsewhere runs that copy at
  the original speed. 0.2.1 introduced the copies but admitted only code a classifier
  could vouch for, refusing a function that used a local or `use`-injected macro, a
  `defguard`, `super`, `quote`, a nested module, `__ENV__`/`__STACKTRACE__`, or a name it
  could not prove bound; those functions now get copies too, and a copy's recursion —
  effectful bodies included — stays inside the copy. A copy that fails to compile is
  attributed to its function by poison recovery and dropped in a rebuild, costing no
  mutant and no id; the live display reports it as `kept N functions fully instrumented`.
  A macro that counts or registers its own expansions, or code that reflects on its own
  function name, meets copies it was previously shielded from — the metamutant is
  invisible to callers, not to reflection, and the remedy is `skip_lifting` or
  `# mutare:ignore`, as before.

### Added

- **`:lazy_expression`, a position treatment for a callee that may not evaluate an
  argument eagerly.** Mutare treats every call as ordinary in every respect its route does
  not address, including when its arguments run: to deliver a whole-call mutant on a pipe
  stage it evaluates the piped value once, ahead of the stage. A macro that evaluates
  that operand late, conditionally, or never (`value |> lazy(enabled?)`) routes the
  position `:lazy_expression`. The argument is mutated exactly like an `:expression`, and
  is handed to the callee unevaluated in every branch. Accepted in `call_routes:` and
  from `call_routes/0` alike.

- **Whole-suite runs are announced, in every mode but `--quiet`.** A mutant whose line
  the probe saw only from a process no test owns (a spawned process, a `setup`'s
  `on_exit`) runs the whole suite, and so does every covered mutant when the probe itself
  fails or overruns its cap. Both used to be silent — the first even under `--verbose` —
  and a run that stalls on one such mutant read as a hang. The live display now leaves a
  line after the probe (`↺ 14 of 140 covered mutants run the whole suite …`, or
  `⚠ coverage probe exited 1 …` naming the cause), marks each such mutant on its
  in-flight line (`· whole suite`) and, under `--verbose`, on its own line
  (`(whole suite)`); the verbose breakdown counts the shapes apart (`120 narrowed to
  tests · 6 per-file · 14 whole-suite`). `Mutare.Result` records what ran as `selection`
  (`:suite`/`:app`/`:files`/`:tests`), and the JSON report carries it as
  `testSelection`. For hook authors: `{:coverage_done, summary}` now carries
  `tests`/`files`/`suite` counts (not `covered`), the run-all `degrade` reason, `mode`,
  `app_scoped?` and `broad_ids`; `Mutare.Runner.CoverageProbe.run/4` returns
  `{:run_all, degrade}` in place of `:run_all`.

- **A test module using `Mutare.Test`'s live-mutant helpers may be `async: true`.** The
  helpers select on a `:persistent_term` key private to one execution of the ExUnit test
  module — two `:parameterize` instances are apart too — taken before a metamutant is
  transformed or a mutant selected (`Mutare.Test.isolate_selector/0`), so two modules
  selecting at once no longer run each other's mutant as a baseline. A test that
  transforms through `Mutare.Transform` itself calls `isolate_selector/0` first. While
  ExUnit is running, a process no test runs above must be given the key
  (`isolate_selector/1`), or the helper raises rather than share the VM-wide key; outside
  ExUnit the VM-wide key stays in force, as before.

### Fixed

- **A binding made inside a mutated expression reaches the code after it.** An in-place
  selector is a `case`, whose branches trap what they bind, and through 0.3.1 the
  bindings a mutated call's arguments made stayed trapped: `result = div(y = 10, 2);
  {result, y}` under the arithmetic family failed the metamutant compile at the read of
  `y`, on a line no mutant owns, so poison recovery could not attribute it and the run
  aborted (`{:error, :compile_failed, …}`). A `|>` closure trapped the same way
  (`10 |> div(y = 2)`). Such bindings are now returned through a tuple and rebound
  outside the selector, whether they are made by an argument, a callee, a live
  `unquote`, a `quote`'s options, a keyword value under a keyed route, or an interpolated
  keyword key. What a selector exports is decided from the scope, not from the branches:
  a name bound on entry is exported by every branch — one that does not rebind it names
  the incoming value, as the source does — so a mutant dropping a rebinding
  (`p = :before; Enum.count(xs, p = f)` → `Enum.count(xs)`) leaves `p` as the source
  leaves it; a name bound fresh is exported when every live branch binds it, a mutant
  that drops a fresh binding something reads later — a source patch that could not
  compile — is withheld, and one that drops a fresh binding nothing reads is delivered
  with the binding unexported. A name an earlier sibling of the same expression writes —
  the callee or another argument of a call, another element of a tuple or list, the
  other operand — is not exported as incoming either: Elixir lets sibling writes out only
  after the whole expression, the last one winning. The readers respect a routed
  position's declaration: a `:binding_pattern` binds what it names, a `:lazy_expression`
  vouches for nothing, and a configured `:skip` withholds mutation without changing what
  the arguments of the skipped call mean.
- **A withheld candidate no longer shapes the program.** Delivery was planned from every
  candidate before ignore directives, poison `skip_ids` and `emit_ids` withheld some, so
  an ignored or poisoned binding-dropping mutant still trapped a live mutant's binding.
  Delivery is now planned from the candidates that get a branch.
- **Two pipe stages the shared closure would have misordered get their own delivery.**
  The closure a written pipe's stages share is created before its piped operand runs and
  evaluates that operand ahead of the stage. A stage reading, or rebinding, a name the
  operand rebinds (`m = 10; (m = 1) |> div(m)`) saw the value captured at creation, and
  the metamutant failed to compile; a replacement that keeps the operand but calls
  through a receiver expression of its own (`receiver().count(xs)` for `xs |> Enum.count()`,
  from a custom mutator) ran that receiver after the operand, where the source runs it
  before. Both are delivered branch-locally now.
- **A name displaced out of `Kernel` is treated as what it resolves to.** In a module
  that writes `import Kernel, except: […]` beside its own definition — or whose `use`
  does — Mutare still read the name as `Kernel`'s:
  - A displaced `|>` was the pipe. A mutated stage was lifted into a closure that applied
    the custom operator twice, which could change the *unmutated* program (an
    `{:ok, value}`-binding pipe skipped the stage), and the stage was resolved and offered
    to mutators at the piped arity. A displaced `|>` is now an ordinary call to that
    operator: both operands are values, and a `call_routes:` entry on the operator —
    the name-only `{:*, :|>, 2, …}` included, which was ignored on it — takes any
    positional treatments. A pipe-shaped *macro*, which reads its right side as syntax,
    wants `{MyPipe, :|>, 2, [:expression, :interior]}` — the stage's own node withheld,
    its arguments mutated.
  - A displaced `if`/`unless` got the conditional family's mutants inside its arguments,
    and a local `if(value, opts)` gained spurious `true`/`false` mutants; with a
    `:pattern` route, or a `:raw` `do:` body, the metamutant failed to compile.
  - A displaced `defmodule`/`def`/`defp`, operator, `and`/`or`/`in`, `abs`/`div`/`min`
    or sigil got `Kernel`'s instrumentation, lifting, rename or literal mutants: the
    metamutant failed to compile, or a custom `+` was mutated to `-`. A displaced
    `defimpl` got no mutants at all, and `argument_marks:` on a displaced `defmodule`
    were ignored; both hold now.
- **A `super` written as a bare pipe stage compiles.** `n |> super` in an overriding
  function whose clause is lifted failed the metamutant compile (`super must be called
  with the same number of arguments`).
- **A call taking options led by `do:` renders again.** The metamutant is rendered by the
  stdlib formatter, which spells any call whose final keyword list starts with `do:` as a
  do-block; with an ordinary key beside it (`value(do: n, other: 0)`, a function taking
  options) that key was stranded inside the block, and the metamutant did not compile.
  Such a list is now rendered bracketed; a list of block keys alone is the do-block it
  always was.
- **A call nested under the same function keeps its mutants.** Removing the outer call of
  `String.upcase(String.upcase(s))` leaves the program that replacing the inner call with
  `s` would, and overlap resolution took that for a rewrite that made the inner call's
  mutants redundant: its own removal, and its `upcase` → `downcase` rename, which
  duplicates nothing. Only a literal or a module alias is now treated as covered by a
  call rewrite. The piped spelling was never affected.
- **A mutant covered from a deep `setup_all` is narrowed to that module's file.** The
  coverage probe attributes a hit to its test by the `__ex_unit__/2` frame on the stack,
  and the VM reports only the innermost 20 frames; a `setup_all` running deep code (a
  recursive walker over fixtures) had the frame cut off, so every id it covered ran the
  whole suite, silently. Dogfooding found one file whose run took hours for it. When the
  reported frames name no owner and fill the cap, the probe now reads the process's full
  backtrace instead.
- **A survivor's diff and JSON/SARIF range cover exactly the node's text.** A site's
  range was read from Sourceror, which extends some parenthesized nodes over their
  parentheses and not others, so `(a + b) * c` with `a + b` → `a - b` was reported as
  `a - b * c`, a different program from the mutant that ran, and a mutant inside
  `&(&1 > 2)` as the unparseable `&&1 >= 2`; a node ending in a parenthesized operand
  (`0 == (if … end)`) was ranged to inside the `)`, one beginning with a parenthesized
  callee (`(fn x -> … end).(1) |> f()`, `(a).b`) from inside the `(`, so a
  whole-expression replacement read `(nil`; and a `<<…>>` ending a clause body was ranged
  one column too far, over the line break. Each range now stops at the node's own text.
- **A survivor's replacement is parenthesized where its position needs it.** A site
  renders its replacement alone, and patched into the source that text could be a
  different program from the mutant that ran: `!(a == 0) |> f()` with the negation
  removed was reported as `a == 0 |> f()` (that is, `a == (0 |> f())`), the `0.75` of
  `-0.75` → `-0.25` as the unparseable `--0.25`, `identity(!(t = b; b))` with the
  negation removed as the unparseable two-line `identity(t = b\n  b)`, and
  `case 0 + (if … end) do` with `+` → `-` as `case 0 - if … end do`. `mutated_code` now
  carries parentheses in exactly those places — `(a == 0)`, `(-0.25)`, `(t = b; b)` —
  and nowhere else: a statement, a call argument and `x == -1` read as before.

## [0.3.1] - 2026-09-19

### Fixed

- Whole-call mutants on a pipe stage preserve a syntax-valued left operand. Routed
  declarations, patterns, keyword fragments and interpolations reach the macro directly,
  instead of being evaluated through a closure. This lets adapters mutate stages such as
  `(p in Post) |> from(order_by: …)` without poisoning the single build. Mutations inside
  the left operand remain reachable without duplicating their selectors.
- A generated interpolation on a pipe's left keeps its precedence when rendered, including
  when only the left operand carries mutations.

## [0.3.0] - 2026-09-19

### Added

- **`--verify-invariants` (`verify_invariants:`) checks each transformed file
  before the run relies on it.** Mutare reads the metamutant back and emits the
  file a second time. It aborts with `Mutare.InvariantError` when a
  recorded mutant has no branch that runs while it alone is active, when a
  mutant has no coverage record, when generated code names an id that no mutant
  records, when a mutant renders identically to its original code, or when the
  second pass differs. These problems would otherwise distort the report
  silently. They come from custom mutators, hosts, and extensions (for example,
  a host splice that overwrites selectors core has already placed). The checks
  add roughly a sixth to scan time and are off by default.
- `Mutare.Manifest` lists every generated mention of a mutant id (`:mentions`).
- **A routed call written as a pipe stage is shown the pipe's left side.**
  `Mutare.CallRouting.Call` gains `pipe_left` — `:unpiped`, or `{:piped, left}`
  with the left side as written. The piped position is the call's effective
  first argument, and adapters used to route it without seeing it; a
  `route_arguments/2` classifier can now route it by shape (`Post |> from(…)`
  held back from the `alias` family, `build(x) |> from(…)` left mutable), and a
  host or mutator can read a declaration written there. It is the same value
  in `route_arguments/2`, in `host/2`, and from
  `Mutare.Calls.resolved_routed_call/1`. It is read-only, so the piped position
  still cannot be routed `:hosted`.
- `Mutare.CallRouting.Call`'s `new/5` builds a call value from its independent
  facts and derives `arguments`, `pipe_mode`, and `effective_arity`.

### Changed

- **Breaking: a hand-built `%Mutare.CallRouting.Call{}` must name `pipe_left`.** The key
  is enforced, so a test that builds the struct literally stops compiling; build
  it with `Call.new/5` instead. Matching on the struct is unaffected.
- **`Mutare.Test`'s source helpers run the invariant checks by default.**
  `diffs/3`, `diffs_for/4`, `metamutant_source/3`,
  `assert_metamutant_compiles/3`, and `compile_metamutant/3` raise
  `Mutare.InvariantError` for a mutator that breaks the metamutant; pass
  `verify_invariants: false` to opt out.
- **Hosts that target the same fragment share one selector.** Inside a function
  body, a later `Mutare.Mutator.MacroHost`'s mutants join the earlier host's
  selector instead of nesting a second selector around it, and one coverage
  record names every id. Each mutant keeps its own host's `wrap`, the first
  host's wrapped original stays the fallback, and every host's `splice` still
  runs in order — a later one now receives the combined selector. Where no
  active-id binding is in scope (a default argument, a function of a module
  defined at runtime) the selectors nest as before.
- **A lifted function's guard mutants share one clause.** Where a clause's
  mutants change only its guard, they become `when` alternatives of a single
  generated clause instead of each copying the clause body. On fixtures of
  large-bodied clauses with several guard mutants this cut the generated source
  by up to 4× and the compile's CPU time by up to half. Mutants and their results
  are unchanged.

### Fixed

- **A `with`/`for`/`try` clause with alternative guards no longer crashes the
  metamutant compile.** Mutating a guard such as `x when x > 10 when x < 0`
  produced a nested `when` that the compiler's type checker rejected with no
  file or line, so poison recovery could not drop the mutant and the whole run
  aborted.

## [0.2.1] - 2026-09-17

### Fixed

- **Mutant locations are correct again under Sourceror 1.12.3.** Sourceror used to
  size a bare `true`/`false`/`nil` one column too wide, and Mutare subtracted that
  phantom column to compensate. Sourceror 1.12.3 fixed the over-count upstream, so
  the subtraction began cutting a real character instead: a survivor whose range
  ends at one of those three rendered its diff a character short (`trim: tru`,
  closing paren left behind), and the JSON/SARIF reporters emitted the short
  `endColumn`. The compensation is gone, and `sourceror` is now floored at
  `~> 1.12.3` so there is one upstream behaviour rather than two. Mutation
  behaviour was never affected — a metamutant is built from the AST, never the
  range — and reports on Sourceror 1.12.2 and earlier were correct as they stood.

### Changed

- **Mutant runs execute far more of the target at its original speed.** A function
  holding two or more mutation sites now keeps its own source beside the instrumented
  code, and a mutant elsewhere runs that source. This previously reached only lifted
  functions of eight or more variants written in a narrow subset of Elixir; it now covers
  functions that stay in place and ordinary code — local bindings, sibling calls, closures,
  comprehensions, bitstrings and interpolation, structs, `raise`, `Logger` — about 89–97%
  of generated mutants in the projects measured, up from under 10%. Benchmark kernels that
  previously missed it run at 0.11–0.76× their former time while another mutant is active.
  The one metamutant compile costs about 8% more CPU and 17% more BEAM size.
- **Cheaper entry into every instrumented function.** The active file is stored and
  compared as an atom instead of a path string, and the id projection tells the compiler
  it holds an integer. `Mutare.Selector.put/1` and `active/0` are unchanged; manual
  selection in a generated sandbox still uses `MUTARE_MUTANT_NAMESPACE` and
  `MUTARE_ACTIVE_MUTANT`.

## [0.2.0] - 2026-09-14

### Changed

- **Breaking: score API moved from `Mutare.Report` to `Mutare.Score`:** `score/1`,
  `percent/1`, `passes_gate?/2`, `gate_failures/2`, `harness_error_rate/1`, and
  `harness_errors_exceed?/2`.
- **Breaking: `Mutare.Sandbox.prepare/3` now returns `{sandbox, materialized}`.**
  Seed-reuse outcomes and declined inference overrides are returned as data;
  the runner delivers their progress events.
- **Breaking: live-report text helpers moved to `Mutare.Report.Live.Lines`.**
  Callers of the rendering and time-formatting functions previously on
  `Mutare.Report.Live` should use the new module.
- **Breaking for manual sandbox selection: runtime mutant IDs are now local
  to each file.** Manual selection in a generated sandbox needs both
  `MUTARE_MUTANT_NAMESPACE` (the root-relative file) and `MUTARE_ACTIVE_MUTANT`
  (its local ID). Changing another file's candidate count no longer changes an
  otherwise unchanged metamutant, allowing retained builds to survive unrelated
  changes. Reports still use globally unique IDs; standalone transforms retain
  integer-only selection.

- **Focused runs and ignore directives produce smaller builds.** `--line`,
  `--since`, and `--max-mutants` now limit generated branches as well as execution,
  and ignore directives suppress branches before compilation. IDs, ignore
  diagnostics, and mutant-cap accounting are preserved. Files with no emitted
  mutants keep their original bytes, allowing their compiled modules to be reused.
- **Smaller metamutants and less processing overhead.** Clause mutations share
  code in eligible `case`, anonymous-function, `receive`, and `try/rescue`
  constructs, and exclusion guards compress consecutive IDs. Scanning and poison
  recovery avoid redundant parsing; coverage recording caches hits per file and
  writes a more compact dump.
- **Custom string-pattern mutations follow the built-in redundancy rule.** When
  one mutator offers both empty and non-empty string replacements for an exact
  pattern, Mutare drops the empty replacement.

### Added

- **Guard mutations in more clause positions:** `with` and `for` generators,
  `with` and `try` `else` clauses, `try` `catch` clauses, and `for … reduce:`
  bodies. These are supported inside functions where the runtime selector is
  bound; module-level and default-argument positions remain excluded.

### Fixed

- **Mutations activate before project evaluation, runtime configuration, and
  application startup.** Timeouts and owner-death watchers also start before
  target project code, containing mutations that hang during startup. Closures
  and workers created before test helpers load retain the correct selection and
  can record coverage when they run after recording begins; execution confined
  to startup is still not recorded as coverage.
- **Mutations that prevent startup count as kills.** Failures during project
  evaluation, runtime configuration, or `Application.start/2` use the startup
  retry budget before being scored as killed. Errors, exits, and throws retain
  the evidence needed for this classification even when deep stacktraces lose
  the project or configuration frames. Infrastructure failures remain harness
  errors.
- **An empty coverage result no longer manufactures survivors.** A successful
  probe that records no hits marks the selected mutants `:no_coverage`, including
  runs focused entirely on untested code. Missing or malformed capture data
  still falls back to running the suite.
- **Signature inference stays disabled in sandbox Mix projects on Elixir 1.20.**
  The override now reaches effective compiler options, including umbrella
  children and custom configuration paths, and overrides an explicit
  `infer_signatures: true` to prevent pathological metamutant compile times.
  Other compiler options are preserved. If a project cannot be safely rewritten,
  `--verbose` reports the file and reason, and its seeded compiler cache is left
  consistent with the options it actually uses.
- **Generated operators respect Mutare's semantics under restricted or replaced
  `Kernel` imports.** Selectors, guards, and coverage code no longer resolve
  operators through the target's imports. Coverage short-circuits also work on
  Elixir 1.21 development builds, where `:erlang.andalso` is guard-only.
- **Protocol implementations receive lifted mutations.** Functions in
  module-level `defimpl` blocks now receive guard, head-pattern, and clause
  mutations, with `:skip_lifting` resolving to the implementation module.
- **Immediately invoked anonymous functions are mutated.** Mutare now analyzes
  the callee in `callee.(args)`, including the guards, patterns, and bodies of
  `(fn … end).(args)`.
- **Binding conditions preserve custom and return-value mutations.** Custom
  `condition_replacements` callbacks now receive `if`/`unless` conditions whose
  bindings must escape into the body, even with `IfCondition` disabled. Rewriting
  those conditions also preserves per-branch return mutations and the exclusion
  of unit-returning tails.
- **Bitstring generators no longer produce invalid value mutations.** The
  generator wrapper in `for <<… <- binary>>` is treated as syntax, avoiding
  spurious compile-poison recovery.
- **Macro poison recovery associates each expansion with its own file.** Nested
  expansion stacks no longer cross-match macro names and unrelated call sites;
  findings without a corresponding mutant are discarded instead of crashing
  recovery.
- **Configuration rejects inconsistent extension and routing declarations.**
  Mutator modules cannot be registered as non-mutating extensions merely by
  omitting `@behaviour`; declarative routes reject the internal `{:hosted, hosts}`
  form; and `:partition_env` cannot overwrite `ERL_COMPILER_OPTIONS` or other
  environment variables managed by Mutare.
- **The sandbox ownership-marker writer no longer follows symlinks.**
- **Self-hosted fixture coverage no longer overwrites the outer probe's state or
  dump.**

### Security

- Updated locked Igniter and Mint dependencies to 0.8.4 and 1.10.0 respectively
  to address advisories reported by `mix hex.audit`.

## [0.1.2] - 2026-09-07

### Fixed

- **The kept sandbox preserves empty directories.** The incremental
  materialisation that the default kept sandbox uses mirrored files and
  symlinks only, so a directory with nothing in it never reached the sandbox —
  and a shallow git checkout under `deps/` keeps `.git/refs/heads` and
  `.git/refs/tags` empty. git then no longer recognised the checkout and Mix
  reported every git dependency as a lock mismatch before the metamutant could
  compile; a freshly generated Phoenix 1.8 app (`heroicons`, `daisyui`) could
  not run Mutare at all.
- **Rendering no longer consults the target project's `.formatter.exs`.**
  Sourceror reads `locals_without_parens` from it through `Mix.Tasks.Format` on
  every render — evaluating its `import_deps` and plugins inside Mutare's own
  process — and Mix could refuse the lookup mid-scan ("Unknown dependency
  `:ecto_sql` given to `:import_deps`"). Every render now pins the option
  (`Mutare.AST.render_opts/1`); a parsed call keeps the spelling its metadata
  records, and a node built without metadata renders with parentheses.
- **`mix igniter.install mutare` fetches the companion packages it adds.** The
  companions are chosen from the project's own deps at run time, and Igniter
  writes a dep added that way to `mix.exs` without fetching it — so the
  generated `.mutare.exs` named modules of packages that were never fetched or
  locked. The installer now applies the `mix.exs` change and runs `deps.get`
  before writing `.mutare.exs`.

## [0.1.1] - 2026-09-07

### Fixed

- **Unit-return classification exempts behaviour callbacks.** A function that is a
  callback of one of its module's declared behaviours (direct `@behaviour` or
  `use`-injected, read through the behaviour's `behaviour_info/1` when it is
  loadable), or whose first clause carries an `@impl` other than `@impl false`, is
  never classified unit-returning, however its body reads. Its caller is the
  behaviour's runtime, which the source never shows and which may treat a lone
  `:ok` as one contract outcome among several — `Oban.Worker.perform/1`'s `:ok`
  is one of six. 0.1.0 silenced the `:ok` return mutants of every such callback,
  including `mutare_oban`'s worker-return family.

## [0.1.0] - 2026-09-07

Initial release.

### Added

- **Compile-once metamutant.** Source under `lib/` is rewritten into a single
  program that embeds every mutant behind a `:persistent_term` runtime switch,
  compiled once; the suite then runs once per mutant by flipping
  `MUTARE_ACTIVE_MUTANT` — no per-mutant recompilation.
- **A broad built-in mutator set** (all on by default): arithmetic/operator and
  operand swaps, relational and logical swaps, strict-equality relaxation,
  literals of every kind (integer/float/string/charlist/atom/sigil/regex/
  bitstring/date-time), collection/string/map/keyword call rewrites, pattern and
  clause restructurings, guard/default/call drops, and more. See `Mutare.Mutators`.
- **Unit-return classification** — a function (or anonymous function) whose every
  return path is literally `:ok` or `nil` returns no data, so its tails draw no
  return-value constant and no `:ok → :error` swap. Syntactic, and one-sided: it
  can miss a unit function, never silence a data-returning one.
- **Coverage-guided test selection** — coverage is self-recorded by the metamutant
  at runtime and keyed by mutant id; each mutant runs only the test cases that
  cover it (`--per-file` widens that to the covering test *files*, for stateful
  `async: false` suites; `--full` runs the whole suite every time). Uncovered
  mutants are skipped and excluded from the score.
- **Parallel workers with per-mutant timeouts** — mutants run `:workers` at a
  time, each capped by a wall-clock deadline; a mutation that hangs halts itself
  and counts as a kill (no process-tree killing).
- **Compile-poison recovery** — a mutant that won't compile is identified from the
  compile error, dropped (reported as *poisoned*, excluded from the score), and
  the build retried, for a bounded number of rounds; only a compile error that
  can't be attributed to any mutant (or that outlasts the bound) aborts the run,
  with a copy-pasteable `:skip` snippet.
- **`# mutare:ignore` directive** — suppress a known-equivalent mutant per line,
  per span (`-start`/`-end`), or per file (`-file`), with an optional free-text
  reason and an optional `[family]` / `[family:label]` filter; ineffective
  directives are surfaced (`--strict-ignores` escalates).
- **Reporters** — human (default, survivor diffs + score), plus machine-readable
  `json` (Stryker / mutation-testing-elements schema), `html` (interactive
  viewer), and `sarif` (GitHub code scanning) via `--report FORMAT[:PATH]`
  (repeatable) or `:reporters`.
- **Live progress** on stderr; the detailed report and score are printed to stdout.
- **CI integration** — `--since <ref>` to scope to the lines changed against a
  git ref, `--min-score` to gate, `--line` to target lines, and a kept sandbox
  (the default) so the
  compiled build carries across runs; `--sandbox <path>` pins it at a CI cache,
  `--no-keep-sandbox` opts back into a throwaway copy.
- **Umbrella-aware** — target one app, several, or the whole workspace.
- **Extension surface** — `Mutare.Mutator` (custom mutators), independent
  `Mutare.CallRouting` and `Mutare.UseExpansion` capabilities, `:extensions` for
  non-mutating integrations, declarative `:call_routes` configuration
  (user-tier treatments only; the adapter-grade treatments must come from a
  module implementing `Mutare.CallRouting`), the `Mutare.AST` node
  constructors that discharge Sourceror's emission invariants for plugins, and
  the `Mutare.Calls` call-resolution readers (`resolved_call_to/3`,
  `module_key/1`) so plugins match calls without building core's key
  representation, and a declarative environment guard (`required_modules/0`,
  on mutators and extensions): the modules a DSL plugin routes are checked
  loadable once at startup, aborting with `Mutare.EnvironmentError` instead of
  silently registering routes against nothing on an external-source run.
- **`mix igniter.install mutare`** installer that detects frameworks and wires up
  the matching companion packages and `.mutare.exs`.
- **Call routes** (`call_routes:` / `--skip-call Module.fun/arity`) — leave a
  call alone: `:skip` makes a whole call an inert leaf (functions, macros, and
  the construct special forms alike — `Kernel.if/2` or `case` included; a piped receiver and
  the enclosing function's return-value mutants are unaffected), `:raw` leaves
  an argument as written, `:interior` mutates an argument's contents but never
  its own node, and a keyed refinement (`[:expression, timeout: :raw]`) reaches
  one option of a literal keyword argument. The forms Mutare analyzes
  structurally (`if`, `case`, the boolean operators, …) take `:skip` only, and
  definitions (`def`, `defmodule`, …) and literal syntax (`{}`, `%{}`, `=`, …)
  take no route. Routes match qualified,
  aliased, imported, and piped forms, and an entry that matches no call in a
  full scan is warned about.
- **Argument marks** (`argument_marks:`) — extend the built-in timeout table (or
  any label a mutator declares) to your own functions, with the mutators'
  value-aware reaction: `{MyApp.Http, :get, 2, [{:keyword, :recv_timeout}], :timeout}`.

[Unreleased]: https://github.com/foxbenjaminfox/mutare/compare/v0.6.4...HEAD
[0.6.4]: https://github.com/foxbenjaminfox/mutare/compare/v0.6.3...v0.6.4
[0.6.3]: https://github.com/foxbenjaminfox/mutare/compare/v0.6.2...v0.6.3
[0.6.2]: https://github.com/foxbenjaminfox/mutare/compare/v0.6.1...v0.6.2
[0.6.1]: https://github.com/foxbenjaminfox/mutare/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/foxbenjaminfox/mutare/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/foxbenjaminfox/mutare/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/foxbenjaminfox/mutare/compare/v0.4.3...v0.5.0
[0.4.3]: https://github.com/foxbenjaminfox/mutare/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/foxbenjaminfox/mutare/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/foxbenjaminfox/mutare/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/foxbenjaminfox/mutare/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/foxbenjaminfox/mutare/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/foxbenjaminfox/mutare/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/foxbenjaminfox/mutare/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/foxbenjaminfox/mutare/compare/v0.1.2...v0.2.0
[0.1.2]: https://github.com/foxbenjaminfox/mutare/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/foxbenjaminfox/mutare/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/foxbenjaminfox/mutare/releases/tag/v0.1.0
