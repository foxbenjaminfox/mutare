defmodule Mutare.Test.Pairwise do
  @moduledoc """
  Recipes over a keyword of dimensions that together contain every pair of values from two
  different dimensions: the shared cover behind the generated fixture vocabularies, each of
  which keeps its full cross-product for a random property and runs this cover as examples.
  """

  @type dimensions :: [{atom(), [term()]}]

  @doc """
  The cover, as maps from dimension to value merged over `base`. Deterministic: the greedy
  choice keeps the first of equals, and the candidates are in the dimensions' order.
  """
  @spec recipes(dimensions(), map()) :: [map()]
  def recipes(dimensions, base \\ %{}) do
    candidates =
      Enum.reduce(dimensions, [base], fn {dimension, values}, recipes ->
        for recipe <- recipes, value <- values, do: Map.put(recipe, dimension, value)
      end)

    uncovered = MapSet.new(Enum.flat_map(candidates, &pairs(&1, dimensions)))
    cover(candidates, dimensions, uncovered, [])
  end

  @doc "The cross-dimension value pairs one recipe contains."
  @spec pairs(map(), dimensions()) :: [{{atom(), term()}, {atom(), term()}}]
  def pairs(recipe, dimensions) do
    entries =
      for {dimension, _values} <- dimensions, do: {dimension, Map.fetch!(recipe, dimension)}

    for {left, i} <- Enum.with_index(entries),
        right <- Enum.drop(entries, i + 1),
        do: {left, right}
  end

  # Greedy: take the recipe covering the most still-uncovered pairs.
  defp cover(candidates, dimensions, uncovered, chosen) do
    if MapSet.size(uncovered) == 0 do
      Enum.reverse(chosen)
    else
      best =
        Enum.max_by(candidates, fn recipe ->
          Enum.count(pairs(recipe, dimensions), &(&1 in uncovered))
        end)

      covered = MapSet.new(pairs(best, dimensions))
      cover(candidates, dimensions, MapSet.difference(uncovered, covered), [best | chosen])
    end
  end
end
