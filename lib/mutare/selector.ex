defmodule Mutare.Selector do
  @moduledoc """
  Runtime selection of the active mutant.

  The active mutant is constant for an entire suite run, so it is read once from
  the environment in the sandbox mix.exs prefix, before target project code, and
  stashed in `:persistent_term` (O(1) reads, built for write-once/read-many). Every
  selector site in the metamutant reads this key, normally hoisted to one read per
  function activation.

  Eligible functions run their uninstrumented source when the active mutation
  belongs elsewhere: a lifted function through a copy of its original clauses, a
  function that stays in place through a second body chosen after its one read.
  Pure direct self-recursion may stay in a lifted function's clean clauses without
  rereading the selector; it relies on selection remaining stable during the
  computation. Ordinary entries and effectful recursion still read afresh, so
  `put/1` can select another mutant between in-process calls.

  A schema mutant is stored as `{root_relative_file, local_id}` in that single
  slot, the file as an **atom** (`namespace_key/1`): every instrumented function
  compares it on entry, and an atom compares in one instruction where a path string
  of equal length is read byte by byte. `Mutare.Metamutant` projects the slot to the
  local integer for the active file, the stored baseline, or `:inactive` for other files.
  Thus only one file can be active and inactive files still short-circuit coverage
  before its tracking-flag read. `put/1` and `active/0` speak the string form.
  Standalone transforms continue to select by plain integer, including `:start_id`.
  The bootstrap combines `MUTARE_ACTIVE_MUTANT` (the local integer) with
  `MUTARE_MUTANT_NAMESPACE` (the file); the runner translates report ids before
  setting these. An absent namespace retains standalone integer selection.

  ## Two baselines

  With no mutant active the slot holds one of two values, and which one is as constant
  for the run as the selection is, so the bootstrap decides it in the same place:

    * `baseline/0` (`0`) where coverage may be recorded: the probe's VM, and any VM the
      bootstrap never ran in (the slot's default — Mutare's own tests select it too).
      A coverage record there goes on to read its readiness flag.
    * `idle_baseline/0` (`-1`) in every other bootstrapped VM with no mutant: the green
      baseline run and each later run that checks a selection with no mutant. Nothing can
      record there, and a coverage record learns that from the id it already holds — its
      comparison with `baseline/0` fails, as it does under a mutant — instead of
      reading the readiness flag at every site.

  Both baselines run the instrumented code, and no selector, gate or exclusion names
  either. Every baseline is at or below `baseline/0` and every mutant id above it, so one
  comparison tells the two kinds apart (`Mutare.Transform.CleanRegion`). The runner still
  asks for a baseline run by `baseline/0`. `active/0` returns that same id for either
  baseline, so `with_selection/2` saves and restores the slot itself.

  This module defines both sides of that contract: `Mutare.Metamutant` uses its key
  and baseline when building selectors, while `Mutare.Sandbox` renders
  `bootstrap_ast/0` into the target project's dependency-free project prefix, with
  an idempotent fallback in the test bootstrap.

  ## Self-hosting: a private key for the suite-under-test

  When the target *is* Mutare, the suite-under-test contains Mutare's own tests,
  many of which drive selection directly (`put/1`, building fixtures via
  `Mutare.Transform`) to exercise the machinery. If those tests wrote the *same*
  `:persistent_term` slot the harness uses to hold the mutant-under-test, they
  would clobber it mid-run — the active mutant would silently revert to baseline
  and every mutant whose killing test ran afterwards would register a **false
  survivor** (see `NOTES.md`, "Self-hosting").

  So the *runtime* key is configurable: `key/0` returns `default_key/0`
  (`:mutare_active`, the harness key) unless `override_env/0` names another, in
  which case the suite plays in that private slot. `Mutare.Sandbox.Command` sets
  that env var (to `suite_key/0`) on every sandbox `mix` it spawns, so the
  suite-under-test reads/writes `:mutare_active__suite` while the *real*
  metamutant — whose sites and bootstrap bake `default_key/0` as literals at
  transform time, in the harness process where the override is unset — keeps
  reading `:mutare_active`. The two never collide. On a normal target there is no
  `Mutare.Selector` compiled in, so the env is inert.

  ## A private key per process

  Ahead of both, a process may hold a private key in its dictionary (`process_key/0`).
  `key/0` returns it there, so a metamutant transformed in that process bakes it into its
  selector sites and `put/1`/`active/0` read and write it: two processes holding different
  private keys select independently. `Mutare.Test.isolate_selector/0` gives each execution of
  an ExUnit test module one, which is what lets tests that drive selection run `async: true`.
  """

  @key :mutare_active
  @env_var "MUTARE_ACTIVE_MUTANT"
  @namespace_env "MUTARE_MUTANT_NAMESPACE"
  @baseline 0
  # Below `@baseline`, as the moduledoc's ordering needs.
  @idle_baseline -1
  # An atom holds at most 255 characters; a longer path keeps its string form.
  @atom_limit 255
  # The env var that lets a sandbox suite-under-test select on a private key (see
  # the moduledoc). Set by `Mutare.Sandbox.Command` on every sandbox `mix`; unset
  # in the harness process, so harness-side site/bootstrap baking keeps `@key`.
  @override_env "MUTARE_SELECTOR_KEY"
  @suite_key "mutare_active__suite"
  # The process-dictionary key under which a process holds a private selection key (see the
  # moduledoc); read ahead of the environment override.
  @process_key :mutare_selector_key

  @doc """
  The `:persistent_term` key the metamutant reads at runtime.

  The calling process's private key (`process_key/0`) where it holds one; else the key
  `override_env/0` names — the knob self-hosting needs so the suite-under-test does not
  clobber the harness's active-mutant slot (see the moduledoc); else `default_key/0`
  (`:mutare_active`).
  """
  @spec key() :: atom()
  def key, do: Process.get(@process_key) || Mutare.Env.atom(@override_env, @key)

  @doc """
  The process-dictionary key under which a process holds a private selection key, read by
  `key/0` ahead of the environment. Set it before transforming a metamutant the process will
  select in, and in every process that selects (`Mutare.Test.isolate_selector/0`). The
  coverage readiness key a transform bakes follows it (`Mutare.Coverage.Recorder.track_key/0`).
  """
  @spec process_key() :: atom()
  def process_key, do: @process_key

  @doc "The harness selection key (`:mutare_active`) — the default `key/0`, env-independent."
  @spec default_key() :: atom()
  def default_key, do: @key

  @doc "Env var a sandbox run sets to give the suite-under-test a private selection key."
  @spec override_env() :: String.t()
  def override_env, do: @override_env

  @doc "The private key (`override_env/0`'s value) the suite-under-test selects on under dogfooding."
  @spec suite_key() :: String.t()
  def suite_key, do: @suite_key

  @doc "The environment variable a runner sets to pick the active mutant."
  @spec env_var() :: String.t()
  def env_var, do: @env_var

  @doc "Environment variable carrying a schema mutant's root-relative file namespace."
  @spec namespace_env() :: String.t()
  def namespace_env, do: @namespace_env

  @doc "Selection environment, explicitly clearing an inherited namespace for integer ids."
  @spec environment(Mutare.RuntimeId.t()) :: [{String.t(), String.t() | nil}]
  def environment({namespace, id})
      when is_binary(namespace) and namespace != "" and is_integer(id) and id > 0,
      do: [{@env_var, Integer.to_string(id)}, {@namespace_env, namespace}]

  def environment(id) when is_integer(id) and id >= 0,
    do: [{@env_var, Integer.to_string(id)}, {@namespace_env, nil}]

  @doc "The baseline id (no mutant active), stored where coverage may be recorded."
  @spec baseline() :: non_neg_integer()
  def baseline, do: @baseline

  @doc """
  The baseline the bootstrap stores in a VM that is not the coverage probe: no mutant is
  active and nothing records (see "Two baselines" in the moduledoc).
  """
  @spec idle_baseline() :: neg_integer()
  def idle_baseline, do: @idle_baseline

  @doc """
  The form a file namespace takes in the stored selection and in the projection generated
  code matches it against (`Mutare.Metamutant.subject_ast/1`): an atom, or the string itself
  when it is too long to be one. `bootstrap_ast/0` applies the same rule inside the target.
  """
  @spec namespace_key(String.t()) :: atom() | String.t()
  def namespace_key(namespace) when is_binary(namespace) and byte_size(namespace) <= @atom_limit,
    do: String.to_atom(namespace)

  def namespace_key(namespace) when is_binary(namespace), do: namespace

  @doc """
  Dependency-free code that reads the selector environment variables and stores
  the active runtime identity. Initialization precedes target project code; repeated
  project prefixes and umbrella helpers preserve the first value, even if target
  code later changes the environment.

  With no mutant selected it stores `baseline/0` where the probe's environment variable
  (`Mutare.Coverage.Recorder.env_var/0`) is set and `idle_baseline/0` elsewhere.

  `Mutare.Sandbox` renders this AST directly into project prefixes and the test
  bootstrap fallback, so the target does not need Mutare as a dependency.
  """
  @spec bootstrap_ast() :: Macro.t()
  def bootstrap_ast do
    key = @key
    env_var = @env_var
    namespace_env = @namespace_env
    baseline = @baseline
    idle_baseline = @idle_baseline
    coverage_env = Mutare.Coverage.Recorder.env_var()
    atom_limit = @atom_limit

    quote do
      if :persistent_term.get(unquote(key), :mutare_uninitialized) == :mutare_uninitialized do
        mutare_id =
          case System.get_env(unquote(env_var)) do
            nil -> unquote(baseline)
            "" -> unquote(baseline)
            raw -> String.to_integer(raw)
          end

        :persistent_term.put(
          unquote(key),
          case System.get_env(unquote(namespace_env)) do
            # `Mutare.Selector.namespace_key/1`, restated where Mutare is not loaded.
            namespace
            when is_binary(namespace) and namespace != "" and mutare_id > 0 and
                   byte_size(namespace) <= unquote(atom_limit) ->
              {String.to_atom(namespace), mutare_id}

            namespace when is_binary(namespace) and namespace != "" and mutare_id > 0 ->
              {namespace, mutare_id}

            _ when mutare_id == unquote(baseline) ->
              case System.get_env(unquote(coverage_env)) do
                nil -> unquote(idle_baseline)
                "" -> unquote(idle_baseline)
                _ -> unquote(baseline)
              end

            _ ->
              mutare_id
          end
        )
      end
    end
  end

  @doc "Set the active mutant id directly for in-process execution."
  @spec put(Mutare.RuntimeId.t()) :: :ok
  # Writes `key/0` — the *runtime* key, so under dogfooding this lands in the
  # suite-under-test's private slot (`suite_key/0`), not the harness's
  # `:mutare_active`. That key isolation is why this is no longer `# mutare:ignore`d:
  # exercising `put/1` used to clobber the harness's active mutant (a false
  # survivor), but now it cannot, so its guard is honestly killable when dogfooding.
  def put(id), do: put(key(), id)

  defp put(key, id) when is_integer(id) and id >= 0 do
    :persistent_term.put(key, id)
  end

  defp put(key, {namespace, id})
       when is_binary(namespace) and namespace != "" and is_integer(id) and id > 0 do
    :persistent_term.put(key, {namespace_key(namespace), id})
  end

  @doc "Run `fun` with `id` selected, then restore the exact stored selection, even if unset."
  @spec with_selection(Mutare.RuntimeId.t(), (-> result)) :: result when result: var
  def with_selection(id, fun) when is_function(fun, 0) do
    key = key()
    previous = :persistent_term.get(key, :unset)
    put(key, id)

    try do
      fun.()
    after
      case previous do
        :unset -> :persistent_term.erase(key)
        stored -> :persistent_term.put(key, stored)
      end
    end
  end

  @doc "The active mutant id for in-process execution (`0` if unset or at either baseline)."
  @spec active() :: Mutare.RuntimeId.t()
  def active do
    case :persistent_term.get(key(), @baseline) do
      @idle_baseline -> @baseline
      {namespace, id} when is_atom(namespace) -> {Atom.to_string(namespace), id}
      selection -> selection
    end
  end
end
