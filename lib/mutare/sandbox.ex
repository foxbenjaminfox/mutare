defmodule Mutare.Sandbox do
  @moduledoc """
  Materialise a schema as a runnable copy of the target project.

  We copy the project to a dedicated directory (excluding build output, other
  worktrees of its git repository nested in it, and directories tagged as caches), write
  each metamutant over its original, and prefix each `mix.exs` with a tiny
  bootstrap that combines `MUTARE_MUTANT_NAMESPACE` (the active
  mutant's file) and `MUTARE_ACTIVE_MUTANT` (its id within that file) into one
  `:persistent_term` entry before target project code runs. Each test helper
  (one per test directory of the `Mutare.Project.TestLayout` it is given) carries an
  idempotent fallback, and after the user's helper Mutare appends a formatter that records a
  failed test (`Mutare.Sandbox.Command.FailureWitness`), so a run that crashes
  after a failure still counts as a kill. A second injection prefixes
  `config/config.exs` with the owner-death watcher
  (`Mutare.Sandbox.Command.Invocation.owner_watch_ast/0`),
  so every sandbox `mix` — including the one-time compile, which runs before any
  test bootstrap — halts itself if the Mutare process that spawned it dies,
  instead of surviving as an orphan. Everything injected is plain Erlang/Elixir
  with no dependency on Mutare, so the sandbox needs nothing added to its deps.
  Sandbox `mix.exs` files also wrap `project/0` to disable signature inference
  in the effective compiler options (`Mutare.Sandbox.CompilerOptions`), including
  every umbrella child. `Mutare.Sandbox.ProjectEvaluation` marks escaping project
  failures so the decoder retains startup-kill attribution even without project
  stack frames. The target's own project files remain untouched.

  One copy serves every concurrent mutant run: they share this sandbox and its
  `_build`, and Mix's build lock serialises only their `--no-compile` boot check —
  a small, fixed fraction of a run (measured in `NOTES.md`,
  "Per-worker `MIX_BUILD_PATH` vs the shared sandbox build") — so there is no
  per-worker isolation to configure.

  Two materialisation modes, chosen by `:keep_sandbox`:

    * **kept (default, `keep_sandbox: true`)** — the sandbox (and its compiled `_build`)
      is *preserved* between runs and re-materialised in place by
      `Mutare.Sandbox.Mirror`: a file is rewritten only when its desired content
      differs (unchanged files keep their mtime, so mix's incremental compiler reuses
      `_build`), and files no longer mirrored, generated, or explicitly managed are pruned. The mirror carries each
      source's permission mode and recreates its symlinks (never following them),
      matching what the fresh copy preserves. Without an explicit `:sandbox` it lives at a stable per-project
      temp dir; CI pins `:sandbox` at a cached directory instead. See `NOTES.md`
      for the cache pattern.
    * **fresh (`keep_sandbox: false`)** — a throwaway dir is wiped and re-copied every run, so
      the previous sandbox build is discarded, and the runner removes the sandbox
      afterwards unless its path was explicitly supplied. Build seeding may still
      reuse artifacts from the original project. It never touches the kept sandbox's
      directory, so it does not reset a kept sandbox that has gone bad; deleting that
      directory does.

  This module materialises the workspace. Sandbox `mix` invocations and
  per-mutant timeouts are implemented in
  `Mutare.Sandbox.Command.Invocation`.
  """

  require Logger

  alias Mutare.{Options, Project, Schema}
  alias Mutare.Coverage.Recorder
  alias Mutare.Project.{TestAlias, TestLayout}
  alias Mutare.Run.Context
  alias Mutare.Sandbox.{CompilerOptions, Lock, Mirror, Ownership, Paths, RuntimeConfig, Seed}
  alias Mutare.Sandbox.ProjectEvaluation
  alias Mutare.Sandbox.Command.{FailureWitness, Invocation}

  # The top-level entries a sandbox never takes from the target: build output, VCS and editor
  # state, and the lock. One list for both modes — the fresh copy skips them and the kept-mode
  # mirror (`Mutare.Sandbox.Mirror`) is handed the same list — so the two can't drift. The lock
  # name is sourced from `Mutare.Sandbox.Lock` (its single owner) so this list and the ownership
  # guard (`Mutare.Sandbox.Ownership`) share one filename.
  @lock_name Lock.name()
  @excluded ~w(_build .git .elixir_ls .lexical cover) ++ [@lock_name]

  # The build environment every sandbox `mix` runs under is owned by
  # `Mutare.Sandbox.Command.Invocation` (`Invocation.mix_env/0`), which sets it on
  # every invocation — so the dependencies' compiled artifacts we seed (see
  # `Mutare.Sandbox.Seed.dep_build/3`) live under `_build/<env>/lib`.

  # The bootstrap is four dependency-free snippets, each rendered the same way
  # from a quoted AST its owner defines: the mutant selector
  # (`Mutare.Selector.bootstrap_ast/0`), the per-mutant timeout watcher
  # (`Mutare.Sandbox.Command.Invocation.watcher_ast/0`), and the owner-death
  # watcher (`Invocation.owner_watch_ast/0`), plus immutable coverage-probe mode
  # (`Recorder.mode_ast/1`). Both watchers enforce their bound
  # *portably* — instead of the runner killing a hung OS process tree (which
  # needs platform-specific signals), the mutant process halts *itself*: after
  # the deadline for the timeout, on stdin EOF (the spawning Mutare process died)
  # for the owner watch. `System.halt/1` stops the VM immediately and
  # uncatchably, and the BEAM preempts a looping process so a watcher always gets
  # to run; if the suite finishes first they die with the VM. Each snippet stays
  # owned next to its own constants and is parsed at build time, not assembled
  # here as a string.
  @selector_bootstrap Macro.to_string(Mutare.Selector.bootstrap_ast())
  @coverage_mode Macro.to_string(Recorder.mode_ast(:harness))
  @timeout_watcher Macro.to_string(Invocation.watcher_ast())
  @owner_watcher Macro.to_string(Invocation.owner_watch_ast())

  @bootstrap """
  # ---- injected by Mutare: select the active mutant from the environment ----
  #{@selector_bootstrap}
  #{@coverage_mode}

  # ---- injected by Mutare: per-mutant timeout (self-halt; no external kill) --
  #{@timeout_watcher}

  # ---- injected by Mutare: halt when the spawning Mutare process dies --------
  #{@owner_watcher}
  # ---------------------------------------------------------------------------
  """

  # The owner-death watcher again, as a `config/config.exs` prefix: mix evaluates
  # config at boot, *before* the compilers run, so this one injection covers the
  # runs the test bootstrap can't — the one-time metamutant compile (the run most
  # likely to be killed mid-flight and orphaned) and every `mix test`'s boot
  # phase. Prepended ahead of the target's own config so it is armed before any
  # config code that might raise; it calls no `Config` macro, so position is
  # otherwise irrelevant. Inert without `Invocation.owner_watch_env/0` (only
  # `Invocation.mix/4` sets it), so a manual run in a kept sandbox is unaffected.
  #
  # The same "before the compilers run" property carries the compile's wall-clock
  # cap (`Invocation.compile_watcher_ast/0`) — the same self-halt watcher as the
  # per-mutant cap, armed by a dedicated env var (`Invocation.compile_timeout_env/0`)
  # that only the runner's compile invocation sets, so every other sandbox boot
  # evaluates it inert.
  @compile_watcher Macro.to_string(Invocation.compile_watcher_ast())
  @config_rel "config/config.exs"
  # The mirror's manifest of a kept sandbox, sandbox-relative (`Mutare.Sandbox.Mirror.sync/4`).
  @manifest Path.join("_build", ".mutare_mirror")
  @config_bootstrap """
  # ---- injected by Mutare: halt when the spawning Mutare process dies --------
  #{@owner_watcher}
  # ---- injected by Mutare: wall-clock cap for the one metamutant compile -----
  #{@compile_watcher}
  # ---------------------------------------------------------------------------
  """

  # Project prefixes initialize selection and immutable probe mode before target
  # code, even with a custom config_path or a declined inference wrap. Test helpers
  # provide an idempotent fallback, own the capture tables, and enable recording
  # readiness. Dump registration follows the user's ExUnit.start/0.
  @coverage_helper Recorder.helper_source()
  @coverage_setup """
  # ---- injected by Mutare: coverage setup (inert unless probing) ------------
  #{Macro.to_string(Recorder.tables_ast(:harness))}
  # ---------------------------------------------------------------------------
  """
  @coverage_after_suite """
  # ---- injected by Mutare: coverage dump (inert unless probing) -------------
  #{Macro.to_string(Recorder.after_suite_ast())}
  # ---------------------------------------------------------------------------
  """

  # After the user's `ExUnit.start/1` too, so the witness formatter is appended to whatever
  # formatters the helper configured rather than overwritten by them.
  @failure_witness """
  # ---- injected by Mutare: record a failed test (inert unless armed) --------
  #{Macro.to_string(FailureWitness.install_ast())}
  # ---------------------------------------------------------------------------
  """

  # Stable names for the two files Mutare generates (vs. copies): the test helper's
  # basename, joined to each test path, and the single-app coverage helper's relative
  # path. Both modes step the coverage-helper path aside with an `_N` suffix when the
  # original project already owns it; probing the original keeps the path stable.
  @helper_name "test_helper.exs"
  @default_helper "ExUnit.start()\n"
  @coverage_helper_rel "lib/__mutare__/coverage_helper.ex"

  @typedoc """
  Results of `prepare/4` for `--verbose` output, which
  `Mutare.Runner.Compile` relays on the `:on_phase` hook: the app-build seed's outcome
  (`t:Mutare.Sandbox.Seed.summary/0`), and each `mix.exs` whose type-signature-inference
  override was not applied, paired with the reason, in path order. Such a project compiles with
  inference on, which can stretch the one compile from seconds to hours, so a long compile
  should not go unexplained. `test_alias` is the layout's, as the sandbox holds it: where a
  readable alias could not be replaced (the same rewrite, declined), it is opaque, and the
  project files keep the alias they had.
  """
  @type materialized :: %{
          seed: Seed.summary(),
          declined: [{Path.t(), String.t()}],
          test_alias: TestAlias.read()
        }

  @doc """
  Prepare a sandbox for `schema` taken from `root`. Returns the sandbox path and a
  `t:materialized/0` summary of what happened.

  `layout` (`Mutare.Project.TestLayout.read/3`) names the test directories whose
  `test_helper.exs` gets the bootstrap. Each is checked against the project's symlinks
  before the sandbox is claimed, so one that leads outside the project is refused with
  nothing on disk touched (`Mutare.Project.TestPathsError`).

  `opts` may be a `Mutare.Run.Context`, a `Mutare.Options` struct, or a keyword
  list. `:sandbox` selects the target directory; without it Mutare uses a stable
  per-project temp directory (kept mode, the default) or a fresh one (`keep_sandbox:
  false`). The context's project layout controls bootstrap injection into
  umbrella apps; the whole project tree is copied. Its hooks are not consulted —
  the runner reports the summary.

  The sandbox must be separate from the project tree: it may not be the project
  root, contain the project, or live inside it. This check is done here because it
  depends on `root`.

  Mutare will only use a target path that is absent, empty, or already marked as a
  Mutare-owned sandbox. Any other existing path is refused without modification.
  An owned directory is reused only for an explicit `:sandbox` path or when
  `:keep_sandbox` is enabled. If a generated fresh-path sandbox already exists,
  Mutare rejects it as a stale leftover.
  """
  @spec prepare(
          Path.t(),
          Schema.t(),
          TestLayout.t(),
          Context.t() | Options.t() | keyword()
        ) :: {Path.t(), materialized()}
  def prepare(root, %Schema{} = schema, %TestLayout{} = layout, opts \\ []) do
    context = Context.new(opts)
    options = context.options
    project = context.project
    sandbox = sandbox_path(root, options)

    Paths.validate!(root, sandbox)
    helpers = helper_rels(root, layout)
    Ownership.claim!(sandbox, options.keep_sandbox, options.sandbox != nil)

    # Built once for both modes: the manifest carries the generated files, and `wrapped`
    # names the `mix.exs` files whose inference override actually landed — which only the
    # rewrite itself knows, and which `Seed.app_build/6` needs below. `declined` pairs each
    # other `mix.exs` with the rewrite's reason.
    {overrides, wrapped, declined, test_alias} =
      override_files(root, schema, project, options, helpers, layout.test_alias)

    declined = log_declined(declined)

    # Re-materialise the sandbox in place, touching only what changed and pruning what's
    # gone, with every generated file from the **one** `override_files/4` manifest overlaid
    # (metamutant source, coverage helper, wrapped test helper). A fresh sandbox is empty, so
    # the same sync copies the whole project into it. The ownership marker is neither a source
    # nor an override, so the mirror is told to keep it. A kept sandbox also keeps the mirror's
    # manifest, which spares the next sync reading every unchanged file.
    Mirror.sync(
      root,
      sandbox,
      place_project_wrapper(overrides, root, project),
      [exclude: @excluded, managed: [Ownership.marker_name()]] ++
        if(options.keep_sandbox, do: [manifest: @manifest], else: [])
    )

    # Avoid recompiling unchanged dependencies on the one `mix compile` by seeding
    # their already-built artifacts from the original project. Runs for both modes;
    # a kept sandbox reuses its own dep builds except those `mix.lock` has moved,
    # which it drops and reseeds. The reseeded builds are trusted only after the
    # compile succeeds (`compiled/2`).
    Seed.dep_build(root, sandbox, options.keep_sandbox)

    # When a run rewrites only a handful of files (`--line`/`--since`/`--only`, or any
    # `paths:` narrowing — and even a full run with sparse mutation sites), the rest are
    # byte-identical to the original, so their already-built beams are valid. Seed the
    # mutated app's own `_build` too, so the one `mix compile` recompiles only the
    # metamutant file(s) instead of the whole (possibly huge) app — the first-run
    # experience when someone aims Mutare at a single module. Best-effort and fail-safe by
    # construction: it can only ever fall back to today's cold compile. `--no-seed-app-build`
    # (`:seed_app_build` false) opts out entirely, forcing a cold compile.
    seed = Seed.app_build(root, sandbox, schema, options, project, wrapped)

    {sandbox, %{seed: seed, declined: declined, test_alias: test_alias}}
  end

  @doc false
  @spec acquire_lock(Path.t(), Context.t() | Options.t() | keyword()) :: Lock.t() | nil
  def acquire_lock(root, opts \\ []) do
    context = Context.new(opts)
    options = context.options

    if reusable_sandbox?(options) do
      sandbox = sandbox_path(root, options)

      Paths.validate!(root, sandbox)
      Ownership.ensure_lockable!(sandbox)
      Lock.acquire(sandbox)
    end
  end

  # The kept sandbox of a run against `root` — the directory whose `_build` persists from
  # one run to the next — or `nil` when `:keep_sandbox` is off and each run starts from a
  # fresh copy. An explicit `:sandbox` without `:keep_sandbox` is reused as a path but
  # wiped each run, so it is not kept.
  @doc false
  @spec kept_path(Path.t(), Options.t()) :: Path.t() | nil
  def kept_path(root, %Options{keep_sandbox: true} = options), do: sandbox_path(root, options)

  def kept_path(_root, %Options{keep_sandbox: false}), do: nil

  # Read-only counterpart to acquire_lock/2. A preview must not create
  # a directory or consume state from a sandbox a real run would refuse.
  @doc false
  @spec owned_kept_path(Path.t(), Options.t()) :: Path.t() | nil
  def owned_kept_path(root, options) do
    with sandbox when is_binary(sandbox) <- kept_path(root, options),
         true <- Ownership.owned?(sandbox),
         :ok <- Paths.validate!(root, sandbox) do
      sandbox
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Record that a kept `sandbox`'s dependency builds answer to its `mix.lock`, once its
  `mix compile` has succeeded — the only point at which Mix has checked them against it.
  Until then, a dependency build `prepare/4` seeded from the original is not trusted by
  the next run. A sandbox that is not kept has no next run, so nothing is recorded.
  """
  @spec compiled(Path.t(), Options.t()) :: :ok
  def compiled(sandbox, %Options{keep_sandbox: true}), do: Seed.record_lock(sandbox)
  def compiled(_sandbox, %Options{keep_sandbox: false}), do: :ok

  @doc false
  @spec release_lock(Lock.t() | nil) :: :ok
  def release_lock(lock), do: Lock.release(lock)

  @doc """
  Re-render `schema`'s metamutants into an already-prepared `sandbox`, in place.

  This is the poison-recovery path. After a failed compile removes the implicated
  mutant ids and rebuilds the schema, the project copy, bootstrap, coverage
  helper, and seeded builds are still valid. Only the metamutant source files may
  have changed.

  The rewrite is byte-aware, so unchanged files keep their timestamps and Mix
  recompiles as little as possible. The same sandbox path is returned.
  """
  @spec rematerialize(Path.t(), Schema.t()) :: Path.t()
  def rematerialize(sandbox, %Schema{} = schema) do
    write_metamutants(sandbox, schema)
    sandbox
  end

  @doc "The bootstrap snippet prepended to the sandbox's test helper."
  @spec bootstrap() :: String.t()
  def bootstrap, do: @bootstrap

  # --- internals -----------------------------------------------------------

  defp sandbox_path(root, %Options{} = options),
    do: options.sandbox || default_sandbox(root, options.keep_sandbox)

  # Fresh mode gets a unique throwaway dir, salted with this process's OS pid *and*
  # a per-run integer. `System.unique_integer/1` is unique only within *one* BEAM
  # instance, so across separate `mix mutare` runs (two concurrent invocations, or a
  # stale leftover in a shared `/tmp`) the counter restarts and repeats — two runs
  # could land on the same path, and `claim!`'s reset-when-owned would then let one
  # wipe the other's *live* sandbox mid-run (the "weird conflicts"). The OS pid
  # disambiguates concurrent processes and is not reused while this one is alive, so
  # the name is unique by construction. (Mirrors `Mutare.ChangesTest.fresh_tmp/1`.)
  #
  # Kept mode instead needs a *stable* path so the next run finds the same `_build`:
  # derive it deterministically from the project root (a per-project temp dir),
  # unless the caller pinned `:sandbox` explicitly.
  defp default_sandbox(_root, false) do
    Path.join(
      System.tmp_dir!(),
      "mutare_sandbox_#{System.pid()}_#{System.unique_integer([:positive])}"
    )
  end

  defp default_sandbox(root, true) do
    digest =
      :crypto.hash(:sha256, Path.expand(root))
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

    Path.join(System.tmp_dir!(), "mutare_sandbox_#{digest}")
  end

  defp reusable_sandbox?(%Options{sandbox: sandbox, keep_sandbox: keep_sandbox}),
    do: keep_sandbox or sandbox != nil

  # The mirror's byte-aware writer lets poison recovery (`rematerialize/2`) touch only
  # changed metamutants, preserving other mtimes for Mix's incremental compiler.
  # Selection can leave an entry identical to its original even on the first write.
  defp write_metamutants(sandbox, %Schema{metamutants: metamutants}) do
    for {rel, source} <- metamutants do
      Mirror.put_file_if_changed(sandbox, rel, source)
    end
  end

  # The first name in a generated family — `zero`, then `suffixed.(1)`,
  # `suffixed.(2)`, … — that `taken?` rejects: the shared "pick a generated name
  # that doesn't collide with what's already there" primitive. The family is
  # infinite and the taken set finite, so `Enum.find/2` always terminates.
  defp first_free(zero, suffixed, taken?) do
    Stream.iterate(0, &(&1 + 1))
    |> Stream.map(fn
      0 -> zero
      n -> suffixed.(n)
    end)
    |> Enum.find(&(not taken?.(&1)))
  end

  # Minimal child `mix.exs`: only `build_path` matters — it shares the umbrella's
  # single `_build`, so the app compiles once with the rest and its ebin is on the
  # path. No config/deps, so nothing here depends on the target's config layout.
  defp support_mix_exs(app) do
    """
    defmodule #{Macro.camelize(app)}.MixProject do
      use Mix.Project

      def project do
        [app: :#{app}, version: "0.0.0", build_path: "../../_build", elixir: "~> 1.10", deps: []]
      end

      def application, do: []
    end
    """
  end

  defp support_app_rel(root), do: Path.join("apps", support_app_name(root))

  # The umbrella coverage helper lives in a generated child app under `apps/`, named
  # to step aside from any real app at that name (`Mutare.Project` discovers apps from
  # the root, where this app never exists, so it carries no copy of the family: a real
  # `apps/mutare_support` is just a real app, and the helper lands at
  # `mutare_support_1`). Probed against the **project root** as the single source of
  # truth for both modes: in kept mode the name must stay stable across runs (the
  # sandbox accumulates the previous run's app, so probing *it* would drift the name
  # and defeat the `_build` cache), and in fresh mode the sandbox is a copy of root, so
  # the two agree.
  defp support_app_name(root) do
    first_free(
      "mutare_support",
      &"mutare_support_#{&1}",
      &File.exists?(Path.join([root, "apps", &1]))
    )
  end

  # The test helpers whose suite the runner will drive — each gets the selector/timeout/coverage
  # bootstrap wrapped in by `helper_files/3`: one per test directory of every app
  # (`Mutare.Project.TestLayout`). In an umbrella that is *every* app, not just the
  # mutated ones, because a mutant in one app can be killed by a test in another, and the
  # selector must be live in whichever app's process runs the line. Each helper is created if
  # absent.
  defp helper_rels(root, layout) do
    real_root = Path.expand(root)

    for dir <- TestLayout.dirs(layout),
        uniq: true,
        do: Path.join(test_dir!(real_root, dir), @helper_name)
  end

  # Where `path`'s helper really lives, relative to `root`. `Mutare.Options` and
  # `Mutare.Project.MixEval` have refused an entry that leaves the project as written; this
  # also follows the project's symlinks. A link
  # that leads outside is refused like a `..`. A link that stays inside resolves to its target,
  # because the mirror copies a link as a link: a helper written at the link's own path would
  # replace the link and hide every test behind it. An entry the sandbox does not copy
  # (`_build`, …) or that names or descends through a file is refused too: a helper there
  # would sit beside no tests, or overwrite the file.
  defp test_dir!(root, path) do
    case Path.safe_relative(path, root) do
      {:ok, dir} ->
        if Mirror.excluded_path?(root, path, @excluded) do
          refuse_test_path!(root, path, "is not copied into the sandbox")
        end

        # Only a missing directory may be created. A file in the way would be
        # replaced by a directory when the mirror writes the helper.
        case File.stat(Path.join(root, dir)) do
          {:ok, %File.Stat{type: :directory}} ->
            dir

          {:error, :enoent} ->
            dir

          {:ok, _file} ->
            refuse_test_path!(root, path, "is not a directory")

          {:error, :enotdir} ->
            refuse_test_path!(root, path, "has a parent that is not a directory")

          {:error, reason} ->
            refuse_test_path!(root, path, "cannot be read (#{:file.format_error(reason)})")
        end

      :error ->
        refuse_test_path!(root, path, "leads outside the project through a symlink")
    end
  end

  @spec refuse_test_path!(Path.t(), Path.t(), String.t()) :: no_return()
  defp refuse_test_path!(root, path, why),
    do:
      raise(
        Mutare.Project.TestPathsError,
        "test path #{inspect(path)} #{why} (project root #{inspect(root)})"
      )

  # Wrap the user's test helper with the selector/timeout bootstrap, the coverage
  # probe (split around `ExUnit.start/0`; see the constants above) and the failure
  # witness. Shared by both the fresh and keep paths so the rendered helper can't drift.
  defp helper_contents(user_source, attribution) do
    @bootstrap <>
      "\n" <>
      @coverage_setup <>
      "\n" <>
      user_source <>
      "\n" <>
      isolated(attribution <> @coverage_after_suite <> @failure_witness)
  end

  # What follows the user's helper is evaluated from a string, in an environment of its own.
  # Written inline it would be read under whatever the helper aliased and imported:
  # `alias MyApp.Application` sends the witness's `Application.get_env/2` to the target's
  # module, and `import Kernel, except: [if: 2]` takes its conditionals. The one call left
  # in the helper's scope names its module from the root, which no alias reaches.
  defp isolated(source) do
    """
    # ---- injected by Mutare: evaluated apart from this helper's aliases and imports ----
    Elixir.Code.eval_string(#{inspect(source, printable_limit: :infinity)})
    """
  end

  # The probe-gated calls to each coverage-attribution extension
  # (`Mutare.CoverageAttribution`), after the user's helper so the applications and
  # whatever the helper starts are running; empty when no extension attributes.
  defp attribution_source(%Options{extensions: extensions}) do
    attachments =
      for %{module: module, opts: opts} <- extensions,
          Mutare.Reflection.exports?(module, :attach_attribution, 1),
          do: {module, opts}

    case Recorder.attribution_ast(attachments) do
      nil ->
        ""

      ast ->
        """
        # ---- injected by Mutare: coverage attribution (inert unless probing) -------
        #{Macro.to_string(ast)}
        # ---------------------------------------------------------------------------
        """
    end
  end

  # The files Mutare generates rather than copies, keyed by sandbox-relative path (the same
  # key space as `Schema.metamutants` and the mirror's source entries) — the **single manifest**
  # `Mirror.sync/4` overlays in both materialisation modes.
  #
  # Returns `{overrides, wrapped, declined, test_alias}`, where `wrapped` holds the relative
  # paths of the `mix.exs` files that came back with an inference hook actually attached,
  # `declined` pairs every other one with the rewrite's reason, and `test_alias` is the
  # project's as the sandbox now holds it (`t:materialized/0`). `Seed` realigns compile manifests against
  # `wrapped`, never against the list we tried: a file we failed to wrap compiles with
  # inference on, and telling its manifest otherwise both leaves the pathology in place and
  # invents a cache-key mismatch that cold-compiles the app.
  defp override_files(root, %Schema{} = schema, project, options, helpers, test_alias) do
    # Each override carries the bytes it was generated from (`Mirror.override/0`), read once,
    # here or by the scan, so the record of what the sandbox holds names what the run consumed.
    overrides =
      schema
      |> Schema.materialized_files()
      |> Map.merge(coverage_helper_files(root, project))
      |> Map.merge(helper_files(root, helpers, attribution_source(options)))
      |> Map.merge(config_files(root))
      |> Map.merge(RuntimeConfig.files(root, @excluded))
      |> Map.merge(project_files(root, project))

    # Prefix every project with the same bootstrap the test helper gets, so selection
    # and probe mode are initialized before any of the target's own code — whatever
    # its `config_path`, and whether or not its inference hook could be attached.
    # The watchers ride along because they must: activation reaches application
    # startup now, so a mutation that loops or orphans there needs its guard already
    # armed. Every piece is idempotent — repeated umbrella projects, and the test
    # helper's later fallback, preserve the first evaluation rather than reset it.
    #
    # Mark escaping project-evaluation failures, including when inference declines.
    # Wrap in place; only the handful of mix.exs entries need rewriting.
    root_project = Project.project_file(project, ".")

    files =
      overrides
      |> Map.keys()
      |> Enum.filter(&(&1 == root_project or Path.basename(&1) == "mix.exs"))

    # A readable `test` alias is replaced in every project file that holds one, or in none:
    # the setup the runner takes over is the setup those files lose. So one declined wrap
    # among them keeps every alias, and the run treats the project's alias as opaque.
    replacements = alias_replacements(project, test_alias)
    {wrapped_overrides, wrapped, declined} = wrap_projects(overrides, files, replacements)

    case Enum.find(declined, fn {rel, _reason} -> Map.has_key?(replacements, rel) end) do
      nil ->
        {wrapped_overrides, wrapped, declined, test_alias}

      {rel, reason} ->
        {kept_overrides, wrapped, declined} = wrap_projects(overrides, files, %{})
        {kept_overrides, wrapped, declined, {:opaque, {:unwrapped, rel, reason}}}
    end
  end

  defp alias_replacements(_project, {:opaque, _reason}), do: %{}

  defp alias_replacements(project, %TestAlias{projects: projects}),
    do: Map.new(projects, fn {dir, steps} -> {Project.project_file(project, dir), steps} end)

  defp wrap_projects(overrides, files, replacements) do
    Enum.reduce(files, {overrides, MapSet.new(), []}, fn rel, {acc, wrapped, declined} ->
      {content, origin} = Map.fetch!(acc, rel)

      case CompilerOptions.project_source(content, Map.get(replacements, rel)) do
        {:hooked, source} ->
          {Map.put(acc, rel, {@bootstrap <> ProjectEvaluation.wrap(source), origin}),
           MapSet.put(wrapped, rel), declined}

        {:declined, source, reason} ->
          {Map.put(acc, rel, {@bootstrap <> ProjectEvaluation.wrap(source), origin}), wrapped,
           [{rel, reason} | declined]}
      end
    end)
  end

  # Mix and the seed refer to the project file as spelled in MIX_EXS. Only the
  # mirror needs the resolved parent: an override at the link would replace it.
  # Keep the leaf as written, so a symlink at the file itself gets a private wrapper.
  defp place_project_wrapper(overrides, root, %Project{project_file: file})
       when is_binary(file) do
    parent = Path.dirname(file)

    with {:ok, wrapper} <- Map.fetch(overrides, file),
         {:ok, resolved} <- Path.safe_relative(parent, root),
         destination = Path.join(resolved, Path.basename(file)),
         true <- destination != file,
         false <- Mirror.excluded_path?(root, parent, @excluded) do
      overrides |> Map.delete(file) |> Map.put(destination, wrapper)
    else
      _ -> overrides
    end
  end

  defp place_project_wrapper(overrides, _root, _project), do: overrides

  # Log (opt-in debug) each declined wrap, as `Seed` does for its own fallback, and hand them
  # back in path order so the runner's narration is stable from run to run.
  defp log_declined(declined) do
    declined = Enum.sort(declined)

    for {file, reason} <- declined,
        do: Logger.debug("Mutare: #{file} keeps type-signature inference on — " <> reason)

    declined
  end

  # Root and real umbrella children, plus the generated support project's mix.exs
  # already present in coverage_helper_files/2. Derived from the original project
  # on every materialisation so retained sandboxes never stack wrappers. An unreadable
  # mix.exs is dropped — the third way a project dir ends up unwrapped, and why `Seed`
  # cannot infer the wrapped set from `Project.project_dirs/1`.
  defp project_files(root, project) do
    for dir <- Project.project_dirs(project),
        rel = Project.project_file(project, dir),
        {:ok, source} <- [File.read(Path.join(root, rel))],
        into: %{},
        do: {rel, {source, source}}
  end

  # The root config with the owner-death watcher prepended (see
  # `@config_bootstrap`). Mix loads the default `config_path` whenever the file
  # exists, so a target that ships none gets a generated one holding just the
  # watcher. Deliberately no attempt to resolve a custom `config_path:` — that
  # would mean divining it from `mix.exs` without evaluating target build code.
  # A project pointing `config_path` elsewhere simply never loads this file
  # (harmless dead weight): the project prefix still guards owner death and
  # runtime deadlines, but the compile's own deadline lives only in this config
  # prefix. The content is derived from the *root's* config on every (re-)materialisation, so
  # kept-mode syncs are stable and never stack a second prefix.
  defp config_files(root) do
    case File.read(Path.join(root, @config_rel)) do
      {:ok, original} -> %{@config_rel => {@config_bootstrap <> "\n" <> original, original}}
      {:error, _} -> %{@config_rel => {"import Config\n\n" <> @config_bootstrap, :generated}}
    end
  end

  # The dependency-free coverage helper, compiled with the app so the metamutant's per-site
  # `hit/1` call resolves (the module uses an Erlang-style atom name to avoid colliding with a
  # target's own `MutareCov`). A single app's root `lib/` is compiled, so the helper goes there;
  # an umbrella root has no compiled `lib/`, so it becomes a generated child app under `apps/`
  # that `mix compile` builds with the rest (its ebin is on every app's code path — no per-app
  # dep edit needed).
  defp coverage_helper_files(root, %{umbrella?: true}) do
    app_rel = support_app_rel(root)
    app = Path.basename(app_rel)

    %{
      Path.join([app_rel, "mix.exs"]) => {support_mix_exs(app), :generated},
      Path.join([app_rel, "lib", "mutare_cov.ex"]) => {@coverage_helper <> "\n", :generated}
    }
  end

  defp coverage_helper_files(root, _project) do
    %{coverage_helper_rel(root) => {@coverage_helper <> "\n", :generated}}
  end

  # The single-app coverage-helper rel-path, probed against the **project root** (like
  # `support_app_name/1`), so both modes agree and the chosen path stays stable across kept
  # runs. The `_N` suffix is reached only if the target itself ships
  # `lib/__mutare__/coverage_helper.ex` (essentially never — the `__mutare__` namespace is
  # reserved); when it does, that file is a mutated source in `metamutants`, so probing root
  # steps the helper aside and the `Map.merge` keys stay distinct. (Fresh's sandbox is a copy of
  # root, so probing root matches probing the sandbox; probing the *accumulating* sandbox in
  # kept mode would instead drift the name run-to-run.)
  defp coverage_helper_rel(root) do
    first_free(
      @coverage_helper_rel,
      &"lib/__mutare__/coverage_helper_#{&1}.ex",
      &File.exists?(Path.join(root, &1))
    )
  end

  defp helper_files(root, helpers, attribution) do
    Map.new(helpers, fn rel ->
      case File.read(Path.join(root, rel)) do
        {:ok, source} -> {rel, {helper_contents(source, attribution), source}}
        _ -> {rel, {helper_contents(@default_helper, attribution), :generated}}
      end
    end)
  end
end
