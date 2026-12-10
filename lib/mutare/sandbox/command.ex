defmodule Mutare.Sandbox.Command do
  @moduledoc """
  Decode what a `mix test` mutant run *did*, and orchestrate one typed run.

  Every mutant is exercised by its own `mix test` process (spawned by
  `Mutare.Sandbox.Command.Invocation`). This module implements the *decoding side* of the
  **exit-code contract** — reading a run's exit code and output into a mutant
  verdict — plus the one entry point that runs a mutant and hands back a typed
  `Mutare.Sandbox.Command.Result`. The neighbouring modules implement the rest of what was
  once one file:

    * `Mutare.Sandbox.Command.Exit` — the exit codes themselves and their by-code
      reading (`Exit.decode/1`), the leaf both sides of the contract read from.
    * `Mutare.Sandbox.Command.Invocation` — process execution, the environment a run
      gets (one builder per run option, from which the reserved variable set derives),
      and the watcher ASTs (the *producing* side of the timeout and owner-death codes).
    * `Mutare.Sandbox.Command.Output` — every pattern that reads `mix`'s human-readable
      output, including the discriminators used by `outcome/4` below.
    * `Mutare.Sandbox.CompilerOptions` — the env that speeds the one metamutant compile.

  ## The exit-code contract

  The codes themselves — and the total by-code reading, `decode/1` — live in the
  leaf `Mutare.Sandbox.Command.Exit`, which both the watcher ASTs (the producing
  side, in `Invocation`) and this module (the decoding side) read from.

  `outcome/4` refines `Exit.decode/1`'s ambiguous "anything else" case. The first
  refinement reads no output: the test bootstrap's failure witness
  (`Mutare.Sandbox.Command.FailureWitness`) records that a test failed, so a run that
  crashed afterwards — a formatter raising while it printed the failure takes `mix test`
  down at ExUnit's teardown, exit `1`, before Mix can exit with the failure code — is
  `:failed_then_crashed`, a kill. After an abnormal end the witness is evidence in one
  direction only: its absence decides nothing. A clean exit is another matter — the witness
  has seen the whole suite by then — so it also refines exit `0`: a run in which it saw no
  test run is `:no_test_ran`, not a pass, and one that did not load every test file its
  selection named, or run a test of every name it named, is `:selection_unrun`
  (`timed_test/4`, from the witness's census).

  The rest read the run's output (via the `Mutare.Sandbox.Command.Output`
  discriminators). Three recover *detected*-mutant cases from the
  otherwise-`:harness_error` bucket:

    * a mutation that broke the **test suite's** own compilation (it ran at the
      test modules' compile time) exits `1` with a test-script compile-error
      banner (`Output.suite_compile_error?/1`) — a kill, not infra.
    * a mutation that minted **unbounded atoms** (an unterminated search building a
      fresh `:"\#{x}_\#{i}"` per step) crashes the BEAM when the global atom table
      fills (`Output.atom_exhausted?/1`) — a resource-divergence exactly like a CPU-bound
      timeout (the suite can never pass with it), so also a kill. The VM aborts
      before the in-process timeout watcher can self-halt, which is why it surfaces
      here rather than as a clean `Exit.timeout/0`.
    * a mutation reachable from **application startup** stops `mix test` before it
      loads a single test: the sandbox selects the mutant in the `mix.exs` prefix,
      project evaluation fails (`Output.project_failure?/1`),
      runtime configuration raises (`Output.config_failure?/1`), or `app.start`
      raises and Mix exits `1` with `Could not start application …`
      (`Output.app_start_failure?/1`). The baseline
      boots the same sandbox green, so the mutation is what broke it — a kill, on the
      same reasoning as the suite-compile case. `Mutare.Runner.MutantRun` spends the
      boot-contention retry budget first, so only a *persistent* one is charged.

  A fourth refinement does **not** change the verdict — it stays a harness error —
  but *names a known-transient cause* so the runner can message and retry it
  better (`Output.boot_failure?/1` → `:boot_failure`): the sandbox node died **during
  boot** and its own diagnostic was erased by a secondary `:standard_error`
  failure (a torn-down IO device). This provides no verdict on the mutation: concurrent
  workers are contending on shared singletons at startup — so it is kept out of the
  score like any harness error, but it is recognised here so the engine stops
  pointing at output that can't help (the real cause is unrecoverable) and retries
  it harder (see `Mutare.Runner`).

  `timed_test/4` applies the `--exit-status` flag (`test_argv/1`), runs the mutant via
  `Mutare.Sandbox.Command.Invocation.timed_mix/4` with a fresh failure witness armed, and
  returns a typed `Mutare.Sandbox.Command.Result` decoded via `outcome/4`.

  ## Kill detection stops at the first failure

  A mutant is killed the moment *any* test fails — the verdict is killed-vs-survived,
  not *which* tests fail — so `timed_test/4` also forces `--max-failures 1`. ExUnit
  then stops scheduling tests at the first failure, which is a strict speedup on the
  kill path (the common case for a healthy suite) and changes nothing else: the
  exit-status path is driven solely by `failures > 0` (so one failure still exits
  `Exit.failure/0` → `:failed`), and an all-pass survivor run never reaches the cap,
  so it still runs the whole (selected) suite to confirm survival. This is the kill
  path *only* — the baseline (`Mutare.Runner.Baseline`, a whole-suite green check and
  the timing source) and the coverage probe (`Mutare.Runner.CoverageProbe`, which
  must run every test to capture coverage) bypass `timed_test/4` and are unaffected.
  """

  alias Mutare.TestSelection

  alias Mutare.Sandbox.Command.{
    Exit,
    FailureWitness,
    Invocation,
    Output,
    Result,
    RunDir,
    TestNames
  }

  # Startup work a per-mutant `mix test` can safely skip. The metamutant lib is compiled
  # **once** before any mutant runs and its sources never change between runs (the
  # one-compile invariant), so each per-mutant boot otherwise re-does pure-overhead checks:
  #
  #   * `--no-compile` — skip mix's compile-staleness scan (it `stat`s every source against
  #     the compile manifest only to find nothing changed). The beams are already present;
  #     `.exs` test scripts are still evaluated, so a mutation that breaks a *test file* at
  #     load time still surfaces as `:suite_compile_error` (a lib compile error can't happen
  #     per-mutant — the lib is built once).
  #   * `--no-deps-check` — deps are resolved/compiled at the one compile step and don't change.
  #   * `--no-archives-check` — installed archives don't change between runs.
  #
  # Pure overhead paid N times: a per-mutant run is process boot + the covering tests, and for
  # a fast suite that boot dominates (see NOTES "Skip redundant per-mutant `mix test` startup
  # work"). Applied to the per-mutant kill-detection path only — not the one-time baseline /
  # coverage probe, where the saving is negligible and a plain `mix test` is the conservative
  # authoritative check.
  @boot_skip_flags ["--no-compile", "--no-deps-check", "--no-archives-check"]

  @typedoc """
  What a `mix test` mutant run did, decoded from its exit status (and, for the
  last case, its output):

    * `:passed` — exit `0`, and the failure witness saw a test pass: every test passed
      despite the mutation.
    * `:no_test_ran` — exit `0`, and the failure witness started but saw no test run: every selected
      test was excluded, or none matched. A survivor is a mutant tests ran against and
      did not fail, so this reached no verdict. What `mix test --only` reports as "no test
      was executed".
    * `:selection_unrun` — would have been `:passed`, but the run did not run all of its
      selection (`ran_selection?/3`): Mix ran a slice of the files (a `test` alias passing
      `--partitions`, say), or a name the selection named matched no test. The mutant was
      not tested against the rest, so this reached no verdict either.
    * `:failed` — exit `Exit.failure/0`: a test failed (a clean ExUnit failure).
    * `:timeout` — exit `Exit.timeout/0`: the watcher self-halted an overrun.
    * `:harness_error` — any other exit: the suite never ran to a verdict (a
      compile error, a missing dependency, a filesystem race, an OS signal). Not
      a statement about the mutation — the harness itself failed.
    * `:suite_compile_error` — a refinement of `:harness_error`: the *test suite*
      failed to compile because the mutation broke code that runs at the test
      modules' compile time (a `Plug.Router` route macro calling a mutated
      `Plug.Router.Utils` helper, an `EEx`/`use`-time call, a compile-time
      `@attr` expression…). The mutation *was* detected — the suite can't even
      build with it — so the runner counts it as a kill, not an infra failure
      (see `outcome/4`).
    * `:atom_exhausted` — a refinement of `:harness_error`: the mutation made the
      program mint unbounded atoms and the BEAM aborted when the atom table filled.
      A resource-divergence like a timeout (the suite can never pass with it), so
      the runner counts it as a kill — see `outcome/4` and `Output.atom_exhausted?/1`.
    * `:app_start_failure` — a refinement of `:harness_error`: Mix refused to start
      the target's OTP application because the mutation broke project evaluation
      (`Output.project_failure?/1`), configuration
      (`Output.config_failure?/1`) or code reachable from `Application.start/2`
      (`Output.app_start_failure?/1`). The suite never ran, but
      the mutation *was* detected — the app can't even boot with it — so the runner
      counts it as a kill once the boot-contention retries are spent (see `outcome/4`
      and `Mutare.Runner.MutantRun`).
    * `:boot_failure` — a refinement of `:harness_error` that is **still not a
      kill**: the sandbox node died during boot and its own diagnostic was erased
      by a secondary `:standard_error` failure (`Output.boot_failure?/1`). A known-
      transient contention signature (concurrent workers stampeding shared
      services at startup), kept out of the score like any harness error but named
      so the runner messages it actionably and retries it harder.
    * `:sigkilled` — exit `Exit.sigkill/0`: the OS SIGKILLed the run. A harness
      error by verdict, but recognised so the runner *never* retries it: the
      dominant cause is the kernel OOM killer reaping a mutant made to allocate
      unboundedly, and re-running such a mutant re-detonates the same memory
      blowup on the host (see `Mutare.Runner` and the `:max_heap_mb` option).
    * `:failed_then_crashed` — a refinement of `:harness_error`: the failure witness
      saw a test fail, and the run then crashed before Mix could exit with the
      failure code (typically a formatter raising while printing the failure). The
      verdict was reached before the crash, so the runner counts it as a kill and
      warns about the crash (see `outcome/4`).
  """
  @type outcome ::
          :passed
          | :failed
          | :timeout
          | :harness_error
          | :suite_compile_error
          | :atom_exhausted
          | :app_start_failure
          | :boot_failure
          | :sigkilled
          | :failed_then_crashed
          | :no_test_ran
          | :selection_unrun

  @doc """
  Decode an exit status *refined by the run's failure witness and output* — the only
  place this contract looks past the exit code, and only to split one ambiguous case.

  The witness comes first. When it records a failed test (`:test_failed`), a run that
  exited off the contract is `:failed_then_crashed`: a test failed, so the mutation was
  detected, whatever ended the run afterwards. Its absence (`:none`) is no evidence there —
  the witness is a formatter, fed by casts, and can lose the race with a halting VM — so
  every other reading below is unchanged by it. After exit `0` it can lose no race (ExUnit
  stops its formatters, each having handled every event, before `mix test` returns), so a
  clean run whose witness started and saw no test finish (`:no_test`) is `:no_test_ran`. A
  missing witness is no evidence there either — the run had no test bootstrap — and leaves
  the pass a pass. One that did not run all of its selection — a test file it named, or a
  test of a name it named (`ran_selection?` false, from the witness's census,
  `ran_selection?/3`) — is `:selection_unrun`.
  A pass stands only for the tests that ran; a kill stands whatever else did not run.

  Exit `1` covers both a real harness failure (a missing dep, an infra compile
  error) *and* a mutation that broke the test suite's own compilation. They are
  indistinguishable by code, but they are not the same verdict: the latter means
  the mutation was *detected* (the suite can't build with it), so it is a kill,
  not an infra failure left out of the score.

  We can tell them apart because the metamutant lib is compiled **once** before
  any mutant runs (poison handled at baseline), so a *fresh* compilation error
  during a per-mutant `mix test` can't come from the lib — it can only be a
  re-evaluated `.exs` **test** file the mutation broke at load time. So when an
  otherwise-`:harness_error` run's output reports a compilation error in a test
  script (`Output.suite_compile_error?/1`), it is `:suite_compile_error`. A second
  refinement recovers `:atom_exhausted` — a VM abort from the mutation minting
  unbounded atoms (`Output.atom_exhausted?/1`), a detected resource-divergence. Both
  are kills. So is a third — `:app_start_failure` (`Output.app_start_failure?/1`) —
  where Mix refused to start the application because the mutation broke project evaluation
  (`Output.project_failure?/1`), configuration (`Output.config_failure?/1`), or code
  reachable from `Application.start/2`;
  the baseline boots the same sandbox green,
  so the mutation is what stopped it. A fourth — `:boot_failure`
  (`Output.boot_failure?/1`) — stays a harness error but names a known-transient
  boot-time contention crash, so the runner can message and retry it better.
  Everything else (a lib-file compile error, a missing dep, no marker at all) stays
  `:harness_error` — fail safe: an ambiguous failure is never a kill.

  The two boot markers are ordered `:boot_failure` first, deliberately. A node that
  died mid-boot with its own diagnostic erased is unambiguously infrastructure,
  whatever Mix printed on the way down; a `Could not start application` banner on its
  own is not. Startup contention that *does* reach Mix therefore still lands on
  `:app_start_failure` — which is why `Mutare.Runner.MutantRun` spends the dedicated
  boot-contention retry budget on it before recording the kill, rather than charging
  the first attempt.

  `:sigkilled` (exit `Exit.sigkill/0`) deliberately bypasses the output
  refinements: a SIGKILLed run's output is truncated wherever the kill landed, so
  matching output markers in it would be unreliable — and none of these markers'
  causes exits via SIGKILL anyway (a compile error exits `1`; atom exhaustion is
  the VM aborting itself). It bypasses the witness too: read as a kill, it would be
  re-run under `:kill_runs`, re-detonating the memory blowup a SIGKILL most often means.
  """
  @spec outcome(non_neg_integer(), String.t(), FailureWitness.t(), boolean()) :: outcome()
  def outcome(status, output, witness, ran_selection? \\ true) when is_binary(output) do
    case Exit.decode(status) do
      :harness_error ->
        cond do
          # Not read off the output, and first: a failed test is the verdict itself, and
          # whatever ended the run afterwards cannot undo it.
          witness == :test_failed ->
            :failed_then_crashed

          # These two kills come first: a detected mutation must never be masked by a
          # boot banner (they don't co-occur — a node dead at boot never compiled a
          # test script nor filled the atom table — but precedence is fail-safe).
          Output.atom_exhausted?(output) ->
            :atom_exhausted

          Output.suite_compile_error?(output) ->
            :suite_compile_error

          # The one place an infra marker outranks a kill, and deliberately so: a node
          # dead mid-boot with its own diagnostic erased is unambiguously infra, and
          # may well have printed Mix's banner on the way down. See the moduledoc.
          Output.boot_failure?(output) ->
            :boot_failure

          Output.app_start_failure?(output) or Output.config_failure?(output) or
              Output.project_failure?(output) ->
            :app_start_failure

          true ->
            :harness_error
        end

      :passed ->
        cond do
          witness == :no_test -> :no_test_ran
          not ran_selection? -> :selection_unrun
          true -> :passed
        end

      decoded ->
        decoded
    end
  end

  @doc """
  Build the `mix test` argv for a mutant kill-detection run from a test selection.

  Always prepends `test --exit-status #{Exit.failure()} --max-failures 1` plus the
  boot-skip flags `#{Enum.join(@boot_skip_flags, " ")}`:

    * `--exit-status #{Exit.failure()}` makes a clean test failure (a kill)
      distinguishable from a harness error — see the moduledoc.
    * `--max-failures 1` stops ExUnit at the first failure, since one failing test
      is enough to declare a kill (also see the moduledoc).
    * `#{Enum.join(@boot_skip_flags, " ")}` skip mix startup checks that are pure
      overhead under the one-compile invariant (the lib is built once, sources never
      change between runs) — see `@boot_skip_flags`.

  The selection stays typed until this boundary. Its file paths or app directories
  become arguments here, after the common flags; a `:tests` selection's names do not,
  since `timed_test/4` hands them over in a file (`Mutare.Sandbox.Command.TestNames`).
  `:no_coverage` has no command: it must be handled before execution. Pure, so the
  contract is unit-testable without spawning `mix`.
  """
  @spec test_argv(TestSelection.runnable()) :: [String.t()]
  def test_argv(selection) do
    ["test", "--exit-status", Integer.to_string(Exit.failure()), "--max-failures", "1"] ++
      @boot_skip_flags ++ selection_args(selection)
  end

  @doc """
  Run the suite against mutant `mutant_id`, wall-clock-timed, and return a typed
  `Mutare.Sandbox.Command.Result`.

  `selection` names the tests to run; `test_argv/1` serializes it to Mix arguments
  (forcing `--exit-status #{Exit.failure()}` and `--max-failures 1`). `opts` are the
  run options of `Mutare.Sandbox.Command.Invocation.mix/4` — `:cap` bounds an
  overrun via the watcher, `:max_heap_mb` caps the heap, `:schedulers` trims the
  run's scheduler threads, `:partition` carries the per-worker partition entry; `[]`
  sets none. `:failure_witness` is always set here, to a path in a directory this run alone
  uses (`Mutare.Sandbox.Command.RunDir`), and read back once the run ends; so is
  `:test_names`, for a `:tests` selection. The directory is removed with both.
  """
  @spec timed_test(
          Path.t(),
          TestSelection.runnable(),
          Mutare.RuntimeId.t(),
          Invocation.run_opts()
        ) ::
          Result.t()
  def timed_test(sandbox, selection, mutant_id, opts \\ []) do
    RunDir.with_dir(fn run_dir ->
      opts =
        Keyword.merge(opts,
          failure_witness: run_dir,
          test_names: test_names(selection, run_dir)
        )

      {ms, output, status} = Invocation.timed_mix(sandbox, test_argv(selection), mutant_id, opts)

      ran? =
        not Exit.success?(status) or
          ran_selection?(sandbox, selection, FailureWitness.census(run_dir))

      %Result{
        outcome: outcome(status, output, FailureWitness.take(run_dir), ran?),
        exit_status: status,
        output: output,
        duration_ms: ms
      }
    end)
  end

  @doc """
  Whether a run of `selection` in `sandbox` ran it, by the run's witness
  (`FailureWitness.census/1`): it loaded every test file the selection names
  (`loaded_selection?/3`), and ran each covering test name in its attributed file. A run's
  arguments do not say what it ran. Mix decides what a list of paths runs — a `test` alias
  passing `--partitions` runs a slice of it — and a name the coverage probe recorded may
  match no test now (a name built from data that differs from run to run), while the
  selection's other names still run.

  A whole-suite or per-app selection names no files, and is what Mix makes of it. Where the
  census cannot say (`selection_evidence/3`'s `:unknown`: an alias replaced the formatters)
  nothing can be told, and the answer is `true`, as before there was a census.
  """
  @spec ran_selection?(Path.t(), TestSelection.runnable(), FailureWitness.census()) ::
          boolean()
  def ran_selection?(sandbox, selection, census),
    do: selection_evidence(sandbox, selection, census) != :unrun

  @doc """
  What a run's census (`FailureWitness.census/1`) establishes about `selection`:

    * `:ran` — the run loaded every file the selection names and, of a `:tests` selection,
      ran a test of every name in one of them, excluding none of that name there.
    * `:unrun` — it left out a file, or a named test.
    * `:unknown` — it cannot say: there is no census, or the selection reaches into an
      umbrella app whose suite the witness did not see (an alias replaced its formatters),
      and nothing the census does hold already shows a file or a test left out. An app
      selection also has unknown evidence because it names directories whose membership Mix decides.

  A coverage selection carries each file with the names observed there. A run of a shared
  name vouches only for the selected file in which the census saw it run.
  """
  @spec selection_evidence(Path.t(), TestSelection.runnable(), FailureWitness.census()) ::
          :ran | :unrun | :unknown
  def selection_evidence(_sandbox, _selection, :unknown), do: :unknown

  # A directory selection carries no list of the files that Mix runs for it alone.
  # Even a complete census of a different invocation cannot establish that it ran them.
  def selection_evidence(_sandbox, {:app, _dirs}, _census), do: :unknown

  def selection_evidence(sandbox, selection, census) do
    files = Enum.map(selection_files(selection), &Path.expand(&1, sandbox))
    {observed, complete?} = observed_files(files, census.scopes)

    case match_files(observed, census.files) do
      {:ok, loaded} -> named_evidence(sandbox, selection, loaded, census, complete?)
      :missing -> :unrun
    end
  end

  defp observed_files(files, :all), do: {files, true}

  defp observed_files(files, scopes) do
    # Paths outside a witnessed app (including an alias we cannot resolve) are
    # uncertain. An observed app can still establish that its own file was omitted.
    # An app's directory is spelled as its VM's working directory, through no symlink,
    # which a sandbox path may not be: failing the spelling, a directory is matched as a
    # file is (`match_files/2`), by the directory itself.
    by_id = for {dir, witnessed?} <- scopes, id = identity(dir), into: %{}, do: {id, witnessed?}

    {observed, unknown} =
      Enum.split_with(files, &observed_directory?(Path.dirname(&1), scopes, by_id))

    {observed, files != [] and unknown == []}
  end

  defp observed_directory?(dir, scopes, by_id) do
    with :error <- Map.fetch(scopes, dir),
         :error <- Map.fetch(by_id, identity(dir)) do
      parent = Path.dirname(dir)
      parent != dir and observed_directory?(parent, scopes, by_id)
    else
      {:ok, witnessed?} -> witnessed?
    end
  end

  defp named_evidence(sandbox, {:tests, _, expected} = selection, loaded, census, complete?) do
    names = MapSet.new(TestSelection.names(selection))
    files = Map.values(loaded)

    # The launcher re-includes the union of names in every selected file, including
    # a same-named test the plain baseline excluded in another selected file.
    excluded? =
      Enum.any?(files, &(not MapSet.disjoint?(names, Map.get(census.excluded, &1, MapSet.new()))))

    cond do
      excluded? -> :unrun
      missing_name?(expected, loaded, census.tests, sandbox, complete?) -> :unrun
      complete? -> :ran
      true -> :unknown
    end
  end

  defp named_evidence(_sandbox, _selection, _loaded, _census, true), do: :ran
  defp named_evidence(_sandbox, _selection, _loaded, _census, false), do: :unknown

  defp missing_name?([{_, _} | _] = groups, loaded, ran, sandbox, _complete?) do
    Enum.any?(groups, fn {file, names} ->
      case Map.fetch(loaded, Path.expand(file, sandbox)) do
        {:ok, actual} ->
          tests = Map.get(ran, actual, MapSet.new())
          Enum.any?(names, &(not MapSet.member?(tests, &1)))

        :error ->
          # An unwitnessed app cannot say.
          false
      end
    end)
  end

  # For a caller selecting names across files without coverage attribution.
  defp missing_name?(names, loaded, ran, _sandbox, complete?) do
    complete? and
      Enum.any?(names, fn name ->
        not Enum.any?(loaded, fn {_, actual} ->
          MapSet.member?(Map.get(ran, actual, MapSet.new()), name)
        end)
      end)
  end

  @doc """
  Whether a run of `selection` in `sandbox` loaded every test file the selection names, as
  far as its census says (`ran_selection?/3`, asked of the files alone). A file is matched by
  the path the target's VM spelled it with, or failing that by the file itself: the VM spells
  a path through the real directory, which a sandbox path through a symlink does not.
  """
  @spec loaded_selection?(Path.t(), TestSelection.runnable(), FailureWitness.census()) ::
          boolean()
  def loaded_selection?(sandbox, {:tests, files, _names}, census),
    do: ran_selection?(sandbox, {:files, files}, census)

  def loaded_selection?(sandbox, selection, census),
    do: ran_selection?(sandbox, selection, census)

  defp match_files(files, loaded) do
    {matched, missing} =
      Enum.split_with(files, &MapSet.member?(loaded, &1))

    matched = Map.new(matched, &{&1, &1})

    if missing == [] do
      {:ok, matched}
    else
      by_id = for file <- loaded, id = identity(file), into: %{}, do: {id, file}

      Enum.reduce_while(missing, {:ok, matched}, fn path, {:ok, acc} ->
        case Map.fetch(by_id, identity(path)) do
          {:ok, file} -> {:cont, {:ok, Map.put(acc, path, file)}}
          :error -> {:halt, :missing}
        end
      end)
    end
  end

  defp selection_files({:files, files}), do: files
  defp selection_files({:tests, files, _names}), do: files
  defp selection_files(_whole), do: []

  # The file a path names, whatever directories it was reached through.
  defp identity(path) do
    case File.stat(path) do
      {:ok, %File.Stat{major_device: major, minor_device: minor, inode: inode}} when inode != 0 ->
        {major, minor, inode}

      _ ->
        nil
    end
  end

  # A `:tests` selection's names, written to a file in the run's private directory; any other
  # selection names no tests.
  defp test_names({:tests, _files, _names} = selection, run_dir) do
    path = TestNames.path(run_dir)
    TestNames.write!(path, TestSelection.names(selection))
    path
  end

  defp test_names(_selection, _run_dir), do: nil

  defp selection_args(:suite), do: []
  defp selection_args({:files, [_ | _] = files}), do: files
  defp selection_args({:app, [_ | _] = dirs}), do: dirs

  # The names travel in a file (`TestNames`), which `timed_test/4` writes and arms.
  defp selection_args({:tests, [_ | _] = files, [_ | _]}), do: files
end
