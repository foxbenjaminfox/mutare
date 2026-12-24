defmodule Mutare.CompareBoundaryTest do
  @moduledoc """
  An equality test against `:lt` or `:gt` is an ordering test over a `compare/2` result, and
  takes its boundary neighbour: the complementary operator and the opposite atom together
  (`c == :lt` → `c != :gt`). It differs from the original on `:eq` alone, which neither
  ConventionAtom's direction change nor Relational's polarity flip does.
  """
  use ExUnit.Case, async: true

  # Some tests transform through `Mutare.Transform` itself, so every process takes this
  # module execution's private selection key first.
  setup {Mutare.Test, :isolate_selector}

  import Mutare.Test.Metamutant
  import Mutare.Test.SourcePatch

  alias Mutare.Mutators.CompareBoundary

  @family [:compare_boundary]

  @earlier ~D[2024-03-01]
  @later ~D[2024-03-02]

  # Every order two dates can stand in: `:lt`, `:eq`, `:gt`.
  @orders [[@earlier, @later], [@earlier, @earlier], [@later, @earlier]]

  defp calls(function), do: for(order <- @orders, do: {function, order})

  # compare_boundary sites for a one-line function body `def f(a, b), do: <expr>`.
  defp boundary_sites(expr),
    do:
      family_sites(
        "defmodule T do\n  def f(a, b), do: #{expr}\nend\n",
        @family,
        :compare_boundary
      )

  defp mutated_codes(expr), do: expr |> boundary_sites() |> Enum.map(& &1.mutated_code)

  describe "the complementary operator over the opposite atom" do
    test "each equality operator against `:lt` and `:gt`" do
      assert mutated_codes("Date.compare(a, b) == :lt") == ["Date.compare(a, b) != :gt"]
      assert mutated_codes("Date.compare(a, b) == :gt") == ["Date.compare(a, b) != :lt"]
      assert mutated_codes("Date.compare(a, b) != :gt") == ["Date.compare(a, b) == :lt"]
      assert mutated_codes("Date.compare(a, b) != :lt") == ["Date.compare(a, b) == :gt"]
      assert mutated_codes("Date.compare(a, b) === :lt") == ["Date.compare(a, b) !== :gt"]
      assert mutated_codes("Date.compare(a, b) !== :gt") == ["Date.compare(a, b) === :lt"]
    end

    test "the atom on either side" do
      assert mutated_codes(":lt == Date.compare(a, b)") == [":gt != Date.compare(a, b)"]
      assert mutated_codes(":gt != Date.compare(a, b)") == [":lt == Date.compare(a, b)"]
    end

    test "whatever the other operand is: any module's compare, a variable, a piped call" do
      assert mutated_codes("Version.compare(a, b) == :gt") == ["Version.compare(a, b) != :lt"]
      assert mutated_codes("Decimal.compare(a, b) == :lt") == ["Decimal.compare(a, b) != :gt"]
      assert mutated_codes("a == :lt") == ["a != :gt"]

      assert mutated_codes("a |> Date.compare(b) == :lt") ==
               ["a |> Date.compare(b) != :gt"]
    end

    test "the callback returns the one mutant, and skips everything else" do
      parse = &Sourceror.parse_string!/1

      assert [mutant] = CompareBoundary.mutate(parse.("c == :lt"))
      assert Sourceror.to_string(mutant) == "c != :gt"

      for other <- ["c == :eq", "c == :ok", "c < :lt", "c in [:lt]", ":lt", "f(c, :lt)"] do
        assert CompareBoundary.mutate(parse.(other)) == :skip, other
      end
    end
  end

  describe "what the mutant decides" do
    # Baseline and mutant over the three results a comparison has.
    defp truth_table(expr, pattern) do
      source = "defmodule Fixture do\n  def f(a, b), do: #{expr}\nend\n"
      {[module], sites} = Mutare.Test.compile_metamutant(source, @family)

      for [a, b] <- @orders do
        Mutare.Test.observe_mutant(sites, pattern, fn -> module.f(a, b) end)
      end
    end

    test "`== :lt` (`a < b`) differs from its neighbour (`a <= b`) on `:eq` alone" do
      assert truth_table(
               "Date.compare(a, b) == :lt",
               {"Date.compare(a, b) == :lt", "Date.compare(a, b) != :gt"}
             ) == [{true, true}, {false, true}, {false, false}]
    end

    test "`!= :lt` (`a >= b`) differs from its neighbour (`a > b`) on `:eq` alone" do
      assert truth_table(
               "Date.compare(a, b) != :lt",
               {"Date.compare(a, b) != :lt", "Date.compare(a, b) == :gt"}
             ) == [{false, false}, {true, false}, {true, true}]
    end

    test "under a written negation it is the neighbour of the whole" do
      # `not (a < b)` is `a >= b`; with the mutant, `not (a <= b)` is `a > b`.
      assert truth_table(
               "not (Date.compare(a, b) == :lt)",
               {"Date.compare(a, b) == :lt", "Date.compare(a, b) != :gt"}
             ) == [{false, false}, {true, false}, {true, true}]
    end
  end

  describe "beside the families that share the expression" do
    @all [:compare_boundary, :relational, :convention, :logical, :conditional]

    defp triples(source) do
      %{sites: sites} = Mutare.Transform.transform_string_with_sites(source, mutators: @all)
      for site <- sites, do: {site.mutator, site.original_code, site.mutated_code}
    end

    test "direction, polarity and boundary are three mutants of one test" do
      source = """
      defmodule T do
        def f(a, b), do: Date.compare(a, b) == :lt
      end
      """

      triples = triples(source)

      assert {:convention, ":lt", ":gt"} in triples
      assert {:relational, "Date.compare(a, b) == :lt", "Date.compare(a, b) != :lt"} in triples

      assert {:compare_boundary, "Date.compare(a, b) == :lt", "Date.compare(a, b) != :gt"} in triples
    end

    # Relational's flip under a `not` is Logical's strip and is withheld. The boundary is a
    # complement operator too, but over another operand: under the `not` it is `c == :gt`,
    # which nothing else produces, so it stays — in a body and in a guard.
    test "under a negation the polarity flip is withheld and the boundary kept" do
      for source <- [
            "defmodule T do\n  def f(c), do: not (c == :lt)\nend\n",
            "defmodule T do\n  def f(c), do: !(c == :lt)\nend\n",
            "defmodule T do\n  def f(c) when not (c == :lt), do: 1\n  def f(_), do: 2\nend\n"
          ] do
        triples = triples(source)

        assert {:compare_boundary, "c == :lt", "c != :gt"} in triples, source
        refute Enum.any?(triples, &match?({:relational, _, _}, &1)), source
        refute Enum.any?(triples, &match?({:conditional, "c == :lt", _}, &1)), source
      end
    end
  end

  describe "the source patch" do
    test "it runs as the metamutant does, in a body, a guard, and under a negation" do
      source = """
      defmodule Fixture do
        def body(a, b), do: Date.compare(a, b) == :lt
        def reversed(a, b), do: :gt != Date.compare(a, b)
        def strict(a, b), do: Date.compare(a, b) === :gt
        def negated(a, b), do: not (Date.compare(a, b) == :lt)
        def banged(a, b), do: !(Date.compare(a, b) != :gt)
        def conjunct(a, b), do: Date.compare(a, b) != :lt and a != nil
        def condition(a, b), do: if(Date.compare(a, b) == :gt, do: :late, else: :due)

        def bound(a, b) do
          result = Date.compare(a, b)
          result == :lt
        end

        def guarded(a, b), do: guard(Date.compare(a, b))
        defp guard(result) when result == :lt, do: :before
        defp guard(result) when not (result != :gt), do: :after
        defp guard(_result), do: :same
      end
      """

      functions = ~w(body reversed strict negated banged conjunct condition bound guarded)a

      sites = assert_patches(source, @family, Enum.flat_map(functions, &calls/1))

      assert length(sites) == 10
    end

    test "a comparison other than a calendar's" do
      source = """
      defmodule Fixture do
        def supported?(version), do: Version.compare(version, "1.4.0") != :lt
      end
      """

      sites =
        assert_patches(source, @family,
          supported?: ["1.3.9"],
          supported?: ["1.4.0"],
          supported?: ["1.4.1"]
        )

      assert for(site <- sites, do: site.mutated_code) == [
               ~s|Version.compare(version, "1.4.0") == :gt|
             ]
    end
  end

  describe "not mutated" do
    test "a test against `:eq`, or against any other atom" do
      assert boundary_sites("Date.compare(a, b) == :eq") == []
      assert boundary_sites("Date.compare(a, b) != :eq") == []
      assert boundary_sites("a == :ok") == []
    end

    test "an ordering or membership test" do
      assert boundary_sites("a < :lt") == []
      assert boundary_sites("Date.compare(a, b) in [:lt, :eq]") == []
    end

    test "two of the atoms tested against each other" do
      assert boundary_sites(":lt == :gt") == []
    end

    test "a pattern" do
      source = """
      defmodule T do
        def f(a, b) do
          case Date.compare(a, b) do
            :lt -> :before
            _ -> match?(:gt, Date.compare(b, a))
          end
        end
      end
      """

      assert family_sites(source, @family, :compare_boundary) == []
    end

    test "an `==` that is not Kernel's" do
      source = """
      defmodule T do
        import Kernel, except: [==: 2]

        def left == right, do: {left, right}
        def f(c), do: c == :lt
      end
      """

      assert family_sites(source, @family, :compare_boundary) == []
    end
  end

  # In a membership list the boundary is already there: replacing `:eq` removes the tie.
  test "membership's boundary is AtomLiteral's replacement of `:eq`" do
    source = """
    defmodule Fixture do
      def f(a, b), do: Date.compare(a, b) in [:lt, :eq]
    end
    """

    {[module], sites} = Mutare.Test.compile_metamutant(source, [:atom])

    assert for(
             [a, b] <- @orders,
             do: Mutare.Test.observe_mutant(sites, {":eq", ":mutare"}, fn -> module.f(a, b) end)
           ) == [{true, true}, {true, false}, {false, false}]
  end

  test "`# mutare:ignore[compare_boundary]` suppresses it and leaves the other families running" do
    source = """
    defmodule T do
      def f(at, now), do: DateTime.compare(at, now) == :lt # mutare:ignore[compare_boundary] a tie is unspecified
    end
    """

    %{sites: sites} =
      Mutare.Transform.transform_string_with_sites(source,
        mutators: [:compare_boundary, :relational, :convention]
      )

    assert Map.new(sites, &{&1.mutator, {&1.ignored, &1.ignore_reason}}) == %{
             compare_boundary: {true, "a tie is unspecified"},
             relational: {false, nil},
             convention: {false, nil}
           }
  end
end
