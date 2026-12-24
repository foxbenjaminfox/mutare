defmodule Mutare.MutationOriginTest do
  use ExUnit.Case, async: true

  alias Mutare.{Analyze, AST, Schema}
  alias Mutare.Mutator.Mutation
  alias Mutare.Test.SourcePatch

  defmodule DSL do
    defmacro hosted(expression), do: expression
    defmacro plain(expression), do: expression
    defmacro options(pairs), do: pairs
    defmacro deletable(pairs), do: pairs
    defmacro inner({:>, _, _} = comparison), do: comparison
    defmacro inner({:^, _, [value]}), do: value
  end

  defmodule Adapter do
    @behaviour Mutare.Mutator
    @behaviour Mutare.CallRouting
    @behaviour Mutare.Mutator.MacroHost

    alias Mutare.CallRouting.Call
    alias Mutare.Mutator.MacroHost.Target

    def name, do: :origin_adapter
    def variants, do: [:replacement, :drop]

    def call_routes do
      [
        {DSL, :hosted, 1, [:hosted]},
        {DSL, :inner, 1, [:hosted]},
        {DSL, :options, 1, [:hosted]},
        {DSL, :plain, 1, [:raw]}
      ]
    end

    def hosted_macros, do: [{DSL, :hosted, 1}, {DSL, :inner, 1}, {DSL, :options, 1}]

    def mutate(node, context) do
      case Mutare.Calls.resolved_call_to(node, DSL, :plain) do
        {:ok, :plain, [inner], rebuild} ->
          for mutation <- Analyze.collect_expression(inner, context.mutators, context),
              do: Mutation.map_node(mutation, &rebuild.(:plain, [&1]))

        _ ->
          []
      end
    end

    def host(%Call{name: :hosted, arguments: [inner]}, context) do
      mutations = Analyze.collect_expression(inner, context.mutators, context)
      wrap = fn node -> quote do: (fn value -> value end).(unquote(node)) end
      [Target.new(inner, mutations, &replace_argument/2, wrap: wrap)]
    end

    def host(%Call{name: :inner, arguments: [comparison]}, _context) do
      pin = fn value -> {:^, [], [value]} end

      mutants =
        for value <- [AST.literal(true), nil],
            do: Mutation.new(value, attribution: Mutation.at(comparison, pin.(value)))

      wrap = fn branch -> quote do: Function.identity(unquote(branch)) end
      splice = fn call, selector -> replace_argument(call, pin.(selector)) end
      [Target.new(comparison, mutants, splice, wrap: wrap)]
    end

    def host(%Call{name: :options, arguments: [[{key, value} = pair]]}, _context) do
      replacement = Mutare.AST.literal(7)

      mutant =
        Mutation.new({key, replacement},
          attribution: Mutation.at(value, replacement),
          variant: :replacement
        )

      [Target.new(pair, [mutant], &replace_argument(&1, [&2]))]
    end

    def host(%Call{name: :options, arguments: [pairs]}, _context) do
      [{key, value}, dropped] = pairs
      replacement = Mutare.AST.literal(7)

      mutants = [
        Mutation.new([{key, replacement}, dropped],
          attribution: Mutation.at(value, replacement),
          variant: :replacement,
          note: "replacement note"
        ),
        Mutation.new([{key, value}],
          attribution: Mutation.at_drop(dropped),
          variant: :drop,
          note: "drop note"
        )
      ]

      [Target.new(pairs, mutants, &replace_argument/2)]
    end

    defp replace_argument({form, meta, [_]}, replacement), do: {form, meta, [replacement]}
  end

  defmodule DropAtom do
    @behaviour Mutare.Mutator

    def name, do: :drop_atom
    def mutate({:*, _meta, [_left, _right]}), do: [:drop]
    def mutate(_), do: []
  end

  defmodule UntaggedDeletion do
    @behaviour Mutare.Mutator

    def name, do: :untagged_deletion
    def variants, do: [:replacement]
    def variant(_, _), do: raise("a deletion has no replacement pair to classify")

    def mutate(node) do
      case Mutare.Calls.resolved_call_to(node, DSL, :deletable) do
        {:ok, :deletable, [[kept, dropped]], rebuild} ->
          [Mutation.new(rebuild.(:deletable, [[kept]]), attribution: Mutation.at_drop(dropped))]

        _ ->
          []
      end
    end
  end

  @mutators [Adapter, {Mutare.Mutators.Arithmetic, as: :math}]

  defp source(expression) do
    """
    defmodule Fixture do
      import Mutare.MutationOriginTest.DSL
      def run(n), do: #{expression}
    end
    """
  end

  test "collection retains the changed node, producer and label through mapping" do
    original = Sourceror.parse_string!("left + right * 2")
    mutations = Analyze.collect_expression(original, [Mutare.Mutators.Arithmetic])
    assert length(mutations) == 2

    multiplication =
      Enum.find(mutations, &(node_source(&1.attribution.original) == "right * 2"))

    assert multiplication.producer.name == :arithmetic
    assert multiplication.variant == ["/"]
    assert node_source(multiplication.attribution.mutated) == "right / 2"
    mapped = Mutation.map_node(multiplication, &{:box, [], [&1]})
    assert %{mapped | node: multiplication.node} == multiplication

    assert Enum.map(mutations, &{&1.producer, &1.node, &1.note, &1.variant}) ==
             Analyze.expression_mutations(original, [Mutare.Mutators.Arithmetic])
  end

  test "a collected capture delivers the function its attribution describes" do
    original = Sourceror.parse_string!("&{&1, &2 > 2}")
    mutations = Analyze.collect_expression(original, [Mutare.Mutators.Conditional])
    assert [_, _] = mutations

    for mutation <- mutations do
      assert mutation.node == mutation.attribution.mutated
      {fun, _} = Code.eval_quoted(mutation.node)
      assert fun.(:kept, 3) == {:kept, mutation.variant == ["true"]}
    end
  end

  test "standalone collection needs the spelling for a lost capture end" do
    for {source, args, lost?} <- [
          {"&(!&1)", [false], not negation_parentheses_parsed?()},
          {"& &2 > 3 and &01", [true, 4], true}
        ] do
      original = Sourceror.parse_string!(source)
      mutators = [Mutare.Mutators.Conditional]
      bare = Analyze.collect_expression(original, mutators)
      located = Analyze.collect_expression(original, mutators, %{source: source})
      assert length(bare) == length(located)
      assert bare != []

      for {mutation, with_source} <- Enum.zip(bare, located) do
        at = with_source.attribution
        assert range(mutation.attribution) == if(lost?, do: nil, else: at.range)
        {fun, _} = Code.eval_quoted(mutation.node)
        patch = Mutare.Report.patch_range(source, at.range, Sourceror.to_string(at.mutated))
        {patched, _} = Code.eval_string(patch)
        assert apply(fun, args) == apply(patched, args)
      end
    end
  end

  test "a recorded closing parenthesis fixes the end even without the placeholder token" do
    source = "&(&2 > 3 and &01)"

    mutations =
      Analyze.collect_expression(Sourceror.parse_string!(source), [Mutare.Mutators.Conditional])

    assert mutations != []

    for mutation <- mutations do
      assert Mutare.Report.patch_range(source, mutation.attribution.range, "fn") == "fn"
    end
  end

  test "standalone collection accounts for identifiers before the supplied subtree" do
    name = "cafe\u0301"

    for prefix <- [name, ~s({"#{name}", #{name}, #{name}}), ~s("#{name}")],
        capture <- ["&(&1 > 2)", "&(!&0x01)", "&( # comment (\n !&1)"] do
      source = "foo(#{prefix}, #{capture}, :ok)"
      {:foo, _, [_, subtree, _]} = Sourceror.parse_string!(source)

      [truth, _] =
        Analyze.collect_expression(subtree, [Mutare.Mutators.Conditional], %{source: source})

      at = truth.attribution
      patch = Mutare.Report.patch_range(source, at.range, Sourceror.to_string(at.mutated))
      assert patch == "foo(#{prefix}, fn _ -> true end, :ok)"
    end
  end

  test "an enclosing comparison needs the missing opening parenthesis of a negation" do
    source = "(!a) == b"
    tree = Sourceror.parse_string!(source)
    mutators = [Mutare.Mutators.Conditional]
    [_, _, truth, _] = Analyze.collect_expression(tree, mutators)
    [_, _, located, _] = Analyze.collect_expression(tree, mutators, %{source: source})
    assert Mutare.Report.patch_range(source, located.attribution.range, "true") == "true"

    assert range(truth.attribution) ==
             if(negation_parentheses_parsed?(), do: located.attribution.range)
  end

  # Elixir 1.21's parser records where the parentheses around a negation are. Before it
  # they are in the source alone, and an edge that depends on them is lost without it.
  defp negation_parentheses_parsed? do
    {:__block__, meta, [_negation]} = Sourceror.parse_string!("(!a)")
    Keyword.has_key?(meta, :closing)
  end

  defp range(nil), do: nil
  defp range(%Mutation.Attribution{range: range}), do: range

  test "a restated capture keeps the host's pin in both the patch and the lowered call" do
    capture = "(&{&1, inner(&2 > 0)}).(:kept, n)"

    for expression <- [capture, "plain(#{capture})"] do
      src = source(expression)
      [truth, nothing] = SourcePatch.assert_patches(src, [Adapter], run: [-1], run: [1])
      assert truth.mutated_code == "fn arg1, _ -> {arg1, inner(^true)} end"
      assert nothing.mutated_code == "fn arg1, _ -> {arg1, inner(^nil)} end"
      %{metamutant: program} = Mutare.transform_string(src, mutators: [Adapter])
      assert program =~ "Function.identity(true)"
    end
  end

  test "a restated capture keeps the piped operand of a relayed stage edit" do
    for capture <- [
          "&{&1, hosted(&1 |> Map.get(:x, &2))}",
          "&plain(&1 |> Map.get(:x, &2))",
          "&hosted(plain(&1 |> (Map.get(:x, &2) |> List.wrap())))"
        ] do
      src = source("(#{capture}).(n, :fallback)")

      assert [%{mutated_code: "fn arg1, _ -> " <> _}] =
               SourcePatch.assert_patches(src, [Adapter, :default_drop],
                 run: [%{x: 1}],
                 run: [%{}]
               )
    end
  end

  test "a hosted keyword pair can attribute its replacement to just the value" do
    src = source("(&options(keep: &1)).(n)")
    assert [%{variant: ["replacement"]}] = SourcePatch.assert_patches(src, [Adapter], run: [3])
  end

  for expression <- [
        "(&options(keep: &1, drop: &2)).(n, :second)",
        "hosted((&options(keep: &1, drop: &2)).(n, :second))"
      ] do
    test "a hosted capture replaces the whole keyword list in #{expression}" do
      src = source(unquote(expression))

      assert [%{variant: ["replacement"]} = replace, %{variant: ["drop"]} = drop] =
               SourcePatch.assert_patches(src, [Adapter], run: [3])

      # Check the adapter's intended values independently of agreement with the patch.
      {[module], _} = Mutare.Test.compile_metamutant(src, [Adapter])

      assert Mutare.Test.with_active_mutant(replace.id, fn -> module.run(3) end) ==
               [keep: 7, drop: :second]

      assert Mutare.Test.with_active_mutant(drop.id, fn -> module.run(3) end) == [keep: 3]
    end
  end

  for expression <- [
        "plain((&(&1 > 2)).(n))",
        "hosted({n, (&{&1, &2 > 2}).(:kept, n)})",
        "hosted((&{&1, hosted(&2 > 2)}).(:kept, n))"
      ] do
    test "a collected capture keeps its arity through #{expression}" do
      sites =
        SourcePatch.assert_patches(source(unquote(expression)), [Adapter, :conditional],
          run: [1],
          run: [3]
        )

      assert [%{variant: ["true"]}, %{variant: ["false"]}] = sites
      assert Enum.all?(sites, &String.starts_with?(&1.mutated_code, "fn "))
    end
  end

  for template <- ["EXPR", "hosted(EXPR)", "hosted(plain(hosted(EXPR)))"] do
    @template template

    test "the atom :drop remains a replacement through #{template}" do
      expression = String.replace(@template, "EXPR", "{n * 2, options(first: n, second: 2)}")
      sites = SourcePatch.assert_patches(source(expression), [Adapter, DropAtom], run: [3])

      assert [replacement] = Enum.filter(sites, &(&1.mutator == :drop_atom))
      assert replacement.operation == :replace
      assert replacement.original_code == "n * 2"
      assert replacement.mutated_code == ":drop"

      assert [%{mutated_code: "", variant: ["drop"]}] =
               Enum.filter(sites, &(&1.operation == :delete))
    end

    test "untagged deletions keep their labels and ignores through #{template}" do
      expression = String.replace(@template, "EXPR", "deletable(first: n, second: 2)")
      mutators = [Adapter, UntaggedDeletion]
      [site] = SourcePatch.assert_patches(source(expression), mutators, run: [3])

      assert site.operation == :delete
      assert site.variant == []

      for {qualifier, ignored?} <- [{":replacement", false}, {"", true}] do
        src = source(expression <> " # mutare:ignore[untagged_deletion#{qualifier}]")
        assert %{mutants: [site]} = Mutare.transform_string(src, mutators: mutators)
        assert site.variant == []
        assert site.ignored == ignored?
      end
    end
  end

  for expression <- [
        "hosted(n * 2)",
        "plain(n * 2)",
        "hosted(plain(hosted(n * 2)))",
        "plain(hosted(plain(n * 2)))"
      ] do
    test "patch and selected mutation agree through #{expression}" do
      [site] =
        SourcePatch.assert_patches(source(unquote(expression)), @mutators, run: [6], run: [0])

      assert site.original_code == "n * 2"
      assert site.mutated_code == "n / 2"
      assert site.mutator == :math
      assert site.variant == ["/"]
    end
  end

  for expression <- [
        "options(first: n, second: 2)",
        "hosted(plain(options(first: n, second: 2)))"
      ] do
    test "explicit replacement and deletion attribution survive #{expression}" do
      sites = SourcePatch.assert_patches(source(unquote(expression)), [Adapter], run: [3])
      assert [replace, drop] = sites

      assert {replace.original_code, replace.mutated_code, replace.note, replace.variant} ==
               {"n", "7", "replacement note", ["replacement"]}

      assert {drop.original_code, drop.mutated_code, drop.operation, drop.note, drop.variant} ==
               {"second: 2", "", :delete, "drop note", ["drop"]}
    end
  end

  test "a line ignore reaches one of two identical nested expressions" do
    src =
      source("""
      hosted({
        plain(hosted(n * 2)), # mutare:ignore[math:/]
        plain(hosted(n * 2))
      })
      """)

    Mutare.Test.isolate_selector()
    %{mutants: sites} = Mutare.transform_string(src, mutators: @mutators)
    assert [ignored, live] = sites
    assert ignored.ignored
    refute live.ignored
    assert live.line == ignored.line + 1
    assert ignored.original_code == live.original_code
    assert ignored.mutated_code == live.mutated_code
  end

  test "an infix not-in origin includes its left operand through hosting" do
    [site] =
      SourcePatch.assert_patches(
        source("hosted(n not in [1, 2])"),
        [Adapter, Mutare.Mutators.Logical],
        run: [1],
        run: [3]
      )

    assert site.original_code == "n not in [1, 2]"
    assert site.mutated_code == "n in [1, 2]"
  end

  test "a collected pipe stage keeps its selection line separate from its patch range" do
    src =
      source("""
      hosted(plain(hosted(
        n
        |> Enum.uniq()
      )))
      """)

    mutators = [Adapter, Mutare.Mutators.CallRemoval]
    [site] = SourcePatch.assert_patches(src, mutators, run: [[1, 1, 2]])
    assert site.line == site.range.start[:line] + 1
    assert site.original_code == "n\n|> Enum.uniq()"
    assert site.mutated_code == "n"

    ignored_source =
      String.replace(src, "|> Enum.uniq()", "|> Enum.uniq() # mutare:ignore[call_removal]")

    assert %{mutants: [%{ignored: true, line: line}]} =
             Mutare.transform_string(ignored_source, mutators: mutators)

    assert line == site.line
  end

  @tag :tmp_dir
  test "count and emission select the same attributed hosted line", %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "lib"))

    File.write!(
      Path.join(root, "lib/fixture.ex"),
      source("""
      hosted({
        n * 2,
        n * 2
      })
      """)
    )

    full = Schema.build(root, mutators: @mutators)
    assert [first, second] = full.sites

    focused =
      Schema.build(root,
        mutators: @mutators,
        lines: MapSet.new([{"lib/fixture.ex", second.line}])
      )

    assert focused.sites == [second]
    assert first.line != second.line
  end

  # A parsed node carries Sourceror's comment keys, which Elixir ≥ 1.21's `Macro.to_string/1`
  # reads (an empty `:leading_comments` breaks a binary operator's line), so strip them first.
  defp node_source(node), do: node |> AST.strip_comments() |> Macro.to_string()
end
