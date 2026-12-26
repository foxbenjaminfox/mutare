defmodule Mutare.Test do
  @moduledoc """
  Test helpers for projects that implement their own `Mutare.Mutator`.

  Import this module into an `ExUnit.Case` to test a mutator at three levels:

    * `node_mutations/2` tests the replacements returned for one parsed node;
    * `diffs/3`, `diffs_for/4`, and `metamutant_source/3` test what the full source transform produces;
    * `compile_metamutant/3` and `with_active_mutant/2` (or `observe_mutant/3`, which composes them) verify that selecting a mutant changes the compiled program's behaviour.

  The source-driven helpers all call `Mutare.transform_string/2` and inherit its defaults — notably `expand_uses: true`, which the schema/query routing of `use`-heavy DSLs depends on. Each takes a trailing `opts` keyword list forwarded to `Mutare.transform_string/2` (the `mutators` argument overrides any `:mutators` option), so a suite can thread `:call_routes`, `:extensions`, or `expand_uses: false` without dropping to `Mutare.transform_string/2` itself.

  One default differs: the source-driven helpers pass `verify_invariants: true` unless `opts` says otherwise, so every transform a test makes also checks that the mutators left the metamutant sound — each recorded mutant selectable and listed in a coverage record, none rendering unchanged, the render deterministic — and raises `Mutare.InvariantError` if not. A mutator that breaks one of these fails its own tests instead of silently distorting a real run's report. Pass `verify_invariants: false` to skip the checks, which cost a second emit pass and a parse per transform.

  > #### Selection is private to the test module {: .info}
  >
  > The live-mutant helpers select on a `:persistent_term` key private to the running ExUnit
  > test module (`isolate_selector/0` — one key per *execution* of the module, so two
  > `:parameterize` instances are apart too), set before a metamutant is transformed or a
  > mutant selected, so a test module using them may be `async: true`. A process no ExUnit
  > test runs above must be given the key (`isolate_selector/1`), or the helper raises;
  > outside ExUnit the key is the VM-wide one, and such callers must not run concurrently
  > with one another.

  `import Mutare.Test` in an `ExUnit.Case` to use them:

      defmodule MyMutatorTest do
        use ExUnit.Case, async: true
        import Mutare.Test

        test "swaps + for -" do
          assert node_mutations("1 + 2", MyApp.PlusMutator) == ["1 - 2"]
        end
      end

  ## Driving a live mutant in-process

  The semantic check — *does the mutant actually run?* — compiles a metamutant once, then flips the selection switch per id:

      defmodule MyQueryTest do
        use ExUnit.Case, async: true
        import Mutare.Test

        test "the mutant changes the result, not just the source" do
          {[mod], sites} =
            compile_metamutant("defmodule Q do\n  def n, do: 1 + 1\nend", [MyApp.PlusMutator])

          id = site_id(sites, {"1 + 1", "1 - 1"})

          assert mod.n() == 2                              # baseline
          assert with_active_mutant(id, fn -> mod.n() end) == 0   # the mutant is live
          assert mod.n() == 2                              # restored
        end
      end
  """

  import ExUnit.Assertions

  alias Mutare.MutationSite
  alias Mutare.Selector

  @typedoc """
  A mutator entry the **source** helpers accept — anything `:mutators` takes: a family
  atom (`:arithmetic`), a custom module, a `{module, opts}` pair, or an already-resolved
  `Mutare.Mutator.Spec`.
  """
  @type mutator ::
          atom() | module() | {atom() | module(), term()} | Mutare.Mutator.Spec.t()

  @doc """
  Returns the rendered node-level mutations for a parsed source snippet.

  This helper calls mutators directly without the transform's resolution passes or
  structural mutations. `mutators` must therefore be a module, a resolved
  `Mutare.Mutator.Spec`, or a list of either; family atoms are not accepted.

  A pipe stage reaches a mutator as the direct call it is sugar for, so write the snippet
  that way: `Enum.sort(xs)` stands for `xs |> Enum.sort()` too.

      iex> import Mutare.Test
      iex> node_mutations("1 + 2", Mutare.Mutators.Arithmetic)
      ["1 - 2"]

      iex> node_mutations("Enum.sort(xs, :desc)", Mutare.Mutators.CollectionArity)
      ["Enum.reverse(xs)"]
  """
  @spec node_mutations(
          String.t(),
          module() | Mutare.Mutator.Spec.t() | [module() | Mutare.Mutator.Spec.t()]
        ) :: [String.t()]
  def node_mutations(snippet, mutators) do
    node = Mutare.AST.parse!(snippet)

    for %Mutare.Mutator.Dispatch.Result{node: mutated} <-
          Mutare.Mutator.Dispatch.mutations(node, instances(mutators)),
        do: Mutare.AST.to_string(mutated)
  end

  # The specs for a direct dispatch, each told of the entries of its module before it, as the
  # specs of a resolved `:mutators` list are.
  defp instances(mutators) do
    mutators
    |> List.wrap()
    |> Enum.map(&Mutare.Mutator.Spec.coerce/1)
    |> Mutare.Mutator.Spec.with_earlier_instances()
  end

  @doc """
  Returns every recorded mutation as
  `{family_name, original_code, mutated_code}`.

  This helper uses the complete transform pipeline, including name resolution, pipe
  handling, overlap suppression, and structural families. `opts` is forwarded to
  `Mutare.transform_string/2` (the `mutators` argument overrides any `:mutators`
  option).

      iex> import Mutare.Test
      iex> diffs("def f(a, b), do: a + b", [Mutare.Mutators.Arithmetic])
      [{:arithmetic, "a + b", "a - b"}]
  """
  @spec diffs(String.t(), [mutator()], keyword()) :: [{atom(), String.t(), String.t()}]
  def diffs(source, mutators, opts \\ []) do
    result = transform(source, mutators, opts)
    for site <- result.mutants, do: {site.mutator, site.original_code, site.mutated_code}
  end

  @doc """
  Returns the `{original_code, mutated_code}` pairs recorded for one family.

  `name` is the recorded family name, including any configured `:as` override.
  `opts` is forwarded as in `diffs/3`.

      iex> import Mutare.Test
      iex> mutators = [Mutare.Mutators.Arithmetic, Mutare.Mutators.ReturnValue]
      iex> diffs_for("def f(a, b), do: a + b", mutators, :arithmetic)
      [{"a + b", "a - b"}]
  """
  @spec diffs_for(String.t(), [mutator()], atom(), keyword()) :: [{String.t(), String.t()}]
  def diffs_for(source, mutators, name, opts \\ []) do
    for {mutator, original, mutated} <- diffs(source, mutators, opts),
        mutator == name,
        do: {original, mutated}
  end

  @doc """
  Returns the rendered metamutant source for `source`.

  For `=~` assertions on the scaffolding the transform weaves — a selector, a host's
  `dynamic([u], …)` — without destructuring `Mutare.Transform.Result`. `opts` is
  forwarded as in `diffs/3`.

      metamutant = metamutant_source(source, [{Mutare.Ecto, repo: MyApp.Repo}])
      assert metamutant =~ "dynamic([u]"
  """
  @spec metamutant_source(String.t(), [mutator()], keyword()) :: String.t()
  def metamutant_source(source, mutators, opts \\ []) do
    %{metamutant: metamutant} = transform(source, mutators, opts)
    metamutant
  end

  @doc """
  Transforms `source`, compiles the complete metamutant, and returns its compiled
  `{module, binary}` pairs.

  `source` must contain a complete compilation unit such as a `defmodule`. The
  helper compiles it inside a unique wrapper and captures compiler output. The
  compiled modules stay loaded under their unique names, as in `compile_metamutant/3`.
  `opts` is forwarded as in `diffs/3`.

      defmodule MyMutatorTest do
        use ExUnit.Case, async: true
        import Mutare.Test

        test "every mutant compiles" do
          assert_metamutant_compiles(
            "defmodule Sample do\n  def f(a, b), do: a + b\nend",
            [MyApp.PlusMutator]
          )
        end
      end
  """
  @spec assert_metamutant_compiles(String.t(), [mutator()], keyword()) :: [{module(), binary()}]
  def assert_metamutant_compiles(source, mutators, opts \\ []) do
    metamutant = metamutant_source(source, mutators, opts)
    {compiled, _wrapper} = compile_metamutant_source!(metamutant, true)
    compiled
  end

  @doc """
  Render `source` to its metamutant, compile it, and return `{modules, mutants}`.

  By default, compilation occurs inside a uniquely named wrapper module. This
  prevents module-name collisions and keeps ordinary self-references working.
  The compiled modules stay loaded after the test, a few kilobytes each: no later
  compile reuses their names, and unloading a module blocks the VM's single code
  server while it checks every process for the old code, which slows an `async: true`
  suite far more than the memory is worth. With `uniquify: false` the modules keep
  their written names, which a later test may compile again, so they are unloaded
  when the test exits.

  Wrapper nesting can capture references to a real module with the same leading
  namespace, and it cannot resolve a forward reference to a later sibling module.
  Use self-contained fixtures with short module names. When top-level names are
  required, pass `uniquify: false` and manage collisions explicitly.

  Each isolated compilation creates permanent module-name atoms and loaded modules,
  so this helper is intended for a bounded set of fixtures rather than an unbounded
  generated test.

  Options are forwarded to `Mutare.transform_string/2`. `:uniquify` is consumed by
  this helper, and the `mutators` argument overrides any `:mutators` option.

  `modules` are the metamutant's own compiled module atoms (the empty wrapper shell excluded), in
  compilation order — typically a single-element list for a single `defmodule`; `mutants` are
  public `Mutare.MutationSite` DTOs, used to resolve a mutant's id from its logical diff
  (`site_id/2` / `site_by/3`).

      {[module], mutants} =
        compile_metamutant(
          "defmodule Q do\n  def n, do: 1 + 1\nend",
          [MyApp.PlusMutator]
        )

      assert module.n() == 2
      id = site_id(mutants, {"1 + 1", "1 - 1"})
      assert with_active_mutant(id, fn -> module.n() end) == 0
  """
  @spec compile_metamutant(String.t(), [mutator()], keyword()) :: {[module()], [MutationSite.t()]}
  def compile_metamutant(source, mutators, opts \\ []) do
    {isolate?, transform_opts} = Keyword.pop(opts, :uniquify, true)

    result = transform(source, mutators, transform_opts)

    {compiled, _wrapper} = compile_metamutant_source!(result.metamutant, isolate?)
    modules = for {module, _binary} <- compiled, do: module

    # Only written names are reused, so only they are unloaded (see the doc above).
    unless isolate?, do: ExUnit.Callbacks.on_exit(fn -> Enum.each(modules, &purge/1) end)

    {modules, result.mutants}
  end

  # The source helpers' one transform call: `mutators` overrides `opts`, and the invariant checks
  # are on unless `opts` turns them off.
  # How far up the parent chain the walk for the module runner goes: a test process or
  # `setup_all` process is one hop from it, a task a test starts is two.
  @walk 8

  @doc """
  Selects, for this process, on a key private to the running ExUnit test module, and
  returns it.

  The key names one *execution* of the module. ExUnit's runner records the running test in
  the process that runs the module — the parent of each test process and of the
  `setup_all` process — so the key is found by walking up from the caller, and
  is the same in a `setup_all`, in each test, and in a task a test starts: a metamutant
  compiled once in `setup_all` and selected in a test read one slot. Two executions of one
  module (`:parameterize` runs an async module once per parameter set, concurrently) have
  different runners and so different keys. Every helper here that transforms or selects
  calls it first; a test that transforms through `Mutare.Transform` itself calls it before
  doing so.

  Under ExUnit, isolation is not optional: where the walk finds no test while ExUnit is
  running this raises, rather than fall back to the VM-wide key and share it. A process the
  walk cannot reach — one started under a supervisor, say — is given the key instead:
  `isolate_selector/1` puts it in the setup context, and
  `Process.put(Mutare.Selector.process_key(), key)` in that process installs it, ahead of
  the walk. Outside ExUnit the process keeps the key in force (`Mutare.Selector.key/0`).

  The key also gives the process a private coverage readiness key
  (`Mutare.Coverage.Recorder.track_key/0` derives it), so a test module that turns
  coverage recording on for its metamutants reaches no other module's.
  """
  @spec isolate_selector() :: atom()
  def isolate_selector do
    case Process.get(Selector.process_key()) do
      nil ->
        case test_execution(self(), @walk) do
          {module, runner} ->
            private_key(module, runner)

          nil ->
            if ex_unit_running?(), do: raise(no_test_message()), else: Selector.key()
        end

      key ->
        key
    end
  end

  @doc """
  `isolate_selector/0` as a setup callback — `setup_all :isolate_selector`, or `setup` —
  taking the key ahead of the module's first transform and putting it in the context as
  `:mutare_selector_key`, for a process the walk cannot reach to install.
  """
  @spec isolate_selector(map()) :: %{mutare_selector_key: atom()}
  def isolate_selector(context) when is_map(context),
    do: %{mutare_selector_key: isolate_selector()}

  # The ExUnit module execution `pid` runs under, as `{module, runner}`: the runner is the
  # process running the module (`ExUnit.Runner` keeps the current `%ExUnit.Test{}` or
  # `%ExUnit.TestModule{}` in its dictionary), an ancestor of the test and `setup_all`
  # processes, and runs one execution of a module at a time.
  defp test_execution(_pid, 0), do: nil

  defp test_execution(pid, hops) do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         nil <- test_module(List.keyfind(dictionary, ExUnit.Runner, 0)),
         {:parent, parent} when is_pid(parent) <- Process.info(pid, :parent) do
      test_execution(parent, hops - 1)
    else
      module when is_atom(module) and module != nil -> {module, pid}
      _ -> nil
    end
  end

  defp test_module({ExUnit.Runner, %{__struct__: ExUnit.Test, module: module}}), do: module
  defp test_module({ExUnit.Runner, %{__struct__: ExUnit.TestModule, name: module}}), do: module
  defp test_module(_), do: nil

  defp private_key(module, runner) do
    key = :"#{Selector.default_key()}__#{inspect(module)}__#{:erlang.pid_to_list(runner)}"
    Process.put(Selector.process_key(), key)
    key
  end

  defp ex_unit_running?, do: Process.whereis(ExUnit.Server) != nil

  defp no_test_message do
    "no ExUnit test runs above this process, so there is no test-module key to select " <>
      "on. Call Mutare.Test's helpers from the test process (or a task it starts), or " <>
      "install the key the module took — `setup_all :isolate_selector`, then " <>
      "`Process.put(Mutare.Selector.process_key(), context.mutare_selector_key)` in this " <>
      "process."
  end

  defp transform(source, mutators, opts) do
    isolate_selector()
    opts = opts |> Keyword.put(:mutators, mutators) |> Keyword.put_new(:verify_invariants, true)
    Mutare.transform_string(source, opts)
  end

  # Compile a rendered metamutant, swallowing its diagnostics (a custom mutator's mutant may
  # warn) and asserting it produced at least one module of its own. `Code.with_diagnostics/2`
  # collects them for this process alone; capturing `:stderr` instead would capture the
  # whole VM's, so under `async: true` a warning printed by one test's compile reached every
  # other test capturing `:stderr` at the time. The shared core of
  # `compile_metamutant/3` and `assert_metamutant_compiles/2`. Returns `{own_modules, wrapper}`,
  # where `wrapper` is the isolating shell module (`nil` when `isolate?` is false), never
  # reported as a metamutant module.
  #
  # Isolation is by *nesting*, not renaming: the metamutant is wrapped in `defmodule <unique> do
  # … end`, so (a) two compiles of one fixture never redefine a single module name through the
  # global `Code.compile_string`, and (b) a plainly-named top-level `Foo` nests to `<unique>.Foo`
  # and can't collide with a real top-level `Foo`. Elixir's nested-alias rule rebinds a fixture's
  # short-name self-references and backward sibling references (`Foo.b()`, `%Foo{}`, `defimpl`,
  # `__MODULE__`) to the nested name, so the common single-`defmodule` fixture compiles untouched —
  # no source rewriting, no fragile regex. The sharp edge (see the `compile_metamutant/3` doc): the
  # alias rebinds a defined module's *leading* segment, so a namespaced fixture referencing a real
  # same-prefix module, or forward-referencing a later sibling, captures that reference into the
  # wrapper and fails — `uniquify: false` is the escape hatch. The empty wrapper shell is dropped
  # from the returned list (the empties check is on the metamutant's *own* modules, so a
  # non-`defmodule` source still fails — only the shell would compile).
  defp compile_metamutant_source!(metamutant, isolate?) do
    {to_compile, wrapper} =
      if isolate? do
        wrapper = Module.concat(Mutare.Test.Sandbox, :"M#{System.unique_integer([:positive])}")
        {"defmodule #{inspect(wrapper)} do\n#{metamutant}\nend", wrapper}
      else
        {metamutant, nil}
      end

    {compiled, _diagnostics} = Code.with_diagnostics(fn -> Code.compile_string(to_compile) end)

    own = Enum.reject(compiled, fn {module, _binary} -> module == wrapper end)

    if own == [] do
      flunk("metamutant compiled to no modules — is the source a complete `defmodule`?")
    end

    {own, wrapper}
  end

  # Unload a compiled module, reclaiming its code: `delete` makes the current code "old", then
  # `purge` frees it. (The reverse order — `purge` then `delete` — leaves the just-compiled code
  # resident as "old", never reclaimed.) Only `uniquify: false` compiles are unloaded: their
  # written names may be compiled again by a later test.
  defp purge(module) do
    :code.delete(module)
    :code.purge(module)
  end

  @doc """
  Runs zero-arity `fun` with mutant `id` selected, then restores the previous
  selection.

  Selects on the test module's private key (`isolate_selector/0`), the one a metamutant
  compiled by `compile_metamutant/3` in this module reads; restoration keeps sequential
  calls from leaking into one another.
  """
  @spec with_active_mutant(non_neg_integer(), (-> result)) :: result when result: var
  def with_active_mutant(id, fun) when is_integer(id) and id >= 0 and is_function(fun, 0) do
    isolate_selector()
    Selector.with_selection(id, fun)
  end

  @doc """
  Runs `fun` once at baseline and once with the site matching `pattern` active,
  returning `{baseline, mutated}`.

  `sites` and `pattern` are as in `site_id/2`. The baseline runs first, and with the
  baseline selection pinned explicitly — so a wrong first element means the *fixture*
  is broken, not the mutant.

      {baseline, mutated} =
        observe_mutant(sites, {"u.age > 18", "u.age >= 18"}, fn -> Repo.all(adults()) end)

      assert boundary_user in mutated -- baseline
  """
  @spec observe_mutant([MutationSite.t()], {pattern, pattern}, (-> result)) ::
          {result, result}
        when result: var, pattern: String.t() | Regex.t()
  def observe_mutant(sites, pattern, fun) when is_function(fun, 0) do
    id = site_id(sites, pattern)
    baseline = with_active_mutant(Selector.baseline(), fun)

    {baseline, with_active_mutant(id, fun)}
  end

  @doc """
  Returns the id of the single site matching `{original_code, mutated_code}`.

  A string matches exactly. A `Regex` matches the corresponding code field by
  pattern, and either side may use a different match type. The lookup fails when
  zero or multiple sites match and lists the candidates in the failure message.

  Use `site_by/3` when code matching cannot identify the site.
  """
  @spec site_id([MutationSite.t()], {pattern, pattern}) :: pos_integer()
        when pattern: String.t() | Regex.t()
  def site_id(sites, {original_code, mutated_code}) do
    sites
    |> site_by(inspect({original_code, mutated_code}), fn site ->
      match_code?(site.original_code, original_code) and
        match_code?(site.mutated_code, mutated_code)
    end)
    |> Map.fetch!(:id)
  end

  defp match_code?(code, %Regex{} = pattern), do: code =~ pattern
  defp match_code?(code, pattern) when is_binary(pattern), do: code == pattern

  @doc """
  Returns the single site for which `predicate` returns true.

  `label` identifies the lookup in failure messages. The lookup fails and lists
  candidates when zero or multiple sites match.
  """
  @spec site_by([MutationSite.t()], String.t(), (MutationSite.t() -> boolean())) ::
          MutationSite.t()
  def site_by(sites, label, pred) when is_function(pred, 1) do
    case Enum.filter(sites, pred) do
      [site] ->
        site

      [] ->
        flunk("no site matching #{label}\nrecorded sites:\n#{render_sites(sites)}")

      many ->
        flunk("ambiguous: #{length(many)} sites match #{label}\n#{render_sites(many)}")
    end
  end

  defp render_sites(sites) do
    Enum.map_join(sites, "\n", fn site ->
      "  id=#{site.id} #{site.mutator}: #{inspect(site.original_code)} -> #{inspect(site.mutated_code)}"
    end)
  end
end
