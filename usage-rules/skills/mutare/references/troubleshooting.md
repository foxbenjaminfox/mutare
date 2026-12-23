# Troubleshooting a Mutare run

Mutare's error messages usually name their fix; read the whole message before
acting. This page covers the causes that aren't obvious from the message alone.
`mix help mutare` has the matching options.

## "baseline suite is not green", but `mix test` passes

The baseline runs the suite against the metamutant with no mutant active, inside the
sandbox. Differences from a plain `mix test` that can break it:

- **Lifting shows through.** To mutate guards, head patterns, and clause structure,
  Mutare moves a function's clauses into generated functions behind a dispatcher
  that keeps the original name. Callers can't tell, but a test asserting a
  `FunctionClauseError`'s `function`/`arity`, an exact stacktrace frame, or
  `__ENV__.function` can. Prefer asserting the behaviour. Otherwise keep that
  function in place with `skip_lifting: [{Mod, :fun, arity}]` (or
  `--skip-lifting Mod.fun/arity`), which forgoes its guard, head-pattern, and
  clause-drop mutants. `mix help mutare`, "Troubleshooting baseline-only failures",
  has the details.
- **The sandbox lacks something the tests read.** The copy leaves out `.git` and
  anything outside the project root, including path dependencies that point outside
  it. A test that shells out to `git`, or reads a sibling directory, fails there.
- **Scheduler trimming.** Each run gets the schedulers divided by the worker count
  (the baseline too), so a timing-sensitive test can fail. Try `--schedulers all`,
  or better, remove the timing assumption.
- **A heap cap that is too small.** `--max-heap-mb` applies to the baseline as well,
  on purpose; raise it well above the suite's largest process.
- **A flaky test.** `--baseline-runs 2` makes flakiness explicit instead of
  intermittent. Fix the test: flakes also manufacture false kills later.
- **A bad kept sandbox.** A build artifact corrupted by an interrupted run. Delete
  the kept sandbox directory the message names; the next run rebuilds it from
  scratch. `--no-keep-sandbox` runs elsewhere and leaves the bad directory in place.

Dependencies are not fetched inside the sandbox. If the compile reports a dependency
problem, run `MIX_ENV=test mix deps.get` in the project. If the project compiles and
the run still fails, delete the kept sandbox directory the message names.

## The metamutant fails to compile

A mutant that the compiler rejects is attributed from the error, dropped as
`poisoned`, and the build retried, with a line of progress per round. When the error
can't be attributed (usually a macro that rejects an expression in an argument), the
run stops and prints a copy-pasteable `call_routes:` entry. Before a long run on an
unfamiliar project, run `mix mutare --check`, which finds all of this without running
any tests. For libraries with companion packages (Ecto, Phoenix, LiveView, Oban,
Gettext, Plug, Swoosh, Decimal), install the package rather than writing routes by
hand.

`--fail-on-poisoned` turns remaining poison into a CI failure. Poison from built-in
mutators on plain Elixir is a Mutare bug worth reporting.

## Many harness errors (`RuntimeError` in JSON)

A harness error is a run that reached no verdict. It is excluded from the score, and
`statusReason` carries the diagnostic. When most mutants have one:

- **Workers share state on disk.** All workers run in one sandbox, so a test that
  writes to a fixed path in the project or its `_build` collides with the same test
  in another worker. ExUnit's `@tag :tmp_dir` doesn't help: its path is derived from
  the test's name, and two workers can run the same test at the same time. Confirm
  with `--workers 1`, then give each OS process its own path, for example by
  including `System.pid()`. Every sandboxed run has `MUTARE_ACTIVE_MUTANT` set (to
  `0` for the baseline), which is how a project's config can tell it is under
  Mutare. PropCheck's counter-example file is a known case; Mutare's own `mix.exs`
  gives each process a private one:

  ```elixir
  propcheck: [
    counter_examples:
      if System.get_env("MUTARE_ACTIVE_MUTANT") do
        Path.join(File.cwd!(), "_build/propcheck-#{System.pid()}.ctex")
      end
  ]
  ```

