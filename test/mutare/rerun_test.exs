defmodule Mutare.RerunTest do
  use ExUnit.Case, async: true
  use PropCheck

  alias Mutare.{Options, Rerun, Result, Sandbox, Schema, Transform}
  alias Mutare.Rerun.Fragments
  alias Mutare.Test.Project
  alias Mutare.Transform.Candidate.Report
  alias Mutare.Transform.Resolve.NodeIds

  setup do
    Mutare.Test.isolate_selector()
    :ok
  end

  defp source(body), do: "defmodule Demo do\n#{body}\nend\n"

  defp keys(body, opts \\ []) do
    report = Transform.count_report(source(body), [progress: :record] ++ opts)
    assert map_size(report.progress.keys) == report.mutants
    MapSet.new(Map.values(report.progress.keys))
  end

  test "a fragment moves as a whole across unrelated edits and formatting" do
    foo = "def foo(x) when x > 0, do: x + 1\ndef foo(_), do: :error"
    bar = "def bar(x), do: x |> String.trim() |> String.downcase()"
    before = keys(foo <> "\n" <> bar)
    assert before == keys(bar <> "\n\n" <> String.replace(foo, "x + 1", "x+1 # comment"))
    after_edit = keys(String.replace(foo, ":error", ":no") <> "\n" <> bar)
    assert MapSet.intersection(before, after_edit) == keys(bar)
    assert MapSet.disjoint?(keys(foo), keys(String.replace(foo, "x + 1", "x - 1")))
  end

  test "resolving a pipe cannot move a kill between identical literals after it" do
    scan = fn mod, progress ->
      source("""
      alias #{mod}, as: R
      def f(x), do: {R.h(x |> abs()), 1, 1}
      """)
      |> Transform.count_report(
        progress: progress,
        mutators: [:integer],
        call_routes: [{A, :h, 1, :skip}]
      )
    end

    before = scan.("A", :record)
    assert before.mutants == 4
    rerun = scan.("B", %{Map.fetch!(before.progress.keys, 1) => :killed})
    assert rerun.selected_ids == [2, 3, 4]
    assert rerun.progress.keys == before.progress.keys
  end

  test "clauses inside parentheses are a group of their own" do
    opts = [mutators: [:arithmetic], warnings: false]
    inner = "(def f(1), do: 3 + 1; def f(2), do: 7)"
    outer = "def f(x), do: x + 3"
    both = keys(inner <> "\n" <> outer, opts)
    assert both == MapSet.union(keys(inner, opts), keys(outer, opts))
    edited = String.replace(inner, "f(2)", "f(4)")
    assert MapSet.intersection(both, keys(edited <> "\n" <> outer, opts)) == keys(outer, opts)
  end

  test "a guard on a variable named unquote_splicing reopens its fallback" do
    scan = fn threshold, progress ->
      code =
        source("""
        def f(unquote_splicing) when unquote_splicing > #{threshold}, do: :yes
        def f(x), do: x + 1
        """)

      Transform.count_report(code, mutators: [:arithmetic], progress: progress)
    end

    %{1 => key} = scan.(0, :record).progress.keys
    assert scan.(0, %{key => :killed}).selected_ids == []
    assert scan.(5, %{key => :killed}).selected_ids == [1]
  end

  test "a spliced clause has its own fragment even without a fixed arity" do
    clause = "def f(unquote_splicing(args)), do: 2 + 2"
    opts = [mutators: [:return_value]]
    before = keys("args = [:b, :c]; " <> clause, opts)
    assert MapSet.size(before) == 2
    assert before == keys("args = [:b, :c]; def g, do: :ok; " <> clause, opts)
    edited = String.replace(clause, "f(", "h(")
    assert MapSet.disjoint?(before, keys("args = [:b, :c]; " <> edited, opts))
  end

  test "an intervening statement still separates clauses inside a block" do
    opts = [mutators: [:arithmetic], warnings: false]
    left = "def f(1), do: 3"
    right = "def f(x), do: x + 3"
    assert keys("(#{left}; @value 1)\n#{right}", opts) == keys(right, opts)
  end

  test "syntax inside a quote can change a function even when its mutation stays the same" do
    before = "def f, do: 1 + byte_size(Macro.to_string(quote(do: x.value)))"
    edited = String.replace(before, "x.value", "x.value()")
    [key] = MapSet.to_list(keys(before, mutators: [:arithmetic]))

    for {body, expected} <- [{before, []}, {edited, [1]}] do
      report =
        Transform.count_report(source(body), progress: %{key => :killed}, mutators: [:arithmetic])

      assert report.selected_ids == expected
    end
  end

  test "the same occurrence needs the same replacement syntax, independent of layout" do
    original = "x" |> Sourceror.parse_string!() |> NodeIds.stamp()
    fragment = Fragments.start(Fragments.new(:record), Demo, original)

    key = fn replacement ->
      report =
        Report.replace(
          original,
          Sourceror.parse_string!(replacement),
          Sourceror.get_range(original)
        )

      state = Fragments.claim(fragment, 1, report)
      {_, %{keys: %{1 => key}}} = Fragments.select(state, nil, 1..1)
      key
    end

    refute key.("x.value") == key.("x.value()")
    assert key.("x.value()") == key.("\n  x.value() # moved")
  end

  # Reports `right → 0` for every `left + right`, and delivers `left + <:value>`.
  defmodule Attributing do
    @behaviour Mutare.Mutator
    alias Mutare.Mutator.Mutation

    def name, do: :attributing

    def mutate({:+, meta, [left, right]}, %{opts: opts}) do
      delivered = {:+, meta, [left, Mutare.AST.literal(Keyword.fetch!(opts, :value))]}
      [Mutation.new(delivered, attribution: Mutation.at(right, Mutare.AST.literal(0)))]
    end

    def mutate(_node, _context), do: :skip
  end

  test "an attributed edit is told apart by the node delivered for it" do
    body = "def f(a, b), do: a + b"
    keys = fn body, value -> keys(body, mutators: [{Attributing, value: value}]) end

    sites = fn value ->
      Transform.transform_string_with_sites(source(body), mutators: [{Attributing, value: value}]).sites
    end

    assert [%{original_code: "b", mutated_code: "0"}] = sites.(5)
    assert sites.(5) == sites.(6)

    assert MapSet.size(keys.(body, 5)) == 1
    assert keys.(body, 5) == keys.("def g, do: :ok\n\n" <> body <> " # moved", 5)
    assert MapSet.disjoint?(keys.(body, 5), keys.(body, 6))
  end

  test "identical subexpressions have distinct occurrences" do
    assert MapSet.size(keys("def f(a,b), do: {a + b, a + b}", mutators: [:arithmetic])) == 2
  end

  test "a reconstructed guard-drop head retains its source occurrence" do
    f = """
    def f(x) do
      a = case x do
        y when is_integer(y) -> y
        _ -> nil
      end

      Enum.map([a], fn
        y when is_integer(y) -> y
        _ -> nil
      end)
    end
    """

    before = keys(f, mutators: [:guard_drop])
    assert MapSet.size(before) == 2
    assert keys("def g, do: :ok\n" <> f, mutators: [:guard_drop]) == before
  end

  test "a DSL invocation or a whole generator is a fragment, without expansion" do
    dsl = "mydef foo(a, b) do\n a + b\nend"
    gen = "for name <- [:twice, :double] do\n def unquote(name)(x), do: x * 2\nend"
    both = keys(dsl <> "\n" <> gen)
    assert MapSet.size(keys(dsl)) > 0
    assert MapSet.size(keys(gen)) > 0
    assert both == keys(gen <> "\n" <> dsl)
    assert MapSet.disjoint?(both, keys(String.replace(dsl, "foo", "bar")))
    assert MapSet.disjoint?(both, keys(String.replace(gen, ":twice", ":other")))
  end

  test "ambiguous blocks cannot donate or receive an observation" do
    block = "repeat do\n a + b\nend\n"
    [key] = MapSet.to_list(keys(block))
    prior = %{key => :killed}
    two = Transform.count_report(source(block <> block), progress: prior)
    assert two.selected_ids == [1, 2]
    assert two.progress.keys == %{}
  end

  test "different modules and different definitions cannot share history" do
    code = "def f(x), do: x + 1"

    [{_, a}, {_, b}] =
      for name <- ~w(A B) do
        report = Transform.count_report("defmodule #{name} do\n#{code}\nend", progress: :record)
        {name, Map.values(report.progress.keys)}
      end

    assert MapSet.disjoint?(MapSet.new(a), MapSet.new(b))
    assert MapSet.disjoint?(keys(code), keys(String.replace(code, "f(", "g(")))
  end

  @tag :property
  property "the same written positions follow preserved and desugared pipe chains",
    numtests: 30 do
    forall {depth, n, value} <- {choose(1, 6), choose(2, 8), choose(0, 20)} do
      pipe = "x" <> String.duplicate(" |> abs()", depth)
      tail = String.duplicate(", #{value}", n)
      opts = [progress: :record, mutators: [:integer], call_routes: [{A, :h, 1, :skip}]]

      [preserved, rewritten] =
        for mod <- ["A", "B"] do
          code = source("alias #{mod}, as: R\ndef f(x), do: {R.h(#{pipe})#{tail}}")
          Transform.count_report(code, opts).progress.keys
        end

      assert map_size(preserved) >= n
      assert preserved == rewritten
    end
  end

  @tag :property
  property "insertions outside a fragment and ignore edits preserve the candidate population",
    numtests: 40 do
    forall {a, b, n} <- {choose(1, 80), choose(1, 80), choose(1, 10)} do
      f = "def f(x), do: {x + #{a}, x + #{b}}"
      other = "def g(y), do: y * #{a}"
      span = "# mutare:ignore-start[arithmetic]\n" <> String.duplicate("\n", n)
      edited = span <> other <> "\n" <> f <> " # mutare:ignore[integer]\n# mutare:ignore-end"
      base = keys(f)
      combined = keys(edited)
      assert MapSet.size(base) > 0
      assert MapSet.union(base, keys(other)) == combined
      report = Transform.count_report(source(edited), progress: %{})
      assert MapSet.size(report.progress.omitted) > 0
      assert length(report.selected_ids) + MapSet.size(report.progress.omitted) == report.mutants
    end
  end

  describe "kept progress" do
    setup do
      paths =
        Project.build(:progress, %{
          "lib/a.ex" => source("def f(x), do: x + 1 + 2\ndef g(y), do: y + 3"),
          "lib/b.ex" => "defmodule B do\n def h(a,b), do: a + b\nend"
        })

      Sandbox.Ownership.claim!(paths.sandbox, true, true)
      paths
    end

    defp scan(paths, args \\ [], rerun? \\ true) do
      options =
        Options.new(
          [sandbox: paths.sandbox, mutators: [:arithmetic], verify_invariants: true]
          |> Keyword.merge(args)
        )

      progress = Rerun.open(paths.project, options, rerun?)
      ctx = %{Mutare.Run.Context.new(options) | progress: progress}
      {Schema.build(paths.project, ctx), progress}
    end

    defp save(paths, {schema, progress}, statuses, uncertain \\ []) do
      results =
        for {site, status} <- Enum.zip(schema.sites, statuses) do
          %Result{site: site, status: status, partition: site.id}
        end

      run = %Mutare.Run{
        schema: schema,
        results: results,
        sandbox: paths.sandbox,
        baseline_ms: 1,
        uncertain_kills: MapSet.new(uncertain),
        stopped: if(length(results) < length(schema.sites), do: :max_survivors, else: :complete)
      }

      :ok = Rerun.record(progress, run)
      run
    end

    defp ids({schema, _}), do: Enum.map(schema.sites, & &1.id)

    test "a kill retired during the scan invalidates an empty rerun before publication", paths do
      full = scan(paths, [], false)
      save(paths, full, List.duplicate(:killed, 4))
      {schema, progress} = scan(paths)
      assert schema.sites == []
      options = schema.snapshot.context.options

      save(paths, full, [:survived])

      assert_raise Rerun.StaleError, ~r/progress changed/, fn ->
        Rerun.with_empty_record(progress, paths.project, options, schema, fn _ ->
          flunk("published stale empty selection")
        end)
      end

      refute File.exists?(Path.join(paths.sandbox, Sandbox.Lock.name()))
      assert ids(scan(paths)) == [1]
    end

    test "a vanished progress file cannot turn an obsolete empty scan into success", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      {schema, progress} = scan(paths)
      options = schema.snapshot.context.options
      File.rm!(Path.join(paths.sandbox, "_build/.mutare_progress.json"))

      assert_raise Rerun.StaleError, fn ->
        Rerun.with_empty_record(progress, paths.project, options, schema, fn _ ->
          flunk("published after the history disappeared")
        end)
      end
    end

    test "a nonempty rerun checks the selection under lock before compiling", paths do
      full = scan(paths, [], false)
      save(paths, full, [:killed])
      {schema, progress} = scan(paths)
      assert Enum.map(schema.sites, & &1.id) == [2, 3, 4]
      save(paths, full, [:survived])

      ctx = %{
        schema.snapshot.context
        | progress: progress,
          on_phase: fn _ -> flunk("compiled stale selection") end
      }

      assert_raise Rerun.StaleError, fn ->
        Mutare.Runner.run_with_schema(schema, paths.project, ctx)
      end

      refute File.exists?(Path.join(paths.sandbox, Sandbox.Lock.name()))
      assert ids(scan(paths)) == [1, 2, 3, 4]
    end

    test "only an owned directory can supply progress to a preview", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      assert ids(scan(paths)) == []
      linked = Path.join(paths.base, "linked")
      File.ln_s!(paths.sandbox, linked)

      for path <- [linked, linked <> "/", linked <> "/."] do
        assert ids(scan(paths, sandbox: path)) == [1, 2, 3, 4]

        assert_raise ArgumentError, ~r/symlink/, fn ->
          Sandbox.acquire_lock(paths.project, sandbox: path)
        end
      end

      refute File.exists?(Path.join(paths.sandbox, Sandbox.Lock.name()))
      assert ids(scan(paths, sandbox: paths.sandbox <> "/")) == []

      missing = Path.join(paths.base, "missing")
      assert ids(scan(paths, sandbox: missing)) == [1, 2, 3, 4]
      refute File.exists?(missing)

      marker = Path.join(paths.sandbox, Sandbox.Ownership.marker_name())
      File.rm!(marker)
      assert ids(scan(paths)) == [1, 2, 3, 4]
      refute File.exists?(marker)
      File.write!(marker, "unrelated file")
      assert ids(scan(paths)) == [1, 2, 3, 4]
      assert File.read!(marker) == "unrelated file"
    end

    test "a partial run, a position check and a capped rerun compose per mutant", paths do
      full = scan(paths, [], false)
      assert ids(full) == [1, 2, 3, 4]
      save(paths, full, [:killed, :survived, :killed])
      assert ids(scan(paths)) == [2, 4]
      assert ids(scan(paths, max_mutants: 1)) == [2]
      assert ids(scan(paths, within_lines: [{"lib/a.ex", 2}])) == [2]
      assert ids(scan(paths, within_lines: [{"lib/a.ex", 3}])) == []
      {only_b, _} = scan(paths, paths: ["lib/b.ex"])
      assert [%{id: 1, file: "lib/b.ex"}] = only_b.sites
      {schema, _} = full
      second = Enum.at(schema.sites, 1)

      scoped =
        scan(paths, paths: [], lines: MapSet.new([{second.file, second.line, second.column}]))

      assert ids(scoped) == [2]
      save(paths, scoped, [:killed])
      assert ids(scan(paths)) == [4]
      assert ids(scan(paths, [], false)) == [1, 2, 3, 4]
    end

    test "an edit anywhere in a clause group reopens its mutations only", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      file = Path.join(paths.project, "lib/a.ex")
      File.write!(file, source("def g(y), do: y + 3\ndef f(x), do: x + 1 + 5"))
      {schema, _} = scan(paths)
      assert [%{line: 3}, %{line: 3}] = schema.sites
    end

    test "changing only the ignore range cannot spend the next batch on ignored sites", paths do
      file = Path.join(paths.project, "lib/a.ex")
      original = File.read!(file)

      File.write!(
        file,
        "# mutare:ignore-start\n" <>
          String.replace(original, "def g", "# mutare:ignore-end\ndef g")
      )

      assert ids(scan(paths, max_mutants: 1)) == [3]
    end

    test "a kill outlives a change to the mutators that leaves its edit alone", paths do
      spec = Mutare.Mutator.Spec.configured(Mutare.Test.InitMutator, replacement: 4)
      changed = %{spec | config: %{replacement: 5}}
      opts = [mutators: [spec, :arithmetic]]
      {schema, progress} = scan(paths, opts)
      save(paths, {schema, progress}, List.duplicate(:killed, length(schema.sites)))
      assert ids(scan(paths, opts)) == []

      # Narrowing, widening and reordering the families select from the same history.
      assert ids(scan(paths, mutators: [:arithmetic])) == []
      assert ids(scan(paths, mutators: [:relational, :arithmetic, spec])) == []

      # A changed configuration reopens the edits it changed, and no others.
      {rerun, _} = scan(paths, mutators: [changed, :arithmetic])
      assert [_ | _] = rerun.sites
      assert Enum.all?(rerun.sites, &(&1.mutator == :initialized))
    end

    test "an inconclusive run still replaces an incompatible generation", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      assert ids(scan(paths)) == []

      {_, progress} = changed = scan(paths, [expand_uses: false], false)
      save(paths, changed, List.duplicate(:no_coverage, 4))

      record = Path.join(paths.sandbox, "_build/.mutare_progress.json")

      assert JSON.decode!(File.read!(record)) == %{
               "generation" => progress.generation,
               "files" => %{}
             }

      assert ids(scan(paths)) == [1, 2, 3, 4]
    end

    test "an empty rerun replaces an incompatible generation under the sandbox lock", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      {schema, progress} = scan(paths, mutators: [:relational], expand_uses: false)
      assert schema.sites == []
      assert progress.previous == %{}
      options = schema.snapshot.context.options

      lock = Sandbox.acquire_lock(paths.project, options)

      try do
        assert {:error, message} =
                 Rerun.with_empty_record(progress, paths.project, options, schema, fn _ ->
                   flunk("published reports before acquiring the lock")
                 end)

        assert message =~ "already in use"

        assert ids(scan(paths)) == []
      after
        Sandbox.release_lock(lock)
      end

      :ok =
        Rerun.with_empty_record(progress, paths.project, options, schema, fn save ->
          assert ids(scan(paths)) == []
          save.()
        end)

      assert ids(scan(paths)) == [1, 2, 3, 4]
    end

    test "a damaged progress file reopens the selection", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      assert ids(scan(paths)) == []
      [record] = Path.wildcard(Path.join(paths.sandbox, "_build/*.json"), match_dot: true)
      history = File.read!(record)
      unknown = String.replace(history, ~s("killed"), ~s("unknown"), global: false)
      assert history != unknown

      for invalid <- [
            "{",
            unknown,
            JSON.encode!(%{JSON.decode!(history) | "generation" => "old"})
          ] do
        File.write!(record, invalid)
        assert ids(scan(paths)) == [1, 2, 3, 4]
      end
    end

    test "poison rebuilds preserve the exact selection", paths do
      save(paths, scan(paths), [:killed, :survived, :killed, :no_coverage])
      {schema, _} = scan(paths, max_mutants: 1)
      assert [%{id: 2, poisoned: true}] = Schema.rebuild(schema, MapSet.new([2])).sites
    end

    test "a removed range ignore reopens the affected mutations only", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      file = Path.join(paths.project, "lib/a.ex")
      original = File.read!(file)

      File.write!(
        file,
        "# mutare:ignore-start\n" <>
          String.replace(original, "def g", "# mutare:ignore-end\ndef g")
      )

      {schema, progress} = scan(paths)
      assert schema.sites == []
      options = schema.snapshot.context.options

      :ok =
        Rerun.with_empty_record(progress, paths.project, options, schema, fn save -> save.() end)

      File.write!(file, original)
      assert ids(scan(paths)) == [1, 2]
    end

    test "an early stop retains unreached kills unless the schema has already ruled them out",
         paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      file = Path.join(paths.project, "lib/b.ex")
      original = File.read!(file)

      File.write!(
        file,
        "# mutare:ignore-start[arithmetic]\n" <> original <> "\n# mutare:ignore-end"
      )

      {schema, progress} = scan(paths, [], false)
      recovered = Schema.rebuild(schema, MapSet.new([2]))
      assert [_, %{poisoned: true}, _, %{ignored: true}] = recovered.sites
      save(paths, {recovered, progress}, [:survived])

      File.write!(file, original)
      assert ids(scan(paths)) == [1, 2, 4]
    end

    test "an ignore outside an ordinary run's cap retires its kill in a scanned file", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      file = Path.join(paths.project, "lib/a.ex")
      original = File.read!(file)
      File.write!(file, String.replace(original, "y + 3", "y + 3 # mutare:ignore[arithmetic]"))
      save(paths, scan(paths, [max_mutants: 1], false), [:killed])
      File.write!(file, original)
      assert ids(scan(paths)) == [3]
    end

    test "an inconclusive, poisoned or unconfirmed result also retires a prior kill", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      save(paths, scan(paths, [], false), [:killed, :timeout, :poisoned, :harness_error], [1, 2])
      assert ids(scan(paths)) == [1, 2, 3, 4]
      save(paths, scan(paths), [:killed, :timeout, :no_coverage, :killed])
      assert ids(scan(paths)) == [3]
    end

    test "the summary counts only the kills that can close a previous survivor", paths do
      save(paths, scan(paths), List.duplicate(:survived, 4))
      {_, progress} = next = scan(paths)
      run = save(paths, next, [:killed, :survived, :timeout, :killed], [3, 4])

      assert Rerun.summary(progress, run) =~ "Rechecked 2 previous survivors, 1 now killed"
      assert ids(scan(paths)) == [2, 3, 4]
    end

    test "CI gates judge a rerun only when it left out no earlier kill", paths do
      report = fn run, gates ->
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          Mutare.CLI.Outcome.report(run, Options.new([reporters: []] ++ gates), nil)
        end)
      end

      # With no history a rerun tests the whole selection, so its score is the selection's.
      {schema, _} = first = scan(paths)
      assert Rerun.carried(schema) == 0
      run = save(paths, first, [:killed, :survived, :survived, :survived])

      assert_raise Mix.Error, ~r/score 25.0% is below the required minimum/, fn ->
        report.(run, min_score: 50)
      end

      # The next one leaves that kill out. Its three survivors alone would score 0%.
      {schema, _} = next = scan(paths)
      assert Rerun.carried(schema) == 1
      run = save(paths, next, [:survived, :survived, :survived])

      assert report.(run, min_score: 50) =~
               "leaves out 1 mutant killed in earlier runs, so CI gates were not applied. " <>
                 "Run without --rerun to apply them."

      assert report.(run, fail_on_poisoned: true) =~ "CI gates were not applied"
      refute report.(run, []) =~ "CI gates"

      # An ordinary run over the same selection leaves nothing out and is gated.
      {schema, _} = ordinary = scan(paths, [], false)
      assert Rerun.carried(schema) == 0
      run = save(paths, ordinary, [:killed, :survived, :survived, :survived])

      assert_raise Mix.Error, ~r/below the required minimum/, fn ->
        report.(run, min_score: 50)
      end
    end

    test "a narrow ordinary run can reopen a kill and retains the rest", paths do
      save(paths, scan(paths), List.duplicate(:killed, 4))
      assert ids(scan(paths)) == []
      save(paths, scan(paths, [max_mutants: 1], false), [:survived])
      assert ids(scan(paths)) == [1]
      assert ids(scan(paths, mutators: [:arithmetic, :relational])) == [1]
      assert ids(scan(paths, expand_uses: false)) == [1, 2, 3, 4]
    end
  end
end
