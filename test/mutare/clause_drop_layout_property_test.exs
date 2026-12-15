# A dropped clause's source patch removes that clause and nothing else, however the clause is
# written among its neighbours. The random property, the pairwise recipes and their coverage
# check share `check/1`; the pairwise recipes are spread over shard modules, so they run side
# by side with the property and with each other.
defmodule Mutare.ClauseDropLayoutProperty do
  @moduledoc false
  import ExUnit.Assertions

  alias Mutare.Test.ClauseLayoutGenerators, as: Gen
  alias Mutare.Test.SourcePatch

  @shards 4

  @doc "How many modules the pairwise recipes are spread over."
  def shards, do: @shards

  @doc "The pairwise recipes shard `shard` runs."
  def pairwise(shard) do
    for {recipe, i} <- Enum.with_index(Gen.pairwise()), rem(i, @shards) == shard, do: recipe
  end

  def check(recipe), do: Gen.known_limit?(recipe) or check_patches(recipe)

  defp check_patches(recipe) do
    fixture = Gen.fixture(recipe)

    try do
      sites = SourcePatch.assert_patches(fixture.source, fixture.mutators, fixture.calls)

      # Both clauses of `f/1` and nothing else, each keyed at its own `def`, inside any
      # parentheses written around it.
      assert [first, second] = sites
      assert {first.line, first.column} < {second.line, second.column}

      for site <- sites do
        line = fixture.source |> String.split("\n") |> Enum.at(site.line - 1)
        assert String.starts_with?(String.slice(line, (site.column - 1)..-1//1), "def")
      end

      true
    rescue
      exception ->
        IO.puts("Clause layout recipe: #{inspect(recipe)}\n#{inspect(fixture.source)}")
        reraise exception, __STACKTRACE__
    end
  end
end

defmodule Mutare.ClauseDropLayoutPropertyTest do
  use ExUnit.Case, async: true
  use PropCheck

  import Mutare.ClauseDropLayoutProperty, only: [check: 1]

  alias Mutare.Test.ClauseLayoutGenerators, as: Gen

  @moduletag :property
  @moduletag timeout: 600_000

  property "a dropped clause is patched out alone, however it is laid out", numtests: 150 do
    forall recipe <- Gen.recipe() do
      check(recipe)
    end
  end

  test "the pairwise recipes leave no pair of values untested" do
    covered = Gen.pairwise() |> Enum.flat_map(&Gen.pairs/1) |> MapSet.new()
    dimensions = Gen.dimensions()

    expected =
      for {{left, left_values}, i} <- Enum.with_index(dimensions),
          {right, right_values} <- Enum.drop(dimensions, i + 1),
          left_value <- left_values,
          right_value <- right_values,
          into: MapSet.new(),
          do: {{left, left_value}, {right, right_value}}

    assert MapSet.difference(expected, covered) == MapSet.new()
    # A covering array earns its keep only while it stays far below the full product.
    product = dimensions |> Enum.map(fn {_name, values} -> length(values) end) |> Enum.product()
    assert length(Gen.pairwise()) * 10 < product
  end
end

# Every pair of values from two different dimensions: which combinations ran is asserted
# above, not sampled. The random property composes three and more at a time.
for shard <- 0..(Mutare.ClauseDropLayoutProperty.shards() - 1) do
  defmodule Module.concat(Mutare.ClauseDropLayoutPropertyTest, :"Pairwise#{shard}") do
    use ExUnit.Case, async: true

    import Mutare.ClauseDropLayoutProperty, only: [check: 1]

    @moduletag :property
    @moduletag timeout: 600_000

    for recipe <- Mutare.ClauseDropLayoutProperty.pairwise(shard) do
      test "pairwise: #{inspect(recipe)}" do
        check(unquote(Macro.escape(recipe)))
      end
    end
  end
end
