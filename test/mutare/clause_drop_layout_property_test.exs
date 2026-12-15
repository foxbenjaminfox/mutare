# A dropped clause's source patch removes that clause and nothing else, however the clause is
# written among its neighbours. Every layout is checked, one test each, spread over shard
# modules so that they run side by side.
defmodule Mutare.ClauseDropLayoutProperty do
  @moduledoc false
  import ExUnit.Assertions

  alias Mutare.Test.ClauseLayoutGenerators, as: Gen
  alias Mutare.Test.SourcePatch

  @shards 4

  @doc "How many modules the layouts are spread over."
  def shards, do: @shards

  @doc "The layouts shard `shard` runs."
  def layouts(shard) do
    for {recipe, i} <- Enum.with_index(Gen.all()), rem(i, @shards) == shard, do: recipe
  end

  def check(recipe) do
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
    rescue
      exception ->
        IO.puts("Clause layout: #{inspect(fixture.source)}")
        reraise exception, __STACKTRACE__
    end
  end
end

for shard <- 0..(Mutare.ClauseDropLayoutProperty.shards() - 1) do
  defmodule Module.concat(Mutare.ClauseDropLayoutPropertyTest, :"Shard#{shard}") do
    use ExUnit.Case, async: true

    import Mutare.ClauseDropLayoutProperty, only: [check: 1]

    @moduletag :property
    @moduletag timeout: 600_000

    for recipe <- Mutare.ClauseDropLayoutProperty.layouts(shard) do
      test "a dropped clause is patched out alone: #{inspect(recipe)}" do
        check(unquote(Macro.escape(recipe)))
      end
    end
  end
end
