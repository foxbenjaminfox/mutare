defmodule Mutare.CaptureFormTest.DeleteLiteral do
  @behaviour Mutare.Mutator

  @impl true
  def name, do: :delete_literal

  @impl true
  def mutate({:>, _, _}), do: [quote(do: :delete)]
  def mutate(_node), do: []
end

defmodule Mutare.CaptureFormTest.QuotedCase do
  @behaviour Mutare.Mutator

  @impl true
  def name, do: :quoted_case

  @impl true
  def mutate({:>, _, _}) do
    [
      quote do
        case self() do
          pid -> pid
        end
      end
    ]
  end

  def mutate(_node), do: []
end

defmodule Mutare.CaptureFormTest.DropOption do
  @behaviour Mutare.Mutator
  alias Mutare.Mutator.Mutation

  @impl true
  def name, do: :drop_option

  @impl true
  def mutate({:foo, meta, [[pair]]}),
    do: [Mutation.new({:foo, meta, []}, attribution: Mutation.at_drop(pair))]

  def mutate({:foo, meta, [{:__block__, _, [[pair]]}]}),
    do: [Mutation.new({:foo, meta, [[]]}, attribution: Mutation.at_drop(pair))]

  def mutate(_node), do: []
end

defmodule Mutare.CaptureFormTest.SyntheticHost do
  @moduledoc """
  A host that names its target by a node of its own making and a range of its own choosing:
  nothing in the capture is that node, and none stands exactly there.
  """
  @behaviour Mutare.Mutator
  @behaviour Mutare.Mutator.MacroHost

  @impl Mutare.Mutator
  def name, do: :synthetic_host

  @impl Mutare.Mutator.MacroHost
  def hosted_macros, do: [{Mutare.Test.HostDSL, :filter, :any}]

  @impl Mutare.Mutator.MacroHost
  def host(%Mutare.CallRouting.Call{node: {:filter, _meta, [_query, condition]}}, _context) do
    %Sourceror.Range{} = range = Mutare.Transform.NodeRange.get(condition)
    {op, meta, operands} = condition
    synthetic = {op, Keyword.take(meta, [:line, :column]), operands}
    splice = fn {name, meta, [query, _condition]}, selector -> {name, meta, [query, selector]} end

    [
      Mutare.Mutator.MacroHost.Target.new(
        synthetic,
        [%Mutare.Mutator.Mutation{node: Mutare.AST.literal(true), note: "from the host"}],
        splice,
        range: %{range | end: Keyword.update!(range.end, :column, &(&1 + 1))}
      )
    ]
  end

  def host(_call, _context), do: []
end