- **Workers share a database.** Use `--partition-db` with one pre-created, migrated
  database per worker ("Database isolation across workers" in `mix help mutare`), or
  run `--workers 1`.
- **Mutare keeps one worker on `MIX_TEST_PARTITION=1`.** The project's `test` alias is
  one Mutare could not take apart (see "no coverage probe" under Slow runs), and such an
  alias may pass `--partitions`, which gives each worker a different slice of the tests.
  Make the alias readable, or state it with `test_alias:`, to get the workers back. To
  vary just the database, use a separate variable with `--partition-env`.
- **"partition N's kills may be false".** That partition's database (or whatever the
  partition variable selects) is likely missing or unmigrated, so its runs failed for
  reasons unrelated to the mutants and were counted as kills; the warning's last line
  shows how its tests failed with no mutant active. Fix it and rerun; the score from
  this run is inflated, which is why a `--min-score` the score clears fails anyway, with
  "cannot be checked against the required minimum". If the suite is flaky, a flake can trigger this too;
  `--kill-runs 2` makes the check (like every kill) require a repeat. With timeout
  confirmation enabled (the default), a timed-out check is repeated on its original
  partition without competing checks before the partition can be blamed.
- **"could not check partition N's kills".** A rerun of that partition's check reached
  no verdict (an infrastructure failure, as a harness error is), so its kills are
  unchecked: the run says nothing either way about that partition.
- **"... fail there and on partition 1 too".** The tests that killed that mutant fail
  with no mutant active when run as Mutare selects them, without the rest of the suite
  — they rely on another test file, or are flaky. Their kills may be false on every
  partition. Make them pass when run alone (or use `--kill-runs 2` if they are flaky).
- **Config derives a name from the checkout.** The sandbox is a copy under the
  system temp directory with no `.git`, so a database named from the project's path
  or git branch (one per worktree, say) comes out wrong or fails to resolve. Read
  `MUTARE_PROJECT_ROOT`, the original project's absolute path, when it is set
  (same section of `mix help mutare`).
- **The kept sandbox has gone bad.** Delete the directory the message names.

## "a test failed with this mutation active, then the run crashed"

The kill stands: a test failed before the crash. The crash is usually in the suite
rather than in Mutare. A formatter raised while printing the failure, and the run died
before anyone saw which test failed. ExUnit's own formatter does this for a failure
message that is not valid UTF-8, such as a custom `assert` message or `flunk` built from
raw bytes. The same test crashes plain `mix test` whenever it fails. The warning quotes
the crash. Fix it by making the message printable (`inspect/1` the bytes), not by
suppressing the mutant.

## Suspicious survivors

- **A survivor you think a test kills.** The default selection runs only the test
  cases that executed the mutant. In a stateful `async: false` module, a sibling test
  that never runs the line can still observe corrupted shared state; selection drops
  that sibling. Recheck with `mix mutare --line FILE:LINE --full`. If the kill
  appears, use `--per-file` for the project, or `test_selection: :coverage` in
  `.mutare.exs`.
- **A verdict that changes between runs.** Randomised tests (property tests
  especially) and load-dependent code such as timeout literals can catch a mutant on
  one run and miss it on the next. `--kill-runs 2` records a kill only if it repeats.

## Slow runs

- **Every mutant runs the whole suite, and the probe reports `coverage probe left no
  dump`.** No test helper Mutare wrapped ran to its end, so the probe recorded nothing.
  Mutare reads the test directories from `mix.exs`, so the usual cause is a `test_paths:`
  list in `.mutare.exs` that names none `mix test` loads: drop the list, or correct it. A
  test helper that halts the VM before its last line does the same, and so does a
  `mix.exs` whose `test_paths:` Mutare cannot follow into its copy of the project: one
  chosen from application config in an umbrella, or a fixed absolute path (build it with
  `Path.expand("…", __DIR__)` instead).
