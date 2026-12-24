defmodule Mutare.Coverage.Recorder do
  @moduledoc """
  The generated-code side of coverage capture: the contract the metamutant and
  the test bootstrap share to record coverage **synchronously, in the test
  process**, with no race.

  `Mutare.Coverage` reads what this produces; this module defines *how it is
  produced*. There are three pieces, all emitted into generated code:

    * `record_ast/1` — spliced by `Mutare.Transform` into every selector
      catch-all. At baseline, under a tracking flag, it records the site's mutant
      ids into shared ETS — in whatever process runs the line, including the test
      process. (`Mutare.Selector` defines the *selection* contract the same way.)
    * `helper_source/0` — a dependency-free helper module
      (`Mutare.Sandbox` writes it into the sandbox) holding the ETS writes and the
      end-of-suite dump, so the per-site code stays a single call and the
      OTP-version-tolerant label read lives in one place.
    * Lifecycle ASTs — `mode_ast/1` initializes probe mode in the `mix.exs`
      prefix, before target project/config/application code. `tables_ast/1`
      creates tables and enables recording before user `test_helper.exs` code.
      `attribution_ast/1` calls the coverage-attribution extensions after the
      user's helper, and `after_suite_ast/0` registers the dump after the helper
      starts ExUnit. Both scoped ASTs take `:harness` or `:fixture` explicitly — there is no default,
      because a bootstrap's scope is a property of where it is written, not of the
      environment of the process that rendered it.

  Probe mode (`:mutare_probe`) is immutable after initialization. Recording
  readiness (`:mutare_track`) becomes true only after table setup. They have
  different lifetimes: a function or closure can span table setup, so readiness
  stays a read at each site, where it also keeps early target code from calling the
  helper before it is loadable. Mode is the part a site need not read: the selector
  bootstrap, which runs beside `mode_ast/1`, stores the baseline a record acts on only
  in the probe (`Mutare.Selector`, "Two baselines"). The helper
  checks table existence again for direct calls and fixture table replacement.

  A process that selects on a private key (`Mutare.Selector.process_key/0`, which
  `Mutare.Test.isolate_selector/0` installs) also records under a private readiness
  key derived from it (`track_key/0`): the two switches have the same scope and are
  baked into a metamutant together, so an `async: true` test module that turns
  recording on reaches only its own metamutants.

  A process with no lineage link to a test — a web server's request process in a
  browser-driven test — can declare the pid it works for under the descriptor's
  `anchor_key` (`Mutare.CoverageAttribution.attribute_to/1` writes the harness key,
  typically from hooks an extension installs through `attribution_ast/1`). The
  helper resolves that pid as the declaring process would resolve itself, before
  `$callers` and `$ancestors`, and guards its memo with the declaration, so a
  process re-declared for another test is attributed afresh.

  The compiled `HelperTemplate` uses private fixture tables, process-dictionary
  caches and dump variables. Under self-hosting, the existing helper-name override
  also selects the private recording key for fixture metamutants; generated harness
  bootstraps always use the harness descriptor. Fixture setup cannot alter the
  outer probe, and its table-owning tests can run during that probe.

  ## Why this, not `:cover`

  `:cover`'s counters live in a single global table keyed `{module, line}` — there
  is no per-process partition, so attributing coverage to a test in *one* run
  needs a snapshot at each test boundary, and the only global per-test signal
  ExUnit emits is an **async cast to formatters** that races test execution
  (fast `async: false` modules' coverage is lost). The metamutant, by contrast,
  *is* code we generate and that runs synchronously in the test process. So the
  capture lives there, accumulate-only (never reset), keyed by mutant id directly.

  ## The gate (why it is inert outside the probe)

  The spliced expression (`record_ast/3`) is two nested short-circuits:

      case (case :erlang."=:="(mutare_active, 0) do
              true -> :persistent_term.get(:mutare_track, false)
              _ -> false
            end) do
        true -> <helper>.hit([<ids>])
        _ -> false
      end

    * per-mutant runs (a local id in the selected file, `:inactive` elsewhere)
      short-circuit on the comparison with zero —
      ~zero hot-loop cost;
    * so does every other sandbox run that is not the probe — the baseline green run
      and each later run with no mutant — because the bootstrap stores
      `Mutare.Selector.idle_baseline/0` there and zero only in the probe: whether a VM
      is the probe is as constant as its selection, so the selection carries it and no
      site reads a flag to learn it;
    * a VM the bootstrap never ran in, Mutare's own unit tests among them (zero selected,
      recording disabled), short-circuits on the persistent-term read — the helper is
      never *called*;
    * only the probe run (`MUTARE_COVERAGE` set → `mutare_active == 0`, then
      `:mutare_track` true once the tables exist) records.

  They are `case`s, not `and`s: the record is spliced into the target's own modules,
  where a narrowed or replaced `Kernel` import would redefine `and` under it, and
  `:erlang.andalso` — the form `and` compiles to in a guard — is undefined in a body.
  A special form is the one thing no import can redirect. The comparison is an explicit
  `:erlang` call for the same reason, and neither `case` can read as a hoisted
  selector (`case mutare_active do`).

  Schema emission supplies a namespace to `record_ast/3`, producing
  `hit(namespace, local_ids)`. The helper keeps a seen-cache per namespace and
  qualifies an id as `{namespace, local_id}` only when recording it to ETS, so
  local id 1 in two files stays two hits; the dump groups local ids by namespace.
  `Mutare.Coverage` flattens them and maps them back to the current run's report
  ids before test selection.
  """

  alias Mutare.AST
  alias Mutare.Coverage.HelperTemplate

  @harness_runtime HelperTemplate.runtime(:harness)
  @fixture_runtime HelperTemplate.runtime(:fixture)
  @env_var @harness_runtime.env_var
  @track_key @harness_runtime.track_key

  # The table names, dump file, and umbrella-path env vars the dependency-free helper reads/writes
  # are owned by `HelperTemplate` (the helper's source) and sourced from there, so the bootstrap
  # that *creates* the tables (`tables_ast/1`) and the dump reader (`Mutare.Coverage`) can never
  # drift from the helper that *writes* them.
  @dump_file @harness_runtime.dump_file
  @helper_module HelperTemplate.harness_module()

  # An umbrella runs each app's suite with cwd = that app's dir, so the dump must
  # be written to (and the test-file paths normalised against) absolute locations
  # the probe controls, not cwd-relative ones. The probe sets these; the helper
  # reads them, falling back to the cwd-relative behaviour when unset (single app).
  # (Owned by `HelperTemplate`, like the table names above.)
  @dump_path_env @harness_runtime.dump_path_env
  @root_env @harness_runtime.root_env

  # Self-hosting isolation for the helper module name, mirroring
  # `Mutare.Selector`'s private selection key. When the target *is* Mutare, the
  # sandbox holds **two** definitions of the helper module: the real one
  # `Mutare.Sandbox` writes (`helper_module/0`, with `dump/1`) *and* Mutare's own
  # `test/support/mutare_cov.ex` test stand-in. Two modules with the same atom name
  # is a "redefining module" clash — the stand-in (which has no `dump/1`) can win,
  # and the probe's `after_suite(&:mutare_cov.dump/1)` then raises
  # `UndefinedFunctionError`, collapsing coverage to run-all (see NOTES,
  # "Self-hosting coverage").
  #
  # So fixture emission and the *stand-in's* module name are configurable: `fixture_module/0` returns
  # `helper_module/0` unless `fixture_override_env/0` names another.
  # `Mutare.Sandbox.Command` sets that env var (to `suite_fixture_module/0`) on
  # every sandbox `mix`, so the suite-under-test's stand-in compiles under a private
  # name (`:mutare_cov__suite_fixture`) and never collides with the real helper the
  # sandbox writes. Harness-built metamutants and the bootstrap keep the real
  # helper (the override is unset there). Transforms built by the suite-under-test
  # call its private stand-in instead: fixture hits must not pollute the outer
  # probe with unrelated runtime ids and invalidate its coverage mapping.
  @fixture_override_env "MUTARE_COV_FIXTURE_MODULE"
  @suite_fixture_module "mutare_cov__suite_fixture"

  # The canonical name the catch-all binds the selector subject to, so the coverage
  # record can reuse it (no second `:persistent_term` read). It is only a *default*:
  # `Mutare.Transform` passes a per-file, collision-free name (salted away from a
  # source identifier of the same name) into `catch_all_pattern/1` and `record_ast/2`,
  # and the catch-all pattern and the record's gate must always agree on it.
  @var_name :mutare_active

  @doc "Env var the probe sets to turn coverage recording on for one run."
  @spec env_var() :: String.t()
  def env_var, do: @env_var

  @doc """
  The recording-readiness key a *spliced record* reads.

  A process holding a private selection key (`Mutare.Selector.process_key/0`) gets a
  private readiness key derived from it, so the test module execution that selects on its
  own key also turns recording on and off for its own metamutants alone. Only a test holds
  one; the harness, `Mutare.Schema`'s workers and a sandbox run fall through to the rule
  below.

  Otherwise this follows `fixture_module/0` rather than taking a scope, because it must
  track whatever the emitter is emitting: a transform run in the harness bakes the
  harness key into the metamutant, and a transform run by the suite-under-test (where
  `fixture_override_env/0` is set) bakes the fixture key into its fixtures. The
  lifecycle ASTs are the other half of that contract and take their scope
  **explicitly** (`mode_ast/1`, `tables_ast/1`) — they are written into generated
  bootstraps, where the ambient override need not match the VM that will run them.
  Don't pair this function with a lifecycle AST; reach for `runtime/1` instead, whose
  scope you have then named.
  """
  @spec track_key() :: atom()
  def track_key do
    case Process.get(Mutare.Selector.process_key()) do
      nil -> scoped_track_key()
      selector_key -> :"#{selector_key}__track"
    end
  end

  defp scoped_track_key do
    if fixture_module() == helper_module(), do: @track_key, else: @fixture_runtime.track_key
  end

  @doc """
  Capture state for one scope: `:harness` is what a generated sandbox bootstrap and
  the written `:mutare_cov` helper use; `:fixture` is the disjoint set the compiled
  `HelperTemplate` and Mutare's own in-process fixtures use, so fixture capture can
  run inside an outer dogfood probe without touching it.
  """
  @spec runtime(:harness | :fixture) :: map()
  def runtime(:harness), do: @harness_runtime
  def runtime(:fixture), do: @fixture_runtime

  @doc "The file (relative to the sandbox) the end-of-suite dump is written to."
  @spec dump_file() :: String.t()
  def dump_file, do: @dump_file

  @doc "Env var the probe sets to the absolute path the dump is written to."
  @spec dump_path_env() :: String.t()
  def dump_path_env, do: @dump_path_env

  @doc "Env var the probe sets to the absolute root test-file paths are relative to."
  @spec root_env() :: String.t()
  def root_env, do: @root_env

  @doc "The dependency-free helper module emitted into the sandbox."
  @spec helper_module() :: module()
  def helper_module, do: @helper_module

  @doc """
  The helper used by emitted fixture code and Mutare's `test/support/mutare_cov.ex` stand-in.

  `helper_module/0` (`:mutare_cov`) unless `fixture_override_env/0` names another —
  the one knob self-hosting needs so the stand-in does not collide with the real
  helper the sandbox writes (see the constant's comment above).
  """
  @spec fixture_module() :: module()
  def fixture_module, do: Mutare.Env.atom(@fixture_override_env, @helper_module)

  @doc "Env var a sandbox run sets to give the suite-under-test's stand-in a private module name."
  @spec fixture_override_env() :: String.t()
  def fixture_override_env, do: @fixture_override_env

  @doc "The private stand-in module name (`fixture_override_env/0`'s value) used under dogfooding."
  @spec suite_fixture_module() :: String.t()
  def suite_fixture_module, do: @suite_fixture_module

  @doc "The canonical selector-subject variable name (`:mutare_active`); the default `var`."
  @spec var_name() :: atom()
  def var_name, do: @var_name

  @doc """
  Catch-all clause pattern that binds the selector subject to `var`.

  `Mutare.Transform` uses this instead of `_` so `record_ast/2` can read the
  active id without a second `:persistent_term` lookup. Pass the same per-file
  variable to this function and to `record_ast/2`.
  """
  @spec catch_all_pattern(atom()) :: Macro.t()
  def catch_all_pattern(var \\ @var_name), do: {var, [], nil}

  @doc """
  AST that records coverage for this selector's mutant ids.

  `Mutare.Transform` prepends this expression to a selector catch-all body. It
  records only when the selector is at baseline and the coverage probe has enabled
  tracking; see the moduledoc for the full gate.

  `var` must be the variable introduced by `catch_all_pattern/1`. The AST is
  built directly so it can share that binding and splice `ids` as a literal list
  of integers.

  `namespace` selects the helper's `hit/2` form; `nil` retains standalone `hit/1`.

  Literals use clean metadata (`Mutare.AST.literal/1`); a bare integer can render badly
  when this expression is emitted as a statement in a generated function body.

  The comparison is an explicit `:erlang` call and both short-circuits use `case`,
  so target imports cannot redefine them and no guard-only `:erlang.andalso` call
  appears in a body. `record?/1` recognises the outer case and helper payload
  without depending on the gate's implementation.
  """
  @spec record_ast([pos_integer()], atom(), String.t() | nil) :: Macro.t()
  def record_ast(ids, var \\ @var_name, namespace \\ nil) when is_list(ids) do
    when_true(gate_ast(var), hit_ast(ids, namespace))
  end

  @doc "The coverage gate, independent of the helper payload and its recognition."
  @spec gate_ast(atom()) :: Macro.t()
  def gate_ast(var) do
    recording = AST.erlang_call(:"=:=", [{var, [], nil}, literal(Mutare.Selector.baseline())])
    track_read = {{:., [], [:persistent_term, :get]}, [], [literal(track_key()), literal(false)]}
    when_true(recording, track_read)
  end

  @doc "The helper call carrying this record's literal runtime ids."
  @spec hit_ast([pos_integer()], String.t() | nil) :: Macro.t()
  def hit_ast(ids, namespace) do
    args =
      if is_nil(namespace),
        do: [ids_literal(ids)],
        else: [AST.literal(namespace), ids_literal(ids)]

    {{:., [], [fixture_module(), :hit]}, [], args}
  end

  # `case <condition> do true -> <body>; _ -> false end`: the body runs only when the condition
  # holds. `when_true_args/1` is its inverse.
  defp when_true(condition, body) do
    clauses = [
      {:->, [], [[AST.literal(true)], body]},
      {:->, [], [[{:_, [], nil}], AST.literal(false)]}
    ]

    {:case, [], [condition, [do: clauses]]}
  end

  # `{:ok, condition, body}` for a node `when_true/2` built, seen through the literal wrappers a
  # reparse adds (the `:do` key, the clause list, the `true`). The `_ -> false` arm is checked
  # by its head alone.
  defp when_true_args({:case, _meta, [condition, [{key, clauses}]]}) do
    with true <- AST.key_atom(key) == :do,
         [{:->, _, [[on], body]}, {:->, _, [[{:_, _, ctx}], _false]}] when is_atom(ctx) <-
           AST.unwrap_literal(clauses),
         true <- AST.unwrap_literal(on) do
      {:ok, condition, body}
    else
      _ -> :error
    end
  end

  defp when_true_args(_node), do: :error

  @doc """
  Recognise a gated coverage payload, independently of how its gate is evaluated.

  The outer short-circuit `case` and the helper's literal positive-id payload
  are the record contract. The condition may read tracking inline or use a bound
  boolean. The tuple-selector reader separately verifies the selector identity and
  the input/output variables; a coverage record alone never identifies a selector.
  Both raw and literal-encoded reparsed ASTs are accepted.
  """
  @spec record?(Macro.t()) :: boolean()
  def record?(node), do: match?({:ok, _ids}, recorded_ids(node))

  @doc """
  The runtime ids a gated coverage payload records, or `:error` for any other node.

  The reader half of `hit_ast/2`, under the same recognition as `record?/1`: a namespaced
  payload yields its local ids (the namespace is the file's, which the caller already knows).
  `Mutare.Manifest` reads it to check that every emitted mutant has a record.
  """
  @spec recorded_ids(Macro.t()) :: {:ok, [pos_integer()]} | :error
  def recorded_ids(node) do
    with {:ok, _gate, {{:., _, [helper, :hit]}, _, args}} <- when_true_args(node),
         true <- helper_name(helper) in [helper_module(), fixture_module()],
         {:ok, ids} <- payload(args) do
      {:ok, ids}
    else
      _ -> :error
    end
  end

  # Elixir module atoms render as aliases; the fixed Erlang-style helper name
  # remains an atom. Recognise both representations of an explicitly chosen helper.
  defp helper_name(node) do
    case AST.unwrap_literal(node) do
      {:__aliases__, _, parts} ->
        if Enum.all?(parts, &is_atom/1), do: Module.concat(parts)

      module when is_atom(module) ->
        module

      _ ->
        nil
    end
  end

  defp payload([ids]), do: ids(AST.unwrap_literal(ids))

  defp payload([namespace, ids]) do
    namespace = AST.unwrap_literal(namespace)

    if is_binary(namespace) and namespace != "",
      do: ids(AST.unwrap_literal(ids)),
      else: :error
  end

  defp payload(_), do: :error

  defp ids([_ | _] = ids) do
    ids = Enum.map(ids, &AST.unwrap_literal/1)
    if Enum.all?(ids, &(is_integer(&1) and &1 > 0)), do: {:ok, ids}, else: :error
  end

  defp ids(_), do: :error

  defp literal(value), do: {:__block__, [], [value]}

  # Build the ids list AST so `Sourceror.to_string` renders it as a list literal
  # (`[91, 92]`), never a charlist. A *bare* list of small integers triggers the
  # "small-int list is a charlist" heuristic (`[91, 92]` → `~c"[\\"`), whose
  # rendering can splice an unbalanced quote/backslash into the metamutant and
  # break its re-parse. Wrapping each id in a `:__block__` node leaves them
  # ordinary integers at compile time while keeping the rendered form a list.
  defp ids_literal(ids), do: Enum.map(ids, &{:__block__, [], [&1]})

  @doc """
  AST for the `@compile {:no_warn_undefined, {<helper>, :hit, arity}}` attribute.

  `Mutare.Transform` prepends this to every metamutant module body. Selector
  catch-alls call the generated coverage helper's `hit/2` with a file namespace,
  or `hit/1` for standalone integer ids; the attribute uses the matching arity.
  In an umbrella that helper can live in a generated sibling app, so the mutated app may compile before
  the helper and trigger a benign xref warning. The call resolves at runtime. This
  attribute suppresses only that compile-time warning and is harmless when the
  helper is compiled in the same app.
  """
  @spec no_warn_attr_ast(String.t() | nil) :: Macro.t()
  def no_warn_attr_ast(namespace \\ nil) do
    helper = fixture_module()
    arity = if is_nil(namespace), do: 1, else: 2

    quote do
      @compile {:no_warn_undefined, {unquote(helper), :hit, unquote(arity)}}
    end
  end

  @template_path Path.join(__DIR__, "helper_template.ex")
  @external_resource @template_path
  @helper_template_source File.read!(@template_path)

  # Rename the template module to `helper_module/0` by replacing its `defmodule` *declaration
  # line* — not the bare module name — so the name may also appear in the template's
  # comments/docs/strings without being silently rewritten too. Splitting on the anchor and
  # matching exactly two parts asserts a single occurrence at *Mutare's* compile time: if the
  # template's first line ever changes, this fails here rather than emitting a helper that
  # won't compile in the sandbox.
  @helper_defmodule_anchor "defmodule Mutare.Coverage.HelperTemplate do"
  @helper_source (case String.split(@helper_template_source, @helper_defmodule_anchor) do
                    [before, rest] ->
                      before <> "defmodule #{inspect(@helper_module)} do" <> rest

                    _ ->
                      raise "Mutare.Coverage.HelperTemplate: expected exactly one " <>
                              "#{inspect(@helper_defmodule_anchor)} line in the template source"
                  end)

  @doc """
  Source for the dependency-free coverage helper written into the sandbox.

  The source comes from `Mutare.Coverage.HelperTemplate`, a normal
  compile-checked module. Only its `defmodule` line is rewritten to
  `helper_module/0` (`:mutare_cov`).

  The helper's `hit/1` and `hit/2` write coverage to shared ETS tables. Its `dump/1`
  callback, registered with `ExUnit.after_suite/1`, writes `dump_file/0` and
  maps each test module back to its source file.
  """
  @spec helper_source() :: String.t()
  def helper_source, do: @helper_source

  @doc """
  Initialize immutable probe mode before target project code. Repeated project or
  umbrella helper evaluation leaves the initialized value intact. Harness code
  bakes the harness key; in-process fixture code uses its isolated runtime.
  No helper module or ETS table needs to exist yet.
  """
  @spec mode_ast(:harness | :fixture) :: Macro.t()
  def mode_ast(scope) when scope in [:harness, :fixture] do
    runtime = runtime(scope)

    quote do
      if :persistent_term.get(unquote(runtime.mode_key), :mutare_uninitialized) ==
           :mutare_uninitialized do
        :persistent_term.put(
          unquote(runtime.mode_key),
          System.get_env(unquote(runtime.env_var)) not in [nil, ""]
        )
      end
    end
  end

  @doc """
  Create capture tables in the test-helper process, which owns them through the
  suite. Mode is already initialized; this phase never changes it. Umbrella helpers
  share one set of tables. Recording readiness is enabled only after creation.
  The helper also checks table existence dynamically for direct calls. It also notes
  the modules loaded before the user's helper runs, so `after_suite_ast/0` can tell
  what the helper loaded.

  The `:harness` bootstrap also notes which ExUnit test modules are already loaded and
  which files have been required (`HelperTemplate.note_start/1`): what ran before
  recording began. Mutare wraps the helper of every test directory it read, and Mix
  requires an app's helpers before its tests, so any test module or `test_helper.exs`
  there belongs to a suite, or an earlier helper, that the layout misread. The bootstrap
  also compares the first wrapper's filename with the first helper Mix must load, in case
  an earlier helper is still running. An earlier helper can itself call code under test,
  even before any test loads. The dump names these files so `Mutare.Coverage.read_dump/2`
  refuses incomplete coverage. `:fixture` tables are created by Mutare's own tests, while
  test modules are loaded, so they note nothing.

  Every wrapped helper notes its suite before running user code: the app's first wrapper
  can still see filters left by an earlier umbrella app, and an app with no test files may
  never run an after-suite callback. The note also marks the filter lists the app has
  inherited so far, and `after_suite_ast/0`, where the helper ends, reads which of them
  the helper assigned (`HelperTemplate.helper_ended/0`).
  """
  @spec tables_ast(:harness | :fixture) :: Macro.t()
  def tables_ast(scope) when scope in [:harness, :fixture] do
    runtime = runtime(scope)

    tables =
      for key <- [
            :agg_table,
            :attr_table,
            :unlabeled_table,
            :test_table,
            :wholefile_table,
            :suites_table,
            :times_table
          ],
          do: Map.fetch!(runtime, key)

    note_suite = if scope == :harness, do: quote(do: unquote(@helper_module).note_suite())

    quote do
      if :persistent_term.get(unquote(runtime.mode_key), false) do
        if :ets.whereis(unquote(runtime.agg_table)) == :undefined do
          for table <- unquote(tables) do
            :ets.new(table, [:named_table, :public, :set, write_concurrency: true])
          end

          (unquote_splicing(unrecorded_ast(scope)))
        end

        unquote(note_suite)
        :persistent_term.put(unquote(runtime.track_key), true)
        :persistent_term.put(unquote(runtime.helper_start_key), :erlang.loaded())
      end
    end
  end

  # Statements spliced after table creation: none for `:fixture`.
  defp unrecorded_ast(:fixture), do: []

  defp unrecorded_ast(:harness) do
    [
      quote do
        unquote(@helper_module).note_start(__ENV__.file)
      end
    ]
  end

  @doc """
  Attach each coverage-attribution extension's hooks in the probe's test VM.

  `attachments` pairs each extension module exporting
  `c:Mutare.CoverageAttribution.attach_attribution/1` with its options, in
  `:extensions` order. Appended after the target's test helper, where the project's
  applications and whatever the helper starts are running, and gated on probe mode,
  so no other run calls an extension. An empty list renders nothing.

  Each call must return `:ok`; anything else, or a raise, fails the probe run, as
  `c:Mutare.CoverageAttribution.attach_attribution/1` documents.
  """
  @spec attribution_ast([{module(), keyword()}]) :: Macro.t() | nil
  def attribution_ast([]), do: nil

  def attribution_ast(attachments) when is_list(attachments) do
    mode_key = @harness_runtime.mode_key

    calls =
      for {module, opts} <- attachments do
        quote do
          :ok =
            unquote(attribution_literal(module)).attach_attribution(
              unquote(attribution_literal(opts))
            )
        end
      end

    quote do
      if :persistent_term.get(unquote(mode_key), false) do
        (unquote_splicing(calls))
      end
    end
  end

  # Macro.to_string/1 renders module atoms as relative aliases. These literals
  # must survive being rendered and parsed under the target helper's aliases,
  # including module atoms nested in extension options.
  defp attribution_literal(value) do
    value
    |> Macro.escape()
    |> Macro.postwalk(fn
      atom when is_atom(atom) ->
        if Macro.classify_atom(atom) == :alias, do: {:__aliases__, [], [atom]}, else: atom

      node ->
        node
    end)
  end

  @doc """
  After-suite AST appended after the target's test helper.

  `ExUnit.after_suite/1` requires ExUnit to be started, so the dump callback is
  registered after the user's helper even though coverage tracking starts before
  it. ExUnit retains the callbacks across umbrella apps, so register the callback only
  once: it is a remote capture (`HelperTemplate.suite_finished/1`), which a later helper
  finds among ExUnit's callbacks. The helper itself is compiled with the target's
  application, which does not depend on ExUnit, so the registering helper leaves it a
  function that answers ExUnit's filter decision under the filters in force when it is
  asked (`HelperTemplate.decide_with/1`). From that the callback notes the tests the suite
  excluded (`HelperTemplate.suite_finished/2`). The same point marks what the helper loaded: a case module's script loaded by
  then is no test file of the suite's census. And there the helper's compiler tracer
  starts, before Mix requires the test files, to identify each file Mix hands a compiler
  worker, and the app whose suite it is loading (`HelperTemplate.trace/2`). Last, the
  helper joins the suite's formatters, to time its test modules (`HelperTemplate.init/1`):
  the one thing here a `mix test --formatter` can displace, which costs the run its
  per-selection caps (`Mutare.Runner.Caps`) and nothing else.
  """
  @spec after_suite_ast() :: Macro.t()
  def after_suite_ast do
    mode_key = @harness_runtime.mode_key
    helper = @helper_module

    quote do
      if :persistent_term.get(unquote(mode_key), false) do
        unquote(helper).helper_ended()
        unquote(helper).helpers_loaded()

        Code.put_compiler_option(
          :tracers,
          Enum.uniq([unquote(helper) | Code.get_compiler_option(:tracers)])
        )

        unless :lists.member(
                 &unquote(helper).suite_finished/1,
                 ExUnit.configuration()[:after_suite]
               ) do
          unquote(helper).decide_with(fn ->
            config = ExUnit.configuration()
            {include, exclude} = ExUnit.Filters.normalize(config[:include], config[:exclude])
            &ExUnit.Filters.eval(include, exclude, &1, &2)
          end)

          ExUnit.after_suite(&unquote(helper).suite_finished/1)
        end

        # Each app's helper leaves its own formatter list, so each adds the helper to it.
        ExUnit.configure(
          formatters:
            Enum.uniq(Keyword.get(ExUnit.configuration(), :formatters, []) ++ [unquote(helper)])
        )
      end
    end
  end
end
