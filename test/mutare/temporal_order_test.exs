defmodule Mutare.TemporalOrderTest do
  @moduledoc """
  `before?/2` and `after?/2` take the pair of mutants `<` and `>` take: the direction flip and
  the boundary neighbour (`not` the opposite predicate). The two are told apart by different
  tests — unequal values for the flip, equal ones for the neighbour — which is what is checked
  here, on the compiled metamutant and against each site's source patch.
  """
  use ExUnit.Case, async: true

  # Two tests transform through `Mutare.Transform` itself, so every process takes this module
  # execution's private selection key first.
  setup {Mutare.Test, :isolate_selector}

  import Mutare.Test.SourcePatch

  @family [:temporal_order]

  @earlier ~D[2024-03-01]
  @later ~D[2024-03-02]

  # Every order two dates can stand in.
  @orders [[@earlier, @later], [@earlier, @earlier], [@later, @earlier]]

  defp calls(function), do: for(order <- @orders, do: {function, order})

  defp truth_table(source, pattern) do
    {[module], sites} = Mutare.Test.compile_metamutant(source, @family)

    for [a, b] <- @orders do
      Mutare.Test.observe_mutant(sites, pattern, fn -> module.f(a, b) end)
    end
  end

  describe "what each mutant decides" do
    @source """
    defmodule Fixture do
      def f(a, b), do: Date.before?(a, b)
    end
    """

    test "the direction flip differs from the original off the tie, and agrees on it" do
      assert truth_table(@source, {"Date.before?(a, b)", "Date.after?(a, b)"}) ==
               [{true, false}, {false, false}, {false, true}]
    end

    test "the boundary neighbour differs from the original on the tie alone" do
      assert truth_table(@source, {"Date.before?(a, b)", "not Date.after?(a, b)"}) ==
               [{true, true}, {false, true}, {false, false}]
    end

    test "under a written negation the neighbour is the neighbour of the whole" do
      source = """
      defmodule Fixture do
        def f(a, b), do: not Date.after?(a, b)
      end
      """

      # `a <= b` → `a < b`: the tie alone again, now from the other side.
      assert truth_table(source, {"Date.after?(a, b)", "not Date.before?(a, b)"}) ==
               [{true, true}, {true, false}, {false, false}]
    end
  end

  describe "the variant labels" do
    test "each site carries its kind" do
      sites = assert_patches(@source, @family, calls(:f))

      assert for(site <- sites, do: {site.mutated_code, site.variant}) == [
               {"Date.after?(a, b)", ["direction"]},
               {"not Date.after?(a, b)", ["boundary"]}
             ]
    end

    test "`[temporal_order:boundary]` suppresses the neighbour and leaves the flip running" do
      source = """
      defmodule Fixture do
        def f(at, now), do: DateTime.before?(at, now) # mutare:ignore[temporal_order:boundary] a tie is unspecified
      end
      """

      %{sites: sites} = Mutare.Transform.transform_string_with_sites(source, mutators: @family)

      assert for(site <- sites, do: {site.variant, site.ignored, site.ignore_reason}) == [
               {["direction"], false, nil},
               {["boundary"], true, "a tie is unspecified"}
             ]
    end
  end

  describe "the source patch of the neighbour" do
    test "a piped predicate is negated whole, its operands in written order" do
      source = """
      defmodule Fixture do
        def f(a, b), do: a |> Date.before?(b)
        def g(a, b), do: a |> Date.add(0) |> Date.after?(b) |> Kernel.!()
      end
      """

      sites = assert_patches(source, @family, calls(:f) ++ calls(:g))

      assert for(site <- sites, do: {site.original_code, site.mutated_code}) == [
               {"Date.before?(b)", "Date.after?(b)"},
               {"a |> Date.before?(b)", "not (a |> Date.after?(b))"},
               {"Date.after?(b)", "Date.before?(b)"},
               {"a |> Date.add(0) |> Date.after?(b)", "not (a |> Date.add(0) |> Date.before?(b))"}
             ]
    end

    test "it reads as one operand wherever the predicate stood" do
      # `member` tests a set that tells the two readings apart: `(not x) in [true, false]` is
      # true and `not (x in [true, false])` is false.
      source = """
      defmodule Fixture do
        import Date, only: [after?: 2]
        alias Date, as: D

        def negated(a, b), do: not Date.before?(a, b)
        def banged(a, b), do: !Date.before?(a, b)
        def conjunct(a, b), do: Date.before?(a, b) and a != nil
        def member(a, b), do: Date.before?(a, b) in [true, false]
        def compared(a, b), do: Date.before?(a, b) == Date.after?(b, a)
        def condition(a, b), do: if(Date.after?(a, b), do: :late, else: :due)
        def captured(a, b), do: Enum.filter([a], &Date.before?(&1, b))
        def imported(a, b), do: after?(a, b)
        def aliased(a, b), do: D.before?(a, b)
      end
      """

      functions =
        ~w(negated banged conjunct member compared condition captured imported aliased)a

      sites = assert_patches(source, @family, Enum.flat_map(functions, &calls/1))

      boundary = for %{variant: ["boundary"]} = site <- sites, do: site.mutated_code

      # Parenthesized only where its position would otherwise reread it.
      assert "(not Date.after?(a, b))" in boundary
      assert Enum.count(boundary, &String.starts_with?(&1, "(")) == 1
      assert length(boundary) == 10
    end

    test "the other calendar types take the same pair" do
      source = """
      defmodule Fixture do
        def time(a, b), do: Time.before?(a, b)
        def datetime(a, b), do: DateTime.after?(a, b)
        def naive(a, b), do: NaiveDateTime.before?(a, b)
      end
      """

      values = fn earlier, later -> [[earlier, later], [earlier, earlier], [later, earlier]] end

      calls =
        for {function, orders} <- [
              time: values.(~T[09:00:00], ~T[09:00:01]),
              datetime: values.(~U[2024-03-01 09:00:00Z], ~U[2024-03-01 09:00:01Z]),
              naive: values.(~N[2024-03-01 09:00:00], ~N[2024-03-01 09:00:01])
            ],
            order <- orders,
            do: {function, order}

      sites = assert_patches(source, @family, calls)

      assert for(site <- sites, do: site.mutated_code) == [
               "Time.after?(a, b)",
               "not Time.after?(a, b)",
               "DateTime.before?(a, b)",
               "not DateTime.before?(a, b)",
               "NaiveDateTime.after?(a, b)",
               "not NaiveDateTime.after?(a, b)"
             ]
    end
  end

  test "a capture takes the direction flip only: the neighbour is not a call to capture" do
    source = """
    defmodule Fixture do
      def f(dates), do: Enum.sort(dates, &Date.before?/2)
    end
    """

    sites = assert_patches(source, @family, f: [[@later, @earlier]], f: [[@earlier, @later]])

    assert for(site <- sites, do: {site.original_code, site.mutated_code, site.variant}) == [
             {"&Date.before?/2", "&Date.after?/2", ["direction"]}
           ]
  end

  # `async: true` rules out capturing stderr around the transform, so the warning is looked
  # for where it would be raised: the position probe parses `not … in …`, deprecated spelling
  # the parser warns about unless asked not to.
  test "the position probe relays none of the parser's warnings about a string it only asks about" do
    source = """
    defmodule Fixture do
      def f(a, b), do: Date.before?(a, b) in [true]
    end
    """

    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        Mutare.Transform.transform_string_with_sites(source, mutators: @family)
      end)

    assert diagnostics == []
    assert "(not Date.after?(a, b))" in for(site <- result.sites, do: site.mutated_code)
  end
end
