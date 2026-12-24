defmodule Mix.Tasks.Mutare do
  @shortdoc "Run mutation testing: compile once, run the suite per mutant"
  @moduledoc """
  Mutation-test the current project.

  Mutare builds a single *metamutant*, embedding the selected mutants behind a runtime switch, compiles it once, runs your test suite once as baseline with no mutants active, then for each mutant runs the part of the suite that potentially covers the mutant, reporting back with the mutants your tests failed to catch.

  ## Getting started

  Run it with no arguments to mutate everything under `lib/`. On a large project, start with a single module. It often is convenient to mutation test one module at a time, or otherwise slice-by-slice.

      mix mutare                                 # mutate everything under lib/
      mix mutare --only lib/billing/invoice.ex   # ...or just one file (a good first run)
      mix mutare --max-mutants 50                # ...or just the first 50 mutants (to see mutare in action)

  The workflow is a loop: run it, look at each mutation your tests failed to catch—each survivor—then either add a test that would catch it or mark it with a `# mutare:ignore` comment if it is not worth testing, and run again.

  ## Reading the results

  Every mutant finishes in one of these states. The headline mutation score is the percentage of *testable* mutants your suite killed:

      score = killed / (total − no_coverage − ignored − poisoned − harness_error)

    * `killed`      — a test failed on the mutant. Your suite caught the change.
    * `survived`    — every test still passed: no test distinguishes the mutated code from the original. Each survivor is reported as a one-line diff so you can see exactly what slipped through.
    * `timeout`     — the mutant ran past the per-mutant time cap (e.g. it created an infinite loop). Counts as killed. (So does a mutant that exhausts the atom table and crashes the VM.)
    * `no_coverage` — no test runs that line at all, so nothing could catch it. The report lists these lines per file, collapsing consecutive lines into ranges. Excluded from the score; fix it by covering the line.
    * `ignored`     — suppressed by a `# mutare:ignore` comment (below). Excluded.
    * `poisoned`    — the mutated code would not compile, so it was dropped. Excluded. (Rare — the built-in mutators are compile-safe.)
    * `harness_error` — the mutant's test run never reached a pass/fail verdict (an infrastructure hiccup, not a real result). Excluded.

  A run exits 0 even when mutants survive — survivors are findings to act on, not a build failure. See "Continuous integration" below to make a low score or a stale ignore exit non-zero.

  ## Troubleshooting baseline-only failures

  Mutare's baseline run executes the rewritten metamutant with no mutant active. For ordinary calls it should behave like your original code, but one implementation detail is observable: structural mutations that cannot be selected in-place — guards, head patterns, and clause-shape changes — are delivered by lifting the original function body into a generated dispatcher and leaving a wrapper at the source function name. If that code raises, exact exception metadata or stacktrace frames may name an internal function such as `__mutare_name_arity_g1` instead of the original function.

  A test that asserts `FunctionClauseError.function`, `FunctionClauseError.arity`, or exact stacktrace frame names can therefore pass under plain `mix test` and fail only inside Mutare's baseline. Prefer asserting the observable error and module/behavior, not the rewritten internal function identity.

  If you need a compatibility escape hatch while changing those tests, configure `skip_lifting: [{MyApp.Mod, :fun, arity}]` or pass `--skip-lifting MyApp.Mod.fun/arity`. That keeps the matching function in-place, which also means Mutare will not generate guard, head-pattern, or clause-drop mutants for that function.

  ## Suppressing a mutant

  Some survivors are *equivalent* mutants — the mutation cannot change observable behaviour, so no test could ever kill it — or are simply not worth a test. Silence one with a `# mutare:ignore` comment at the end of the line (or on the line just above it):

      def to_float(n), do: n * 1.0   # mutare:ignore  multiplying by 1.0 is identity

  After the keyword come two optional, ordered parts — a `[family]` filter and a free-text reason:

      # mutare:ignore                            suppress every mutant on the line
      # mutare:ignore the reason text            suppress all; record the reason
      # mutare:ignore[arithmetic, relational]    suppress only those families
      # mutare:ignore[relational:>]              suppress one kind: the `i > j` swap
      # mutare:ignore[integer] off-by-one is ok  a filter and a reason together

  The names inside `[...]` are mutator families (see below). A family may be qualified with `:label` to suppress only one *kind* of its mutants — `relational` declares `> >= < <= == != === !==`, `return_value` declares `empty`/`sentinel`, `integer` declares `zero`/`succ`/`pred`, `boolean` declares `negate`. Run `--list-mutators` to see every built-in family's labels. Filtering fails safe: an unknown family, an empty `[]`, or a malformed `[…` (no closing bracket) matches nothing, so the mutant is run rather than hidden — but a qualified label a known built-in (or active custom) doesn't declare is a hard error (with a "did you mean"), so a typo can't silently fail to match. An ignore that suppresses no mutant (a typo'd family, a line that has no mutant) is reported as a warning — and with `--strict-ignores`, exits the run 1.

  For a span that isn't worth annotating line by line — a literal lookup table, a generated module — two scoped verbs take the same filter and reason:

      # mutare:ignore-start spot-checked; the round-trip test covers the table
      def encode(?A), do: ?B
      def encode(?B), do: ?C
      # mutare:ignore-end

      # mutare:ignore-file generated by `mix gen.tables` — do not hand-edit

  A region suppresses everything from its `-start` through its `-end` (both delimiter lines inclusive); `# mutare:ignore-file`, anywhere in a file, suppresses the whole file. A broken pairing — an `-end` with no `-start`, nested `-start`s, a region never closed — is a hard error, and a scoped directive that suppresses nothing is warned exactly like a line one. Grammar details are in the `Mutare.Ignore` docs; audit what's suppressed with `--list-ignores`.

  A directive is per line or per span. To leave a *call* alone everywhere it appears — an analytics emitter, a metrics call — route it instead: `--skip-call Mixpanel.track/3`, or a `call_routes:` entry in `.mutare.exs` (which can also leave single arguments as written, or keep a DSL macro's body out of the mutation set). See the configuration file section below and the README's "Routing calls".

  ## Mutator families

  All families run by default. Run `mix mutare --list-mutators` to print the catalog. Select a subset with `--mutators a,b,c` (or the `:mutators` key in `.mutare.exs`); list `builtins` to keep the whole default set and add to it — `--mutators builtins,relational` is every built-in, while `--mutators relational` is *only* the relational family. The family atoms, by kind:

    * Operators — `arithmetic`, `operand_swap`, `bitwise`, `relational`, `strict_equality`, `logical`, `list`, `conditional`
    * Literals — `integer`, `boolean`, `string`, `float`, `atom`, `convention`, `charlist`, `word_list`, `string_sigil`, `map`, `tuple`, `bitstring`, `bitstring_spec`, `regex`, `datetime`, `strftime`, `alias`
    * Calls (rewrite or drop a stdlib/remote call) — `collection`, `collection_arity`, `string_call`, `string_byte`, `map_keyword`, `keyword_delete`, `map_set`, `period_boundary`, `call_removal`, `default_drop`, `mode_swap`, `numeric`, `math`, `integer_call`
    * Structural — `return_value`, `if_condition`, `pattern_swap`, `pattern_wildcard`, `rescue_type`, `guard_drop`
    * Behaviour-aware — `genserver` (swaps an OTP callback's return tuple; fires only inside a `@behaviour GenServer` module)

  Each family's module docs list its exact swap table — print one with `mix mutare --explain relational`. You can also list your own module implementing `Mutare.Mutator` under `:mutators` to add a custom mutator.

  While developing a custom mutator (or a host or extension), add `--verify-invariants`. Every transformed file is then read back, and emitted a second time to check the transform is deterministic. The run aborts on a mutant the metamutant cannot select, one no coverage record lists, one that renders identically to its original, or a file whose second pass differs — each of which would otherwise distort the report without any error. The checks add roughly a sixth to the scan (they skip the render, which is most of it), and nothing to the rest of the run, so they are cheap to leave on while developing:

      mix mutare --check --verify-invariants

  ## Inspecting without running

  These flags inspect the project without running the suite — for discovery,
  scripting, and debugging configuration. Only `--check` prepares and compiles a
  sandbox:

      mix mutare --version                # the installed mutare version
      mix mutare --list-mutators          # the built-in mutator catalog (see above)
      mix mutare --explain relational     # one family's full documentation
      mix mutare --list-macros            # macros whose arguments are routed
                                          #   specially (built-ins + your config)
      mix mutare --list-ignores           # every `# mutare:ignore` in scope, each
                                          #   flagged active or ineffective
      mix mutare --show-config            # the effective options after merging
                                          #   .mutare.exs, CLI flags, and defaults
      mix mutare --dry-run                # list the mutants that *would* run, by
                                          #   file — no compile, no tests. Honours
                                          #   --only/--since/--mutators/--line/etc.
      mix mutare --check                  # compile the metamutant (with poison
                                          #   recovery) but run no tests — a fast
                                          #   preflight for "will my DSLs build?".
                                          #   Prints a copy-pasteable :call_routes
                                          #   fix for any unknown macro it had to skip

  ## Choosing what to mutate

      mix mutare path/to/project          # target a different project directory
      mix mutare --only lib/billing       # scope to a directory
      mix mutare --only lib/a --only lib/b   # ...or several paths (repeatable)
      mix mutare --exclude "lib/generated/**" --exclude lib/legacy
                                          # skip files matching globs (repeatable)
      mix mutare --since master           # only lines this branch changed
                                          #   since forking from master, untracked
                                          #   .ex files included
      mix mutare --line lib/billing/invoice.ex:42
                                          # only the mutants on that file:line — a
                                          #   narrow rerun, e.g. to recheck one
                                          #   survivor (repeatable)
      mix mutare --line lib/billing/invoice.ex:42:7
                                          # only the mutants at that position, as
                                          #   the report prints it (expressions that
                                          #   start there share it)
      mix mutare --only lib/web --line lib/billing/invoice.ex:42
                                          # all of lib/web, and that line besides:
                                          #   recheck a survivor while moving on
      mix mutare --mutators relational,arithmetic   # only some families (see above)
      mix mutare --skip-lifting MyApp.Mod.fun/2
                                          # keep one function in-place; no guard,
                                          #   head-pattern, or clause-drop mutants
      mix mutare --skip-call Mixpanel.track/3
                                          # skip every call to it — nothing inside
                                          #   the call is mutated (repeatable; also
                                          #   Mod.fun for any arity, Mod.* for a module)
      mix mutare --no-expand-uses         # don't expand `use` to discover the
                                          #   import/alias/@behaviour it injects
                                          #   (on by default; matters for Phoenix/Ecto)
      mix mutare --no-seed-app-build      # force a cold compile instead of reusing the
                                          #   app's built beams on a narrowed run
                                          #   (on by default)

  ### How the scoping flags combine

  A run tests what its selection flags select, narrowed by its filter flags.

  The **selection** says what the run covers, and its parts add up:

    * `--only PATH` selects every mutant in the files under it; a directory stands for every file beneath it.
    * `--line FILE:LINE` selects the mutants on that line, and `--line FILE:LINE:COLUMN` those at that position, in any `.ex` file of the project.

  Several of either add up, and so do the two: `--only lib/web --line lib/billing/invoice.ex:42` tests all of `lib/web` and that one line. A `--line` in a file an `--only` path covers selects nothing more.

  The **filters** narrow the selection, whichever flag selected each mutant:

    * **Files** — matched by no `--exclude` glob (several each remove more; a directory stands for everything beneath it) and, in an umbrella, in a chosen app. A `--line` in an excluded file selects nothing. A scanned file has to parse as Elixir: one that does not stops the run before anything is compiled, with the parser's diagnostic. Exclude a `.ex` file that is not Elixir source, such as a generator template the project does not compile.
    * **Lines** — under `--since`, on a line changed since the ref.
    * **Families** — produced by a `--mutators` family.
    * **Progress** — under `--rerun`, still to test after removing earlier kills and current ignores (see below).
    * **Count** — `--max-mutants N` applies last: it keeps the first N mutants that passed the filters, ordered by file path, then as each file numbers its mutants. That numbering puts an expression's operands before the expression itself, so it does not run strictly top to bottom: in a call spanning several lines, its arguments' mutants come before the call's own. Poisoned mutants take places within the N, as do ignored mutants unless `--rerun` has removed them.

  The selection flags replace the configured selection together: given either, `--only` and `--line` stand in for both `paths:` and `lines:` from `.mutare.exs`, so `--line` alone tests those lines and not the configured `paths:` besides. With neither flag, `paths:` and `lines:` stand, and `paths:` defaults to `["lib"]` only when `lines:` names no line. A run must select something: `paths: []` is refused unless `lines:` names a line. Of the filters, `--exclude` replaces `exclude:` (the file's excludes no longer apply), `--mutators` replaces `mutators:`, and `--max-mutants` replaces `max_mutants:`, so each can widen a run as well as narrow it; `--since` has no counterpart in the file, which may not set the `within_lines:` it computes. `--dry-run` lists what a combination selects without running anything. The human report's score line names the scoping flags given — `--since`, `--rerun`, `--only`, `--exclude`, `--line`, and `--max-mutants` — and, as the flags they stand for, a `max_mutants:` that `.mutare.exs` set and a `lines:` it set (with the `paths:` beside it, as `--only`), since its score covers those mutants alone: `— scoped by --since master --only lib/billing`.

  Paths are resolved relative to the **target project**, not the directory `mix` was invoked from: targeting another checkout is `mix mutare ./phoenix --only lib/phoenix/naming.ex` — not `--only phoenix/lib/...`. In an umbrella, the project is the whole umbrella, even when the target is `apps/billing`, and the apps chosen (see "Umbrella projects") come first: `--only` paths (and `paths:`) are read inside each chosen app, so `--only lib/billing` means `apps/<app>/lib/billing` in each. `--exclude` and `--line` take paths from the umbrella root, as does `--since`'s diff. Those are the paths the report prints, so a survivor's location can be pasted into `--line` as it stands. An `--only` or `--line` path given as an absolute path or through a `..` segment is refused: paths are read inside the project, spelled as the report prints them.

  A path that matches nothing aborts with `no mutation sites found`. Under `--since`, a scope that exists but whose changed lines hold no mutation site is not an error: the run reports `nothing to test`, writes empty reports, and exits 0.

  ## Working through survivors

      mix mutare --only lib/billing/invoice.ex --max-survivors 5
      # Add tests, simplify a function, or ignore an equivalent mutant.
      mix mutare --only lib/billing/invoice.ex --max-survivors 5 --rerun

  Repeat the second command to work through the module. `--rerun` filters the
  **current** selection. Give it the paths or lines you want each time. It skips
  individual mutants killed earlier and applies the current ignore directives,
  even a range starting outside the function. It revisits survivors, uncovered
  and untested mutants, and any that failed to compile or run. It also retries
  kills left in doubt by an unfinished timeout confirmation, a partition
  check, or a test selection that failed without a mutant during a stage check.
  Use `--dry-run --rerun` to preview the selection. An empty selection reports `nothing to rerun`.

  The comparison uses the source before macro expansion. Moving an unchanged
  function within its module and file, reformatting it or adding comments can
  preserve progress. Editing a clause reopens its whole group of consecutive
  clauses. For a module-level block such as `mydef ... do ... end` or a `for`
  that defines functions, the whole statement counts as one unit. If the same
  unit occurs twice, both are tested again.

  Each completed run in a kept sandbox records progress, including a run stopped
  by `--max-survivors` or `--time-budget`. An early stop preserves earlier kills
  for mutants it didn't reach, except those the scan found ignored or the compiler
  rejected. Removing an ignore after such a run reopens the mutant.
  Even when `--since` selects no mutants, Mutare applies ignores in files it
  scanned. Keep the same sandbox. `--mutators` and a mutator's own options can
  change between runs: progress follows each mutation, whichever family
  produced it. Changing `call_routes:`, `argument_marks:`, `skip_lifting:`,
  `expand_uses:` or `extensions:` starts a new history even if no mutant was
  killed or survived.
  `--no-keep-sandbox` disables recording and cannot be combined with `--rerun`.
  A dry run, `--check` or an interrupted run leaves progress alone. Mutare
  commits progress after writing the final reports and before checking CI
  gates. A SIGTERM during those writes interrupts the run. Once Mutare starts
  committing progress, a SIGTERM waits for the finish event and exits with
  status 143 without changing the recorded outcome.

  A preview reads progress only from a directory Mutare owns. A rerun checks
  the progress again after locking the sandbox. If another run changed it
  during the scan, Mutare stops before replacing reports. Repeat the command
  to select from the latest progress.

  **An earlier kill can go stale.** A test, a callee, a module attribute or a
  macro may have changed while the mutation stayed the same. So may a clause of
  the same function that stands outside its group: after another definition,
  inside parentheses or generated by a macro. Mutare selects tests afresh and counts only
  this run's results in reports and scores. A rerun that skipped earlier kills
  applies no CI gate, since its score leaves those kills out, and says so when a
  gate is configured. Finish without `--rerun` or caps to check the whole scope
  again and apply the gates.

  ## Continuous integration

  By default a run exits 0 no matter how many mutants survive. CI gates add a non-zero exit when a run violates the policy you choose:

      mix mutare --min-score 70           # exit 1 if the mutation score is below 70%
      mix mutare --max-no-coverage 0      # exit 1 if any mutant has no covering test
      mix mutare --fail-on-poisoned       # exit 1 if any mutant had to be dropped
                                          #   because the mutated code would not compile
      mix mutare --fail-on-harness-error  # exit 1 if any mutant run reached no verdict
      mix mutare --strict-ignores         # exit 1 if any `# mutare:` comment matched
                                          #   no mutant (a typo'd verb/family or stale line)

  Combine `--since` with CI gates to gate only the code a pull request changed, and `--quiet` to drop the live progress (spinner, phases, per-survivor and `PROGRESS` lines); the final report (and any machine reports) will still be printed. When stderr is not a terminal, the `PROGRESS` lines are what keep a long run from looking silent, so leave them on where a CI system kills jobs that produce no output for a while. A pull request that changes no mutatable line — only tests, docs, or comments — passes, with empty reports written.

      mix mutare --since origin/master --min-score 80 --quiet

  ## Tuning the run

      mix mutare --workers 8              # run 8 mutants concurrently (default: half
                                          #   your schedulers, capped at 4 — each worker
                                          #   is a full `mix test` BEAM; with neither
                                          #   this nor --schedulers, a suite that is
                                          #   mostly boot gets up to a worker per
                                          #   scheduler, still capped at 4, once one
                                          #   more run of the suite shows it is faster)
      mix mutare --schedulers 2           # scheduler threads per worker (default:
                                          #   your schedulers ÷ workers, so the workers
                                          #   share the machine instead of each taking
                                          #   all of it; given alone, workers become
                                          #   your schedulers ÷ this, capped at 4 like
                                          #   the default — pass both for more)
      mix mutare --schedulers all         # don't trim the workers' schedulers
      mix mutare --full                   # run the whole suite for every covered mutant
                                          #   (default: only the test cases that cover it)
      mix mutare --per-file               # run whole covering test *files*, not just
                                          #   the individual covering tests — the opt-out
                                          #   for stateful async:false suites where
                                          #   per-test narrowing could hide a kill
      mix mutare --no-full                # force coverage-guided selection even if
                                          #   .mutare.exs set test_selection: :full
                                          #   (--no-per-file likewise restores :tests)
      mix mutare --timeout 30000          # per-mutant wall-clock cap, in ms
                                          #   (default: derived from the baseline run,
                                          #   and, for a mutant that runs only its
                                          #   covering test files, from the time those
                                          #   files took in it)
      mix mutare --timeout-multiplier 5   # ...or set the cap to baseline × this
                                          #   (default: 3.0; ignored if --timeout is set)
      mix mutare --min-timeout 2000       # the least that baseline × multiplier gives,
                                          #   in ms (default: 10000; ignored if --timeout
                                          #   is set) — lower it for a fast suite whose
                                          #   hangs should be called sooner
      mix mutare --probe-timeout 600000   # wall-clock cap for the coverage probe run,
                                          #   in ms (default 240× a preceding baseline,
                                          #   at least 100 s, uncapped before a baseline)
                                          #   independent of mutant timeouts. An overrun
                                          #   makes every mutant run the whole suite
      mix mutare --max-heap-mb 4096       # cap each BEAM process's heap (in MB) in the
                                          #   baseline/probe/mutant runs — a mutation can
                                          #   make code allocate without bound (faster
                                          #   than the time cap can catch), and a capped
                                          #   runaway dies as an ordinary test failure
                                          #   instead of OOMing the machine. Size it well
                                          #   above the suite's largest unmutated process;
                                          #   the baseline runs under the same cap, so a
                                          #   too-small value fails fast, up front
                                          #   (default: no cap)
      mix mutare --baseline-runs 2        # run the green baseline 2× and abort if a
                                          #   test flakes (passes once, fails once) —
                                          #   a flaky test manufactures false kills
      mix mutare --baseline-retries 3     # retry an all-red baseline up to 3× before
                                          #   aborting; mixed pass/fail baseline runs
                                          #   still abort as flaky
      mix mutare --kill-runs 2            # require each killed mutant to kill twice;
                                          #   a passing rerun is reported survived
      mix mutare --no-confirm-timeouts    # record a timed-out run as :timeout right
                                          #   away. By default a timeout is confirmed
                                          #   with one sequential (uncontended) re-run
                                          #   first — the cap is derived from an
                                          #   uncontended baseline, so under parallel
                                          #   workers a slow-but-finite mutant could
                                          #   otherwise be falsely recorded as killed
      mix mutare --harness-retries 4      # re-run a mutant up to 4× if its run fails
                                          #   at the infrastructure level (default 2)
      mix mutare --max-harness-error-rate 0.3
                                          # abort if more than 30% of the mutants
                                          #   that ran failed at the infrastructure
                                          #   level (1.0 = never abort on these)
      mix mutare --max-survivors 5        # stop the run once 5 mutants have survived
                                          #   (in source order) — surface a few test
                                          #   gaps to fix without a full run. The result
                                          #   set is then partial, so CI gates are skipped
      mix mutare --time-budget 10m        # stop launching new mutants once 10 minutes of
                                          #   the per-mutant phase elapse (units h/m/s,
                                          #   e.g. 90s, 1h30m), draining the in-flight ones.
                                          #   "see what I can get in 10 minutes"; like
                                          #   --max-survivors the result set is partial, so
                                          #   CI gates are skipped
      mix mutare --verbose                # print details at each step: a
                                          #   line per mutant (with its duration, and
                                          #   "(whole suite)" when it ran that) plus
                                          #   per-phase detail — compile time, baseline
                                          #   timing, coverage breakdown by run shape,
                                          #   timeout cap, worker count. (--quiet wins
                                          #   over it)

  ### Flaky tests: expect mutation testing to find them

  A mutation run re-runs your suite (or coverage-selected slices of it) far more times, in far more configurations, than normal CI does — so it is disproportionately good at *surfacing* pre-existing flaky tests. A flake at the baseline blocks the whole run (`baseline suite is not green`); one mid-run can manufacture a false kill. If your suite occasionally fails on its own, fix that first (or detect it explicitly with `--baseline-runs 2`) — it's a property of the target suite, not a Mutare failure to debug.

  A related, narrower instability: a mutant on a **timeout-shaped configuration literal** (`timeout: :infinity`, a generous deadline) may be observable only under load — its verdict can honestly differ between runs because the mutated timeout only fires when something is slow. For codebases with such literals, `--kill-runs 2` requires every kill to be reproduced, surfacing that load-dependence instead of recording whichever verdict the first run happened to produce.

  ## Umbrella projects

      mix mutare apps/billing             # mutate one app (copies the whole umbrella)
      mix mutare --app billing,web        # specific apps (repeatable, and comma-separated)
      mix mutare --app billing --app web  #   (equivalent to the line above)
      mix mutare --workspace              # mutate every app in the umbrella

  ## Database isolation across workers

  A suite with shared state (a database, say) can collide when several mutants run at once. `--partition-db` (or `--partition-env <NAME>` for a custom variable) gives each of the `--workers` concurrent runs a distinct partition id (`1..workers`) under an environment variable — `MIX_TEST_PARTITION` by default — so each worker can point at its own database:

      mix mutare --workers 4 --partition-db           # distinct MIX_TEST_PARTITION per worker
      mix mutare --workers 4 --partition-env MY_SLOT  # ...under a custom variable name
      mix mutare --no-partition-db                    # disable a partition_env from .mutare.exs

  This is the same convention as `mix test --partitions`, so a project already set up for that needs no code change:

      # config/test.exs
      config :my_app, MyApp.Repo,
        database: "my_app_test\#{System.get_env("MIX_TEST_PARTITION")}"

  The `--workers` partitioned databases must exist and be migrated (just as `mix test --partitions` requires). A `test` alias that creates and migrates the database does so for every partition: Mutare runs the tasks the alias lists before `test` once per partition (see "The `test` alias" below). Without such an alias, pre-create them. The pool recycles ids across the run, so `--workers 4` needs four databases, not one per mutant; the compile, baseline and coverage probe use partition `1`.

  An alias Mutare cannot take apart stays in place, and since it could pass `--partitions`, which deals each database slot different tests, a `--partition-db` run then warns and uses one worker on partition `1`. To vary only the database there, use a separate variable with `--partition-env`.

  ## The `test` alias

  Many projects alias `test` to prepare the environment first:

      # mix.exs
      aliases: [test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]]

  Mutare reads the alias from `mix.exs` and takes it apart. The tasks before `test` run once, with no mutant active, before the baseline (once per partition under `--partition-db`), and every `mix test` in the sandbox then runs the `test` task with the arguments the alias gives it (`test --no-start`) and nothing else. So a mutant's run does not repeat the setup, and a setup task never runs under a mutant. An umbrella app's alias is read the same way, and Mix runs the setup tasks as `mix test` would have: each in the project it ran in, the apps in the same order, a task that runs at the umbrella root once.

  The setup runs once per run, not once per mutant: a suite that relies on its alias to reset state before every `mix test` (an `ecto.drop` at the front, say) should reset it in `test_helper.exs` instead.

  The setup also runs in a `mix` of its own, where `mix test` runs it in the VM that then runs the tests. A suite that needs what a setup task leaves in that VM (application env, a started process, loaded code) fails the baseline, which says so. Do that work in `test_helper.exs`, or keep the alias whole:

      test_alias: :keep

  A kept alias runs in every `mix test` as the project wrote it, and the run has no test selection, as with an alias Mutare cannot take apart.

  An alias has to be task strings, the last of them `test`, whose arguments are among `--no-start`, `--include`, `--exclude`, `--seed`, `--max-cases`, `--timeout`, `--trace`, `--no-color`, `--preload-modules`, `--no-compile` and the `--no-*-check` switches. (`--warnings-as-errors` and `--color` are accepted too, and left out of the sandbox's runs: neither decides what a test does.) Anything else Mutare cannot take apart: a function, tasks after `test`, `test` run twice, or an argument that chooses files or changes how the run reports (`--only`, `--partitions`, `--formatter`, a path). The run then keeps the alias and says so. It takes no coverage, so every mutant runs the whole suite through the alias, as the baseline did, and none is skipped as uncovered. To get test selection back, write the alias in the readable shape, or state one for Mutare alone in `.mutare.exs`, in the same grammar:

      test_alias: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]

  The stated alias stands for the alias of the whole project (in an umbrella, the root's and every app's): its setup runs at the root, where an entry such as `"do --app my_app ecto.create --quiet"` reaches one app. With `test_paths:` named in `.mutare.exs`, Mutare still asks `mix.exs` for the alias. Where it cannot evaluate the file, state the alias with `test_alias:` (`["test"]` for a project with none); with both stated, no `mix.exs` is evaluated before the sandbox is built.

  Only partition `1` is checked before the mutants run: a missing or unmigrated database for any other partition makes every mutant run there fail, and those failures are recorded as kills, inflating the score. After the run, Mutare takes each other partition's fastest kill and reruns its tests on that partition with no mutant active. If they fail (on every `--kill-runs` attempt, so a suite you have called flaky is given the same benefit of the doubt as its kills), or the application won't start, the same tests are run on partition `1`; if they pass there, Mutare warns that the partition's kills may be false. If they fail there too, the tests fail when run on their own, whatever the partition, and Mutare warns about that instead. Only one kill's tests are rerun, so a partition broken for some tests but not those may go unnoticed.

  The partition's kills stand as recorded, since some may be real, but every report says they may be false: the human report lists the partition, the JSON report gives each such kill a `statusReason`, and the SARIF report carries a tool notification. A `--min-score` gate fails whatever the score, since the score counts those kills. Fix the partition and rerun.

  Mutare runs the suite in a copy of the project under the system temp directory, without `.git`. A config that names its database after the checkout — one database per git worktree, derived from the path or the branch — would name it after the copy instead. Every sandbox `mix` has `MUTARE_PROJECT_ROOT` set to the absolute path of the directory it copies (the umbrella root, for an umbrella), so derive the name from that when it is set:

      # config/test.exs
      root = System.get_env("MUTARE_PROJECT_ROOT") || Path.expand("..", __DIR__)

      config :my_app, MyApp.Repo,
        database: "my_app_test_\#{worktree_tag(root)}\#{System.get_env("MIX_TEST_PARTITION")}"

  where `worktree_tag/1` is whatever the project already derives from a checkout path (`git -C root …` for the branch). With `--partition-db`, each worktree then needs its own `--workers` databases.

  ## Sandbox and build cache

      mix mutare --sandbox /tmp/mut       # put the sandbox at a path of your choosing (inspect it, or cache it on CI)
      mix mutare --no-keep-sandbox        # fresh sandbox: discard its previous build

  By default Mutare keeps the sandbox between runs (`--keep-sandbox`, on): it lives at a stable per-project temp dir and is re-materialised incrementally — only changed files are rewritten, so mix's compiler reuses the cached `_build` and a re-run after adding a test recompiles nothing. A file whose size, modification time and inode are as the last run left them is not even read again. Either sandbox leaves out what is not part of the project: build output, other git worktrees nested in it (an agent's under `.claude/worktrees`, say), and any directory carrying a `CACHEDIR.TAG` (a Rust `target/`, ExUnit's `tmp/`). That is the compile-once bet applied across runs, not just within one; the cost is one project copy plus its build sitting in the temp dir per project. `--sandbox <path>` chooses the location — handy for inspecting the generated metamutant, and on CI point it at a cached directory (cache `<path>/_build` and `<path>/deps`, keyed on `mix.lock`; tar-based caches preserve the mtimes the incremental compile relies on). `--no-keep-sandbox` opts out of that reuse: the sandbox is copied afresh, though build seeding may still reuse artifacts from the original project, and the runner removes it afterwards unless `--sandbox` supplied its path. It runs in a directory of its own and leaves the kept sandbox as it was, so it does not repair a kept sandbox that has gone bad — a build artifact corrupted by a crashed run, say, shows up as every mutant reporting a harness error. Delete that directory instead; the next run rebuilds it cold. The baseline, harness-error and dependency aborts name it when they suspect it.

  A project whose Mix project file is not `mix.exs` is run with `MIX_EXS` set, as Mix itself is: `MIX_EXS=mix.ci.exs mix mutare`. Mutare reads the file relative to the target (an absolute path must lie inside it) and hands it to every `mix` it runs in the sandbox. Mix reads `MIX_EXS` only for the project it starts in, so an umbrella's apps keep their `mix.exs`, and an umbrella app cannot be the target with another file.

  ## Output formats

      mix mutare --report json:mutare.json
                                          # write a machine report to a file; the
                                          #   human report is still printed to the console
      mix mutare --report sarif           # emit SARIF to stdout (this suppresses the
                                          #   human report, so the two don't collide)
      mix mutare --report json:mutare.json --report sarif:mutare.sarif
                                          # `--report` is repeatable; omit :PATH to
                                          #   write that report to stdout

  `--report` takes `FORMAT[:PATH]`, where `FORMAT` is one of `human` (the default console report), `json` (the mutation-testing-elements / Stryker report schema), `html` (that JSON embedded in the interactive report viewer), or `sarif` (survivors as findings for GitHub code scanning).

  Each destination takes one report: at most one may omit `:PATH` (two documents on stdout would be valid in neither format), and no two may name the same path (only the last written would survive). Either collision is a startup error naming the clashing formats.

  A run that is killed keeps what it found. While mutants run, a `json` or `html` report bound for a file is rewritten at each tenth of the mutants and within two minutes of any new result, with every mutant not yet tested marked `Pending`; each write replaces the file whole, so even a SIGKILL leaves the last complete checkpoint. A SIGTERM stops the run at once: every report except SARIF is written from the results so far (untested mutants `Pending` in JSON and HTML), a note on stderr says how far the run got, and the run exits with status 143. SARIF is written only by a run that finishes or stops early on `--max-survivors`/`--time-budget` — a partial upload would close the code-scanning alerts of every mutant it did not test. A report written after an early stop also marks the untested mutants `Pending`. A SIGINT (Ctrl-C) is not trapped — the VM answers it with its BREAK menu — so it leaves only the last checkpoint.

  ### Following a run: `--events`

      mix mutare --events mutare.events.jsonl
                                          # append a JSON line to the file for each
                                          #   phase and each mutant's verdict

  The reports describe a run once it has finished; `--events FILE` describes it while it runs. Each line is one JSON object: a `start`, a `scanned` with the number of mutants, a `phase` as the run enters each phase, a `mutant` for each verdict — its location, family, status, the patch as `original` and `replacement` over a source `range`, and `evaluated`, how many verdicts the file holds so far — and, last, a `finish` saying why the run stopped (`complete`, `max_survivors`, `time_budget`, `sigterm`, or `error`) with its counts and score. Verdicts are written in source order, as the run accepts them, so a slow mutant holds back the lines of later ones that have finished, and a timeout confirmed by its sequential re-run comes at the end. The `finish` line is written after the reports, so a reader that waits for it finds them complete — except after an `error`, which writes no final report: a report file then holds what it held before, an earlier run's report or, when the error came after mutants had run (too many harness errors), possibly this run's last checkpoint, with the mutants it had not tested `Pending`. A SIGTERM that arrives while the final reports are being written stops the writes, so each report is then either its final version or the last checkpoint, which may hold fewer verdicts than the `finish` counts. A file that ends without a `finish` belongs to a run still going or one that died. The file is truncated as the run starts. Only a mutation run writes events: `--check`, `--dry-run` and the other inspect-and-exit flags leave the file alone. `Mutare.Report.Events` documents every field.

      tail -f mutare.events.jsonl | jq -c 'select(.status == "survived")'

  ## Configuration file (`.mutare.exs`)

  Configuration may also be placed in `.mutare.exs` (a keyword list); a CLI flag overrides the matching key. Every option is optional. The example below combines defaults with project-specific exclusions, routes, and marks; its worker and scheduler counts illustrate a machine with 16 schedulers:

      # .mutare.exs
      [
        # --- what to mutate ---
        paths: ["lib"],
        # file:line and file:line:column locations, tested besides the files
        # under paths: (as --line); with lines: set and paths: unset, only these
        lines: [{"lib/billing/invoice.ex", 42}, {"lib/billing/invoice.ex", 57, 9}],
        exclude: ["lib/generated/**"],
        # built-in family atoms and/or your own Mutare.Mutator modules. The
        # `:builtins` token means "all built-ins", so `[:builtins, MyMutator]`
        # extends the defaults and `[MyMutator]` replaces them;
        # `{:builtins, except: [:arithmetic]}` drops a family. Omit the key for
        # the full default set.
        mutators: [:builtins],
        # skip a call outright (`:skip` — an analytics emitter; Logger's calls are
        # skipped already), or leave a macro's arguments as written (`:raw` — a
        # DSL body, a pattern) so they aren't mutated; a list treats each position
        # (`:expression`, `:raw`, `:interior`, a keyed `[timeout: :raw]` refinement
        # of a keyword argument);
        # `:*` wildcards a slot: {M, :*, :skip} = whole module, {:*, name, :raw}
        # = that name in any module (a more specific line overrides); a module or
        # name list, {MyApp.Metrics, [:increment, :gauge], :skip}, routes each alike
        call_routes: [{Mixpanel, :track, 3, :skip}, {Ecto.Query, :from, :raw}],
        # extend the built-in timeout table (and any label a companion package
        # documents) to your own functions: {Module, :fun, arity, positions, label}
        argument_marks: [{MyApp.Http, :get, 2, [{:keyword, :recv_timeout}], :timeout}],
        # keep specific functions in-place when lifted function names are observable;
        # entries are {Module, function_name_atom_or_string, arity}
        skip_lifting: [],
        # non-mutating modules implementing Mutare.CallRouting, Mutare.UseExpansion
        # (both source understanding), or Mutare.CoverageAttribution (test selection)
        extensions: [],
        # expand `use` to surface the import/alias it injects (--no-expand-uses)
        expand_uses: true,

        # --- how the suite runs ---
        # where each app's tests live: omitted, as here, its `test_paths:` is read from its
        # mix.exs with one `mix eval`, and each test directory's test_helper.exs gets the
        # selector and coverage bootstrap. Named here, they are not asked of Mix: the way
        # out for a mix.exs Mutare cannot evaluate (state test_alias: too, below), or
        # misreads. A single app gives a list,
        # each entry inside the project
        # test_paths: ["test", "integration"],
        # and an umbrella a list per app, keyed by the app's directory name under apps/,
        # each entry relative to that directory (an app left out gets Mix's default,
        # test/ when it has one)
        # test_paths: [my_app: ["test", "integration"]],
        # what the project's `test` alias does: omitted, as here, it is read from mix.exs
        # with the test paths. Its tasks before `test` run once before the baseline, and
        # every `mix test` in the sandbox then runs the `test` task with the alias's own
        # arguments. Stated here, for an alias Mutare cannot take apart (a function, say),
        # it stands for the alias of the whole project, in the same grammar
        # test_alias: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
        # or kept whole, for a suite that needs the alias's setup to run in the VM of its
        # tests: every `mix test` then runs the alias, and there is no test selection
        # test_alias: :keep,
        # :tests runs only the individual test cases covering each mutant; :coverage
        # runs whole covering files (opt-out for stateful async:false suites); :full
        # runs the whole suite for every covered mutant
        test_selection: :tests,
        # concurrent mutant runs; default: half the schedulers, capped at 4 (each
        # worker is a full `mix test` BEAM). With neither this nor `schedulers:` set,
        # a suite that is mostly boot gets up to a worker per scheduler instead, still
        # capped at 4. Setting either one fixes the division.
        workers: 4,
        # scheduler threads per worker (`+S`), so that workers × schedulers fits the
        # machine; default: the schedulers ÷ workers (if only this is set, workers are
        # the schedulers ÷ this, capped at 4 like the default). The baseline runs
        # trimmed the same way.
        # :all leaves every worker every scheduler.
        schedulers: 4,
        # give each concurrent worker a distinct partition id under this env var
        # (1..workers), for per-worker DB isolation — read it in config/test.exs
        # like `mix test --partitions`; nil (default) is off. Needs `workers` DBs.
        partition_env: nil,
        # per-mutant wall-clock cap = baseline run × multiplier, unless an
        # absolute `timeout:` in ms is given instead (then the multiplier is moot)
        timeout_multiplier: 3.0,
        # ...but never below this many ms
        min_timeout: 10_000,
        timeout: nil,
        # cap each BEAM process's heap (MB) in the baseline/probe/mutant runs, so a
        # mutation that allocates without bound dies as an ordinary test failure
        # instead of OOMing the machine; nil (default) is no cap
        max_heap_mb: nil,
        # run the baseline N×, aborting if a test flakes (passes one run, fails another)
        baseline_runs: 1,
        # retry a consistently-red baseline attempt before aborting (useful for
        # target suites with occasional startup/load flakes)
        baseline_retries: 0,
        # require a killed mutant to kill N times before recording the kill; if any
        # rerun passes, record it as survived (unanimous-kill, default unchanged)
        kill_runs: 1,
        # retry a mutant whose run fails at the harness (infra) level before recording it
        # (a boot-time node crash, a known-transient contention signature, is retried
        # harder still from its own dedicated budget — see `mix help mutare`)
        harness_retries: 2,
        # abort if more than this fraction of the mutants that ran erred at the
        # harness level (1.0 = never abort on harness errors)
        max_harness_error_rate: 0.5,
        # test at most the first N mutants in source order (a quick smoke run)
        max_mutants: nil,
        # stop the run once the first N surviving mutants are found (an
        # iterate-and-fix workflow); the partial result set skips CI gates
        max_survivors: nil,
        # stop launching new mutants once this much wall-clock time in the
        # per-mutant phase elapses — a duration string like "10m"/"90s"/"1h30m"
        # (nil = no budget); in-flight mutants drain, and the partial result set
        # skips CI gates, exactly like max_survivors
        time_budget: nil,

        # --- sandbox reuse / build cache (see "Sandbox and build cache" above) ---
        sandbox: nil,
        # keep the sandbox (and its compiled _build) between runs, re-materialising
        # it incrementally; false = fresh copy (build seeding still applies),
        # removed afterwards unless :sandbox supplied its path
        keep_sandbox: true,
        # on a narrowed run (--only/--line/--since), reuse the app's already-built
        # beams so the one compile rebuilds just the mutated file(s) — not the whole
        # app. On by default; --no-seed-app-build forces a cold compile
        seed_app_build: true,

        # --- output & CI gates ---
        # exit the run with code 1 if the mutation score drops below this percentage; by default there is no minimum score
        # min_score: 70,
        # exit 1 if the run records more than this many uncovered mutants; nil disables the gate
        max_no_coverage: nil,
        # exit 1 if any mutant had to be dropped because the mutated code would not compile
        fail_on_poisoned: false,
        # exit 1 if any mutant's test run reached no pass/fail/timeout verdict
        fail_on_harness_error: false,

        # exit 1 if any `# mutare:ignore` suppresses no mutant (a typo or stale
        # line), or any `# mutare:` comment names no recognized directive
        strict_ignores: false,
        # check every transformed file before trusting it (for developing custom
        # mutators; see "Mutator families" above)
        verify_invariants: false,
        # suppress the live stderr progress
        quiet: false,
        # print each step in detail: a line per mutant + per-phase numbers
        # (compile/baseline timing, coverage breakdown, cap, workers). `quiet` wins
        verbose: false,
        # emit several reports at once (default is [:human]; the file path is optional and if omitted the report is printed to stdout.)
        # reporters: [:human, {:json, "mutare.json"}, {:sarif, "mutare.sarif"}]
        # append the run's events to this file as JSON lines (see "Following a run: `--events`")
        # events: "mutare.events.jsonl"
      ]
  """
  use Mix.Task

  alias Mutare.{Config, Options, Project, Runner, Sandbox, Schema}
  alias Mutare.CLI
  alias Mutare.CLI.{Diagnostics, EventLog, Info, Outcome, PartialReport}
  alias Mutare.Options.Registry
  alias Mutare.Report.Live
  alias Mutare.Rerun
  alias Mutare.Run.Context

  # The strict `OptionParser` switch list, composed from three sources so each flag's parse shape
  # lives next to its meaning: the **passthrough** option flags from `Mutare.Options.Registry`
  # (a 1:1 `--key`/`--no-key` rename), the **exceptional/translated** flags from `Mutare.Config`
  # (`--only`/`--full`/`--report`/…), and the task's own **project/scope + inspect-and-exit** flags
  # below (which are neither options nor config-translated). Adding a passthrough option is then a
  # single registry entry — no edit here.
  @switches Registry.cli_switches() ++
              Config.cli_switches() ++
              [
                app: [:string, :keep],
                workspace: :boolean,
                rerun: :boolean,
                # inspect-and-exit flags (print information, run nothing)
                version: :boolean,
                list_mutators: :boolean,
                explain: :string,
                list_macros: :boolean,
                list_ignores: :boolean,
                show_config: :boolean,
                dry_run: :boolean,
                # compile-only preflight: compile (with poison recovery) but run no tests
                check: :boolean
              ]
  @parse_error_switches Enum.map(@switches, fn
                          {key, [type, :keep]} -> {key, type}
                          switch -> switch
                        end)

  @impl Mix.Task
  def run(argv) do
    {flags, rest} = parse_args!(argv)

    # Inspect-and-exit flags print information and do nothing else. These three need
    # no project or config, so they short-circuit before any resolution.
    cond do
      flags[:version] -> Mix.shell().info(Info.version_string())
      flags[:list_mutators] -> Info.print_mutator_catalog()
      flags[:explain] -> Info.explain_mutator(flags[:explain])
      true -> dispatch_with_options(flags, rest)
    end
  end

  defp parse_args!(argv) do
    OptionParser.parse!(argv, strict: @switches)
  rescue
    error in OptionParser.ParseError ->
      Mix.raise(Exception.message(error))

    error in ArgumentError ->
      # Elixir releases through 1.19 render a missing-argument parse error (`--only` with no
      # value) by `to_string`-ing the raw switch spec, which fails on a repeatable
      # `[type, :keep]` spec; fixed upstream. Re-parse with equivalent non-repeatable specs
      # so the usage error still renders as one.
      Mix.raise(parse_error_message(argv, error, __STACKTRACE__))
  end

  # The usage message the repeatable specs kept `OptionParser` from formatting. A re-parse
  # that finds nothing wrong means the `ArgumentError` was not the formatter's, so it is
  # re-raised untouched.
  defp parse_error_message(argv, error, stacktrace) do
    OptionParser.parse!(argv, strict: @parse_error_switches)
    reraise error, stacktrace
  rescue
    parse_error in OptionParser.ParseError -> Exception.message(parse_error)
  end

  # The exceptions the task renders as a clean Mix abort rather than a raw stacktrace, from any
  # mode (`dispatch_with_options/2`); a mutation run also ends its event log on them, and on a
  # `Mix.Error` (`run_mutation_testing/4`), so add a new one here, not at either rescue:
  #
  #   * `Mutare.Ignore.SpecError` — a variant-label spec error from *any* scan: a normal run *or*
  #     a `--dry-run`/`--list-ignores` info mode (both build a `Mutare.Schema`, so both can
  #     raise), e.g. a `# mutare:ignore[family:label]` naming a known family's bad variant, or a
  #     mutator declaring a wire-unsafe label/name.
  #   * `Mutare.InvariantError` — a `--verify-invariants` violation: the message names every
  #     violation and its site, which is what a mutator author needs; the checker's stacktrace
  #     is not.
  #   * `Mutare.Schema.AliasedPathError` — a `--line` file the scan also reads under another
  #     spelling (letter case, on a case-insensitive filesystem); the message names both.
  #   * `Mutare.Schema.UnparseableSourceError` — a scanned file that does not parse as Elixir;
  #     the message carries the parser's diagnostic for each, and the `exclude:` entry that
  #     leaves it out.
  #   * `Mutare.Rerun.StaleError` — another run changed the progress used for selection.
  #   * `Mutare.Project.TestPathsError` — the runner could not read or use the project's test
  #     paths: a `mix.exs` Mix cannot evaluate (the message carries Mix's output), or a test
  #     path that leaves the project.
  @clean_aborts [
    Mutare.Ignore.SpecError,
    Mutare.InvariantError,
    Mutare.Schema.AliasedPathError,
    Mutare.Schema.UnparseableSourceError,
    Rerun.StaleError,
    Mutare.Project.TestPathsError
  ]
  @event_log_aborts [Mix.Error | @clean_aborts]

  # Everything past the no-config flags resolves the project + options first; the
  # remaining inspect-and-exit flags then branch off that, and a normal run falls
  # through to `run_mutation_testing/4`.
  defp dispatch_with_options(flags, rest) do
    target = List.first(rest) || "."
    project = resolve_project(target, flags)
    options = resolve_options(project, flags)

    # `project` is run *context*, not configuration — it rides on the `Run.Context` alongside the
    # validated options (and, later, the live-progress hooks), not inside the `Options` struct.
    root = project.copy_root
    context = Context.new(options, project: project)

    try do
      cond do
        flags[:show_config] -> Info.print_effective_config(project, options)
        flags[:list_macros] -> Info.print_macro_registry(options)
        flags[:list_ignores] -> Info.print_ignores(project, scan(context, root))
        true -> run_selection(project, context, root, flags)
      end
    rescue
      error in @clean_aborts -> Mix.raise(Exception.message(error))
    end
  end

  defp run_selection(project, context, root, flags) do
    if flags[:rerun] && !context.options.keep_sandbox,
      do: Mix.raise("--rerun needs a kept sandbox")

    mode = if flags[:rerun], do: :rerun, else: :none

    cond do
      flags[:dry_run] ->
        Info.print_dry_run(project, scan(context, root, mode))

      flags[:check] ->
        run_check(project, prepare_scan(context, root, mode), root, scope_reason(flags))

      true ->
        run_mutation_testing(project, context, root, flags)
    end
  end

  defp scope_reason(flags), do: if(flags[:rerun], do: :rerun, else: flags[:since])

  defp run_mutation_testing(%Project{} = project, %Context{} = context, root, flags) do
    options = context.options
    since = scope_reason(flags)
    scope = Outcome.scope(flags, options)

    # Defer the per-mutant diff render (the build's dominant cost) when the active reporters need
    # diff text for survivors *alone* — re-derived at report time (`Mutare.Runner.Hydrate`). Set on
    # the context so both the scan (`Schema.build`) and the run (`run_with_schema`) see it. The
    # info commands (`--dry-run`/`--list-ignores`) use the un-flagged context above, so they keep
    # rendering eagerly (they describe *every* site).
    context = %{context | defer_site_code: defer_site_code?(options)}

    # A killed run keeps its reports: the partial report checkpoints the JSON/HTML reports as
    # results arrive, and a SIGTERM writes every report but SARIF from the results so far, then
    # halts with the status a SIGTERM death reports. Trapped before the scan, so a SIGTERM at
    # any point of the run exits non-zero; `begin/3` replaces the scan-time callback once the
    # schema and the live reporter exist. NOTES "A killed run keeps its reports".
    #
    # The event log opens first, before the scan, so its file holds this run's events alone from
    # the start.
    events = start_event_log(options)

    {:ok, partial} =
      PartialReport.start_link(options, &interrupted(&1, nil, nil, options, scope, events))

    sigterm = trap_sigterm(fn -> PartialReport.interrupt(partial) end)

    runner = fn schema, root, run_context, live, on_success ->
      # `scanned` before `begin/3`: a SIGTERM's `finish` counts the mutants once the scan has.
      if events, do: EventLog.scanned(events, schema)

      :ok =
        PartialReport.begin(
          partial,
          schema,
          &interrupted(&1, schema, live, options, scope, events)
        )

      Runner.run_with_schema(
        schema,
        root,
        observe(run_context, partial, events, schema),
        on_success
      )
    end

    # Stop checkpoints before the final reports overwrite them. A signal
    # during those writes can still end the run without committing progress.
    close = fn ->
      PartialReport.close(partial, fn _results ->
        if events, do: EventLog.interrupted(events)
      end)
    end

    try do
      mode = if flags[:rerun], do: :rerun, else: :record
      context = prepare_scan(context, root, mode)
      progress = context.progress

      run_compiled(project, context, root, since, runner, %{
        ok: fn run ->
          close.()
          Outcome.warn_poison_recovery(run)
          if flags[:rerun], do: IO.puts(:stderr, Rerun.summary(progress, run))

          Outcome.report(run, options, scope, fn ->
            PartialReport.complete(partial, fn ->
              Rerun.record(progress, run)
              if events, do: EventLog.finished(events, run, options)
            end)
          end)
        end,
        unchanged: fn schema ->
          if events, do: EventLog.scanned(events, schema)
          close.()

          publish_empty(context, root, schema, fn record ->
            if flags[:rerun], do: IO.puts(:stderr, Rerun.summary(progress, schema))

            Outcome.report_unchanged(schema, since, options, scope, fn ->
              PartialReport.complete(partial, fn ->
                record.()
                if events, do: EventLog.unchanged(events)
              end)
            end)
          end)
        end,
        error: fn reason, message ->
          close.()
          if events, do: EventLog.failed(events, reason, message)
        end
      })
    rescue
      # An abort the task renders as a clean failure (`@clean_aborts`, or a `Mix.Error` such as
      # `--strict-ignores`) ends the event log too, so a reader can tell it from a crash. A
      # runner error has written its own `finish` by now, and a failing gate raises after one;
      # the log keeps the `finish` it has.
      error in @event_log_aborts ->
        if events, do: EventLog.failed(events, :aborted, Exception.message(error))
        reraise error, __STACKTRACE__
    after
      if sigterm, do: System.untrap_signal(:sigterm, sigterm)
      GenServer.stop(partial)
      if events, do: EventLog.stop(events)
    end
  end

  # The `--events` writer, or `nil` when the run writes no events. A file that cannot be opened
  # aborts the run before it starts: an agent waiting on it would otherwise wait for nothing.
  defp start_event_log(%Options{events: nil}), do: nil

  defp start_event_log(%Options{events: path}) do
    case EventLog.start_link(path) do
      {:ok, events} ->
        events

      {:error, reason} ->
        Mix.raise("cannot write the events to #{path}: #{:file.format_error(reason)}")
    end
  end

  # The runner's hooks with the partial report, and the event log if there is one, listening.
  defp observe(run_context, partial, nil, _schema),
    do: PartialReport.observe(run_context, partial)

  defp observe(run_context, partial, events, schema) do
    run_context
    |> PartialReport.observe(partial)
    |> EventLog.observe(events, schema)
  end

  # The VM's own SIGTERM handler (`init:stop()`, exit status 0) runs after every trap, so the
  # trap must not return: `PartialReport.interrupt/1` halts. `nil` where the OS has no SIGTERM
  # to trap.
  defp trap_sigterm(fun) do
    case System.trap_signal(:sigterm, fun) do
      {:ok, id} -> id
      {:error, :not_sup} -> nil
    end
  end

  # A SIGTERM before the final reports, in the partial report's process, which halts after it.
  defp interrupted(results, schema, live, options, scope, events) do
    finish_live(live)
    Outcome.report_interrupted(results, schema, options, scope, "SIGTERM")
    if events, do: EventLog.interrupted(events)
  end

  # `--check`: the compile-only preflight. Scan + compile the metamutant (with the same
  # poison recovery a full run does), then stop before the baseline and per-mutant phase.
  # It answers "will this project's DSLs let Mutare build?" cheaply — the value on a
  # first run against an unfamiliar macro-heavy codebase, where the alternative is
  # discovering poison mid-run. Shares the scan/live prelude with the full run; only the
  # runner call and the reporting differ. Site diffs are never shown, so the scan defers
  # them (`defer_site_code: true`) to keep the render cheap.
  defp run_check(%Project{} = project, %Context{} = context, root, since) do
    context = %{context | defer_site_code: true}

    runner = fn schema, root, run_context, _live, on_success ->
      with {:ok, check} <- Runner.check_with_schema(schema, root, run_context) do
        {:ok, on_success.(check)}
      end
    end

    run_compiled(project, context, root, since, runner, %{
      ok: &Info.print_check(&1, project),
      unchanged: fn schema ->
        publish_empty(context, root, schema, fn _record ->
          Mix.shell().info(Outcome.unchanged_note(since))
        end)
      end,
      error: fn _reason, _message -> :ok end
    })
  end

  # Empty --check --rerun also relies on the progress read before the scan.
  # It verifies the selection but never calls the save callback.
  defp publish_empty(context, root, schema, publish) do
    case Rerun.with_empty_record(context.progress, root, context.options, schema, publish) do
      :ok -> :ok
      {:error, message} -> Mix.raise(message)
    end
  end

  # The shape both compile-backed runs share: scan with live progress, hand the schema to
  # `runner`, tear the live status block down before anything else prints (so the final
  # report / error lands on a clean terminal — the block lives on stderr). Let the runner
  # call `on_success` while it holds the sandbox lock. On failure tell `on.error` the
  # error's reason and message and raise with the message. The
  # `after` is the backstop for an unexpected raise inside the runner; `Live.finish/1` is
  # idempotent. A scan-time abort (a variant-label `Mutare.Ignore.SpecError`, or a
  # `--strict-ignores` failure) is already torn down inside `start_live_scan/3` before it
  # reaches here.
  #
  # A `--since` scan that found nothing on the changed lines is an answer, not a mistake —
  # a branch that touched only tests, docs or comments changes no code to mutate — so it
  # goes to `on.unchanged` instead of the runner, whose zero-sites abort is for a scope the
  # user named and got wrong. A configured path that exists nowhere is that mistake even
  # under `--since`, so it still reaches the abort. `--rerun` treats an exhausted
  # selection the same way as an empty diff.
  defp run_compiled(project, context, root, since, runner, on) do
    {live, schema, run_context} = start_live_scan(project, context, root)

    try do
      if unchanged?(schema, since, root, run_context) do
        finish_live(live)
        on.unchanged.(schema)
      else
        on_success = fn value ->
          finish_live(live)
          on.ok.(value)
        end

        case runner.(schema, root, run_context, live, on_success) do
          {:ok, value} ->
            value

          {:error, reason, detail} ->
            finish_live(live)

            message =
              Outcome.format_error(
                reason,
                detail,
                root,
                Sandbox.kept_path(root, run_context.options)
              )

            on.error.(reason, message)
            Mix.raise(message)
        end
      end
    after
      finish_live(live)
    end
  end

  defp unchanged?(_schema, nil, _root, _context), do: false

  defp unchanged?(schema, _since, root, context),
    do: Schema.count(schema) == 0 and Schema.missing_paths(root, context) == []

  # Tear the live reporter down, or nothing under `--quiet` (no reporter).
  defp finish_live(nil), do: :ok
  defp finish_live(live), do: Live.finish(live)

  # The shared scan/live prelude of a compile-backed run (`run_mutation_testing/4` and
  # `--check`): host-compile for `use` expansion, start the live reporter, scan with live
  # progress, announce + emit the scan-time warnings, and wire the runner's live hooks.
  # Returns `{live, schema, run_context}`. Callers set `context.defer_site_code` before
  # calling (it drives the `summarize_sites` decision below and the scan's render), then
  # own the `try/after` around the runner call and the `Live.finish` teardown.
  defp start_live_scan(%Project{} = project, %Context{} = context, root) do
    options = context.options

    # `--quiet` (`:quiet`) suppresses the live progress reporter entirely: no `Live`
    # process, none of its four hooks wired, so nothing is written to stderr as the
    # run proceeds (for CI / piped use). `nil` here threads through every `if live`
    # below; the runner/scan treat the unset hooks as no-ops, and the final +
    # machine reports are untouched.
    live = maybe_start_live(options)

    # The scan runs here, *before* the caller's `try/after` — so a scan-time abort (a
    # variant-label `Mutare.Ignore.SpecError` from `Schema.build`, a `--strict-ignores`
    # `Mix.raise` from `enforce_strict_ignores`, or a custom mutator/extension `throw`/exit)
    # would bypass that `Live.finish` and leave the live block dangling on the terminal. Own
    # the teardown here: tear it down on any non-successful exit — a raise, throw, or exit
    # alike — then re-raise as it was for `dispatch_with_options/2` to render
    # exception-shaped aborts as clean Mix failures. `finish/1` is idempotent, so the
    # caller's `after` remains a harmless backstop.
    try do
      scan_with_live(project, context, options, root, live)
    catch
      kind, reason ->
        finish_live(live)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # The scan body of `start_live_scan/3`, wrapped by its teardown guard. Returns
  # `{live, schema, run_context}` on success.
  defp scan_with_live(
         %Project{} = project,
         %Context{} = context,
         %Options{} = options,
         root,
         live
       ) do
    # Build the cheap per-site live `summary` only when the in-flight activity line will actually
    # consume it — which needs *both*:
    #   * an **animating** (ANSI/tty) reporter — a plain piped/CI run prints only leave-behind
    #     lines and drops `{:start, …}`, so the activity line, and the summary, are never shown; and
    #   * a **deferred** scan (`defer_site_code`) — the eager modes (`--verbose`, JSON/HTML) already
    #     carry `*_code`, so the activity line falls back to `describe/1` and the summary is redundant.
    # Everything else (`--quiet`, a pipe, an eager render) builds no summary and pays no `Macro` cost.
    summarize? = live != nil and Live.animating?(live) and context.defer_site_code
    context = %{context | summarize_sites: summarize?}

    # The scan (discovery + transform of every source) runs before the runner, so
    # we drive its live progress directly from here — `:on_scan` updates the block
    # per file. `clear/1` tears that block down before the count prints to stdout
    # so the two don't collide; the runner then redraws its own phases.
    if live, do: Live.phase(live, :scanning)
    on_scan = if live, do: &Live.scanned(live, &1)
    schema = Schema.build(root, %{context | on_scan: on_scan})
    if live, do: Live.clear(live)
    announce(schema, project, options)
    Diagnostics.surface(schema, options)

    # Wire the runner's live hooks (reporter/phase/start) now that the scan is done — the
    # scan drove `:on_scan` directly above; these drive the per-mutant phase. A distinct
    # binding (not a rebind of `context`) so it stays clear that the scan/announce above ran
    # on the unhooked context and only the runner + report see the hooked one.
    {live, schema, wire_live_hooks(context, live)}
  end

  # Compile before fingerprinting. A project-local mutator can arrive as
  # a resolved spec without its module having been loaded. Both the scan
  # and its progress must see the code this compilation puts on the path.
  defp prepare_scan(context, root, mode) do
    ensure_host_compiled(context.options, root)
    progress = if mode != :none, do: Rerun.open(root, context.options, mode == :rerun)
    %{context | progress: progress}
  end

  # The info commands scan without preparing a sandbox.
  defp scan(context, root, mode \\ :none) do
    Schema.build(root, prepare_scan(context, root, mode))
  end

  # Whether the run may defer per-mutant diff rendering — the build's dominant cost (rendering a
  # `Sourceror` diff for *every* mutant when only the displayed handful need it). Safe to defer
  # when every active reporter needs diff text for survivors **alone**: the default human report
  # and SARIF. `--verbose` leaves a line (with its diff) for *every* mutant as the run streams,
  # `--events` writes every mutant's replacement,
  # and `:json`/`:html` emit *every* mutant's replacement, so those render eagerly up front.
  # `Mutare.Runner.Hydrate` re-derives the deferred survivors' code at report time. Scoped to the
  # Mix task's known reporters; the library `Mutare.run/2` path never sets it (a custom `:reporter`
  # hook may read any result's code), so it stays eager.
  defp defer_site_code?(%Options{verbose: true}), do: false
  defp defer_site_code?(%Options{events: path}) when is_binary(path), do: false

  defp defer_site_code?(%Options{reporters: reporters}),
    do: Enum.all?(reporters, fn {format, _path} -> format in [:human, :sarif] end)

  # Start the live progress reporter unless `--quiet`. `nil` means "no live
  # reporter" — the Mix task leaves every `Live` hook unset and the run is silent
  # on stderr.
  defp maybe_start_live(%Options{quiet: true}), do: nil

  defp maybe_start_live(%Options{verbose: verbose}) do
    {:ok, live} = Live.start_link(verbose: verbose)
    live
  end

  # Point the runner's three live hooks at the `Live` server, or leave the `Run.Context`
  # untouched when there is no live reporter (`--quiet`, or the direct `Mutare.run/2` API).
  defp wire_live_hooks(context, nil), do: context

  defp wire_live_hooks(context, live) do
    %{
      context
      | reporter: &Live.report(live, &1),
        on_phase: &Live.phase(live, &1),
        on_start: &Live.started(live, &1)
    }
  end

  # Compile the host project so its own modules are loadable for in-process `use` expansion
  # (`Mutare.Transform.Uses`). `Mix.Task.run("compile")` only ever builds the **current** Mix
  # project (cwd), so it helps only when that project overlaps the copied tree — i.e. when the
  # target *is*/*contains*/*is contained by* the current project (`targets_current_project?/1`).
  # The literal `copy_root` can be `"."`, `"./"`, or the **absolute umbrella root** (the
  # documented `mix mutare apps/billing` form resolves to it), so we compare expanded paths, not
  # the string. A genuinely external-path target runs in *this* process with *its* deps absent,
  # so compiling here wouldn't help and its `use`s degrade to no-ops. Best-effort: a compile
  # failure never aborts the run (the metamutant still compiles later in the sandbox), and a
  # still-unloadable `use` is simply left unexpanded. Skipped entirely when `--no-expand-uses`.
  # `Mix.Task.run` runs `compile` at most once, so this is a no-op if mix already compiled.
  defp ensure_host_compiled(%Options{expand_uses: true}, root) do
    if targets_current_project?(root), do: Mix.Task.run("compile", [])
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp ensure_host_compiled(_options, _root), do: :ok

  # Does the copied tree overlap the current Mix project (cwd)? True when the two are equal or one
  # contains the other; false only for a disjoint external path. `mix` always loads the mix.exs in
  # cwd, so cwd is the current project root.
  defp targets_current_project?(root) do
    target = Path.expand(root)
    cwd = File.cwd!()
    target == cwd or within?(target, cwd) or within?(cwd, target)
  end

  # Is `path` at or below `ancestor`? (Both already absolute, no trailing slash from `Path.expand`.)
  defp within?(ancestor, path), do: String.starts_with?(path, ancestor <> "/")

  # Resolve the target path + `--app`/`--workspace` into copy-root and
  # mutate-scope. A bad `--app` (no matching umbrella app) or `MIX_EXS` raises
  # `ArgumentError`, surfaced as a clean Mix failure like the other resolution errors.
  # `Project.resolve/2` reads `MIX_EXS`, as it does for a programmatic run.
  defp resolve_project(target, flags) do
    Project.resolve(target, apps: parse_apps(flags), workspace: flags[:workspace] || false)
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  # `--app` is repeatable (`:keep`) *and* comma-separated, so `--app billing,web` and
  # `--app billing --app web` are equivalent — each occurrence contributes one or more
  # app names, accumulated in order. No `--app` (`[]`) means `nil`: "all apps".
  defp parse_apps(flags) do
    case Keyword.get_values(flags, :app) do
      [] ->
        nil

      csvs ->
        csvs |> Enum.flat_map(&String.split(&1, ",", trim: true)) |> Enum.map(&String.trim/1)
    end
  end

  # Resolve `.mutare.exs` + CLI flags into a validated `Mutare.Options`. An unknown
  # mutator or an unresolvable `--since` ref (from `Config`) and an invalid option (from
  # `Options.new/1`) all raise `ArgumentError`, surfaced here as a clean Mix failure.
  # `.mutare.exs` and `--since` resolve against the copy-root (the umbrella root for an
  # umbrella).
  defp resolve_options(%Project{} = project, flags) do
    project.copy_root
    |> Config.load()
    |> Config.merge(flags, project.copy_root)
    |> Options.new()
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  # --- output --------------------------------------------------------------

  defp announce(%Schema{} = schema, %Project{} = project, %Options{} = options) do
    files = schema.metamutants |> map_size()

    Mix.shell().info(
      "mutare#{CLI.scope_label(project)}: #{Schema.count(schema)} mutants" <>
        "#{cap_label(options)}#{stop_label(options)} across #{files} file(s)"
    )

    # The phase progress (compiling, baseline, coverage probe, then the per-mutant
    # loop) is shown live by `Mutare.Report.Live`, so we don't pre-announce it here.
    Mix.shell().info("")
  end

  # `--max-mutants` caps the run; the count above is already the (capped) number
  # we'll test, so note the cap so a small count isn't a surprise.
  defp cap_label(%Options{max_mutants: nil}), do: ""
  defp cap_label(%Options{max_mutants: n}), do: " (--max-mutants #{n})"

  # Neither `--max-survivors` nor `--time-budget` reduces the candidate count (every mutant is still
  # compiled in), but either may end the run early — the first once N survivors surface, the second
  # once the wall-clock budget elapses — so flag them up front rather than have the run stop
  # unexpectedly.
  defp stop_label(%Options{} = options), do: survivor_label(options) <> budget_label(options)

  defp survivor_label(%Options{max_survivors: nil}), do: ""

  defp survivor_label(%Options{max_survivors: n}),
    do: " (stop after #{n} survivor#{CLI.plural(n)})"

  defp budget_label(%Options{time_budget: nil}), do: ""
  defp budget_label(%Options{time_budget: budget}), do: " (time budget #{budget})"
end