- **Every mutant runs the whole suite, and the run reports `no coverage probe, because
  …`.** Mutare reads the project's `test` alias so that it need not run it for every
  mutant, and this one it could not take apart: a function, tasks after `test`, several
  `test` entries, or an argument to `test` it does not let through (`--partitions`,
  `--formatter`, a path; the line names which). The alias then stays, and each mutant
  runs it whole. Write it as task strings ending in `test`
  (`test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]`), or leave the
  project's alias alone and state one for Mutare in `.mutare.exs` with `test_alias:`, in
  the same form. Where the line says Mutare could not evaluate `mix.exs` to read the
  alias (a project that names `test_paths:` in `.mutare.exs` for that reason), state
  `test_alias:` beside the paths (`["test"]` when it has no alias). The option covers
  the whole project: an umbrella whose apps need different setup keeps it in their
  `mix.exs` aliases. If the line names `test_alias: :keep`, the project chose to keep its
  alias whole (next entry), and the whole suite per mutant is the price.
- **Tests fail under Mutare that pass under `mix test`, in a project whose `test` alias
  sets something up.** Mutare runs the tasks before `test` once (once per partition
  under `--partition-db`), not before every mutant. A suite that relied on the alias to
  reset state between runs (`ecto.drop` then `ecto.create`, say) resets it in
  `test_helper.exs` instead. A setup task that fails stops the run and prints its output.
  The setup also runs in a `mix` of its own, so a suite that needs what a setup task
  leaves in the test VM (application env, a started process) fails the baseline, and the
  message ends by saying so. Prefer moving that work into `test_helper.exs`, which keeps
  test selection; `test_alias: :keep` in `.mutare.exs` keeps the alias whole instead, and
  every mutant then runs the whole suite.
- **Every mutant runs the whole suite, and the probe reports that it `ran <file> before
  any test helper Mutare wrapped`.** A helper or test script ran before recording
  began.
  Check that `test_paths:` includes every directory Mix uses in the sandbox,
  where `.git` is absent. An umbrella app may also choose its paths from application
  config, which Mutare does not load when it reads them. Choose the paths independently
  of config or name them in `.mutare.exs` with `test_paths: ["test", "spec"]` for a
  single app or `test_paths: [my_app: ["test", "spec"]]` for an umbrella.
- **Whole-suite runs are not narrowed, and the probe reports that it ran a file `in the
  suite of <app>, but Mutare read it as a test of <other app>`.** Mutare read one app's
  `test_paths:` differently from `mix test`, again usually through application config, so
  it cannot trust its own map of where each app's tests are. The mutants those tests cover
  run the whole umbrella; the same two fixes apply.
- **A warning says whole-suite runs that take in `<app>` run the whole umbrella.** A run
  narrowed to that app's test directories could change which tests run, so
  the mutants of that app, and of the apps it depends on, keep the whole umbrella where
  they need a whole-suite run. The warning names the cause. One is an app that sets
  `test_load_filters:` and spells a `test_paths:` entry otherwise than relative to the
  app: Mix asks the filters about each file as the path spells it, and a narrowed run
  spells it relative to the app. ExUnit filters can also persist
  across apps: an app whose own `test_helper.exs` assigns no `exclude:` (or `include:`)
  runs under the list an earlier app's helper left, and selecting only some apps can
  skip the helper that set or cleared it. Have that app's helper assign the list itself
  (`ExUnit.start(exclude: [...])`, an empty list included) and its runs are narrowed
  again. A broad run also keeps the whole umbrella if the owning app and its
  declared dependents would omit a known covering file. In that case check
  for a sibling that calls the app without declaring it in `deps`.
