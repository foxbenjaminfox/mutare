defmodule Mutare.Runner.Stream do
  @moduledoc false
  # The per-mutant run loop, extracted from `Mutare.Runner`: stream every site through
  # `Mutare.Runner.MutantRun.run/2` across `:workers` partition lanes, collect in source order,
  # and report each result the collector **accepts** — stopping early at the Nth survivor
  # (`--max-survivors`) or when the wall-clock budget (`--time-budget`) elapses, whichever fires
  # first (draining, never killing, in-flight runs). `confirm_timeouts/2` is the sequential,
  # uncontended re-run that settles a provisional streamed `:timeout` (`:confirm_timeouts`).
  # `deadline/1` reads the budget once, as the phase begins. Both passes take the
  # `Mutare.Runner.RunCtx` — the partition pool, deadline, hooks, and options all ride there — and
  # return results in source order. The stream says which condition stopped it, if either did.
  # Confirmation names the ids still pending when the budget ran out.

  alias Mutare.{Duration, Options, Result, Run}
  alias Mutare.Runner.{MutantRun, Partitions, RunCtx}

  # An accepted verdict is a Result. Only runs still awaiting confirmation
  # retain their command outcome and have yet to be reported.
  @type collected :: Result.t() | MutantRun.t()

  # Run every site concurrently (one partition slot per lane) and collect in source order,
  # reporting each accepted result — stopping early at the Nth survivor (`--max-survivors`) or
  # when a task launched after the wall-clock budget elapsed (`--time-budget`) skips its real
  # run, whichever comes first. Returns `{results, stopped}`: `:complete` where every site ran.
  @spec stream_and_collect(RunCtx.t(), [Mutare.Site.t()]) :: {[collected()], Run.stopped()}
  def stream_and_collect(%RunCtx{options: %Options{} = options} = ctx, sites) do
    # Set once the survivor cap is reached or the launch deadline has elapsed: tasks that start
    # *after* it skip their real run, letting the collector **drain** the rest of the stream cheaply
    # rather than halting it. Draining lets the already-in-flight `mix test` runs finish instead of
    # being killed mid-write — which used to leave a dying subprocess racing the sandbox/project
    # teardown (a flaky `File.rm_rf`). No extra mutant is actually run after the cap: at most the
    # in-flight stragglers (≤ one per worker, exactly as before) complete, and every later site comes
    # back a trivial skip.
    capped = :atomics.new(1, signed: false)
    deadline = ctx.deadline

    # The task body must not close over `ctx`: a task copies everything its closure and input
    # hold, and the `:tests` selection maps every mutant to its covering test names (128 MB on
    # a 6,777-test suite), so each task paid for a copy of the whole run's selection — and
    # draining an early stop's skipped remainder took minutes. Each task gets the context it
    # needs, built here in the collecting process.
    task_ctx = %{ctx | reporter: &unreported/1}

    sites
    |> Elixir.Stream.map(&{&1, for_site(task_ctx, &1)})
    |> Task.async_stream(
      fn {site, site_ctx} ->
        cond do
          :atomics.get(capped, 1) == 1 ->
            :capped

          past_deadline?(deadline) ->
            :atomics.put(capped, 1, 1)
            :capped

          true ->
            # No reporting here — that's the collector's call to make (this result may still be
            # discarded as a post-stop straggler). Hydration stays in the worker, where it
            # parallelises (NOTES "Deferred site-code hydration").
            MutantRun.run(site_ctx, site)
        end
      end,
      # `max_concurrency` is driven from the pool itself so it can never drift from
      # the token count: the pool's non-blocking checkout relies on one token per
      # concurrency lane. Falls back to `options.workers` when partitioning is off
      # (no pool). See `Mutare.Runner.Partitions`.
      max_concurrency: Partitions.max_concurrency(ctx.partitions, options.workers),
      ordered: true,
      timeout: :infinity
    )
    |> collect_until_stop(ctx, capped)
  end

  # `ctx` as one site's run reads it: the selection holds that site's entry alone. A run-all
  # selection is the same for every site and carries nothing per mutant.
  defp for_site(%RunCtx{selection: {:selective, outcomes}} = ctx, site),
    do: %{ctx | selection: {:selective, Map.take(outcomes, [site.id])}}

  defp for_site(%RunCtx{} = ctx, _site), do: ctx

  # A task's reporter: reporting is the collector's (`collect_until_stop/3`), and a reporter
  # can hold run-sized state (5.8 MB under `--events` on the same suite) a task would copy.
  defp unreported(_result), do: :ok

  # The monotonic instant the wall-clock budget (`--time-budget`) expires, or nil when unset. Read
  # once, here, so the clock starts as the per-mutant phase begins (compile/baseline/probe are not
  # charged against it — the budget is "how long to spend running mutants"). The string is already
  # validated by `Options`, so parsing cannot fail.
  def deadline(nil), do: nil

  def deadline(time_budget) do
    {:ok, ms} = Duration.parse(time_budget)
    System.monotonic_time(:millisecond) + ms
  end

  # Consume the ordered per-mutant result stream. With neither early-stop condition set we drain the
  # whole stream; otherwise we record results until the Nth `:survived` (`--max-survivors`) or until
  # a task reports that it skipped because the wall-clock budget had elapsed (`--time-budget`) —
  # whichever fires first — then signal `capped` (so tasks not yet started skip — see
  # `stream_and_collect/2`) and **drain the rest** rather than halting. Returns
  # `{results_in_source_order, stopped}`, naming the condition this collector saw first — the
  # one place that can tell the two apart, so nothing downstream infers it.
  #
  # Every accepted result is reported *here*, as the collector takes it, never in the worker that
  # produced it: only the collector knows whether a result survives the cap, so a worker-side report
  # emits live/verbose lines for stragglers that never reach `run.results`. Reporting from the
  # ordered collector also fixes the reported order (source order — the order the final report
  # prints) and leaves `:reporter` single-threaded; `:on_start` still fires from every worker, so
  # the live reporter stays a `GenServer`.
  #
  # Because the stream is consumed `ordered: true`, a survivor stop is deterministic: the Nth
  # survivor *in source order*, regardless of which worker finished first, so the reported survivors
  # are exactly the first N. The deadline is observed in the task body immediately before the real
  # run starts, rather than here, because `ordered: true` may buffer later completions while still
  # launching replacement tasks as worker slots free. That makes launch gating independent of ordered
  # result delivery. A complete run whose final result lands after the deadline stays complete: no
  # task skipped, so this collector never marks it partial.
  #
  # We drain (not halt) either way, so the in-flight `mix test` runs already started before the trigger
  # finish cleanly instead of being killed mid-write; their real results are discarded, and every
  # post-trigger site comes back as a cheap `:capped` skip. Draining is what keeps the sandbox/project
  # teardown from racing a dying subprocess. See NOTES "Early stop: survivor cap and time budget".
  defp collect_until_stop(stream, %RunCtx{options: %Options{} = options} = ctx, capped) do
    {acc, _survivors, stopped} =
      Enum.reduce(stream, {[], 0, :complete}, fn
        # A task that skipped its run. The survivor cap is set here, together with `stopped`, so
        # a skip this collector meets before any stop is a task that found the launch deadline
        # expired: the budget stopped the run, and the reported prefix is partial.
        {:ok, :capped}, {acc, survivors, :complete} ->
          {acc, survivors, :time_budget}

        # Past the stop: a later skip, or an in-flight straggler that finished its real run —
        # drain but discard, keeping the reported set to exactly the mutants evaluated before it.
        {:ok, _discarded}, {_acc, _survivors, stopped} = state when stopped != :complete ->
          state

        {:ok, %MutantRun{result: result} = run}, {acc, survivors, :complete} ->
          acc = [accept(ctx, run) | acc]
          survivors = survivors + survivor_count(result)

          if stop_now?(survivors, options.max_survivors) do
            :atomics.put(capped, 1, 1)
            {acc, survivors, :max_survivors}
          else
            {acc, survivors, :complete}
          end
      end)

    {Enum.reverse(acc), stopped}
  end

  # Report one accepted result. Under `:confirm_timeouts` a kill that needed a timeout is
  # *provisional* — the sequential confirmation pass (`confirm_timeouts/2`) re-runs it and
  # reports the final verdict, so no (possibly false) TIMEOUT line may land here. That is a
  # `:timeout`, and also a kill made over several `:kill_runs` attempts one of which timed
  # out, whatever the last attempt reported (`Result.relies_on_timeout?/1`).
  defp accept(ctx, run) do
    if ctx.options.confirm_timeouts and Result.relies_on_timeout?(run.result),
      do: run,
      else: MutantRun.report(run, ctx.reporter)
  end

  # Stop once the survivor cap is reached. The wall-clock launch budget is enforced in the task
  # body, where it cannot be hidden by ordered stream buffering.
  defp stop_now?(survivors, limit), do: limit != nil and survivors >= limit

  defp past_deadline?(nil), do: false
  defp past_deadline?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  # 1 for a survivor (`:survived`), 0 otherwise — the only status `--max-survivors`
  # counts. A timeout/atom-exhaustion is a kill, and no-coverage/ignored/poisoned/
  # harness-error reached no verdict, so none of those is an "unkilled" survivor.
  defp survivor_count(%Result{status: :survived}), do: 1
  defp survivor_count(_result), do: 0

  # A streamed `:timeout` is provisional (`:confirm_timeouts`, on by default): the cap
  # is scaled from an *uncontended* baseline, but the stream runs `:workers` mutants
  # wide — each a full BEAM — so a slow-but-finite run can overrun the cap without
  # hanging. Survivors are hit hardest: a kill exits at its first failing test
  # (`--max-failures 1`), while a survivor must run its *entire* selected set, so the
  # slowest honest runs are exactly the ones a contended cap falsely kills — and a
  # false `:timeout` is a false kill hiding a true survivor. So each timed-out mutant
  # is re-run here *sequentially* (no contention) with the same cap, and that verdict
  # recorded instead; only a repeat overrun stays `:timeout`. A genuine hang pays one
  # extra cap — cheap next to a silently wrong score. The same wall-clock deadline
  # used by the async stream gates this pass too: if the budget has elapsed, the
  # provisional timeout is reported as-is and no new `mix test` process starts. Runs
  # after the stream (and after a `--max-survivors` stop, whose drained stragglers
  # were discarded, not confirmed), so a confirmed survivor can push the reported
  # survivors past the requested cap — the honest reading of a run that was already
  # stopped early. With `:confirm_timeouts` off (`--no-confirm-timeouts`) the streamed
  # verdicts stand as reported.
  # Return exactly the IDs that still need confirmation. Any such ID
  # makes the run partial, and cannot supply a kill to a later rerun.
  @spec confirm_timeouts(RunCtx.t(), [collected()]) :: {[Result.t()], MapSet.t(pos_integer())}
  def confirm_timeouts(%RunCtx{reporter: reporter, deadline: deadline} = ctx, results) do
    count = Enum.count(results, &match?(%MutantRun{}, &1))

    if count > 0 and not past_deadline?(deadline) do
      ctx.on_phase.({:confirming_timeouts, count})
    end

    Enum.map_reduce(results, MapSet.new(), fn
      %Result{} = result, pending ->
        {result, pending}

      %MutantRun{} = provisional, pending ->
        if past_deadline?(deadline) do
          {MutantRun.report(provisional, reporter),
           MapSet.put(pending, provisional.result.site.id)}
        else
          confirmed = MutantRun.run(ctx, provisional.result.site)
          {MutantRun.report(confirmed, reporter), pending}
        end
    end)
  end
end
