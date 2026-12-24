defmodule Mutare.Runner.CoverageProbe do
  @moduledoc """
  Select the test files to run for each mutant — coverage-driven test selection.

  The probe is a whole-suite run with no mutant active, so a green probe has also
  checked what `Mutare.Runner.Baseline` checks: `run_green/3` is that single run, timed,
  and `Mutare.Runner` uses it in place of the baseline when it can. `run/4` is the
  probe alone, after a plain baseline has confirmed the suite green and timed it, so
  it never green-checks or times anything.

  It is **one instrumented suite run**. The probe runs `mix test` once at baseline
  with the coverage-capture flag set, so the metamutant self-records — *in the test
  process, synchronously* — which mutant ids each test file covers, plus a
  process-agnostic aggregate of every id that ran at all (`Mutare.Coverage.Recorder`
  implements the capture, `Mutare.Coverage` reads the dump). No `:cover`, no per-file
  subprocess fan-out, and no async-formatter race that loses fast `async: false`
  modules' coverage.

  Three modes, set by `:test_selection`, a granularity ladder from safest/slowest to
  fastest — `:full` ⊃ `:coverage` ⊃ `:tests`:

    * `:tests` (default) — per mutant, run only the individual **test cases** that
      covered its line: its covering files, filtered to the covering tests' names
      (`Mutare.Sandbox.Command.TestNames`). Finer than `:coverage`: where `:coverage` runs a whole
      covering file, `:tests` runs just the tests in it that touched the line. It
      falls back to `:coverage`'s whole-file selection for any id whose coverage
      can't be pinned to runnable tests (`setup_all`/`on_exit`) or whose covering
      names could change which tagged tests run. The dump marks both in `wholefile`.
      Coverage from an unlabeled process still requires the whole suite.
    * `:coverage` — per mutant, run only the test *files* that covered its line (a
      `setup_all` attributes to its own module's file via the `__ex_unit__/2`
      stacktrace frame; a `Task` via its caller chain; a test-registered `on_exit`
      via its closure frame); a mutant whose code ran in an *unlabeled* process (a
      bare spawn, a `setup`-registered `on_exit` closure, or a `setup_all` whose work
      happened in a spawned `Task`) runs the whole suite — even if some file *also*
      attributes it, since that partial attribution would otherwise mask the
      unlabeled coverage and produce a false survivor. When some files do attribute
      it, and they are at most a quarter of the test files the whole-suite run would
      run (`scoped/4`), the mutant runs its whole covering files first, and the whole
      suite only if they do not kill it (a staged selection, `Mutare.TestSelection`).
      Both modes run whole files here to preserve the broad stage's test exclusions.
      A mutant that never ran at all is `:no_coverage` (skipped, and kept out of the
      score's denominator).
    * `:full` — no per-file selection: every covered mutant runs the whole suite,
      the rest are `:no_coverage`. Safest for suites with cross-file dependencies —
      including a `setup_all` with cross-module global side effects, which `:coverage`
      attributes to its own file only (see `Mutare.Coverage.Recorder`).

  ## `:tests` and the file-granular safety margin it trades away

  `:coverage` is file-granular on purpose: if any test in a file covers the line, the
  whole file runs — so a **sibling test that kills the mutant indirectly** (fails
  because a covering test in the same `async: false` module ran the mutated line and
  left corrupt shared state, without the sibling touching the line itself) is still
  run. `:tests` narrows to the covering tests only, dropping that sibling — so on a
  stateful, cross-test-dependent suite `:tests` can turn such a kill into a false
  survivor. It is the default on the assumption that suites are predominantly
  `async: true` with per-test-isolated state (where a sibling that never runs the
  line cannot observe the mutation, so nothing is lost); `:coverage` is the opt-out
  (`--per-file`) and `:full` the fully conservative escape hatch.

  The probe runs only where a sandbox `mix test` is the `test` task and nothing else:
  the project has no `test` alias, or one the sandbox replaced
  (`Mutare.Project.TestAlias`). Where the alias stays, `Mutare.Runner` takes no probe and
  every mutant runs the baseline's invocation (`{:run_all, %{cause: :test_alias}}`).

  Every name emitted is a test that actually ran in one of the included files during the
  probe. Should none of them match when the mutant runs (a name that varies between runs),
  no test runs, and the run reaches no verdict (`:no_test_ran`) rather than a survival. The
  selection carries each covering test with its module, and a clean run that did not run one
  of them reaches no verdict either (`:selection_unrun`,
  `Mutare.Sandbox.Command.ran_selection?/3`).

  And a name runs nothing the probe did not. Mix applies the names as one filter over every
  file it is given, and an included name wins over an excluded tag, so naming a covering
  test would also run a test of the same name that the suite's configuration excludes (an
  `:integration` test whose service is down, say), in the same file or another of the
  selection. Its failure would be recorded as a kill. The probe therefore notes the tests
  each suite excluded, by file (`Mutare.Coverage`'s `excluded`), and a mutant one of whose
  covering files excludes a test that shares a covering test's name runs its covering files
  whole, under the suite's own filters. So does a mutant covered from a file whose
  exclusions the probe could not establish: it reads them off ExUnit's own filter decision
  and keeps them only where they add up to ExUnit's count of excluded tests. A run says
  when that happened (`unknown_exclusions/1`, a `--verbose` line), since nothing else
  tells whole files run for this reason from whole files run by design.

  A name alone cannot unskip a test either. When a suite explicitly includes `:skip`, the
  probe keeps whole files for what its tests cover (`Mutare.Coverage`'s `wholefile`), so
  that Mix does not replace that inclusion with the names.

  Coverage is advisory, never authoritative. Anything uncertain — a non-zero
  probe exit, an unreadable dump, missing capture tables, or tests that ran before
  recording began — degrades to run-all (`{:run_all, degrade}`, the reason attached):
  we never skip a mutant on doubt. If Mutare read `test_paths:` differently from
  `mix test`, an earlier helper or even an entire umbrella app's suite can run
  before any test helper Mutare wrapped. Its coverage
  is missing, so its mutants would be filed `:no_coverage` and its tests left out of the
  other mutants' selections. A valid empty dump means none of
  the emitted mutants ran; focused selection can legitimately leave the entire
  aggregate empty. But because run-all makes every covered mutant run the
  whole suite — prohibitive on a large project — a failed probe run is retried
  once before degrading: the baseline was green moments earlier, so a probe
  failure is usually a flaky test, and one extra suite run is cheap next to a
  whole run's selection quality. The probe run is wall-clock capped for the same reason: a
  pathological interaction between the coverage capture and the target's hot loops must
  degrade to run-all, not hang the whole run at the probe stage. `:probe_timeout` sets the
  cap. By default `cap/2` scales it from a preceding plain baseline, independently of
  the per-mutant timeouts. A probe that stands for the baseline has no time to derive
  one from, and is uncapped unless `:probe_timeout` is set, as a baseline is.

  Every path into "run the whole suite" is loud. The selection's `summarize/1` counts
  whole-suite runs apart from narrowed ones and carries the run-all reason, and
  `broad_ids/1` names the mutants concerned, so `Mutare.Runner`'s `{:coverage_done, …}`
  event lets `Mutare.Report.Live` say so in every mode but `--quiet` and mark each such
  mutant as it runs — a silent whole-suite run reads as a hang, or as Mutare being slow.
  """

  alias Mutare.{Coverage, Schema, Selector, TestSelection}
  alias Mutare.Coverage.Recorder
  alias Mutare.Sandbox.Command.{Exit, Invocation, Output}
  alias Mutare.Sandbox.Paths

  require Logger

  # How many times the probe run may be attempted in total (1 + retries). The
  # baseline was confirmed green moments before the probe, so a failed probe is
  # far more often a flaky test than anything systematic — and degrading to
  # run-all on one flake makes *every* covered mutant run the whole suite, which
  # on a large project can make the run de facto infeasible. One retry buys back
  # that whole class of degradations for the price of one extra suite run.
  @probe_attempts 2

  @typedoc """
  What the probe decided for one mutant: a whole suite, whole files, particular
  tests, or no coverage; and, once `scoped/4` has narrowed it, an umbrella app's suite.
  Until then a suite decision retains any known covering files, which the app's scope
  must hold.
  """
  @type outcome :: TestSelection.covered() | :no_coverage

  @typedoc """
  Why the probe degraded to run-all (`t:selection/0`): the probe run exited non-zero
  (`:probe_failed`, with its exit status), it overran its wall-clock cap
  (`:probe_timed_out`, with the cap in ms), it exited green but its dump was
  unreadable (`:dump_unreadable`, with `Mutare.Coverage.read_dump/2`'s error), or the
  dump names test files that ran before recording began (`:unrecorded_tests`). One
  cause is not the probe's: `:test_alias`, set by `Mutare.Runner` where the project keeps
  a `test` alias Mutare could not take apart, and no probe ran. Data, not text:
  `Mutare.Report.Live.Lines` renders it, and the API caller reads it.
  """
  @type degrade ::
          %{cause: :probe_failed, exit_status: non_neg_integer()}
          | %{cause: :probe_timed_out, cap_ms: pos_integer()}
          | %{cause: :dump_unreadable, error: term()}
          | %{cause: :unrecorded_tests, files: nonempty_list(String.t())}
          | %{cause: :test_alias, reason: Mutare.Project.TestAlias.reason()}

  @typedoc """
  What the probe decided for the whole run:

    * `{:run_all, degrade}` — coverage is unusable or uncertain (the probe failed, the
      dump couldn't be read, or capture tables were missing — `t:degrade/0` says which).
      Run *every* mutant against the whole suite — never skip on doubt.
    * `{:selective, outcomes}` — a per-mutant decision. `outcomes` is **total**:
      every mutant id maps to an explicit `outcome`, so a `:no_coverage` mutant
      is named, never implied by a missing key.
  """
  @type selection :: {:run_all, degrade()} | {:selective, %{pos_integer() => outcome()}}

  @typedoc """
  The test files whose excluded tests a probe could not establish (`Mutare.Coverage`'s
  `excluded`): how many, and, for those of a suite where the probe's reading of the filters
  did not add up to ExUnit's count, each distinct `{derived, counted}` pair. Under `:tests`,
  a mutant one of them covers runs its covering files whole.
  """
  @type unknown_exclusions :: %{
          test_files: non_neg_integer(),
          miscounts: [{non_neg_integer(), non_neg_integer() | nil}]
        }

  @all_known %{test_files: 0, miscounts: []}

  @typedoc """
  What the probe saw of the suite, or `:unknown` when it degraded to run-all and left no
  dump to read it from: `files`, each test file it loaded with the directory of the app
  whose suite loaded it, `suites`, each app's directory with the test directories its suite
  used, and `unnarrowable`, the apps whose suite a narrowed run could not reproduce, each
  with why (see `Mutare.Coverage`).
  """
  @type tests_ran ::
          %{
            files: %{Path.t() => Path.t()},
            suites: %{Path.t() => [Path.t()]},
            unnarrowable: %{Path.t() => Coverage.unnarrowable()}
          }
          | :unknown

  @doc """
  The probe's wall-clock cap in ms, given the plain baseline's time (if any) and
  `:probe_timeout`. An explicit cap wins even before a baseline.

  The probe runs the whole suite and records at every site. A mutant may run just
  one test, and even the plain baseline skips the readiness read at each site.
  Recording took up to 182× the idle time in a hot loop (NOTES "Whether a run is
  the probe is part of its selection"). Allow 240× and keep the 100 s floor for
  small suites.
  """
  @spec cap(non_neg_integer() | nil, pos_integer() | nil) :: pos_integer() | nil
  def cap(_plain_ms, ms) when is_integer(ms) and ms > 0, do: ms
  def cap(nil, nil), do: nil
  def cap(plain_ms, nil) when is_integer(plain_ms), do: max(plain_ms * 240, 100_000)

  @doc """
  Build the per-mutant test selection (see `t:selection/0`), with the coverage it was
  decided from (`nil` under run-all).

  Never fails: every uncertainty degrades to the conservative run-all. The
  green check and timing live in `Mutare.Runner.Baseline`, which runs first.

  `opts` are the probe run's options (`t:Mutare.Sandbox.Command.Invocation.run_opts/0`):
  a fixed `:partition` entry (e.g. `MIX_TEST_PARTITION=1`) when `:partition_env` is
  on, so the partitioned suite finds a valid database (the probe is a single
  sequential run, so one fixed partition suffices — `Mutare.Runner.Partitions`); the
  `:max_heap_mb` cap; the mutants' `:schedulers` trim, so the probe executes what a mutant
  run will (a suite may branch on the scheduler count, and ExUnit's concurrency follows it);
  and a `:cap` (ms, or `nil` for uncapped) bounding the probe's
  wall clock via the same injected self-halt watcher a per-mutant run uses — an
  overrun exits `Mutare.Sandbox.Command.Exit.timeout/0` and degrades to run-all
  like any other non-zero probe exit (see the moduledoc). The probe adds its own
  `:coverage` option; `[]` (the default) sets nothing else. `:attempts` (default
  #{@probe_attempts}) is how many times a failed probe run may be attempted in all — fewer
  when a probe run has already failed before this one.
  """
  @spec run(Path.t(), Schema.t(), :tests | :coverage | :full, keyword()) ::
          {selection(), Coverage.t() | nil}
  def run(sandbox, %Schema{} = schema, mode, opts \\ [])
      when mode in [:tests, :coverage, :full] do
    # Absolute paths: an umbrella runs each app's suite with cwd = the app dir, so
    # the dump must land at one fixed place and the test-file paths must be
    # normalised against the sandbox root, not whichever app is running.
    root = root(sandbox)
    dump = Path.join(root, Recorder.dump_file())
    {attempts, opts} = Keyword.pop(opts, :attempts, @probe_attempts)

    with :ok <- attempt_probe(sandbox, root, dump, opts, attempts),
         {:ok, coverage} <- Coverage.read_dump(dump, Mutare.RuntimeId.index(schema.sites)) do
      {select(mode, schema, coverage), coverage}
    else
      {:error, %{cause: _} = degrade} ->
        {{:run_all, degrade}, nil}

      {:error, {:unrecorded_tests, files}} ->
        {{:run_all, %{cause: :unrecorded_tests, files: files}}, nil}

      {:error, error} ->
        {{:run_all, %{cause: :dump_unreadable, error: error}}, nil}
    end
  end

  @doc "What `coverage` leaves unknown of the tests its suites excluded (`t:unknown_exclusions/0`)."
  @spec unknown_exclusions(Coverage.t() | nil) :: unknown_exclusions()
  def unknown_exclusions(nil), do: @all_known

  def unknown_exclusions(%Coverage{loaded_files: files, excluded: excluded}) do
    unknown = for {file, _app} <- files, not match?(%{^file => %MapSet{}}, excluded), do: file

    miscounts =
      for file <- unknown,
          {:miscounted, derived, counted} <- [Map.get(excluded, file)],
          uniq: true,
          do: {derived, counted}

    %{test_files: length(unknown), miscounts: Enum.sort(miscounts)}
  end

  @doc """
  The probe run as the run's green check: one attempt, timed, that stands for the baseline
  when it passes.

  A probe is a whole-suite run with no mutant active, so a green one has checked what
  `Mutare.Runner.Baseline` checks. Returns `{:ok, ms, coverage}` — the coverage `select/3`
  decides from — when the run exits green and its dump reads back, else `{:not_green, why}`:
  `:overran` when the run hit its `:cap`, `:failed` for a red suite or an unusable dump, which
  the caller tells apart by running the plain baseline. `ms` includes the capture's overhead,
  which grows with the number of instrumented mutants the suite executes. Takes the same
  options as `run/4`.
  """
  @spec run_green(Path.t(), Schema.t(), Invocation.run_opts()) ::
          {:ok, non_neg_integer(), Coverage.t()} | {:not_green, :overran | :failed}
  def run_green(sandbox, %Schema{} = schema, opts \\ []) do
    root = root(sandbox)
    dump = Path.join(root, Recorder.dump_file())

    {micros, {_output, status}} = :timer.tc(fn -> run_probe(sandbox, root, dump, opts) end)

    with {:status, true} <- {:status, Exit.success?(status)},
         {:ok, coverage} <- Coverage.read_dump(dump, Mutare.RuntimeId.index(schema.sites)) do
      {:ok, div(micros, 1000), coverage}
    else
      {:status, false} ->
        if overran?(status, opts[:cap]), do: {:not_green, :overran}, else: {:not_green, :failed}

      {:error, _unusable} ->
        {:not_green, :failed}
    end
  end

  @doc """
  What `coverage` says the probe saw of the suite (`t:tests_ran/0`): `:unknown` with no
  coverage, as under run-all.
  """
  @spec tests_ran(Coverage.t() | nil) :: tests_ran()
  def tests_ran(nil), do: :unknown

  def tests_ran(%Coverage{} = coverage),
    do: %{
      files: coverage.loaded_files,
      suites: coverage.suites,
      unnarrowable: coverage.unnarrowable
    }

  @doc """
  `selection` as it will run, once the umbrella scopes are known: each whole-suite run
  narrowed to its mutant's app and that app's dependents (`Mutare.TestSelection.narrow_to_app/3`,
  `scopes` from `Mutare.Project.app_test_scopes/5`), and each staged selection kept staged only
  where its first stage is small next to the run it stands before: its files at most a quarter
  of the test files (`loaded_files`, the probe's census, each with its app) the broad stage would run. A whole-suite
  kill stops at its first failure, so what it costs over a first-stage kill is loading, and
  running ahead of the killer, the files the first stage leaves out; a survivor pays for the
  first stage on top of the whole suite. Run-all passes through: it is narrowed per mutant as
  it runs. Pure.
  """
  @spec scoped(selection(), Schema.t(), %{optional(atom()) => [Path.t()]}, %{
          Path.t() => Path.t()
        }) :: selection()
  def scoped({:run_all, _degrade} = selection, _schema, _scopes, _loaded_files), do: selection

  def scoped({:selective, outcomes}, %Schema{sites: sites}, scopes, loaded_files) do
    files = Map.new(sites, &{&1.id, &1.file})

    narrowed =
      Map.new(outcomes, fn {id, outcome} ->
        {id, TestSelection.narrow_to_app(outcome, Map.fetch!(files, id), scopes)}
      end)

    # Many mutants share a broad stage (an umbrella app's scope), and counting its files
    # walks the census: once per distinct stage, not per mutant.
    broad_sizes =
      for({_id, {:staged, _first, broad}} <- narrowed, uniq: true, do: broad)
      |> Map.new(&{&1, broad_size(&1, loaded_files)})

    {:selective,
     Map.new(narrowed, fn {id, outcome} -> {id, worth_staging(outcome, broad_sizes)} end)}
  end

  defp worth_staging({:staged, {:files, files}, broad} = staged, broad_sizes) do
    if length(files) * 4 > Map.fetch!(broad_sizes, broad),
      do: broad,
      else: staged
  end

  defp worth_staging(outcome, _broad_sizes), do: outcome

  defp broad_size(:suite, loaded_files), do: map_size(loaded_files)

  defp broad_size({:app, dirs}, loaded_files) do
    Enum.count(loaded_files, fn {file, _app} ->
      Enum.any?(dirs, &String.starts_with?(file, String.trim_trailing(&1, "/") <> "/"))
    end)
  end

  @doc """
  Summarise a `t:selection/0` for display (the `{:coverage_done, …}` phase event
  `Mutare.Report.Live` renders): how many mutants run under each `Mutare.TestSelection` shape —
  `tests`, `files`, `suite` (an umbrella app's narrowing of one included) — versus were
  skipped as `no_coverage`. A whole-suite
  run under `:tests`/`:coverage` is the slowdown nobody asked for, so it is counted
  apart, never folded into a "covered" total. `{:run_all, degrade}` (coverage unusable
  or uncertain) carries no per-mutant counts — every covered mutant runs the whole
  suite — so its counts are zero, `run_all?` is true, and `degrade` says why. Pure (no
  IO), so it is unit-testable without a probe run.
  """
  @spec summarize(selection()) :: %{
          tests: non_neg_integer(),
          files: non_neg_integer(),
          suite: non_neg_integer(),
          staged: non_neg_integer(),
          no_coverage: non_neg_integer(),
          run_all?: boolean(),
          degrade: degrade() | nil
        }
  def summarize({:run_all, degrade}),
    do: %{
      tests: 0,
      files: 0,
      suite: 0,
      staged: 0,
      no_coverage: 0,
      run_all?: true,
      degrade: degrade
    }

  def summarize({:selective, outcomes}) do
    counts =
      Enum.reduce(outcomes, %{tests: 0, files: 0, suite: 0, staged: 0, no_coverage: 0}, fn
        {_id, {:staged, _first, _broad} = selection}, acc ->
          acc |> Map.update!(:staged, &(&1 + 1)) |> Map.update!(count(selection), &(&1 + 1))

        {_id, selection}, acc ->
          Map.update!(acc, count(selection), &(&1 + 1))
      end)

    Map.merge(counts, %{run_all?: false, degrade: nil})
  end

  @doc """
  The ids whose run is the whole suite (`:suite`, or its umbrella app's narrowing of it),
  staged or not, in a selective selection — what
  the live display marks in flight, so a run that takes fifty times its neighbours is
  explained on the line that shows it. `:all` under run-all. Pure.
  """
  @spec broad_ids(selection()) :: :all | MapSet.t(pos_integer())
  def broad_ids({:run_all, _degrade}), do: :all

  def broad_ids({:selective, outcomes}),
    do: for({id, selection} <- outcomes, broad?(selection), into: MapSet.new(), do: id)

  @doc """
  Does `selection` hold a whole-suite run — run-all, or any whole-suite or app outcome,
  staged or not (`:full` mode's covered mutants; an id covered from an unlabeled process)?
  `Mutare.Runner` reads the umbrella dependency graph (a Mix boot) only when it does,
  since that graph narrows nothing else. Pure.
  """
  @spec broad_runs?(selection()) :: boolean()
  def broad_runs?({:run_all, _degrade}), do: true

  def broad_runs?({:selective, outcomes}),
    do: Enum.any?(outcomes, fn {_id, selection} -> broad?(selection) end)

  defp broad?(selection), do: shape(selection) in [:suite, :app]

  # The counter a selection adds to: an app's run is its umbrella's narrowing of a whole-suite
  # one, which the summary's `app_scoped?` says apart.
  defp count(selection) do
    case shape(selection) do
      :app -> :suite
      shape -> shape
    end
  end

  defp shape(selection), do: TestSelection.shape(selection)

  @doc """
  Widen to the whole suite each file-level outcome naming a test file `routable?` rejects:
  one `mix test` cannot run by its path (`Mutare.Project.test_file_routable?/4`). Returns
  the selection and how many outcomes it widened, which the live display explains apart
  from the whole-suite runs coverage itself asked for. Run-all passes through. Pure.
  """
  @spec route(selection(), (Path.t() -> boolean())) :: {selection(), non_neg_integer()}
  def route({:run_all, _degrade} = selection, _routable?), do: {selection, 0}

  def route({:selective, outcomes}, routable?) do
    routed = Map.new(outcomes, fn {id, outcome} -> {id, route_outcome(outcome, routable?)} end)
    widened = Enum.count(outcomes, fn {id, outcome} -> widened?(outcome, routed[id]) end)
    {{:selective, routed}, widened}
  end

  # A staged selection runs the whole suite either way: losing its first stage widens nothing.
  defp widened?({:staged, _first, _broad}, _routed), do: false
  defp widened?(outcome, routed), do: routed != outcome

  defp route_outcome({:files, files} = outcome, routable?),
    do: if(Enum.all?(files, routable?), do: outcome, else: TestSelection.suite(files))

  defp route_outcome({:tests, files, _names} = outcome, routable?),
    do: if(Enum.all?(files, routable?), do: outcome, else: TestSelection.suite(files))

  defp route_outcome({:staged, {:files, files}, :suite} = outcome, routable?),
    do: if(Enum.all?(files, routable?), do: outcome, else: TestSelection.suite(files))

  defp route_outcome(outcome, _routable?), do: outcome

  # Run the probe, retrying a failed attempt while attempts remain; `:ok` on a green
  # run, else `{:error, degrade}` naming why (`t:degrade/0`). A cap overrun
  # (`overran?/2`) is NOT retried: the overrun is systematic — the retry
  # would just burn another full cap and overrun again. Each attempt clears the
  # dump first: `ExUnit.after_suite/1` writes it even for a failing suite, so a
  # failed attempt can leave a partial dump the next read must not trust.
  defp attempt_probe(sandbox, root, dump, opts, attempts_left) do
    {output, status} = run_probe(sandbox, root, dump, opts)

    cond do
      Exit.success?(status) ->
        :ok

      not overran?(status, opts[:cap]) and attempts_left > 1 ->
        Logger.warning(
          "coverage probe exited #{status} (the baseline was green, so likely a flaky test); " <>
            "retrying (#{attempts_left - 1} left) rather than degrading to run-all selection"
        )

        attempt_probe(sandbox, root, dump, opts, attempts_left - 1)

      true ->
        # The baseline already confirmed the suite green, so a non-zero probe is
        # unexpected — and degrading to run-all (every covered mutant runs the whole
        # suite) is a big slowdown. The reporter gets the headline through the returned
        # degrade (`{:coverage_done, …}`); the probe's own output — the diagnostic, too
        # long for a status line — is logged here, and is all a caller with no reporter
        # (`--quiet`, the direct API) sees.
        Logger.warning(
          probe_failure(status, opts[:cap]) <>
            "; falling back to run-all selection " <>
            "(every covered mutant runs the whole suite). Probe output:\n#{Output.output_tail(output, 15)}"
        )

        {:error, degrade(status, opts[:cap])}
    end
  end

  defp degrade(status, cap) do
    if overran?(status, cap),
      do: %{cause: :probe_timed_out, cap_ms: cap},
      else: %{cause: :probe_failed, exit_status: status}
  end

  # Only an armed watcher overruns: an uncapped suite that exits with the watcher's code
  # did so itself, and failed like any other.
  defp overran?(status, cap), do: is_integer(cap) and Exit.timed_out?(status)

  # The root the probe's test files are made relative to, inside its VM: the sandbox through
  # no symlink, since the VM spells each test file through the real directory, and a parent
  # through a symlink (a macOS temp dir) would leave every path absolute, matching no file the
  # selection names.
  defp root(sandbox), do: Paths.resolve(sandbox)

  # One instrumented baseline run: the metamutant self-records coverage. A non-zero
  # exit means the dump may be partial (for example `max_failures` can abort before
  # later files run), so the caller treats it as uncertainty → retry/run-all
  # (`attempt_probe/5` owns that policy). The `:coverage` run option carries the
  # dump path and the path-normalisation root (`Invocation.environment/2`).
  defp run_probe(sandbox, root, dump, opts) do
    File.rm(dump)
    Invocation.mix(sandbox, ["test"], Selector.baseline(), [{:coverage, {dump, root}} | opts])
  end

  # Name the overrun case explicitly: "exited 124" hides that the probe was
  # halted by its own cap, which is the one failure whose remedy (`:probe_timeout`)
  # differs from an ordinary suite failure.
  defp probe_failure(status, cap) do
    if overran?(status, cap) do
      "coverage probe overran its #{cap}ms cap and was halted " <>
        "(set `:probe_timeout` / --probe-timeout if the instrumented suite is legitimately slow)"
    else
      "coverage probe exited #{status}"
    end
  end

  @doc """
  Compute the per-mutant `t:selection/0` from an already-decoded coverage dump.

  The pure core of `run/4` (no IO): given the `mode`, the `Mutare.Schema` (for the
  total id list), and a valid `Mutare.Coverage.t()`, it returns a **total**
  `{:selective, outcomes}`. An empty aggregate marks every mutant `:no_coverage`;
  `run/4` handles probe failures and unusable dumps before selection. Exposed so
  the mode reconciliation — including `:tests` narrowing and its whole-file/whole-suite
  fallbacks — is unit-testable without spawning a probe.

  A whole-suite mutant some files also cover is staged here wherever it can be
  (`Mutare.TestSelection.staged/1`); `scoped/4` keeps the staging only where it is worth it.
  """
  @spec select(:tests | :coverage | :full, Schema.t(), Coverage.t()) ::
          {:selective, %{pos_integer() => outcome()}}
  def select(mode, %Schema{} = schema, coverage) do
    # Even a broad run needs its known covering files. Index the hits once
    # instead of scanning every file for every mutant, including in :full.
    by_id =
      for {file, ids} <- coverage.by_file, id <- ids, reduce: %{} do
        acc -> Map.update(acc, id, [file], &[file | &1])
      end

    outcomes =
      Map.new(schema.sites, fn %{id: id} ->
        {id, outcome(mode, id, Map.get(by_id, id, []), coverage)}
      end)

    {:selective, outcomes}
  end

  # Per id:
  #   * never ran (not in the aggregate) → `:no_coverage`;
  #   * no file attributes it, or `:full` → the whole suite, with whatever files are known
  #     to cover it: a lower bound on what any app selection must run;
  #   * ran in an unlabeled process (a bare spawn / a `setup`-registered `on_exit`
  #     closure / a `setup_all` whose work ran off-stack in a `Task`) → whole
  #     suite. This dominates attribution on purpose: an id can be attributed to
  #     file A (a test there touches the line) *and* be covered via an unlabeled
  #     process. Trusting the partial attribution would run only A and miss the
  #     unlabeled killer — a false survivor. Running A *first* is another matter: a
  #     kill there is a kill, and only a mutant A does not kill needs the whole
  #     suite, so an id some file attributes is staged (`TestSelection.staged/1`).
  #   * otherwise → only the files that attributed it (a `setup_all` attributes to
  #     its own module's file via the `__ex_unit__/2` stacktrace recovery, and a
  #     test-registered `on_exit` via its closure frame, so neither is forced to
  #     whole-suite — see `Mutare.Coverage.Recorder`).
  #
  # `:tests` refines that last decision: it narrows a whole-file selection to the individual
  # covering tests when — and only when — every attribution of the id is a concrete,
  # runnable test (the id is not in `wholefile`). A staged kill must also be a kill under
  # the broad stage's filters. Including a name can re-include an excluded test of the same
  # name in another module, so stages keep the whole covering files and the suite's own
  # filters.
  defp outcome(mode, id, files, coverage) do
    cond do
      not MapSet.member?(coverage.aggregate, id) ->
        :no_coverage

      files == [] or mode == :full ->
        TestSelection.suite(files)

      MapSet.member?(coverage.unlabeled, id) ->
        TestSelection.staged(TestSelection.files(files))

      mode == :tests and not MapSet.member?(coverage.wholefile, id) ->
        named_selection(files, id, coverage)

      true ->
        TestSelection.files(files)
    end
  end

  # The covering tests by name — unless a name would run more than the probe saw. Mix takes
  # the names as one filter over every file it is given, and an included name wins over an
  # excluded tag: a test the suite's configuration excludes runs once a covering test
  # shares its name, in the same file or another of the selection. That test never ran in
  # the probe, so nothing says it passes with no mutant, and tests excluded by default are
  # the ones that need what is not there: its failure would be recorded as a kill. Where
  # any covering file excludes such a test, or its exclusions are not known, the files run
  # whole, under the suite's own filters.
  defp named_selection(files, id, coverage) do
    groups =
      for file <- files, do: {file, Enum.to_list(get_in(coverage.test_names, [file, id]) || [])}

    names = for {_file, tests} <- groups, {_module, name} <- tests, into: MapSet.new(), do: name

    if Enum.all?(files, &names_run_only_covering?(coverage.excluded, &1, names)),
      do: TestSelection.covering_tests(groups),
      else: TestSelection.files(files)
  end

  defp names_run_only_covering?(excluded, file, names) do
    case excluded do
      %{^file => %MapSet{} = out} -> MapSet.disjoint?(out, names)
      _unknown -> false
    end
  end
end