- **Mutants run the whole suite because `mix test` cannot run their covering test files
  by path** (a `↺` line says so). Usually the tests sit outside their umbrella app:
  `mix test` from the umbrella root cannot run a test file by path unless it is under
  `apps/<app>/`, so a shared test directory such as `test_paths: ["../../integration"]`
  costs per-mutant selection, and moving those tests under the app restores it. Avoid
  repeating the app prefix as in `apps/core/apps/core/spec/`, since Mix strips both
  copies. A path has the same cost anywhere if Mix parses a colon-separated part as a
  positive line number.
- **A mutant runs whole files despite having covering tests.** If the suite
  excluded tests, check whether two modules share a test name. Selecting that
  name can override tag exclusions, so Mutare keeps the file selection. Distinct
  names let it narrow to individual tests again. A suite that explicitly
  includes `:skip` also keeps whole files because a test name alone cannot
  override a skip tag.
- **Whole-suite fallbacks.** A mutant whose code runs in a process no test can be
  traced to runs the whole suite, after the tests that do cover it when they are few
  (a quarter of the suite's files at most): a kill there settles it. After the
  coverage probe, a `↺` line says how many
  mutants may. `--verbose` tags each line the whole suite decided `(whole suite)`,
  and the JSON marks it `testSelection: "suite"`. Application-supervised processes are
  the usual source, and so are browser-driven tests (Wallaby, Playwright): their
  requests run in server processes. In a Phoenix project using the Ecto SQL sandbox,
  listing `Mutare.Phoenix.Ecto` (from `mutare_phoenix_ecto`) under `:extensions`
  attributes each request to the test that sent it. So is work a test leaves running
  when it ends, such as a LiveView's `start_async` task that the test never waits for:
  a test that awaits it (`render_async/1`, or asserting on its result) lets its
  mutants narrow to that test. Narrowing the scope with `--only` helps; `--per-file`
  does not.
- **Timeouts.** The per-mutant cap defaults to 3 × the baseline's duration, or, for a
  mutant that runs only its covering test files, 3 × what a run of those files is
  estimated to take. Each timeout is confirmed by an uncontended re-run before it
  counts as a kill, so a hang costs two caps. With many timeouts, that dominates. The
  derived cap never drops below 10 s, which sets it for a suite, or a selection, that
  runs in a few seconds; `--min-timeout` (in ms) lowers that floor while keeping the
  cap scaled. A fixed `--timeout` (in ms) replaces all of it with one cap for every
  mutant run, which has to allow for the slowest of them.
- **The coverage probe overruns its cap.** Use `--probe-timeout` (in ms) to give it
  more time. The probe runs the whole suite and records each hit, so its cap is
  independent of mutant timeouts. By default it gets 240 times a preceding baseline's
  duration, at least 100 s. A probe that runs first has no default cap.
- **More mutants than the job needs.** Scope first (`--only`, `--since`,
  `--mutators`), and bound the per-mutant phase with `--time-budget`. `--verbose`
  prints per-phase timing and a line per mutant with its duration.
- **A scan warning says `pattern_swap` exchanged only variables at most 10 places apart.**
  A pattern binds twelve or more variables in one tuple, list, map or binary, and
  swapping every pair of them would cost a run per pair. The pairs further apart were not
  generated, so they are untested: kills among the near pairs say nothing about them.
  Usually leave it. In a binary head of interchangeable bytes the distant pairs would
  repeat what the near ones show. Where each field has its own role and the pattern
  matters, `{:pattern_swap, max_distance: :infinity}` in `mutators:` (with
  `{:builtins, except: [:pattern_swap]}`) generates every pair; any `max_distance:`
  silences the warning.

## Umbrella projects

Run from the umbrella root, and choose apps with `--app billing,web`, `--workspace`,
or a positional `apps/billing`. A mutant that would otherwise run the whole suite
runs only the test suites of its own app and the apps that depend on it (`--verbose`
tags it `(app + dependents)`, the JSON `testSelection: "app"`).
