defmodule Mutare.Sandbox.Command.Invocation do
  @moduledoc """
  Spawn `mix` against a materialised sandbox as a fresh OS process.

  Every mutant is exercised by its own `mix test` process: the sources never
  change between runs, so mix's incremental compiler finds nothing to rebuild
  and the per-mutant cost is process boot plus the suite. `MIX_ENV=test` and
  the variables selecting the mutant (`Mutare.Selector.environment/1`) are always
  set; the rest of a run's environment comes from named **run options**
  (`t:run_opts/0`) — an optional wall-clock `:cap` (a mutation can turn a
  terminating loop infinite), the compile's own cap and compiler switches, the
  coverage probe's capture vars, the heap cap, the original project's root
  (`project_root_env/0`) and project file (`MIX_EXS`), and the per-worker partition entry.

  This module implements run invocation: the environment it
  runs under (`environment/2`, the one builder every sandbox `mix` goes through;
  `mix_env/0`; the self-hosting isolation vars), the raw spawn
  (`mix/4`/`timed_mix/4`), and the **timeout enforcement mechanism** — the env var
  used to pass the cap (`timeout_env/0`) and the dependency-free watcher AST
  (`watcher_ast/0`) that `Mutare.Sandbox` renders into the target's project prefix
  and test-bootstrap fallback.
  The matching half — *decoding* what a run did from its exit code — is
  `Mutare.Sandbox.Command`; the codes both halves share are the leaf
  `Mutare.Sandbox.Command.Exit`, and `Mutare.Sandbox.Command.timed_test/5`
  composes the two (run here, decode there).

  ## The reserved variable set is the builder's key set

  Every variable Mutare sets on a sandbox `mix` is emitted by `environment/2` —
  there is no raw env passthrough — so `reserved_env_names/0` is *derived* from it
  (the builder run with every option armed), not maintained alongside it. A new run
  option cannot be forgotten from the reserved set, because the set is whatever the
  builder emits. The one key deliberately outside it is the `:partition` entry: its
  name is the user's `:partition_env`, appended last, and the reserved set is what
  `Mutare.Options` validates that name against.

  ## Self-halt watchers

  The cap is not enforced by killing a process tree (which needs platform-specific
  signals); instead the watcher reads `timeout_env/0` and, after the deadline,
  `System.halt/1`s the run itself with `Mutare.Sandbox.Command.Exit.timeout/0`.

  A second, structurally identical self-halt guards against the opposite failure:
  the *owner* dying rather than the run overrunning. Every run's stdin is a pipe
  whose write end only the spawning Mutare process holds, so if that process dies
  — however abruptly — the pipe hits EOF. The owner-death watcher
  (`owner_watch_ast/0`, gated by `owner_watch_env/0`, rendered by `Mutare.Sandbox`
  into the sandbox's project prefix, config and test bootstrap) blocks reading stdin
  and halts the run with `Mutare.Sandbox.Command.Exit.owner_lost/0` as soon as EOF is read,
  so no sandbox `mix` outlives the run that spawned it.
  """

  alias Mutare.Coverage.Recorder
  alias Mutare.Sandbox.Command.{Exit, FailureWitness, TestNames}
  alias Mutare.Sandbox.CompilerOptions
  alias Mutare.Selector

  @timeout_env "MUTARE_TIMEOUT"
  @compile_timeout_env "MUTARE_COMPILE_TIMEOUT"
  @owner_watch_env "MUTARE_OWNER_WATCH"
  @project_root_env "MUTARE_PROJECT_ROOT"
  @erl_options_env "ELIXIR_ERL_OPTIONS"
  @mix_env "test"

  @doc """
  The `MIX_ENV` every sandbox `mix` runs under (`"test"`). The single home for the value,
  so `Mutare.Sandbox` (which builds `_build/<env>/lib` paths) and `Mutare.Transform.Uses`
  share it rather than re-hardcoding the string.
  """
  @spec mix_env() :: String.t()
  def mix_env, do: @mix_env

  @doc "Env var the runner sets to give a mutant run its wall-clock cap (ms)."
  @spec timeout_env() :: String.t()
  def timeout_env, do: @timeout_env

  @doc """
  Env var the runner sets to give the **one metamutant compile** its wall-clock
  cap (ms).

  A sibling of `timeout_env/0` with its own name on purpose: the watcher that
  reads it (`compile_watcher_ast/0`) lives in the sandbox `config/config.exs`
  prefix, which mix evaluates on *every* sandbox boot — so it must be armed only
  when `Mutare.Runner` sets this variable on the compile invocation, and stay
  inert on the baseline, the coverage probe, and every per-mutant `mix test`
  (whose cap is `timeout_env/0`, armed from the project prefix with a
  test-bootstrap fallback).
  """
  @spec compile_timeout_env() :: String.t()
  def compile_timeout_env, do: @compile_timeout_env

  @doc """
  Env var that arms the owner-death watcher (`owner_watch_ast/0`).

  Set by `mix/4` on every sandbox run, and only there: the watcher halts the run
  the moment stdin hits EOF, which is the owner-died signal *only* when stdin is
  the spawning process's pipe. A sandbox `mix` run by hand (or by CI with stdin
  at `/dev/null`) must stay unaffected, so the watcher is inert unless this
  variable is set.
  """
  @spec owner_watch_env() :: String.t()
  def owner_watch_env, do: @owner_watch_env

  @doc """
  Env var naming the absolute path of the directory the sandbox is a copy of
  (`Mutare.Project`'s `copy_root`: the umbrella root, or the single project's root).

  The sandbox lives under the system temp dir and carries no `.git`, so a target
  config that derives something from where it lives — a per-worktree test database
  named from the checkout's path or branch — reads the sandbox instead of the
  checkout. This is the target's way back: `System.get_env("MUTARE_PROJECT_ROOT")`,
  falling back to its usual derivation outside Mutare. The runner sets it (the
  `:project_root` run option) on every sandbox `mix` it spawns, the one compile
  included, since `mix compile` evaluates the target's config too.
  """
  @spec project_root_env() :: String.t()
  def project_root_env, do: @project_root_env

  @typedoc """
  The named run options every sandbox `mix` is invoked with. Each one maps to the
  environment entries `environment/2` emits for it:

    * `:cap` (ms, or `nil`) — the run's wall-clock cap, handed to the injected timeout
      watcher (`timeout_env/0`), which halts the run itself if it overruns.
    * `:compile_cap` (ms, or `nil`) — the **one metamutant compile**'s wall-clock cap
      (`compile_timeout_env/0`), armed only on that invocation.
    * `:compile` (boolean) — the compiler switches that speed the one compile
      (`Mutare.Sandbox.CompilerOptions.compiler_env/0`).
    * `:coverage` (`{dump_path, root}`, or `nil`) — the coverage probe's capture
      flag, dump path and path-normalisation root (`Mutare.Coverage.Recorder`).
    * `:failure_witness` (a directory, or `nil`) — where the test bootstrap records that a
      test failed and which test files the run loaded
      (`Mutare.Sandbox.Command.FailureWitness`).
    * `:test_names` (a path, or `nil`) — the file naming the only tests to run
      (`Mutare.Sandbox.Command.TestNames`).
    * `:max_heap_mb` (MB, or `nil`) — the per-process heap cap (`emulator_flags_env/1`).
    * `:schedulers` (a count, `:all`, or `nil`) — the run's scheduler threads
      (`emulator_flags_env/1`).
    * `:project_root` (a path, or `nil`) — the directory the sandbox is a copy of,
      expanded to an absolute path (`project_root_env/0`).
    * `:project_file` (a path relative to the sandbox, or `nil`) — the root's Mix
      project file (`Mutare.Project`'s `project_file`), as Mix's `MIX_EXS`.
    * `:partition` (`[{name, id}]` or `[]`) — the user-named partition entry
      (`Mutare.Runner.Partitions.entry/2`), appended last.

  Every option is optional. An absent `:cap`, `:compile_cap`, `:coverage`,
  `:failure_witness`, `:test_names`, `:project_root` or `:project_file` clears its variables explicitly
  rather than emitting nothing, so a value inherited from Mutare's own environment cannot
  enable a watcher, probe, witness or filter omitted from this invocation's options, nor point Mix
  at another project file. The remaining absent options emit nothing. `MIX_TARGET` is
  never set or cleared: every sandbox `mix` inherits it, so the target the caller names
  is the one discovery, the compile and each `mix test` get (`Mutare.Project.MixEval`'s
  "Target").
  """
  @type run_opts :: [run_opt()]

  @typedoc "One run option of `t:run_opts/0`."
  @type run_opt ::
          {:cap, pos_integer() | nil}
          | {:compile_cap, pos_integer() | nil}
          | {:compile, boolean()}
          | {:coverage, {Path.t(), Path.t()} | nil}
          | {:failure_witness, Path.t() | nil}
          | {:test_names, Path.t() | nil}
          | {:max_heap_mb, pos_integer() | nil}
          | {:schedulers, pos_integer() | :all | nil}
          | {:project_root, Path.t() | nil}
          | {:project_file, Path.t() | nil}
          | {:partition, [{String.t(), String.t()}]}

  @doc """
  Run `mix <args>` in `sandbox` as a fresh OS process, returning
  `{output, exit_status}`.

  The environment is `environment/2` of `mutant_id` and `opts` (see `t:run_opts/0`).
  `mutant_id` is a runtime identity (`Mutare.Selector.baseline/0` for a baseline
  run); for a schema mutant, `Selector.environment/1` splits its `{file, local_id}`
  into the namespace and integer environment variables, and integer calls clear any
  inherited namespace.

  A named selection starts through `elixir` with `TestNames.launcher/0`, which adds the
  names to Mix's arguments inside the VM before entering its normal CLI.
  """
  @spec mix(Path.t(), [String.t()], Mutare.RuntimeId.t(), run_opts()) ::
          {String.t(), non_neg_integer()}
  def mix(sandbox, args, mutant_id, opts \\ []) do
    {executable, args} =
      if opts[:test_names],
        do: {"elixir", ["-e", TestNames.launcher(), "--" | args]},
        else: {"mix", args}

    System.cmd(executable, args,
      cd: sandbox,
      stderr_to_stdout: true,
      env: environment(mutant_id, opts)
    )
  end

  @doc """
  The full environment a sandbox `mix` for `mutant_id` runs under, given its run
  options (`t:run_opts/0`) — the one builder `mix/4` uses and `reserved_env_names/0`
  derives from.

  Always present: `MIX_ENV`, the owner-death watcher's arming variable, the two
  self-hosting isolation variables, and the selector variables for `mutant_id`. Then
  one group per armed option, in `t:run_opts/0` order, and the `:partition` entry
  last. Pure apart from reading Mutare's *own* environment where an entry merges
  with an inherited value (`emulator_flags_env/1`, `CompilerOptions.compiler_env/0`).
  """
  @spec environment(Mutare.RuntimeId.t(), run_opts()) :: [{String.t(), String.t() | nil}]
  def environment(mutant_id, opts \\ []) do
    [
      {"MIX_ENV", @mix_env},
      # Arm the owner-death watcher: this run's stdin is our pipe, so EOF on it
      # means we died and the run must halt itself rather than orphan.
      {@owner_watch_env, "1"},
      # Self-hosting isolation: give the suite-under-test a private selection
      # key so its own `Selector.put/1` calls can't clobber the harness's
      # active-mutant slot. Inert on a normal target (no `Mutare.Selector`
      # compiled in); see `Mutare.Selector`'s moduledoc.
      {Selector.override_env(), Selector.suite_key()},
      # The same isolation for the coverage helper module name: give the
      # suite-under-test's `test/support/mutare_cov.ex` stand-in a private name so
      # it can't co-define `:mutare_cov` with the real helper the sandbox writes
      # (a clash that breaks the probe's `dump/1`). Inert on a normal target (no
      # such stand-in compiled in); see `Mutare.Coverage.Recorder`'s moduledoc.
      {Recorder.fixture_override_env(), Recorder.suite_fixture_module()}
    ] ++
      Selector.environment(mutant_id) ++
      cap_env(@timeout_env, opts[:cap]) ++
      cap_env(@compile_timeout_env, opts[:compile_cap]) ++
      compile_env(opts[:compile]) ++
      coverage_env(opts[:coverage]) ++
      failure_witness_env(opts[:failure_witness]) ++
      test_names_env(opts[:test_names]) ++
      emulator_flags_env(opts) ++
      project_root_entry(opts[:project_root]) ++
      project_file_entry(opts[:project_file]) ++
      Keyword.get(opts, :partition, [])
  end

  # An unarmed cap *clears* its variable rather than omitting it. `System.cmd/3`
  # merges `:env` over the parent's environment, and the watchers now arm from the
  # `mix.exs` prefix — which every sandbox `mix` evaluates, the one metamutant
  # compile included. Omitting the entry would let a `MUTARE_TIMEOUT` inherited from
  # Mutare's own environment (dogfooding sets it on the suite-under-test) halt the
  # compile, whose cap is deliberately a separate variable so it stays inert.
  defp cap_env(var, nil), do: [{var, nil}]
  defp cap_env(var, ms) when is_integer(ms) and ms > 0, do: [{var, Integer.to_string(ms)}]

  defp compile_env(true), do: CompilerOptions.compiler_env()
  defp compile_env(_), do: []

  # The dump path and the path-normalisation root travel in env vars so the helper,
  # running with a per-app cwd in an umbrella, writes one union dump with
  # root-relative keys.
  defp coverage_env(nil),
    do: [{Recorder.env_var(), nil}, {Recorder.dump_path_env(), nil}, {Recorder.root_env(), nil}]

  defp coverage_env({dump, root}) when is_binary(dump) and is_binary(root),
    do: [{Recorder.env_var(), "1"}, {Recorder.dump_path_env(), dump}, {Recorder.root_env(), root}]

  # Cleared when absent, like the caps: a witness path inherited from an outer run (Mutare
  # under Mutare) would otherwise collect a fixture run's failures.
  defp failure_witness_env(nil), do: [{FailureWitness.env(), nil}]
  defp failure_witness_env(path) when is_binary(path), do: [{FailureWitness.env(), path}]

  # Cleared when absent, like the witness: an outer run's names would narrow a fixture's run.
  defp test_names_env(nil), do: [{TestNames.env(), nil}]
  defp test_names_env(path) when is_binary(path), do: [{TestNames.env(), path}]

  # Cleared when absent, like the caps: Mutare's own suite runs under Mutare, so an
  # inherited `MUTARE_PROJECT_ROOT` would otherwise name the outer project to a fixture's
  # sandbox. Expanded here, so a relative `copy_root` (`"."`) reaches the target absolute.
  defp project_root_entry(nil), do: [{@project_root_env, nil}]
  defp project_root_entry(root) when is_binary(root), do: [{@project_root_env, Path.expand(root)}]

  # Cleared when absent: `MIX_EXS` is Mix's own variable, read wherever a `mix` starts, so
  # one inherited from Mutare's environment would otherwise choose the sandbox's project.
  defp project_file_entry(nil), do: [{"MIX_EXS", nil}]
  defp project_file_entry(file) when is_binary(file), do: [{"MIX_EXS", file}]

  # Every run option armed with a representative value: the environment this builds
  # names every variable Mutare can set, and nothing else.
  @every_option [
    cap: 1,
    compile_cap: 1,
    compile: true,
    coverage: {"mutare_coverage.dump", "."},
    failure_witness: "mutare_failure_witness",
    test_names: "mutare_test_names",
    max_heap_mb: 1,
    schedulers: 1,
    project_root: ".",
    project_file: "mix.exs"
  ]

  @doc """
  The environment variable names Mutare itself sets on a sandbox `mix`: the keys of
  `environment/2` with every run option armed (`:partition` excepted — its name is
  the user's, and this set is what it is validated against).

  Derived, not listed: a run option added to `environment/2` is reserved by
  construction. `Mutare.Options` rejects a `:partition_env` that collides with one
  of these, since the partition entry is appended to the environment and a
  duplicate key's resolution is unspecified (it would silently clobber e.g.
  `MIX_ENV`).
  """
  @spec reserved_env_names() :: [String.t()]
  def reserved_env_names do
    Selector.baseline()
    |> environment(@every_option)
    |> Enum.map(fn {name, _value} -> name end)
  end

  @doc """
  The one `ELIXIR_ERL_OPTIONS` entry carrying the emulator flags a sandbox run is
  armed with — `:max_heap_mb` and `:schedulers` of `t:run_opts/0` — or `[]` when
  neither is armed. One entry for both, since they share the variable.

  A pre-existing `ELIXIR_ERL_OPTIONS` in Mutare's own environment is preserved
  and the flags appended after it (later emulator flags win), so a user's flags
  survive with Mutare's applied on top. With nothing armed the inherited value
  reaches the run untouched.

  ## `:max_heap_mb` — `+hmax <words>`

  The emulator's default per-process `max_heap_size`, which **kills the offending
  process** when exceeded. This is the memory analogue of the wall-clock watcher, and
  like it needs nothing platform-specific: no cgroups, no `ulimit`, no process
  tree to hunt down. A mutation that makes code allocate without bound (the
  motivating incident: a dropped guard turning a function unconditionally
  self-recursive, ~25GB RSS in under a second, OOM-killed) then dies as an
  ordinary, fast, attributable test failure inside the run — the growing heap
  belongs to the test process exercising the mutant — instead of racing the
  kernel's OOM killer for the whole host.

  One limitation: `max_heap_size` counts the process *heap* — lists, tuples,
  maps, small binaries (the incident's growth shape, and the common one for
  runaway recursion). Large (refc) binaries live off-heap and are not counted,
  so a pure binary-append runaway is not contained by this cap.

  Not applied to the one metamutant compile: the metamutant is ~25× the source
  and the compiler's per-process memory is legitimately large — a cap sized for
  the suite's runtime could sink the build. The runtime runs (baseline, coverage
  probe, every per-mutant `mix test`) all get it — the baseline doubles as
  validation that the suite itself fits under the cap, so a too-small value
  surfaces as a red baseline up front rather than as false kills mid-run.

  ## `:schedulers` — `+S <n>:<n>`

  Trims the run's BEAM to `n` scheduler threads, all online. `:workers` such runs
  execute at once, and an untrimmed BEAM takes every core for itself, so without
  this the per-mutant phase oversubscribes the CPU by the worker count. Dirty CPU
  schedulers follow the count, and so does whatever the suite derives from
  `System.schedulers_online/0` — ExUnit's default `max_cases` above all, so a
  trimmed run executes fewer async tests at once. `:all` (and `nil`) emit no flag.

  The baseline runs under the same count as the mutants, so it checks the suite is
  green at the concurrency they get, and times it at their speed — the per-mutant
  cap is a multiple of that time. The coverage probe uses the same trim, so a
  suite that branches on scheduler count executes the same paths. The one compile
  runs without a scheduler trim.
  """
  @spec emulator_flags_env(run_opts()) :: [{String.t(), String.t()}]
  def emulator_flags_env(opts) do
    case heap_flag(opts[:max_heap_mb]) ++ scheduler_flag(opts[:schedulers]) do
      [] -> []
      flags -> [{@erl_options_env, Enum.join(inherited_emulator_flags() ++ flags, " ")}]
    end
  end

  defp heap_flag(nil), do: []

  defp heap_flag(mb) when is_integer(mb) and mb > 0,
    do: ["+hmax #{div(mb * 1_048_576, :erlang.system_info(:wordsize))}"]

  defp scheduler_flag(nil), do: []
  defp scheduler_flag(:all), do: []
  defp scheduler_flag(count) when is_integer(count) and count > 0, do: ["+S #{count}:#{count}"]

  defp inherited_emulator_flags do
    case System.get_env(@erl_options_env) do
      nil -> []
      "" -> []
      existing -> [existing]
    end
  end

  @doc """
  Like `mix/4`, but wall-clock-timed: returns `{elapsed_ms, output, exit_status}`.
  `opts` are the run options (`t:run_opts/0`), passed straight through.
  """
  @spec timed_mix(Path.t(), [String.t()], Mutare.RuntimeId.t(), run_opts()) ::
          {non_neg_integer(), String.t(), non_neg_integer()}
  def timed_mix(sandbox, args, mutant_id, opts \\ []) do
    {micros, {output, status}} = :timer.tc(fn -> mix(sandbox, args, mutant_id, opts) end)
    {div(micros, 1000), output, status}
  end

  @doc """
  Dependency-free watcher that enforces a mutant run's wall-clock cap.

  Reads `timeout_env/0`: with no cap it is inert, otherwise it spawns a process
  that sleeps for the cap and then `System.halt/1`s the run with
  `Mutare.Sandbox.Command.Exit.timeout/0` — so the run halts *itself* and there is
  no process tree to kill. `Mutare.Sandbox` renders this AST into the target
  project prefix and test-bootstrap fallback, alongside `Mutare.Selector.bootstrap_ast/0`,
  so the target needs nothing platform-specific and no dependency on Mutare.
  The first armed evaluation starts the deadline; later prefixes cannot reset it.
  """
  @spec watcher_ast() :: Macro.t()
  def watcher_ast, do: deadline_watcher(@timeout_env)

  @doc """
  Dependency-free watcher that enforces the one metamutant compile's wall-clock cap.

  The same self-halt watcher as `watcher_ast/0`, armed by `compile_timeout_env/0`
  instead: `Mutare.Sandbox` renders it into the sandbox's `config/config.exs`
  prefix (mix evaluates config before the compilers run, the same property the
  owner-death watcher uses), and `Mutare.Runner` sets the variable only on the
  compile invocation — so a thrashing compile halts itself with
  `Mutare.Sandbox.Command.Exit.timeout/0` instead of blocking the run
  indefinitely, and every other sandbox boot evaluates the watcher inert.
  """
  @spec compile_watcher_ast() :: Macro.t()
  def compile_watcher_ast, do: deadline_watcher(@compile_timeout_env)

  # The self-halt deadline primitive both wall-clock watchers share: read a cap
  # (ms) from `env_var`, then sleep-and-halt with the timeout exit code. Inert
  # when the variable is unset or empty, so each watcher fires only for the run
  # kind whose invocation arms it.
  defp deadline_watcher(env_var) do
    timeout_exit = Exit.timeout()

    quote do
      case System.get_env(unquote(env_var)) do
        nil ->
          :ok

        "" ->
          :ok

        raw ->
          key = {:mutare_deadline, unquote(env_var)}

          unless :persistent_term.get(key, false) do
            :persistent_term.put(key, true)

            spawn(fn ->
              Process.sleep(String.to_integer(raw))
              System.halt(unquote(timeout_exit))
            end)
          end
      end
    end
  end

  @doc """
  Dependency-free watcher that halts a sandbox run whose owner died.

  Reads `owner_watch_env/0`: unset (a manual run in a kept sandbox, CI with a
  closed stdin) it is inert, otherwise it spawns a process that blocks reading
  stdin and, on `:eof`, `System.halt/1`s the run with
  `Mutare.Sandbox.Command.Exit.owner_lost/0`. Under `mix/4` the run's stdin is a
  pipe whose write end only the owning Mutare process holds; when that process
  dies — clean exit, crash, or SIGKILL (the kernel closes its descriptors) — the
  pipe hits EOF and the run reaps itself, instead of surviving re-parented (a
  compute-bound `mix` never touches stdout, so it would otherwise run on
  untouched). `Mutare.Sandbox` renders this AST into the sandbox's
  project prefix, `config/config.exs` (mix evaluates config before compiling, so the one-time
  metamutant compile and every run's boot phase are covered) and into the test
  bootstrap alongside `watcher_ast/0` (covering suites under a config layout the
  config injection can't reach). Like the timeout watcher, it needs nothing
  platform-specific and no dependency on Mutare — the same self-halt primitive
  pointed at a second hazard. Only the first armed evaluation starts a watcher.

  No data is sent on stdin under `mix/4` (Mutare writes nothing to the pipe),
  so the watcher simply re-blocks on anything that isn't `:eof`; a target suite
  that reads stdin receives the same input as without the watcher —
  a silent, open pipe.
  """
  @spec owner_watch_ast() :: Macro.t()
  def owner_watch_ast do
    owner_watch_env = @owner_watch_env
    owner_lost_exit = Exit.owner_lost()

    quote do
      case System.get_env(unquote(owner_watch_env)) do
        nil ->
          :ok

        "" ->
          :ok

        _armed ->
          key = {:mutare_owner_watch, unquote(owner_watch_env)}

          unless :persistent_term.get(key, false) do
            :persistent_term.put(key, true)

            spawn(fn ->
              watch = fn watch ->
                # `:io.get_line/2` (not `IO.read/2`) so the rendered snippet stays
                # stable across Elixir versions in the target project.
                case :io.get_line(:standard_io, "") do
                  :eof -> System.halt(unquote(owner_lost_exit))
                  {:error, _} -> System.halt(unquote(owner_lost_exit))
                  _data -> watch.(watch)
                end
              end

              watch.(watch)
            end)
          end
      end
    end
  end
end
