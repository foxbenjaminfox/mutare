defmodule Mutare.Runner do
  @moduledoc """
  Compile once, then run the suite once per mutant in a fresh OS process.

  The flow protects the one-compile invariant: we compile the sandbox a single time, run the tests as a baseline to ensure it passes, then launch one `mix test` process per mutant with `MUTARE_MUTANT_NAMESPACE` and `MUTARE_ACTIVE_MUTANT` set to its file and its id within that file. Sources never change between runs, so mix's incremental compiler finds nothing to rebuild — the per-mutant cost is process boot plus the suite (only up to the first failure for a kill), never recompilation.

  The compile step distinguishes Mix dependency validation from actual compile-poisoning. A dependency failure returns `:dependency_failed` immediately: dropping mutant ids cannot repair copied dependency state, so it never enters poison recovery. The Mix task then points remediation at the original project rather than the disposable sandbox. The compile also carries a wall-clock cap (`:compile_timeout`, default 30 minutes, `nil` to disable): a config-hosted sibling of the per-mutant timeout watcher self-halts a pathological compile, surfaced as `:compile_timed_out` — likewise never fed to poison recovery, since there is no error to attribute and a rebuild cannot make an oversized compile faster.

  `run/2` returns `{:ok, %Mutare.Run{}}`: the `Mutare.Schema` that was run, the list of per-mutant `Mutare.Result`s, the sandbox path, the baseline run's wall-clock in milliseconds, and whether an early-stop condition (`:max_survivors` or `:time_budget`) stopped the run early.

  ## Baseline + coverage probe

  Before the per-mutant loop the suite must pass with no mutant active, and a per-mutant test selection (`Mutare.Runner.CoverageProbe`) picks the test files each mutant needs (or marks it `:no_coverage`). One run usually does both: the coverage probe is itself a whole-suite run with no mutant active, so when it passes it stands for the baseline, and its time is the yardstick for the per-mutant cap. The plain, uninstrumented baseline (`Mutare.Runner.Baseline`) runs when that is not enough: when the probe fails (a red suite aborts, while coverage, being advisory, degrades to running everything), when `:baseline_runs` asks for a flakiness check, and when some mutant's selection is the whole suite, whose cap the probe's capture overhead would inflate. The baseline can be run more than once (`:baseline_runs`) to catch a flaky suite: runs that disagree abort with `:baseline_flaky` rather than let a flaky test manufacture false mutant kills. A consistently red baseline attempt can also be retried (`:baseline_retries`, default 0) to survive startup/load flakes without weakening `:baseline_runs`' mixed-outcome check. See those modules for the selection modes.

  A project's `test` alias is read, not run for every mutant (`Mutare.Project.TestAlias`). The tasks it holds before `test` run once, ahead of the baseline, on each partition the mutants may use, and a failure there aborts with `:test_setup_failed`; every `mix test` after that runs the `test` task with the alias's arguments. The setup therefore runs outside the VM of the tests, and a baseline that fails after it carries a note saying so (`TestAlias.red_baseline_note/1`). An alias Mutare could not take apart, or one `.mutare.exs` says to keep (`test_alias: :keep`), stays in the sandbox instead: then no probe runs, only the plain baseline, and every mutant runs the alias as the baseline did.

  ## Unanimous kill reruns

  `:kill_runs` (`--kill-runs`, default 1) handles the narrower case where a residual flaky test appears only under one mutant's timing. Only kill outcomes are rerun, and every attempt must kill. If a later attempt passes, the mutant is recorded as `:survived`; if a later attempt persistently hits the harness, it remains `:harness_error`. Harness retries are the inner infrastructure layer; kill reruns combine settled test-suite verdicts.

  ## Parallel workers and timeouts

  The per-mutant phase runs `:workers` mutants concurrently, each its own OS process — a full `mix test` BEAM — in the shared sandbox. Left alone, every such BEAM would start a scheduler thread per core, and the phase would oversubscribe the CPU by the worker count; so each is trimmed to `:schedulers` threads (`+S`, see `Mutare.Sandbox.Command.Invocation.emulator_flags_env/1`), and the two options divide `System.schedulers_online/0` between them. Whichever is omitted is derived from the other so that `workers × schedulers` fits the machine, derived workers never above the default's clamp; with neither, workers are half the schedulers, capped at 4 — more of them buy little (what a worker fills is the serial stretch of another's run: boot, app start, `async: false` tests, IO waits) and each costs a BEAM's memory. `schedulers: :all` trims nothing. A division left wholly to Mutare (neither option given, no `:partition_env`) is reconsidered once the probe has timed the suite. Where the suite spends most of its time outside its tests, the schedulers a worker is left stand idle, so the run takes as many workers as the clamp allows, each trimmed to match — if the coverage probe, run once more with no mutant under that trim, is green and fast enough to show the gain (the `:worker_trial` phase). That probe then decides each mutant's tests, and the caps are scaled from the slower of it and the baseline. Whatever the suite derives from the scheduler count follows the trim — ExUnit's default `max_cases` above all.

  The baseline runs under the same trim, so it checks the suite is green at the concurrency a mutant run gets and measures what such a run takes. Each run then has a wall-clock cap: an explicit `:timeout` in ms, or `baseline × :timeout_multiplier` (default 3.0), floored at `:min_timeout` (default 10 s). (A configuration that does oversubscribe — `schedulers: :all`, or explicit counts whose product exceeds the machine — scales the cap by half the oversubscription, since wall time then legitimately inflates past the baseline.) A mutation can turn a terminating loop infinite, so the run is capped; a capped run counts as `:timeout` — a kill, since the hang is observable misbehavior. A mutant that runs only its covering test files is a part of the suite, and is capped as one: where the probe timed those files, its cap is scaled, by the same multiplier and above the same floor, from the time a run of them alone is estimated to take (what the probe spent outside its tests, plus the files' test modules), and is never above the run's cap. An overrun of such a cap stands only where the same selection finishes under it with no mutant active, which is asked once per selection; a selection that does not is capped as the run is. An explicit `:timeout` is the cap of every run. The coverage probe runs under the same trim, so what it records is what a mutant run executes; only the one compile runs alone and keeps every scheduler.

  The cap can still be overrun by a slow-but-finite run — concurrent runs share memory bandwidth, disk and any database even when they do not share cores — and survivors are the most exposed (a kill exits at its first failing test; a survivor must run its entire selected set). A false `:timeout` is a false kill hiding a true survivor, so by default (`:confirm_timeouts`) a streamed `:timeout` is *provisional*: after the stream drains, each timed-out mutant is re-run sequentially — no contention — with the same cap, and that verdict is recorded instead. Only a repeat overrun records `:timeout`; a genuine hang pays one extra cap. `confirm_timeouts: false` (`--no-confirm-timeouts`) records the first overrun as-is. A wall-clock `:time_budget` covers this confirmation pass too: confirmations already launched are allowed to finish, but no new confirmation run starts after the deadline.

  ## Early stop: survivor cap (`:max_survivors`) or time budget (`:time_budget`)

  Two conditions can stop the per-mutant loop before every mutant runs, whichever fires first. `:max_survivors` (`--max-survivors`) stops once that many survivors (`:survived` results) have surfaced — useful for finding and fixing a few concrete test gaps at a time. `:time_budget` (`--time-budget`, a duration string like `"10m"` parsed by `Mutare.Duration`) stops once that much wall-clock elapses in the per-mutant phase — a "see what I can get in ten minutes" run. The clock starts as the phase begins (compile/baseline/probe are not charged against it) and is checked just before a task announces and launches a real mutant run, so ordered result buffering cannot hide an expired budget and allow more mutants to start.

  Unlike `:max_mutants` (a `Mutare.Schema` cap on candidate *sites*), both leave every mutant compiled in — only the *run* halts early. The per-mutant stream is consumed `ordered: true`, so a survivor stop is deterministic: the Nth streamed survivor in source order, regardless of which worker finished first. Later timeout confirmations may reveal more survivors, so the final count can exceed N. (A time-budget stop is not deterministic — it depends on how far the run got.) Runs already in flight when either condition trips are *drained* (not killed), so the sandbox teardown never races a live `mix` subprocess. If the budget elapses after every mutant has already launched, the result set is still complete unless the budget also prevents a provisional timeout from being confirmed. Otherwise the returned run carries `stopped_early`; on an early stop the harness-error abort guard is skipped (the score is already budget-limited or a partial prefix — the Mix task notes it and skips the `--min-score` gate too), since aborting would discard the very survivors the user asked to find.

  ## Per-worker partitioning (DB isolation)

  Optionally (`:partition_env`, off by default), each concurrent run is handed a distinct partition id under a named env var (default `MIX_TEST_PARTITION`), so a stateful suite can point each worker at its own database — the `mix test --partitions` convention. The ids come from a bounded, recycled pool (`Mutare.Runner.Partitions`) sized to `:workers`, so two live runs never share a partition and only `:workers` databases are needed. The one compile, the baseline, and the coverage probe (all sequential, pre-pool) take a fixed partition — the compile too, since it evaluates the target's config, where a partitioned default-less `System.fetch_env!` would otherwise raise. Inert when unset.

  ## Harness errors are kept out of the score

  A mutant run interrupted by a compile error, a missing dependency, or a filesystem race provides no verdict on the mutation. It is recorded as `:harness_error` and excluded from the score's denominator. Treating every non-zero exit as a kill would miscount these failures.

  Two knobs harden this against flakiness and systemic breakage:

    * `:harness_retries` (default 2) re-runs a harness-errored mutant before recording it, so a *transient* failure (a filesystem/lock race) gets another chance; a real verdict is never retried.
    * `:max_harness_error_rate` (default 0.5, `nil` to disable) aborts the whole run — `{:error, :too_many_harness_errors, detail}` — when persistent harness errors exceed that fraction of the mutants that *ran*. Past that, the sandbox is broken, not the mutations tested, and a score over the surviving denominator would mislead; better to fail loudly.

  ## Boot-failure: a known-transient harness error retried harder

  One harness-error *cause* is recognised by name (`Output.boot_failure?/1` → the `:boot_failure` outcome): the sandbox node dies during boot with its own diagnostic erased by a secondary `:standard_error` failure. It is almost always concurrent workers contending on shared singletons at startup (a test DB, a connection pool), so it clears on a retry that doesn't re-collide with the boot stampede. It gets its own retry budget (`@boot_failure_retries`), independent of `:harness_retries` and with a short jittered backoff, plus a *specific* warning that stops pointing at output that can't help (the real cause is unrecoverable) and names the actual contention levers — `--workers` and `--partition-db`/`--partition-env`. (Not `--harness-retries`: a `:boot_failure` draws only from its own dedicated budget, so raising that knob would not retry it more.) The verdict is unchanged (a harness error, out of the score); only the messaging and retry effort differ.

  ## SIGKILL (likely OOM): a harness error never retried, and the `:max_heap_mb` cap

  The mirror-image refinement: a run the OS killed with SIGKILL (exit 137, the `:sigkilled` outcome) is recognised so it is **never** retried — the opposite of `:boot_failure`. Its signature cause is the kernel OOM killer reaping a mutant whose mutation made it allocate without bound (a dropped guard turning a function unconditionally self-recursive can exhaust tens of GB in under a second — faster than any wall-clock watcher can react), and that failure is *deterministic*: a back-to-back retry re-detonates the same blowup on the host. The verdict stays a harness error (out of the score), with a specific warning naming the likely cause and the mitigation.

  The mitigation is `:max_heap_mb` (`--max-heap-mb`, off by default): a per-process BEAM heap cap injected into every *runtime* sandbox run — baseline, coverage probe, per-mutant — so a runaway-allocation mutant dies as an ordinary, fast test failure inside its own run instead of endangering the host. The baseline running under the same cap validates up front that the suite itself fits under it. The one metamutant compile is deliberately not capped. Mechanism and sizing guidance: `Mutare.Sandbox.Command.Invocation.emulator_flags_env/1`.
  """

  alias Mutare.{
    Options,
    Project,
    Report,
    Run,
    Sandbox,
    Schema,
    Score,
    Site,
    TestSelection
  }

  alias Mutare.Options.Parallelism
  alias Mutare.Project.{MixEval, TestAlias, TestLayout}
  alias Mutare.Run.Context

  alias Mutare.Runner.{
    Baseline,
    Caps,
    Compile,
    CoverageProbe,
    Hydrate,
    MutantRun,
    PartitionCheck,
    Partitions,
    RunCtx,
    Setup,
    StageCheck,
    Stream
  }

  require Logger

  # `sandbox` is where the run *was* materialised. For a throwaway
  # (`--no-keep-sandbox`, no `--sandbox`) run it is removed once the run completes —
  # the path is informational, not a live dir; the default kept run and `--sandbox`
  # runs leave it in place. The report reads `schema`/`results`, never the sandbox,
  # so this is safe.
  @type run :: Run.t()

  @type error ::
          {:error,
           :compile_failed
           | :compile_timed_out
           | :dependency_failed
           | :test_setup_failed
           | :baseline_failed
           | :baseline_flaky
           | :nothing_to_mutate
           | :too_many_harness_errors, String.t()}

  @doc """
  Run mutation testing against the project at `root`.

  `opts` is a `Mutare.Run.Context` (or a `Mutare.Options` / keyword list resolved
  into one). Returns `{:ok, %Mutare.Run{}}` or `{:error, reason, detail}`.
  """
  @spec run(Path.t(), Context.t() | Options.t() | keyword()) :: {:ok, run()} | error()
  def run(input_root \\ ".", opts \\ []) do
    context = Context.ensure_project(Context.new(opts), input_root)
    root = context.project.copy_root
    schema = Schema.build(root, context)
    run_with_schema(schema, root, context)
  end

  @doc """
  Run a pre-built schema (lets a caller report the mutant count before launching).

  `opts` may be a `Mutare.Run.Context`, a `Mutare.Options` struct, or a keyword
  list. The resolved context supplies the sandbox options, run options, and live
  progress hooks.

  Live progress hooks:

    * `:reporter` — called with each `Mutare.Result` the run keeps. Streamed results
      arrive in source order, except provisional timeouts: with `:confirm_timeouts`,
      their final results arrive during the later sequential confirmation pass.
      Every reported result appears in the returned run's `:results` (an early stop
      discards the runs still in flight when it trips — those are never reported), and
      the calls are serialized, so the hook needs no synchronization of its own.
    * `:on_start` — called when a worker begins processing each `Mutare.Site`,
      including sites that will be ignored, poisoned, or skipped for no coverage.
      Unlike `:reporter`, this fires concurrently from every worker, and a site whose
      run is later discarded by an early stop still announces its start.
    * `:on_phase` — called as the run enters `:compiling`, `:test_setup` (only when
      the project's `test` alias has tasks before `test`: `Mutare.Project.TestAlias`),
      `:baseline`, `:coverage_probe`, `:worker_trial` and `{:running, total}`. The baseline
      runs only when the probe cannot stand for it, and the worker trial only where the
      probe's times promise a faster division of the machine.

  `:on_phase` may also receive detail events:

    * `{:seed_app_build, summary}` — emitted during `:compiling`, once the sandbox is
      materialised: what the app-build `_build` seed did
      (`Mutare.Sandbox.Seed.summary/0` — `:seeded` with reused/recompiled beam
      counts, `:partial` when only some umbrella apps were seeded, a `:fallback`
      to a cold compile, or `:skipped`). `--verbose` renders all but `:skipped`.
    * `{:inference_override_declined, %{file: file, reason: reason}}` — emitted during
      `:compiling`, once per `mix.exs` whose inference override did not land
      (`Mutare.Sandbox.CompilerOptions.project_source/1`). That project compiles
      with type-signature inference on, which can make the one compile far slower;
      `reason` describes the cause in a short phrase. `--verbose` renders it.
    * `{:poison_round, info}` — one compile-poison recovery round: the compile
      failed, the implicated mutants were dropped, and a rebuild + recompile is
      starting. `info` is `%{dropped: [%{id: id, file: file, line: line,
      mutator: family}], escalated: [t:Mutare.Run.escalation/0], clean:
      [t:Mutare.Run.clean_region/0]}` — the mutants dropped individually this round,
      any unknown block macro escalated wholesale, and any clean region whose
      uninstrumented copy would not compile. Fired on every round (not just verbose), since each one is a
      full recompile the user would otherwise read as a hang.
    * `{:compiled, ms}`
    * `{:baseline_done, ms}`
    * `{:coverage_done, summary}` — the probe's per-mutant selection, once the umbrella
      scopes are known: `Mutare.Runner.CoverageProbe.summarize/1`'s counts (`tests`,
      `files`, `suite`, `staged` — the whole-suite runs that try covering tests first —,
      `no_coverage`, `run_all?`, `degrade`) plus `cap_ms` (the run's
      cap, which no mutant's own exceeds), `mode` (the `:test_selection`), `umbrella?` (which shape of
      `test_paths:` to suggest), `app_scoped?` (an umbrella narrows
      whole-suite runs to the owning app and its dependents), `unscoped_ids` (the mutant
      ids whose whole-suite run it could not narrow, and which run the whole umbrella:
      the scope must include all known covering files; empty unless
      `app_scoped?`), `unroutable` (how many of the `suite` count run the whole suite
      only because Mix cannot run their covering test files by path —
      `Mutare.Runner.CoverageProbe.route/2`), `broad_ids` (the mutant ids that run
      the whole suite, or `:all` under run-all) and
      `unknown_exclusions` (`t:Mutare.Runner.CoverageProbe.unknown_exclusions/0`: the test
      files whose mutants `:tests` runs whole because what they exclude could not be
      established, which `--verbose` renders). A whole-suite run
      nobody asked for — run-all, or a `suite` count under `:tests`/`:coverage` — is
      rendered in every mode but `--quiet`, since a silent one reads as a hang.
    * `{:run_config, cfg}`
    * `{:confirming_timeouts, count}` — the sequential re-run of provisional
      timeouts is starting (see the timeouts section above)
    * `{:checking_partitions, count}` — under `:partition_env`, after the mutants (and
      their timeout confirmations): `count` partitions other than `1` are each rerunning
      one kill's tests with no mutant active (`Mutare.Run`'s `:broken_partitions`)

  Custom hooks should ignore phase or detail events they do not recognise.

  The run uses the resolved `:test_selection`, `:workers`, `:schedulers`, `:timeout`,
  `:timeout_multiplier`, `:min_timeout`, `:max_heap_mb`, `:baseline_runs`, `:baseline_retries`,
  `:kill_runs`, `:confirm_timeouts`, `:harness_retries`, `:max_harness_error_rate`,
  and `:max_survivors` options. When
  `:max_survivors` stops the run early, the returned run has
  `stopped_early: true`.
  """
  @spec run_with_schema(Schema.t(), Path.t(), Context.t() | Options.t() | keyword()) ::
          {:ok, run()} | error()
  def run_with_schema(%Schema{} = schema, input_root \\ ".", opts \\ []) do
    run_with_schema(schema, input_root, opts, &Function.identity/1)
  end

  # The Mix task finishes reporting and commits progress while the run
  # still owns the sandbox. No worker or reporter needs to own the lock.
  @doc false
  @spec run_with_schema(Schema.t(), Path.t(), Context.t() | Options.t() | keyword(), (run() -> a)) ::
          {:ok, a} | error()
        when a: term()
  def run_with_schema(%Schema{} = schema, input_root, opts, on_success) do
    context = Context.ensure_project(Context.new(opts), input_root)

    with_compiled_sandbox(
      schema,
      context,
      &require_tests!(context.project, &1),
      fn layout, schema, sandbox, recovery ->
        with {:ok, run} <- run_mutants(schema, sandbox, context, layout, recovery) do
          {:ok, on_success.(run)}
        end
      end
    )
  end

  # A run needs a suite to run its mutants against. Where the layout names no test
  # directory, no test helper is wrapped: the probe could record nothing, and every mutant
  # would boot `mix test` to run no test. Mix computes its default (`test/`, if it exists)
  # only as the test task runs, so a `test` alias that writes the suite first is a project
  # this refuses, and the option it names is how such a project says where its tests will
  # be. The compile-only preflight needs no suite and does not ask.
  defp require_tests!(%Project{} = project, %TestLayout{} = layout) do
    if TestLayout.dirs(layout) == [] do
      where = if project.umbrella?, do: "any app of the umbrella at", else: "the project at"

      raise Mutare.Project.TestPathsError,
            "Mix finds no test directory in #{where} #{inspect(project.copy_root)}: no " <>
              "test_paths: in mix.exs, and no test/. There is no suite to run the mutants " <>
              "against. If the tests exist only once a `test` alias has written them, name " <>
              "their directory in .mutare.exs: " <>
              TestLayout.override_example(project.umbrella?)
    end

    :ok
  end

  @doc """
  Compile-only preflight (`mix mutare --check`): materialise the sandbox and run the one
  compile — recovering from compile-poisoning exactly like a full run — then stop before
  the baseline and the per-mutant phase.

  Returns `{:ok, %{schema: schema, recovery: recovery}}`, where `schema` is the (possibly
  rebuilt) schema the compile succeeded against and `recovery` summarises any poison
  recovery it took (`t:Mutare.Run.recovery/0`, or `nil` when the metamutant compiled
  clean on the first attempt). Errors are the compile-stage subset of `t:error/0`. The
  `:on_phase` hook receives the same `:compiling` / `{:poison_round, info}` /
  `{:compiled, ms}` events as a full run.
  """
  @spec check_with_schema(Schema.t(), Path.t(), Context.t() | Options.t() | keyword()) ::
          {:ok, %{schema: Schema.t(), recovery: Run.recovery() | nil}} | error()
  def check_with_schema(%Schema{} = schema, input_root \\ ".", opts \\ []) do
    context = Context.ensure_project(Context.new(opts), input_root)

    with_compiled_sandbox(schema, context, fn _layout -> :ok end, &checked/4)
  end

  defp checked(_layout, schema, _sandbox, recovery),
    do: {:ok, %{schema: schema, recovery: recovery}}

  # The shared compile prelude of `run_with_schema/3` and `check_with_schema/3`: read the
  # test layout and let `accept` refuse it (by raising) before anything is built, then
  # lock, materialise, compile with poison recovery, and hand `fun.(layout, schema,
  # sandbox, recovery_summary)` the compiled sandbox. An empty schema never needs
  # the layout (`TestLayout.read/3`, which may run one `mix eval`), so it aborts before
  # reading it. `schema` may differ from the input
  # (poisoners flagged), which is what the run reports against. `Compile.run/3`
  # always hands the sandbox back, so cleanup is owned here on every exit path — the
  # terminal-failure path and the post-`fun` `after` alike.
  defp with_compiled_sandbox(%Schema{} = schema, %Context{} = context, accept, fun) do
    options = context.options
    root = context.project.copy_root
    on_phase = Context.hook(context, :on_phase)

    if Schema.count(schema) == 0 do
      {:error, :nothing_to_mutate, nothing_to_mutate_detail(root, context)}
    else
      # Discovery evaluates the target's `mix.exs` files, as the compile does, so the
      # compile's wall-clock cap bounds it too.
      eval_opts = [
        schedulers: options.schedulers,
        partition: Partitions.entry(options.partition_env, 1),
        compile_cap: options.compile_timeout
      ]

      layout =
        context.project
        |> TestLayout.read(options.test_paths, eval_opts)
        |> TestLayout.settle_alias(context.project, options.test_alias, eval_opts)

      :ok = accept.(layout)
      lock = Sandbox.acquire_lock(root, context)

      try do
        Mutare.Rerun.ensure_current!(context.progress, Sandbox.kept_path(root, options))
        on_phase.(:compiling)
        compile_started = System.monotonic_time(:millisecond)

        case Compile.run(schema, context, layout) do
          {:error, reason, detail, sandbox} ->
            cleanup_sandbox(sandbox, options)
            {:error, reason, detail}

          {:ok, schema, sandbox, recovery, test_alias} ->
            # The one compile is done (the `{:compiled, ms}` covers any poison-recovery
            # rebuilds it took). A verbose reporter renders the timing; non-verbose ignores it.
            on_phase.({:compiled, System.monotonic_time(:millisecond) - compile_started})

            # The alias as the sandbox holds it: opaque where it could not be replaced.
            layout = %{layout | test_alias: test_alias}

            try do
              fun.(layout, schema, sandbox, Compile.Recovery.summary(recovery, schema.sites))
            after
              cleanup_sandbox(sandbox, options)
            end
        end
      after
        Sandbox.release_lock(lock)
      end
    end
  end

  # The zero-sites abort detail. When some configured path doesn't even exist under
  # the target, the likely cause is the cwd-relative instinct (`mix mutare ./phoenix
  # --only phoenix/lib/…` typed from one level up) — paths resolve against the target
  # project. Name that; a bare "found nothing" leaves the user staring at a path that
  # looks right from where they're standing. Existing-but-siteless paths (an empty
  # dir, an excluded glob) keep the plain message — the hint would mislead there.
  defp nothing_to_mutate_detail(root, %Context{} = context) do
    base = "no mutation sites found " <> selection_phrase(context.options)

    case Schema.missing_paths(root, context) do
      [] ->
        base

      _missing ->
        base <>
          " — note that paths (--only/:paths, --line/:lines) are resolved relative to the " <>
          "target project being mutated, not the directory mix was invoked from"
    end
  end

  # What the run selected, in the abort's words: the `:paths` it scanned and the files its
  # `:lines` named.
  defp selection_phrase(%Options{paths: paths, lines: nil}), do: "under #{inspect(paths)}"

  defp selection_phrase(%Options{paths: paths, lines: lines}) do
    on_lines = "on the lines named in #{inspect(Enum.sort(Mutare.LineScope.files(lines)))}"

    case paths do
      [] -> on_lines
      paths -> "under #{inspect(paths)} or " <> on_lines
    end
  end

  # Baseline → coverage probe → per-mutant run, against an already-compiled
  # sandbox. `recovery` is the compile's poison-recovery summary (or `nil`), recorded on
  # the returned run. Returns `{:ok, run}` or a `{:error, reason, detail}` (a red/flaky
  # baseline, or too many harness errors).
  defp run_mutants(schema, sandbox, %Context{} = context, %TestLayout{} = layout, recovery) do
    options = context.options
    on_phase = Context.hook(context, :on_phase)

    # The baseline + coverage probe are sequential (pre-pool), so they share one
    # fixed partition (`1`) — a partitioned suite still needs a valid database.
    # Both also get the `:max_heap_mb` heap cap (`nil` when off), as every per-mutant run
    # does (`MutantRun` reads it off `RunCtx.options`): running the baseline under the same
    # cap the mutants get validates up front that the suite itself fits under it — a
    # too-small cap fails the baseline loudly instead of minting false kills mid-run. (The
    # one metamutant compile is deliberately *not* capped — see
    # `Invocation.emulator_flags_env/1`.) Every run, like the compile, names the
    # directory the sandbox copies (`Invocation.project_root_env/0`) and the project file
    # Mix loads there (`Project`'s `project_file`). `MIX_TARGET` is inherited by all of
    # them, as it was by discovery (`MixEval`'s "Target").
    fixed_opts = [
      partition: Partitions.entry(options.partition_env, 1),
      max_heap_mb: options.max_heap_mb,
      project_root: context.project.copy_root,
      project_file: context.project.project_file
    ]

    # Both also take the mutants' `:schedulers` trim. The baseline then checks the suite is
    # green at the concurrency a mutant run gets, and times it at a mutant run's speed,
    # which the cap below is a multiple of. The probe records what the suite *executes*, and
    # that can follow the scheduler count — a branch on `System.schedulers_online/0`,
    # ExUnit's `max_cases` and the interleaving it allows — so it runs under the mutants'
    # conditions too, or a mutant could be filed `:no_coverage` for a line every mutant run
    # would execute. Only the one compile keeps the whole machine.
    fixed_opts = [{:schedulers, options.schedulers} | fixed_opts]

    with :ok <- run_setup(on_phase, sandbox, layout.test_alias, options, fixed_opts),
         {:ok, prepared} <- prepare(schema, sandbox, context, layout.test_alias, fixed_opts) do
      options = partition_options(options, layout.test_alias)
      {options, prepared} = widen(options, prepared, schema, sandbox, context, fixed_opts)

      # Per-worker partition pool (e.g. `MIX_TEST_PARTITION`) for DB isolation across
      # the concurrent runs; `:disabled` (the default) when `:partition_env` is unset.
      # Sized to `workers` so each concurrency lane has one token. Lifecycle owned
      # here: started before the mutants run, stopped on every exit path.
      partitions = Partitions.new(options.partition_env, options.workers)

      # The deferred-diff hydrator (`nil` for the eager path). Lifecycle owned here like the
      # partition pool. It re-renders a displayed survivor's diff code on demand, since the
      # scan skipped it.
      hydrate = Hydrate.maybe_new(schema, context)

      # Whether each staged first stage passes alone with no mutant, asked once per stage.
      # Owned here like the two above.
      stage_checks = StageCheck.new()

      # Each selection's own cap, and whether it fits it, asked once per selection. Owned
      # here like the three above.
      caps = Caps.new(prepared.cap, prepared.estimate)

      try do
        # Per owning app, the test dirs a whole-suite run may be narrowed to (the app +
        # its declared dependents). Empty for a single project, when nothing broad will
        # run, and when the probe could not show that the layout holds every test Mix ran
        # — see `app_scopes/6`, `layout_confirmed?/3` and
        # `Mutare.TestSelection.narrow_to_app/3`. The graph read evaluates the target's
        # `mix.exs` files, so the compile's cap bounds it.
        scopes =
          if layout_confirmed?(context.project, layout, prepared.tests_ran),
            do:
              app_scopes(
                context.project,
                layout,
                prepared.tests_ran.unnarrowable,
                sandbox,
                prepared.selection,
                [{:compile_cap, options.compile_timeout} | fixed_opts]
              ),
            else: %{}

        selection =
          CoverageProbe.scoped(prepared.selection, schema, scopes, loaded_files(prepared))

        cap = prepared.cap

        # The selection's breakdown, the derived cap, and — for the display to mark each
        # in flight — which mutants run the whole suite (or, `app_scoped?`, their app's,
        # but for the `unscoped_ids`). Fired after the scopes are known, so the note can
        # say which of the two it is.
        on_phase.(
          {:coverage_done,
           selection
           |> CoverageProbe.summarize()
           |> Map.merge(%{
             cap_ms: cap,
             mode: options.test_selection,
             unknown_exclusions: prepared.unknown_exclusions,
             umbrella?: context.project.umbrella?,
             app_scoped?: map_size(scopes) > 0,
             unscoped_ids: unscoped_ids(schema.sites, selection, scopes),
             unroutable: prepared.unroutable,
             broad_ids: CoverageProbe.broad_ids(selection)
           })}
        )

        # The run configuration the verbose running line reports (workers and their
        # schedulers); fired just before `{:running, total}` so the reporter has it when it
        # renders the label.
        on_phase.(
          {:run_config,
           %{
             workers: options.workers,
             schedulers: options.schedulers,
             partition_env: options.partition_env
           }}
        )

        on_phase.({:running, length(schema.sites)})

        ctx = %RunCtx{
          options: options,
          sandbox: sandbox,
          project_root: context.project.copy_root,
          project_file: context.project.project_file,
          test_paths: layout.paths,
          selection: selection,
          cap: cap,
          caps: caps,
          scopes: scopes,
          partitions: partitions,
          # Read here, as the per-mutant phase begins, so compile/baseline/probe are not
          # charged against the budget.
          deadline: Stream.deadline(options.time_budget),
          stage_checks: stage_checks,
          test_modules: prepared.test_modules,
          hydrate: hydrate,
          on_start: Context.hook(context, :on_start),
          reporter: Context.hook(context, :reporter),
          on_phase: on_phase
        }

        {results, stopped_early} = Stream.stream_and_collect(ctx, schema.sites)
        {results, unconfirmed} = Stream.confirm_timeouts(ctx, results)
        contradicted = MutantRun.contradicted_kills(ctx, results)

        # Only partition 1 was checked before the mutants ran; rerun one kill per other
        # partition with no mutant active, and warn where it fails. After the stream, so
        # each rerun has its partition to itself.
        {broken_partitions, unchecked} = PartitionCheck.run(ctx, results)

        run = %Run{
          schema: schema,
          results: results,
          sandbox: sandbox,
          baseline_ms: prepared.baseline_ms,
          stopped_early: stopped_early or MapSet.size(unconfirmed) > 0,
          recovery: recovery,
          broken_partitions: broken_partitions,
          uncertain_kills: unchecked |> MapSet.union(unconfirmed) |> MapSet.union(contradicted)
        }

        finalize_run(run, options)
      after
        Partitions.stop(partitions)
        Hydrate.stop(hydrate)
        StageCheck.stop(stage_checks)
        Caps.stop(caps)
      end
    end
  end

  # The setup tasks of a readable `test` alias, which no sandbox `mix test` runs any more
  # (`Mutare.Runner.Setup`). An opaque alias still runs its own.
  defp run_setup(_on_phase, _sandbox, {:opaque, _reason}, _options, _opts), do: :ok

  defp run_setup(on_phase, sandbox, %TestAlias{} = test_alias, options, opts) do
    if TestAlias.setup?(test_alias) do
      on_phase.(:test_setup)
      Setup.run(sandbox, test_alias, options, Keyword.take(opts, [:project_root, :project_file]))
    else
      :ok
    end
  end

  # An opaque alias may pass `--partitions`, and Mix would then deal a different slice of
  # the suite to each worker of a pool that varies `MIX_TEST_PARTITION`. Every mutant has to
  # run what the baseline ran, so such a run keeps one worker, on the baseline's partition.
  defp partition_options(
         %Options{partition_env: "MIX_TEST_PARTITION", workers: n} = options,
         {:opaque, _reason}
       )
       when n > 1 do
    Logger.warning(
      "Mutare: the project's `test` alias may pass --partitions, so the run uses one " <>
        "worker to keep MIX_TEST_PARTITION=1 as in the baseline."
    )

    %{options | workers: 1}
  end

  defp partition_options(options, _test_alias), do: options

  # What the per-mutant phase starts from, under the fixed (pre-pool) run options `opts`
  # (partition, heap cap, schedulers, project root): the per-mutant selection, the test files
  # the suite has (what staging is measured against), the cap, and the whole-suite time it
  # was scaled from.
  #
  # One whole-suite run gives the green check, the timing and the selection when it can: the
  # probe runs no mutant, so a green probe has checked what the baseline checks, and on a
  # scoped run its capture costs next to nothing (NOTES "The probe is the baseline"). Its time
  # includes the capture, though, which on a broad run over hot code is several times the
  # suite's own; so when some mutant will run the whole suite, whose cap that time would set,
  # a plain baseline times it. Several `:baseline_runs` are a flakiness check of plain runs,
  # made first. A probe that is not green leaves the verdict to the plain baseline, which
  # tells a red suite (abort) from a probe problem (run-all).
  #
  # An opaque `test` alias gets neither a probe nor a selection: the alias runs in every
  # `mix test`, where it may do anything, so what a probe recorded could not be trusted and
  # a selection could not be relied on to run. Every mutant runs the baseline's invocation.
  defp prepare(schema, sandbox, context, test_alias, opts)

  defp prepare(schema, sandbox, %Context{options: options} = context, {:opaque, reason}, opts) do
    with {:ok, baseline_ms} <-
           run_baseline(Context.hook(context, :on_phase), sandbox, options, opts) do
      selection = {:run_all, %{cause: :test_alias, reason: reason}}
      found = found(selection, nil, nil, baseline_ms, context.project)
      {:ok, prepared(found, baseline_ms, schema, options)}
    end
  end

  defp prepare(
         schema,
         sandbox,
         %Context{options: options} = context,
         %TestAlias{} = test_alias,
         opts
       ) do
    on_phase = Context.hook(context, :on_phase)

    with {:ok, plain_ms} <- flakiness_baseline(on_phase, sandbox, options, opts),
         {:ok, found} <- covered(schema, sandbox, context, opts, plain_ms),
         {:ok, plain_ms} <- plain_timing(found, plain_ms, on_phase, sandbox, options, opts) do
      {:ok, prepared(found, plain_ms || found.probe_ms, schema, options)}
    else
      error -> setup_suspected(error, test_alias)
    end
  end

  # A red baseline is the first sign of a suite that needs its alias's setup to have run
  # in the tests' own VM, where `mix test` runs it and this run did not
  # (`TestAlias.red_baseline_note/1`). The note follows the suite's output, where the
  # reports show its tail.
  defp setup_suspected({:error, :baseline_failed, output} = error, %TestAlias{} = test_alias) do
    case TestAlias.red_baseline_note(test_alias) do
      nil -> error
      note -> {:error, :baseline_failed, String.trim_trailing(output) <> "\n\n" <> note}
    end
  end

  defp setup_suspected(error, _test_alias), do: error

  defp prepared(found, baseline_ms, schema, options) do
    %{
      selection: found.selection,
      tests_ran: found.tests_ran,
      unroutable: found.unroutable,
      test_modules: found.test_modules,
      unknown_exclusions: found.unknown_exclusions,
      cap: timeout_cap(baseline_ms, schema, options),
      estimate: selection_estimate(found, schema, options),
      baseline_ms: baseline_ms,
      probe_ms: found.probe_ms,
      times: found.times
    }
  end

  # The default division of the machine suits a suite whose tests use the schedulers a
  # worker is left. Where the probe timed a suite that mostly does not, more workers with
  # fewer schedulers each get through more runs (`Parallelism.wider/5`). Everything this
  # phase learned of the suite, it learned under the trim it meant the mutants to have:
  # that it is green, what it takes, and what it executes. So the trial of another trim
  # is the probe again, with no mutant, under that trim, and the division is taken only
  # where that probe is green inside the time that shows the gain. What the mutants then
  # run by is the trial's — its coverage, its selection, its times — with the run's cap
  # scaled from the slower of the two timings. Only a division the user left to Mutare is
  # changed, and never under `:partition_env`, whose databases were made for the workers
  # named.
  defp widen(
         %Options{default_parallelism: true, partition_env: nil} = options,
         %{probe_ms: probe_ms, times: %{run_ms: run_ms}} = prepared,
         schema,
         sandbox,
         %Context{} = context,
         opts
       )
       when is_integer(probe_ms) do
    measured = %{fixed_ms: max(probe_ms - run_ms, 0), run_ms: run_ms}
    runs = length(schema.sites) - CoverageProbe.summarize(prepared.selection).no_coverage
    machine = System.schedulers_online()

    with %{workers: workers, schedulers: schedulers, cap_ms: cap} <-
           Parallelism.wider(options.workers, options.schedulers, machine, measured, runs),
         Context.hook(context, :on_phase).(:worker_trial),
         trial = [{:cap, cap} | Keyword.put(opts, :schedulers, schedulers)],
         {:ok, ms, coverage} <- CoverageProbe.run_green(sandbox, schema, trial) do
      options = %{options | workers: workers, schedulers: schedulers}
      selection = CoverageProbe.select(options.test_selection, schema, coverage)
      found = found(selection, coverage, ms, nil, context.project)

      {options, prepared(found, max(prepared.baseline_ms, ms), schema, options)}
    else
      _kept -> {options, prepared}
    end
  end

  defp widen(options, prepared, _schema, _sandbox, _context, _opts), do: {options, prepared}

  # What a selection's own cap is scaled from (`Mutare.Runner.Caps`): the probe's time and
  # what it timed, by the factor and above the floor of `timeout_cap/3`. `nil` — every run
  # then has the run's cap — under an explicit `:timeout`, which is the user's for every
  # run, and where no probe both ran green and was timed.
  defp selection_estimate(_found, _schema, %Options{timeout: ms}) when is_integer(ms) and ms > 0,
    do: nil

  defp selection_estimate(%{probe_ms: probe_ms, times: times}, schema, %Options{} = options)
       when is_integer(probe_ms) do
    contention = contention(options, length(schema.sites), System.schedulers_online())
    Caps.estimate(probe_ms, times, options.timeout_multiplier * contention, options.min_timeout)
  end

  defp selection_estimate(_found, _schema, _options), do: nil

  # `:baseline_runs` above 1 asks for a flakiness check of the whole suite before anything
  # else; `nil` when it does not.
  defp flakiness_baseline(_on_phase, _sandbox, %Options{baseline_runs: 1}, _opts),
    do: {:ok, nil}

  defp flakiness_baseline(on_phase, sandbox, options, opts),
    do: run_baseline(on_phase, sandbox, options, opts)

  # The coverage of this run's mutants and the probe that found it: `found` carries the
  # selection, the suite's test files and their test modules, the probe's time when it was
  # green, and the plain baseline's when one had to decide (`not_green/7`).
  defp covered(schema, sandbox, %Context{options: options} = context, opts, plain_ms) do
    on_phase = Context.hook(context, :on_phase)
    probe_cap = probe_cap(plain_ms, schema, options)
    on_phase.(:coverage_probe)

    case CoverageProbe.run_green(sandbox, schema, [{:cap, probe_cap} | opts]) do
      {:ok, ms, coverage} ->
        if is_nil(plain_ms), do: on_phase.({:baseline_done, ms})

        selection = CoverageProbe.select(options.test_selection, schema, coverage)
        {:ok, found(selection, coverage, ms, nil, context.project)}

      {:not_green, why} ->
        not_green(why, probe_cap, schema, sandbox, context, opts, plain_ms)
    end
  end

  # A probe that was not green: the plain baseline, unless the flakiness check already ran
  # one, decides between a red suite (abort) and a probe problem. A probe problem gets one
  # more probe, after the baseline as it always was — unless the failed one overran its cap.
  # A cap the first probe had is `:probe_timeout` or one scaled from the flakiness check's
  # baseline, and this baseline changes neither, so the same probe would overrun again:
  # run-all instead.
  defp not_green(why, cap, schema, sandbox, %Context{options: options} = context, opts, plain_ms) do
    on_phase = Context.hook(context, :on_phase)

    with {:ok, plain_ms} <-
           if(plain_ms,
             do: {:ok, plain_ms},
             else: run_baseline(on_phase, sandbox, options, opts)
           ) do
      {selection, coverage} =
        if why == :overran do
          {{:run_all, %{cause: :probe_timed_out, cap_ms: cap}}, nil}
        else
          on_phase.(:coverage_probe)

          CoverageProbe.run(sandbox, schema, options.test_selection, [
            {:cap, probe_cap(plain_ms, schema, options)},
            {:attempts, 1} | opts
          ])
        end

      {:ok, found(selection, coverage, nil, plain_ms, context.project)}
    end
  end

  # What a probe found, beside the times of the runs that found it: the selection, routed
  # (`route/3`), and what the probe saw of the suite. Under run-all there is no coverage: no
  # test file is known, nor any file's test modules.
  defp found(selection, coverage, probe_ms, plain_ms, project) do
    tests_ran = CoverageProbe.tests_ran(coverage)
    {selection, unroutable} = route(selection, tests_ran, project)

    %{
      selection: selection,
      tests_ran: tests_ran,
      unroutable: unroutable,
      test_modules: if(coverage, do: coverage.test_modules, else: %{}),
      times: coverage && coverage.times,
      unknown_exclusions: CoverageProbe.unknown_exclusions(coverage),
      probe_ms: probe_ms,
      plain_ms: plain_ms
    }
  end

  # The plain whole-suite time the cap is scaled from, where this run must still measure
  # one: the probe ran green and some mutant will run the whole suite, whose cap the probe's
  # time, capture included, would inflate. `nil` when the probe's time serves.
  defp plain_timing(%{plain_ms: plain_ms}, nil, _on_phase, _sandbox, _options, _opts)
       when is_integer(plain_ms),
       do: {:ok, plain_ms}

  defp plain_timing(_found, plain_ms, _on_phase, _sandbox, _options, _opts)
       when is_integer(plain_ms),
       do: {:ok, plain_ms}

  defp plain_timing(found, nil, on_phase, sandbox, options, opts) do
    if CoverageProbe.broad_runs?(found.selection),
      do: run_baseline(on_phase, sandbox, options, opts),
      else: {:ok, nil}
  end

  # The probe's census of test files, which a run-all selection has none of.
  defp loaded_files(%{tests_ran: :unknown}), do: %{}
  defp loaded_files(%{tests_ran: %{files: files}}), do: files

  # A file-level selection must run its test files the way the probe ran them.
  defp route({:run_all, _degrade} = probed, :unknown, _project), do: {probed, 0}

  defp route(probed, tests_ran, project) do
    CoverageProbe.route(
      probed,
      &Project.test_file_routable?(project, tests_ran.files, &1, tests_ran.unnarrowable)
    )
  end

  # Only broad umbrella runs need the graph. Read it where the suite's config is loaded.
  defp app_scopes(
         %Project{umbrella?: true} = project,
         layout,
         unnarrowable,
         sandbox,
         selection,
         opts
       ) do
    if CoverageProbe.broad_runs?(selection) do
      # The generated support app can also inherit filters in the shared VM.
      # It has no test paths and belongs to none of the project's scopes.
      unnarrowable = Map.take(unnarrowable, Map.keys(layout.paths))
      Enum.each(Enum.sort(unnarrowable), &warn_unnarrowable/1)
      graph = MixEval.read_graph(project, sandbox, opts)
      dirs = MapSet.new(Map.keys(unnarrowable))
      Project.app_test_scopes(project, layout, dirs, graph, sandbox)
    else
      %{}
    end
  end

  defp app_scopes(_project, _layout, _unnarrowable, _sandbox, _selection, _opts), do: %{}

  # An app whose suite a narrowed run could not reproduce costs every set it is in the
  # narrowing (`Project.app_test_scopes/5`). Each reason has something the user can
  # change, so each is named with it (`t:Mutare.Coverage.unnarrowable/0`).
  defp warn_unnarrowable({dir, why}) do
    Logger.warning(
      "Mutare: whole-suite runs that take in #{dir} run the whole umbrella, not only the " <>
        "apps concerned, because " <> unnarrowable_text(why)
    )
  end

  defp unnarrowable_text(:inherited_filters),
    do:
      "the app runs under ExUnit filters an earlier app's suite left: none of its own " <>
        "test helpers assigns that list (include: or exclude:). Skipping the earlier " <>
        "app's helper could change which tests run. Have the app's test_helper.exs " <>
        "assign the list itself (ExUnit.start(exclude: [...])) to have those runs narrowed."

  defp unnarrowable_text(:respelled),
    do:
      "its test_load_filters: are asked about each test file as test_paths: spells it, " <>
        "and `mix test`, handed each directory by path, spells them relative to the app. " <>
        "Spell each entry relative to the app (test_paths: [\"test\"]) to have those " <>
        "runs narrowed."

  # The mutants whose whole-suite run stays the whole umbrella's because their
  # app has no scope or it would omit a known covering file. Read as each run reads its
  # selection (`MutantRun.selection/2`), so the display cannot say otherwise than the run
  # does: a selective selection arrives narrowed (`CoverageProbe.scoped/4`), and what is
  # still the whole suite there, staged or not, found no scope; run-all is narrowed per
  # site. Empty where nothing is narrowed: every whole-suite run is whole there.
  defp unscoped_ids(_sites, _selection, scopes) when map_size(scopes) == 0, do: MapSet.new()

  defp unscoped_ids(_sites, {:selective, outcomes}, _scopes) do
    for {id, outcome} <- outcomes,
        TestSelection.shape(outcome) == :suite,
        into: MapSet.new(),
        do: id
  end

  defp unscoped_ids(sites, {:run_all, _degrade}, scopes) do
    for %Site{id: id, file: file} <- sites,
        TestSelection.narrow_to_app(:suite, file, scopes) == :suite,
        into: MapSet.new(),
        do: id
  end

  # Whether the probe confirmed `layout`: every test file it saw Mix load, it saw loaded by an
  # app whose test directories in the layout hold it (`TestLayout.misplaced/2`), and in an
  # umbrella, every app's suite used the test directories the layout gives it
  # (`TestLayout.unconfirmed_suites/2`). Only a confirmed layout may narrow an umbrella's
  # whole-suite runs: one that misreads an app (a `test_paths:` chosen from config, or a
  # fixed absolute path) would narrow to directories that leave out the tests that kill —
  # including a file in one app's directory that another app's suite ran — or that hold
  # tests the suite never runs, without the helper they need. A probe that left no dump
  # (`:unknown`) confirms nothing; its degrade line already says why. A misplaced file is
  # named in every project: one outside the layout because a test script there that a
  # mutant breaks counts as a harness error, not a kill. Only umbrella runs narrow
  # by directory, so only they need the layout's directories confirmed.
  defp layout_confirmed?(_project, _layout, :unknown), do: false

  defp layout_confirmed?(%Project{} = project, layout, %{files: files, suites: suites}) do
    unconfirmed =
      if project.umbrella?, do: TestLayout.unconfirmed_suites(layout, suites), else: []

    placed?(project, layout, files) and suites_confirmed?(unconfirmed)
  end

  defp suites_confirmed?([]), do: true

  defp suites_confirmed?([first | rest]) do
    Logger.warning(
      "Mutare: the coverage probe " <>
        unconfirmed_suite(first) <>
        if(rest == [], do: "", else: " (and #{length(rest)} more such apps)") <>
        ", so this umbrella's whole-suite runs are not narrowed. Does a test_paths: in " <>
        "mix.exs depend on application config? If so, name that app's test directories " <>
        "in .mutare.exs: #{TestLayout.override_example(true)}"
    )

    false
  end

  defp unconfirmed_suite({dir, test_dirs, nil}),
    do:
      "never saw the suite of #{dir} require a test helper Mutare wrapped, but Mutare read " <>
        "its test directories as #{Enum.join(test_dirs, ", ")}"

  defp unconfirmed_suite({dir, test_dirs, suite_dirs}),
    do:
      "saw the suite of #{dir} use the test directories #{dirs_text(suite_dirs)}, but " <>
        "Mutare read them as #{dirs_text(test_dirs)}"

  defp dirs_text([]), do: "(none)"
  defp dirs_text(dirs), do: Enum.join(dirs, ", ")

  defp placed?(project, layout, files) do
    case TestLayout.misplaced(layout, files) do
      [] ->
        true

      [first | rest] ->
        Logger.warning(
          "Mutare: the coverage probe ran " <>
            misplaced_file(first) <>
            if(rest == [], do: "", else: " (and #{length(rest)} more misplaced test files)") <>
            misplaced_cost(project)
        )

        false
    end
  end

  # What a misplaced file costs beyond its own line, and the likely causes. Only an umbrella
  # narrows, and only an umbrella child's `project/0` sees application config; only a single
  # app takes a `.mutare.exs` list.
  defp misplaced_cost(%Project{umbrella?: true}),
    do:
      ", so this umbrella's whole-suite runs are not narrowed. Does a test_paths: in mix.exs " <>
        "depend on application config or name a fixed absolute path? If so, name that " <>
        "app's test directories in .mutare.exs: #{TestLayout.override_example(true)}"

  defp misplaced_cost(%Project{umbrella?: false}),
    do:
      ". Does a test_paths: list in .mutare.exs miss a directory, or does a test_paths: in " <>
        "mix.exs name a fixed absolute path?"

  defp misplaced_file({file, _ran_by, []}),
    do:
      "#{file} outside the test directories Mutare uses, so a test script there that a " <>
        "mutant breaks counts as a harness error"

  defp misplaced_file({file, ran_by, owners}),
    do:
      "#{file} in the suite of #{ran_by}, but Mutare read it as a test of " <>
        Enum.join(owners, ", ")

  # A complete run applies the harness-error abort guard; an early stop
  # (`--max-survivors`) skips it. Aborting on an early stop would discard the very
  # survivors the user asked us to find — and the run is already flagged
  # `stopped_early` (the Mix task notes it and skips the `--min-score` gate).
  defp finalize_run(%Run{stopped_early: true} = run, _options), do: {:ok, run}

  defp finalize_run(%Run{stopped_early: false} = run, %Options{} = options) do
    case harness_error_guard(run.results, options) do
      :ok -> {:ok, run}
      {:error, _reason, _detail} = error -> error
    end
  end

  # Announce the baseline phase, then run it. A thin wrapper so the `:baseline`
  # notification fires immediately before `Baseline.run/4` inside the `with`
  # chain (where a bare side effect between `<-` clauses can't live). `env` carries
  # the fixed partition entry (or `[]`).
  defp run_baseline(on_phase, sandbox, %Options{} = options, opts) do
    on_phase.(:baseline)

    with {:ok, baseline_ms} <-
           Baseline.run(sandbox, options.baseline_runs, options.baseline_retries, opts) do
      # Verbose-only detail: the baseline timing the cap is scaled from.
      on_phase.({:baseline_done, baseline_ms})
      {:ok, baseline_ms}
    end
  end

  # Per-mutant wall-clock cap. An explicit `:timeout` (ms) wins; otherwise
  # baseline × `:timeout_multiplier` (default 3.0), scaled by how far the concurrent
  # runs oversubscribe the CPU (below), floored at `:min_timeout` so tiny suites don't
  # get an absurdly small cap. A mutation can turn a terminating loop infinite, so without a
  # cap a single mutant could hang the whole run.
  defp timeout_cap(_baseline_ms, _schema, %Options{timeout: ms}) when is_integer(ms) and ms > 0,
    do: ms

  defp timeout_cap(baseline_ms, schema, %Options{} = options) do
    contention = contention(options, length(schema.sites), System.schedulers_online())
    max(round(baseline_ms * options.timeout_multiplier * contention), options.min_timeout)
  end

  # The baseline ran alone, under the mutants' own `:schedulers` trim, so with the default
  # division (`workers × schedulers ≤` the machine) its time already is an honest run's
  # time and the factor is 1. Only a configuration that asks for more scheduler threads
  # than there are cores — `schedulers: :all`, where every run takes them all, or explicit
  # counts whose product exceeds the machine — inflates an honest run's wall time past the
  # baseline (measured untrimmed: ~2.4× at 4 workers, >4× at 16 — NOTES "Timeouts"). There
  # the cap scales by half the oversubscription, so slow-but-finite runs rarely reach the
  # confirmation pass; over-generosity only delays catching a genuine hang, which the
  # confirmation re-run bounds anyway. `lanes` is capped by the site count (a `--line`
  # rerun of two mutants has next to no contention).
  defp contention(%Options{workers: workers, schedulers: schedulers}, sites, machine) do
    lanes = min(workers, sites)
    max(1.0, Parallelism.oversubscription(lanes, schedulers, machine) / 2)
  end

  # The coverage probe's wall-clock cap. An explicit `:probe_timeout` (ms) wins — the same
  # explicit-beats-derived shape as `timeout_cap/3`; otherwise ten times the larger of the
  # plain baseline's time and the per-mutant cap, since the instrumented run legitimately pays
  # coverage-capture overhead a plain run doesn't. It exists only so a pathological capture
  # slowdown degrades to run-all selection instead of hanging the whole run at the probe
  # stage; a probe anywhere near the derived bound is already far outside normal overhead.
  # The baseline's time counts beside the cap because an explicit `:timeout` may be sized
  # for a mutant's covering tests, far below the whole suite the probe runs. With no time to
  # derive it from — a probe that stands for the baseline — the probe is uncapped, as a
  # baseline is, whatever `:timeout` says: capped by it, a suite longer than ten such
  # timeouts loses its selection, and every mutant then times out on the whole suite.
  defp probe_cap(_whole_ms, _schema, %Options{probe_timeout: ms}) when is_integer(ms) and ms > 0,
    do: ms

  defp probe_cap(nil, _schema, %Options{}), do: nil

  defp probe_cap(whole_ms, schema, %Options{} = options),
    do: max(whole_ms, timeout_cap(whole_ms, schema, options)) * 10

  # Remove an auto-generated fresh sandbox once the run is done with it, so
  # `--no-keep-sandbox` throwaway dirs don't accumulate in the temp dir across runs.
  # A pinned `--sandbox` is the user's chosen path (left for inspection and their
  # own reuse) and a kept sandbox (the default) deliberately persists for `_build`
  # caching, so neither is touched. Best-effort (`rm_rf`, not `rm_rf!`): a cleanup
  # failure must never mask the run's actual result.
  defp cleanup_sandbox(sandbox, %Options{sandbox: nil, keep_sandbox: false}) do
    File.rm_rf(sandbox)
    :ok
  end

  defp cleanup_sandbox(_sandbox, _options), do: :ok

  # Persistent harness errors (after per-mutant retries) hollow out the score's
  # denominator — many mutants measured nothing. Past `:max_harness_error_rate`
  # (a fraction of the mutants that *ran*; `nil` disables) we abort rather than
  # report a score the broken sandbox makes meaningless. The decision is
  # `Mutare.Score`'s (pure, tested, mirroring `passes_gate?`); the message is here.
  defp harness_error_guard(results, %Options{max_harness_error_rate: max_rate}) do
    if Score.harness_errors_exceed?(results, max_rate) do
      {:error, :too_many_harness_errors, harness_error_detail(results, max_rate)}
    else
      :ok
    end
  end

  defp harness_error_detail(results, max_rate) do
    errors = Enum.count(results, &(&1.status == :harness_error))
    rate = Score.harness_error_rate(results)

    base =
      "#{errors} mutant run(s) failed at the harness level — #{pct(rate)} of the mutants that " <>
        "ran, above the --max-harness-error-rate limit of #{pct(max_rate)}. A harness error " <>
        "means the suite never reached a verdict (a compile error, a missing dependency, or a " <>
        "filesystem/lock problem), so the score would be computed over a denominator hollowed " <>
        "out by infrastructure failures. Fix the sandbox, or raise --max-harness-error-rate " <>
        "to proceed anyway."

    case harness_error_examples(results) do
      "" -> base
      examples -> base <> "\n\nExamples:\n" <> examples
    end
  end

  defp harness_error_examples(results) do
    results
    |> Enum.filter(&(&1.status == :harness_error))
    |> Enum.take(3)
    |> Enum.map_join("\n", &("  " <> Report.HarnessDiagnostic.line(&1)))
  end

  defp pct(rate), do: "#{Score.percent(rate * 100)}%"
end
