defmodule Mutare.Runner.MutantRun do
  @moduledoc false
  # One mutant's test run, extracted from `Mutare.Runner`: `run/2` announces the site, checks out
  # a partition slot, and `classify/3` dispatches the `Mutare.Site` to the right outcome (a
  # poisoned/ignored short-circuit, a no-coverage skip, or a real run narrowed to its selected
  # tests), then `run_mutant/*` executes it with the retry/rerun policy — the general
  # `:harness_retries` budget, the dedicated boot-failure budget, the `:kill_runs` unanimous-kill
  # reruns — taking every per-outcome decision (which budget a retry draws on, what counts as a
  # kill, what to warn about, which `Mutare.Result` status to record) from
  # `Mutare.Runner.OutcomePolicy`. `MutantRun.Attempts` owns the pure transitions
  # between attempts. Stream calls `run/2` in the worker and `report/2` only when the
  # collector accepts its verdict, after timeout confirmation if needed.

  alias Mutare.{Result, Selector, Site, TestSelection}
  alias Mutare.Runner.{Caps, Hydrate, OutcomePolicy, Partitions, RunCtx, StageCheck}
  alias Mutare.Runner.MutantRun.Attempts
  alias Mutare.Sandbox.Command
  alias Mutare.Sandbox.Command.Output

  require Logger

  # Keep the deciding command's outcome until we know whether to warn. Neither
  # discarded stragglers nor overturned provisional kills reach the reporter.
  @enforce_keys [:result]
  defstruct [:result, :outcome]
  @type t :: %__MODULE__{result: Result.t(), outcome: Command.outcome() | nil}

  @doc """
  Run one mutant: announce its start (`on_start`), check out a partition slot for the run and
  its harness retries (`Mutare.Runner.Partitions`), classify + run it, and fill in a displayed
  survivor's deferred diff code before it reaches the reporter (a no-op hydrate on the eager
  path or a killed/no-coverage result — see `Mutare.Runner.Hydrate`). The one sequence both the
  async stream and the sequential timeout-confirmation pass share.
  """
  @spec run(RunCtx.t(), Site.t()) :: t()
  def run(%RunCtx{} = ctx, %Site{} = site) do
    ctx.on_start.(site)

    run =
      Partitions.with_slot(ctx.partitions, fn partition -> classify(ctx, site, partition) end)

    %{run | result: Hydrate.result(ctx.hydrate, run.result)}
  end

  @doc "Issue the accepted run's warning and report its verdict exactly once."
  @spec report(t(), (Result.t() -> term())) :: Result.t()
  def report(%__MODULE__{result: result, outcome: outcome}, reporter) do
    if outcome do
      case OutcomePolicy.warning(outcome) do
        :no_verdict -> warn_no_verdict(result, outcome)
        :contended_kill -> warn_contended_kill(result.site, result)
        :crashed_after_kill -> warn_crashed_after_kill(result.site, result)
        :none -> :ok
      end
    end

    reporter.(result)
    result
  end

  @doc """
  The tests `site`'s run selects, narrowed to its umbrella app — or `:no_coverage`, when
  the coverage probe found none that reach it. Every attempt and retry runs this one
  selection, or, staged, one of its stages; the result records the shape of the one whose
  run decided it (`Mutare.TestSelection.decided_by/2` recovers it). A selective selection
  arrives narrowed (`Mutare.Runner.CoverageProbe.scoped/4`); run-all is narrowed here.
  """
  @spec selection(RunCtx.t(), Site.t()) ::
          TestSelection.runnable() | TestSelection.staged() | :no_coverage
  def selection(%RunCtx{selection: {:run_all, _degrade}} = ctx, site),
    do: TestSelection.narrow_to_app(:suite, site.file, ctx.scopes)

  def selection(%RunCtx{selection: {:selective, outcomes}}, site) do
    case Map.fetch(outcomes, site.id) do
      {:ok, selection} ->
        selection

      # A failed probe has the explicit :run_all variant. A selective result is total;
      # a missing id contradicts that internal contract rather than expressing uncertainty.
      :error ->
        raise "selective coverage missed mutant ##{site.id} (#{Site.location(site)})"
    end
  end

  @doc "The invocation that decided a result, including which stage of a staged run."
  @spec deciding_tests(RunCtx.t(), Result.t()) :: TestSelection.runnable()
  def deciding_tests(ctx, result),
    do: ctx |> selection(result.site) |> TestSelection.decided_by(result.selection)

  # A file run alone can kill one mutant before a different, staged
  # mutant exposes that it fails without any mutation. Reconsider all
  # kills after the last check, including timeout confirmations.
  @spec contradicted_kills(RunCtx.t(), [Result.t()]) :: MapSet.t(pos_integer())
  def contradicted_kills(ctx, results) do
    failed = StageCheck.failed(ctx.stage_checks)

    if MapSet.size(failed) == 0 do
      MapSet.new()
    else
      # A kill was decided under its selection's cap, or under the run's where the
      # selection did not fit its own: which, the result does not say, and a selection
      # found not to fit since then answers for neither. A stage that fails alone under
      # either cap fails alone.
      for result <- results,
          Result.kill?(result.status),
          selection = deciding_tests(ctx, result),
          invocation = TestSelection.invocation_key(selection),
          cap <- possible_caps(ctx, selection),
          MapSet.member?(failed, {invocation, cap, result.partition}),
          into: MapSet.new(),
          do: result.site.id
    end
  end

  # `partition` is the run's partition slot (`nil` when partitioning is off), handed to every
  # attempt as its `:partition` run option and recorded on the result.
  defp classify(_ctx, %Site{poisoned: true} = site, _partition), do: skipped(site, :poisoned)
  defp classify(_ctx, %Site{ignored: true} = site, _partition), do: skipped(site, :ignored)

  defp classify(%RunCtx{} = ctx, site, partition) do
    case selection(ctx, site) do
      :no_coverage -> skipped(site, :no_coverage)
      selection -> run_mutant(ctx, site, selection, partition)
    end
  end

  defp skipped(site, status),
    do: %__MODULE__{result: %Result{site: site, status: status, duration_ms: 0}}

  # The executor alone owns time and jitter; Attempts returns a backoff decision.
  @boot_retry_base_ms 150
  @boot_retry_jitter_ms 350

  defp run_mutant(%RunCtx{} = ctx, site, selection, partition) do
    id = Mutare.RuntimeId.of(site)

    {result, selection} = run_stages(ctx, id, selection, partition)

    %__MODULE__{result: record(site, result, selection, partition), outcome: result.outcome}
  end

  # A staged selection's first stage, and its broad one only when the first did not decide:
  # a survivor, or no verdict a fresh run may get past (`OutcomePolicy.broaden?/1`), is the
  # broad stage's to decide, and so is a kill in a stage that does not pass alone with no
  # mutant (`StageCheck`), whether the stage fails alone or hangs. Any other kill, or a run
  # that must not be repeated, stands. A stage already known not to pass alone can decide
  # nothing, and is skipped.
  # Returns the deciding result, charged with both stages' time, and its stage.
  defp run_stages(ctx, id, {:staged, first, broad}, partition) do
    if StageCheck.failed?(ctx.stage_checks, {first, cap(ctx, first), partition}),
      do: run_stages(ctx, id, broad, partition),
      else: try_first(ctx, id, first, broad, partition)
  end

  defp run_stages(ctx, id, selection, partition) do
    {result, _cap} = run_capped(ctx, id, selection, partition)
    {result, selection}
  end

  defp try_first(ctx, id, first, broad, partition) do
    {first_result, cap} = run_capped(ctx, id, first, partition)

    if OutcomePolicy.broaden?(first_result.outcome) or
         (OutcomePolicy.kill?(first_result.outcome) and
            not passes_alone?(ctx, {first, cap, partition})) do
      {result, _cap} = run_capped(ctx, id, broad, partition)
      {%{result | duration_ms: first_result.duration_ms + result.duration_ms}, broad}
    else
      {first_result, first}
    end
  end

  # Run as `unmutated/3` runs a selection, on the mutant's own partition slot: the answer
  # holds for that partition, and for the cap that decided the mutant's kill. The control
  # is capped as any run is (`run_capped/4`), so one that overruns the selection's own cap
  # says only that the estimate was short: the selection is loose, and the control made
  # again under the run's cap is the answer. A stage that is slow alone does not fail
  # alone, and a kill that did not need the cap stands under either. That answer is also
  # the one later kills of the stage ask for, decided as they are under the run's cap.
  defp passes_alone?(ctx, {selection, cap, partition} = stage) do
    StageCheck.green?(ctx.stage_checks, stage, fn ->
      {control, control_cap} = run_capped(ctx, Selector.baseline(), selection, partition)
      passed? = control.outcome == :passed

      if control_cap != cap,
        do:
          StageCheck.green?(ctx.stage_checks, {selection, control_cap, partition}, fn ->
            passed?
          end)

      passed?
    end)
  end

  # The cap `selection` runs under now: its own (`Mutare.Runner.Caps`), or the run's.
  defp cap(%RunCtx{caps: nil, cap: cap}, _selection), do: cap
  defp cap(%RunCtx{caps: caps}, selection), do: Caps.cap(caps, selection)

  # Every cap `selection` may have run under: its own and the run's.
  defp possible_caps(%RunCtx{caps: nil, cap: cap}, _selection), do: [cap]
  defp possible_caps(%RunCtx{caps: caps}, selection), do: Caps.possible(caps, selection)

  # One selection's run under its cap, and the cap that decided it. A selection's own cap
  # is scaled from an estimate, so an overrun of it is believed only where the selection
  # fits that cap with no mutant active (`Caps.fits?/3`: one such run per invocation, made
  # here, on this run's partition slot). Where it does not, the estimate was short: the
  # selection is loose from then on, and this run is made again under the run's cap, as
  # every run was before selections had caps. A run with no mutant that overruns is itself
  # that answer. A control that reaches no verdict has shown no fit either: what the
  # selection takes is still unknown, and loose is the answer that costs only time.
  defp run_capped(%RunCtx{} = ctx, id, selection, partition) do
    cap = cap(ctx, selection)
    result = run_attempts(ctx, id, selection, partition, cap)

    if cap < ctx.cap and overran?(result) and not fits?(ctx, id, selection, partition, cap) do
      again = run_attempts(ctx, id, selection, partition, ctx.cap)
      {%{again | duration_ms: result.duration_ms + again.duration_ms}, ctx.cap}
    else
      {result, cap}
    end
  end

  defp overran?(result), do: result.outcome == :timeout or result.earlier_timeout?

  defp fits?(ctx, id, selection, partition, cap) do
    if id == Selector.baseline() do
      Caps.loosen(ctx.caps, selection)
      false
    else
      Caps.fits?(ctx.caps, selection, fn ->
        control = run_attempts(ctx, Selector.baseline(), selection, partition, cap)
        OutcomePolicy.verdict?(control.outcome) and not overran?(control)
      end)
    end
  end

  # One selected run, including infrastructure retries and kill confirmations. Only
  # retry/confirmation decisions supply a next state; a terminal decision carries its result.
  defp run_attempts(%RunCtx{} = ctx, id, selection, partition, cap) do
    attempts = Attempts.new(ctx.options.harness_retries, ctx.options.kill_runs)
    run_attempt(ctx, id, selection, partition, cap, attempts)
  end

  defp run_attempt(%RunCtx{} = ctx, id, selection, partition, cap, attempts) do
    result =
      Command.timed_test(ctx.sandbox, selection, id, ctx.test_paths,
        cap: cap,
        max_heap_mb: ctx.options.max_heap_mb,
        schedulers: ctx.options.schedulers,
        project_root: ctx.project_root,
        project_file: ctx.project_file,
        partition: Partitions.slot_entry(ctx.partitions, partition),
        test_modules: ctx.test_modules
      )

    case Attempts.next(attempts, result) do
      {:retry, delay, next} ->
        if delay == :backoff, do: Process.sleep(boot_backoff_ms())
        run_attempt(ctx, id, selection, partition, cap, next)

      {:confirm, next} ->
        run_attempt(ctx, id, selection, partition, cap, next)

      {:done, result} ->
        result
    end
  end

  @doc """
  Run `selection` with no mutant active on partition `slot`, outside the pool, announcing
  and recording nothing. It runs as a mutant does — under the selection's cap, with the same
  boot and harness retries — and a failure, like a kill, must repeat on every one of the
  `:kill_runs` attempts, so a suite the user has called flaky is not believed broken on
  one failure. It asks whether partition `slot` itself works
  (`Mutare.Runner.PartitionCheck`), so it may run only while no pooled run holds `slot`,
  which is after the stream.
  """
  @spec unmutated(RunCtx.t(), TestSelection.runnable(), pos_integer()) :: Command.Result.t()
  def unmutated(%RunCtx{} = ctx, selection, slot) do
    {result, _cap} = run_capped(ctx, Selector.baseline(), selection, slot)
    result
  end

  defp record(%Site{} = site, result, selection, partition) do
    %Result{
      partition: partition,
      site: site,
      status: OutcomePolicy.status(result.outcome),
      earlier_timeout?: result.earlier_timeout?,
      duration_ms: result.duration_ms,
      output: result.output,
      exit_status: result.exit_status,
      selection: TestSelection.shape(selection)
    }
  end

  # Short jittered backoff before a boot-failure retry, so the concurrent workers
  # don't re-stampede shared services in lockstep on the same instant.
  defp boot_backoff_ms, do: @boot_retry_base_ms + :rand.uniform(@boot_retry_jitter_ms)

  # A run that reached no verdict (retries exhausted) is recorded out of the score —
  # but silence would hide infrastructure breakage behind a count buried in the
  # summary. Warn once, naming the mutant and its exit code, so it's actionable;
  # the full `mix` output stays on the `Mutare.Result` for inspection.
  #
  # A `:boot_failure` gets a *specific* message: its real cause is unrecoverable
  # from output (the boot crash erased its own diagnostic), so rather than send the
  # user to output that can't help, we name the actual fix — it is almost always
  # startup contention across concurrent workers.
  defp warn_no_verdict(%Result{site: site} = result, :boot_failure) do
    Logger.warning(
      "#{site_ref(site)} — the sandbox node died during boot " <>
        "(exit #{result.exit_status}). Its underlying error couldn't reach a torn-down " <>
        ":standard_error, so the cause is unrecoverable from the mutant's output. This is " <>
        "almost always resource/connection contention across concurrent workers at startup, " <>
        "which the engine already retries harder on its own — if it persists, lower --workers " <>
        "or partition shared services (--partition-db / --partition-env). Not counted as " <>
        "killed or survived."
    )
  end

  # A `:sigkilled` run also gets a *specific* message: exit 137 is the OS's, not
  # the suite's, and its signature cause is the kernel OOM killer reaping a mutant
  # made to allocate unboundedly. Deliberately not retried (see `OutcomePolicy`),
  # and the actionable mitigation — a per-process heap cap on the sandbox runs —
  # is named here.
  defp warn_no_verdict(%Result{site: site} = result, :sigkilled) do
    Logger.warning(
      "#{site_ref(site)} — the OS killed the run with SIGKILL " <>
        "(exit #{result.exit_status}). This is usually the kernel OOM killer: a mutation can " <>
        "make code allocate without bound (e.g. a dropped guard turning a function " <>
        "unconditionally self-recursive), exhausting memory in well under a second. Not " <>
        "retried — a deterministic blowup would just re-detonate on this machine — and not " <>
        "counted as killed or survived. To contain such mutants, cap the sandbox runs' " <>
        "per-process heap with --max-heap-mb <mb> (a runaway then dies as an ordinary, fast " <>
        "test failure instead of endangering the host)."
    )
  end

  # The selection named tests, and none of them ran: the coverage probe saw them run, so they
  # are excluded now, or no longer carry the names it recorded (a name built from something
  # that differs from run to run).
  defp warn_no_verdict(%Result{site: site}, :no_test_ran) do
    Logger.warning(
      "#{site_ref(site)} — no test ran: the tests the coverage probe saw cover this mutant " <>
        "were all excluded, or matched none of the names it recorded (a test whose name " <>
        "changes from run to run, say). Not counted as killed or survived."
    )
  end

  # The run passed, but did not run all of its selection: a test module of a file it named,
  # or a test it named.
  defp warn_no_verdict(%Result{site: site}, :selection_unrun) do
    Logger.warning(
      "#{site_ref(site)} — the run passed, but did not run every test the coverage probe " <>
        "saw cover this mutant: Mix ran a slice of the files it was given (a `test` alias " <>
        "passing --partitions, say), or a covering test did not run under the name the probe " <>
        "recorded (a test whose name changes from run to run, say). Not counted as killed " <>
        "or survived."
    )
  end

  defp warn_no_verdict(%Result{site: site} = result, _outcome) do
    Logger.warning(
      "#{site_ref(site)} failed at the harness level " <>
        "(exit #{result.exit_status}) — the suite never reached a verdict (a compile error, " <>
        "a missing dependency, or a filesystem/lock race). Not counted as killed or survived; " <>
        "see the mutant's output to diagnose the sandbox."
    )
  end

  # Not a harness error — a kill — but a *silent* one: no test failed, so the
  # survivor diff a user would normally read has no failing test behind it. Say what
  # happened, once, so a startup kill is never mistaken for a mis-scored infra blip.
  # `:app_start_failure` is the one contended kill; another would need its own message.
  defp warn_contended_kill(%Site{} = site, result) do
    Logger.warning(
      "#{site_ref(site)} — the target's application would not start with this " <>
        "mutation active (exit #{result.exit_status}), and kept refusing across the " <>
        "boot-contention retries. `mix test` boots the app before it loads a single test, " <>
        "so a mutation reachable from project evaluation, runtime configuration, or " <>
        "Application.start/2 stops the " <>
        "run there. The baseline boots the same sandbox green, so this counts as killed, " <>
        "not as a harness error."
    )
  end

  # A kill with a broken run behind it. The kill is sound — a test failed before the crash —
  # but the crash usually lives in the user's suite (a formatter that cannot print a failure
  # message, such as one that is not valid UTF-8), and it hides that failure's report from
  # everyone, so name it rather than let the kill swallow it. No report carries a kill's
  # output, so the warning quotes the crash's salient line itself.
  defp warn_crashed_after_kill(%Site{} = site, result) do
    crash =
      case Output.salient_line(result.output) do
        nil -> ""
        line -> ": #{line}"
      end

    Logger.warning(
      "#{site_ref(site)} — a test failed with this mutation active, then the run crashed " <>
        "before mix test could report it (exit #{result.exit_status})#{crash}. Counted as " <>
        "killed. A formatter that raises while printing a failure (ExUnit's own does on a " <>
        "message that is not valid UTF-8) is the usual cause, and then plain mix test " <>
        "crashes the same way whenever that test fails."
    )
  end

  # The `file:line:column: mutant id` prefix shared by the warnings above.
  defp site_ref(%Site{} = site), do: "#{Site.location(site)}: mutant #{site.id}"
end