defmodule Mutare.CaptureFormTest do
  # A mutant inside `&(…)` whose patch would change which placeholders the capture mentions
  # has no faithful patch in capture syntax: with none left the patched capture does not
  # compile, with a gap it is refused, and with the highest dropped it compiles at another
  # arity. Such a mutant is reported over the capture, as the `fn` it stands for
  # (`Mutare.Transform.Analyze.CaptureForm`). Checked against real patches: string equality
  # could not tell that a `fn` behaves as the mutant that ran.
  use ExUnit.Case, async: true

  import Mutare.Test.SourcePatch

  setup do
    Mutare.Test.isolate_selector()
    :ok
  end

  defp restated(sites), do: Enum.filter(sites, &String.starts_with?(&1.mutated_code, "fn"))

  describe "no placeholder left" do
    test "a condition forced inside a capture is a fn that ignores its argument" do
      source = """
      defmodule Fixture do
        def run(xs), do: Enum.filter(xs, &(&1 > 3))
      end
      """

      sites = assert_patches(source, [:conditional, :relational], run: [[1, 4, 5]], run: [[]])

      assert [
               {"&(&1 > 3)", "fn _ -> true end"},
               {"&(&1 > 3)", "fn _ -> false end"}
             ] = for(site <- restated(sites), do: {site.original_code, site.mutated_code})

      assert patch(source, hd(restated(sites))) =~ "Enum.filter(xs, fn _ -> true end)"
    end

    test "a negated capture includes the closing parenthesis around the negation" do
      source = """
      defmodule Fixture do
        def prefix(xs), do: Enum.filter(xs, &(not is_nil(&1)))
        def membership(xs), do: Enum.filter(xs, &(&1 not in [1]))
        def bang(xs), do: Enum.filter(xs, &(
          !is_nil(&1) # a comment with a )
        ))
      end
      """

      xs = [nil, 1, 2]
      sites = assert_patches(source, [:conditional], prefix: [xs], membership: [xs], bang: [xs])
      assert length(restated(sites)) == 6
    end

    test "a negated membership starts at the parenthesized receiver of bracket access" do
      source = """
      defmodule Fixture do
        def run(xs), do: Enum.filter(xs, &((&1 || %{})[:x] not in [1]))
      end
      """

      sites = assert_patches(source, [:conditional], run: [[nil, %{x: 1}, %{x: 2}]])
      assert Enum.any?(sites, &(patch(source, &1) =~ "Enum.filter(xs, fn _ -> true end)"))
    end

    test "a negated membership starts at the first operand of a stepped range" do
      source = """
      defmodule Fixture do
        def run(xs, ranges), do: Enum.map(xs, &((&1 || %{x: 1})[:x]..5//2 not in ranges))
      end
      """

      sites = assert_patches(source, [:conditional], run: [[nil, %{x: 2}], [1..5//2]])
      assert Enum.any?(sites, &(patch(source, &1) =~ "Enum.map(xs, fn _ -> true end)"))
    end

    test "an escaped newline can precede a negation's closing parenthesis" do
      source = ~S"""
      defmodule Fixture do
        def run(x), do: (&(!&1 \
          )).(x)
      end
      """

      for newline <- ["\n", "\r\n"] do
        src = String.replace(source, "\n", newline)
        sites = assert_patches(src, [:conditional], run: [true], run: [false])
        assert length(restated(sites)) == 2
      end
    end

    test "combining marks before a capture preserve its token widths and patch positions" do
      source = """
      defmodule Fixture do
        def f(cafe\u0301), do: Enum.filter(cafe\u0301, &(&1 > 0))
        def g(cafe\u0301), do: {"cafe\u0301", (&(!&0x01)).(cafe\u0301)}
      end
      """

      assert Mutare.Transform.count_string(source, mutators: [:conditional]) == 4
      sites = assert_patches(source, [:conditional], f: [[-1, 1]], g: [true])
      assert length(restated(sites)) == 4
    end

    test "a combining mark immediately after a quote preserves the following capture" do
      source = """
      defmodule Fixture do
        def run(xs), do: {"\u0301", Enum.map(xs, &(&1 > 0))}
        def interpolated(xs), do: {"\u0301\u0300\#{length(xs)}\u0301", Enum.map(xs, &(&1 > 0))}
        def escaped(xs), do: {"x\\"\u0301\#{length(xs)}\\"\u0300", Enum.map(xs, &(&1 > 0))}
      end
      """

      xs = [-1, 1]
      calls = [run: [xs], interpolated: [xs], escaped: [xs]]
      sites = assert_patches(source, [:string, :conditional], calls)
      assert length(restated(sites)) == 6
      assert Enum.count(sites, &(&1.mutator == :string)) == 6
    end

    test "each parenthesized negation contributes its own closing parenthesis" do
      source = """
      defmodule Fixture do
        def nested(x), do: (&(!(!&1))).(x)
        def trailing(x, y), do: (& &2 > 0 and (!&1)).(x, y)
        def comments(x), do: (&(not (
          !&1 # inner )
        ) # outer )
        )).(x)
      end
      """

      sites =
        assert_patches(source, [:conditional],
          nested: [false],
          trailing: [true, 1],
          comments: [true]
        )

      assert length(restated(sites)) == 13
    end

    test "the atom :delete replaces a list element" do
      source = """
      defmodule Fixture do
        def run(x), do: (&[&1 > 0]).(x)
      end
      """

      assert [_] = assert_patches(source, [Mutare.CaptureFormTest.DeleteLiteral], run: [1])
    end

    test "a quoted replacement renders inside a keyword value" do
      source = """
      defmodule Fixture do
        import Mutare.Test.QueryDSL, only: [dyn: 1]
        def run(x), do: (&[ok: &1 > 0]).(x)
        def collected(x), do: dyn([ok: true] < (&[ok: &1 > 0]).(x))
      end
      """

      mutators = [Mutare.CaptureFormTest.QuotedCase, Mutare.Test.SubcontractNodeMutator]
      sites = assert_patches(source, mutators, run: [1], collected: [1])
      assert Enum.count(sites, &(&1.mutator == :quoted_case)) == 2
    end

    test "deleting the sole option removes the argument only for keyword shorthand" do
      source = """
      defmodule Fixture do
        def shorthand(x), do: (&foo(k: &1)).(x)
        def bracketed(x), do: (&foo([k: &1])).(x)
        defp foo(), do: :no_args
        defp foo(opts), do: opts
      end
      """

      assert [_, _] =
               assert_patches(source, [Mutare.CaptureFormTest.DropOption],
                 shorthand: [1],
                 bracketed: [1]
               )
    end

    test "an emptied tuple, list and map" do
      source = """
      defmodule Fixture do
        def tuple(xs), do: Enum.map(xs, &{&1, 5})
        def list(x), do: (&[&1, 1]).(x)
        def map(x), do: (&%{id: &1}).(x)
      end
      """

      sites = assert_patches(source, [:tuple, :list, :map], tuple: [[1, 2]], list: [3], map: [4])

      assert ["fn _ -> {} end", "fn _ -> [] end", "fn _ -> %{} end"] =
               for(site <- restated(sites), do: site.mutated_code)
    end

    test "a capture written without parentheses" do
      source = """
      defmodule Fixture do
        def run(x, flag), do: (& &1 / scale(&2 == :double)).(x, flag)
        defp scale(true), do: 2
        defp scale(false), do: 1
      end
      """

      sites = assert_patches(source, [:conditional], run: [8, :double], run: [8, :single])

      assert ["fn arg1, _ -> arg1 / scale(true) end" | _] =
               for(s <- restated(sites), do: s.mutated_code)
    end
  end

  describe "a placeholder dropped among several" do
    test "a wrapped integer names a placeholder, whether dropped or still in use" do
      source = """
      defmodule Fixture do
        def both(a, b), do: (&(&1 > &(2))).(a, b)
        def kept(a, b), do: (&{&1 > 0, & 2}).(a, b)
        def guard(xs, b), do: (&Enum.map(&1, fn x when x > &(2) -> x; x -> -x end)).(xs, b)
        def pattern(xs, b), do: (&Enum.map(&1, fn &(2) -> :ok end)).(xs, b)
      end
      """

      sites =
        assert_patches(source, [:conditional, :integer],
          both: [3, 1],
          kept: [3, :kept],
          guard: [[1, 3], 2],
          pattern: [[1, 3], 2]
        )

      assert length(restated(sites)) == 6
      refute Enum.any?(sites, &(&1.mutator == :integer and &1.original_code == "2"))
    end

    test "a widened capture consumes the full token of its last placeholder" do
      source = """
      defmodule Fixture do
        def decimal(x, y), do: (& &2 > 0 and &01).(x, y)
        def hex(x, y), do: (& &2 > 0 and &0x1).(x, y)
      end
      """

      sites = assert_patches(source, [:conditional], decimal: [true, 2], hex: [false, 1])
      assert length(restated(sites)) == 6
    end

    test "a widened capture includes a trailing quoted field and any enclosing negation" do
      source = """
      defmodule Fixture do
        def direct(a, b), do: (& &2 > 0 and &1."Active").(a, b)
        def negated(a, b), do: (& &2 > 0 and (!&1."Active")).(a, b)
      end
      """

      row = %{:Active => true}
      sites = assert_patches(source, [:conditional], direct: [row, 1], negated: [row, 1])
      assert Enum.any?(restated(sites), &(&1.mutated_code =~ ~s(arg1."Active")))
    end

    test "a widened capture includes a bare boolean or nil field" do
      for field <- [true, false, nil] do
        source = """
        defmodule Fixture do
          def run(a, b), do: (& &2 > 1 and &1.#{inspect(field)}).(a, b)
        end
        """

        sites = assert_patches(source, [:conditional], run: [%{field => true}, 2])
        assert Enum.any?(restated(sites), &(&1.mutated_code =~ "arg1.#{inspect(field)}"))
      end
    end

    test "an atom replacing an interpolated keyword key keeps keyword syntax" do
      source = ~S"""
      defmodule Fixture do
        def run(a, b), do: (&["key_#{&1}": &2]).(a, b)
      end
      """

      assert [%{mutated_code: "fn _, arg2 -> [mutare: arg2] end"}] =
               assert_patches(source, [:atom], run: [1, 2])
    end

    test "a host embedding the collected function keeps keyword syntax" do
      source = ~S"""
      defmodule Fixture do
        import Mutare.Test.QueryDSL, only: [dyn: 1]
        def run(a, b), do: dyn([m: b] < (&["key_#{&1}": &2]).(a, b))
      end
      """

      sites = assert_patches(source, [Mutare.Test.SubcontractNodeMutator, :atom], run: [1, 2])
      assert Enum.any?(sites, &(&1.mutator == :atom))
    end

    test "the fn keeps the written arity, where the patched capture would lose it" do
      source = """
      defmodule Fixture do
        def arity, do: :erlang.fun_info(&pair(&1, double(&2) > 3), :arity)
        def run(a, b), do: (&pair(&1, double(&2) > 3)).(a, b)
        defp pair(a, b), do: {a, b}
        defp double(a), do: a * 2
      end
      """

      sites =
        assert_patches(source, [:conditional, :relational], arity: [], run: [1, 2], run: [1, 1])

      assert "fn arg1, _ -> pair(arg1, true) end" in for(s <- restated(sites), do: s.mutated_code)
    end

    test "a gap in the numbering, which the capture operator refuses" do
      source = """
      defmodule Fixture do
        def run(a, b), do: (&(&1 > 3 and &2 < 5)).(a, b)
      end
      """

      sites =
        assert_patches(source, [:conditional, :logical], run: [4, 4], run: [1, 4], run: [4, 9])

      assert [
               "fn _, arg2 -> true and arg2 < 5 end",
               "fn _, arg2 -> false and arg2 < 5 end",
               "fn arg1, _ -> arg1 > 3 and true end",
               "fn arg1, _ -> arg1 > 3 and false end",
               "fn _, _ -> true end"
             ] = for(s <- restated(sites), do: s.mutated_code)
    end

    test "a written pipe inside the capture is spelled as the pipe" do
      source = """
      defmodule Fixture do
        def run(a, b), do: (&(&1 |> pair(&2 > 1))).(a, b)
        defp pair(a, b), do: {a, b}
      end
      """

      sites = assert_patches(source, [:conditional], run: [1, 2], run: [1, 0])

      assert "fn arg1, _ -> arg1 |> pair(true) end" in for(
               s <- restated(sites),
               do: s.mutated_code
             )
    end

    test "a whole-call mutant of a piped binding macro keeps the piped pattern" do
      source = """
      defmodule Fixture do
        import Mutare.Test.QueryDSL, only: [unpack: 2]
        def run(xs, pair) do
          (&Enum.map(&1, fn _ ->
            [x, y]
            |> unpack(&2)
            {x, y}
          end)).(xs, pair)
        end
      end
      """

      sites =
        assert_patches(source, [Mutare.Test.UnpackMutator, :pattern_swap], run: [[1], [2, 3]])

      assert [%{mutator: :unpack_call, variant: ["value"], line: 6}] = restated(sites)
    end
  end

  test "a mutant that keeps every placeholder keeps its narrow edit" do
    source = """
    defmodule Fixture do
      def run(a, b), do: (&(&1 + 1 > &2)).(a, b)
    end
    """

    sites = assert_patches(source, [:relational, :arithmetic, :integer], run: [1, 2], run: [2, 1])

    assert [] = restated(sites)
    assert Enum.any?(sites, &(&1.original_code == "&1 + 1 > &2"))
  end

  test "a parameter never takes the name of a variable the body reads" do
    source = """
    defmodule Fixture do
      def run(arg1, x), do: (&(&1 + arg1 > 3 and &2 > 0)).(x, 1)
    end
    """

    sites = assert_patches(source, [:conditional], run: [10, 1], run: [0, 1], run: [0, 9])

    assert "fn capture_arg1, _ -> capture_arg1 + arg1 > 3 and true end" in for(
             s <- restated(sites),
             do: s.mutated_code
           )
  end

  test "a long chain of parameter name collisions stays within the atom length limit" do
    chain = for n <- 0..31, do: String.duplicate("capture_", n) <> "arg1"
    names = Enum.join(["capture_0_arg1" | chain], ", ")

    source = """
    defmodule Fixture do
      def run(#{names}), do: (&{&1, [#{names}], &2 > 0}).(:kept, 1)
    end
    """

    sites = assert_patches(source, [:conditional], run: Enum.to_list(1..33))
    assert length(restated(sites)) == 2
  end

  test "the site stays keyed where the narrow edit stands, under its variant label" do
    source = """
    defmodule Fixture do
      def run(xs) do
        Enum.filter(
          xs,
          &(
            &1 > 3
          )
        )
      end
    end
    """

    sites = assert_patches(source, [:conditional], run: [[1, 4]])

    assert [
             %{line: 6, column: 9, variant: ["true"], range: %{start: %{line: 5, column: 7}}},
             %{line: 6, column: 9, variant: ["false"]}
           ] = restated(sites)

    ignored = String.replace(source, "&1 > 3", "&1 > 3 # mutare:ignore[conditional:true]")

    # An ignored mutant is not emitted, so only its Site is read.
    %{sites: ignored_sites} =
      Mutare.Transform.transform_string_with_sites(ignored, mutators: [:conditional])

    assert [%{ignored: true, variant: ["true"]}, %{ignored: false, variant: ["false"]}] =
             Enum.filter(ignored_sites, &String.starts_with?(&1.mutated_code, "fn"))
  end

  describe "constructs with clauses of their own inside the capture" do
    test "a guard that mentions a placeholder, in a fn, a case and a with" do
      source = """
      defmodule Fixture do
        def in_fn(xs, limit), do: (&Enum.map(&1, fn x when x > &2 -> x; x -> -x end)).(xs, limit)
        def in_case(x, limit), do: (&case(&1, do: (x when x > &2 -> 1; _ -> 0))).(x, limit)
        def in_with(x, limit), do: (&hd([with({:ok, v} when v > &2 <- &1, do: v)])).(x, limit)
      end
      """

      sites =
        assert_patches(source, [:conditional, :relational, :guard_drop],
          in_fn: [[1, 5], 3],
          in_case: [5, 3],
          in_case: [1, 3],
          in_with: [{:ok, 5}, 3],
          in_with: [{:ok, 1}, 3]
        )

      assert [_ | _] = restated(sites)
    end

    test "a condition forced in an if" do
      source = """
      defmodule Fixture do
        def run(x), do: (&if(&1 > 3, do: :big, else: :small)).(x)
      end
      """

      sites = assert_patches(source, [:conditional, :if_condition], run: [1], run: [9])

      assert "fn _ -> if(true, do: :big, else: :small) end" in for(
               s <- restated(sites),
               do: s.mutated_code
             )
    end
  end

  describe "what is restated besides a replaced expression" do
    test "a dropped rescue clause that held a placeholder" do
      source = """
      defmodule Fixture do
        def run(x, fallback) do
          (&try(
             do: String.to_integer(&1),
             rescue: (
               ArgumentError -> &2
               FunctionClauseError -> :not_a_string
             )
           )).(x, fallback)
        end
      end
      """

      sites = assert_patches(source, [:rescue_type], run: ["7", 0], run: ["x", 0], run: [7, 0])

      assert [%{mutator: :rescue_type, original_code: "&try(" <> _, mutated_code: mutated}] =
               restated(sites)

      assert mutated =~ "fn arg1, _ ->"
      refute mutated =~ "ArgumentError"
    end

    test "a fragment a host mutates inside the capture" do
      source = """
      defmodule Fixture do
        import Mutare.Test.HostDSL, only: [filter: 2]
        def run(query, n), do: (&filter(&1, &2 > 1)).(query, n)
      end
      """

      sites =
        assert_patches(source, [Mutare.Test.HostMutator, Mutare.Test.CustomRangeHostMutator],
          run: [[:row], 2],
          run: [[:row], 0]
        )

      assert [
               %{
                 mutator: :custom_range_host,
                 mutated_code: "fn arg1, _ -> filter(arg1, true) end"
               }
             ] =
               restated(sites)
    end

    for literal <- [7, 8] do
      test "a placeholder replacing #{literal} contributes to every live branch's arity" do
        source = """
        defmodule Fixture do
          def run(x, y) do
            f = &(&1 > #{unquote(literal)})
            {:erlang.fun_info(f, :arity), f.(x, y)}
          end
        end
        """

        # The custom mutant changes the baseline's arity too. Compare each active
        # branch to its compiled patch without asking the source baseline to take two arguments.
        mutators = [Mutare.Test.WidensCaptureArity, :conditional, :relational]
        {[module], sites} = Mutare.Test.compile_metamutant(source, mutators)

        for site <- sites do
          {[reference], []} = Mutare.Test.compile_metamutant(patch(source, site), [])
          assert {{:arity, 2}, value} = reference.run(5, 3)

          assert Mutare.Test.with_active_mutant(site.id, fn -> module.run(5, 3) end) ==
                   {{:arity, 2}, value}
        end

        assert Enum.any?(sites, &(&1.mutated_code == "fn _, _ -> true end"))
        assert Enum.any?(sites, &(&1.mutated_code == "fn arg1, arg2 -> arg1 > arg2 end"))
      end
    end

    test "an ignored replacement contributes no placeholders" do
      source = """
      defmodule Fixture do
        def run(x), do: (&(&1 > 7)).(x) # mutare:ignore[widens_arity]
      end
      """

      mutators = [Mutare.Test.WidensCaptureArity, :conditional]
      {[module], [ignored, truth, _]} = Mutare.Test.compile_metamutant(source, mutators)
      assert ignored.ignored
      assert Mutare.Test.with_active_mutant(truth.id, fn -> module.run(1) end)
      assert truth.mutated_code == "fn _ -> true end"
    end
  end

  test "an oversized placeholder never allocates a parameter list during a scan" do
    source = """
    defmodule Fixture do
      import String, only: [upcase: 1]
      def run, do: [&(&4096 > 0), &String.upcase/4096, &upcase/4096]
    end
    """

    opts = [mutators: [:conditional, :call_removal]]

    assert Mutare.Transform.count_string(source, opts) == 2
    assert [_, _] = sites = Mutare.Transform.render_sites(source, opts)
    assert Enum.all?(sites, &(&1.note =~ "BEAM limit"))
    assert restated(sites) == []
    assert {:ok, 255} = Mutare.Transform.Resolve.capture_arity(255)
    assert :error = Mutare.Transform.Resolve.capture_arity(256)
  end

  test "a mutant that cannot be restated is kept, with a note that its diff is no capture" do
    source = """
    defmodule Fixture do
      import Mutare.Test.HostDSL, only: [filter: 2]
      def run(query, n), do: (&filter(&1, &2 > 1)).(query, n)
    end
    """

    %{sites: sites} =
      Mutare.Transform.transform_string_with_sites(source,
        mutators: [Mutare.Test.HostMutator, Mutare.CaptureFormTest.SyntheticHost]
      )

    assert [%{original_code: "&2 > 1", mutated_code: "true", note: note}] =
             Enum.filter(sites, &(&1.mutator == :synthetic_host))

    assert note ==
             "from the host; shown inside a capture whose placeholders it changes, so not " <>
               "valid as written: the mutant ran as a function of 2 arguments"
  end

  test "collection keeps the arity even when the host's synthetic fragment cannot be located" do
    source = """
    defmodule Fixture do
      import Mutare.Test.HostDSL, only: [filter: 2]
      import Mutare.Test.QueryDSL, only: [dyn: 1]
      def run(q, n), do: dyn([] < (&filter(&1, &2 > 1)).(q, n))
      def nested(q, n), do: dyn([] < (&hd([filter(&1, &2 > 1)])).(q, n))
    end
    """

    mutators = [
      Mutare.Test.SubcontractNodeMutator,
      Mutare.Test.HostMutator,
      Mutare.CaptureFormTest.SyntheticHost
    ]

    {[module], sites} = Mutare.Test.compile_metamutant(source, mutators)
    assert [direct, nested] = Enum.filter(sites, &(&1.mutator == :synthetic_host))
    refute module.run([:row], 0)
    assert Mutare.Test.with_active_mutant(direct.id, fn -> module.run([:row], 0) end)
    assert Mutare.Test.with_active_mutant(nested.id, fn -> module.nested([:row], 0) end)
  end
end
