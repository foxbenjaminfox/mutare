defmodule Mutare.Mutators.CompareBoundary do
  @moduledoc """
  Moves the boundary of an ordering test written against a `compare/2` result — an equality test against `:lt` or `:gt` takes the complementary operator and the opposite atom together:

      Date.compare(a, b) == :lt  →  Date.compare(a, b) != :gt
      Date.compare(a, b) == :gt  →  Date.compare(a, b) != :lt
      Date.compare(a, b) != :gt  →  Date.compare(a, b) == :lt
      Date.compare(a, b) != :lt  →  Date.compare(a, b) == :gt

  A comparison returns `:lt`, `:eq`, or `:gt`, so `compare(a, b) == :lt` is `a < b` and its replacement is `a <= b`. The two differ only when the result is `:eq`, so the mutant survives exactly where no test compares equal values — the inclusive-or-exclusive question a deadline, a version floor, or a price limit has to answer. It is the mutant `Mutare.Mutators.Relational` makes of `<` as `<=`, and `Mutare.Mutators.TemporalOrder` of `Date.before?/2`, for the same test in its third spelling.

  Two other families mutate the same expression, and neither reaches the tie. `Mutare.Mutators.ConventionAtom` changes the direction (`== :lt` → `== :gt`), which agrees with the original on `:eq`. `Mutare.Mutators.Relational` changes the polarity (`== :lt` → `!= :lt`), which differs from the original on every result. This family changes both at once.

  It applies to `==`, `!=`, `===`, and `!==`, with the atom on either side, whatever the other operand is: a call to any module's `compare/2` (`Date`, `DateTime`, `Version`, `Decimal`, your own) or a variable holding its result. Like `Mutare.Mutators.ConventionAtom`, it reads `:lt` and `:gt` as the comparison convention and does not ask where the value came from. The operators are guard-safe and are also mutated in guards.

  Not mutated:

    * a test against `:eq`, which has no ordering boundary
    * membership in a list (`compare(a, b) in [:lt, :eq]`) — replacing `:eq` there, as `Mutare.Mutators.AtomLiteral` does, is already the boundary mutant
    * a pattern (`case Date.compare(a, b) do :lt -> …`, `match?(:lt, …)`), which has no complement to take

  Where a neighbouring test already decides the tie, the mutant runs the same program as the original and cannot be killed: in `c == :lt or c == :eq`, the first test becomes `c != :gt` and the whole is unchanged. `# mutare:ignore[compare_boundary]` suppresses it.

  This family is enabled by default.
  """
  @behaviour Mutare.Mutator

  alias Mutare.AST
  alias Mutare.Mutators.Helpers

  # Each equality operator's polarity complement.
  @complements %{:== => :!=, :!= => :==, :=== => :!==, :!== => :===}

  # The comparison convention's two ordered results. `:eq` is the boundary being moved.
  @opposites %{lt: :gt, gt: :lt}

  @impl Mutare.Mutator
  def name, do: :compare_boundary

  @impl Mutare.Mutator
  def mutate(node), do: Helpers.kernel_mutations(node, &mutations/1)

  defp mutations({op, meta, [left, right]}) when is_map_key(@complements, op) do
    complement = Map.fetch!(@complements, op)

    # A test of two such atoms against each other is a constant with no boundary to move.
    case {opposite(left), opposite(right)} do
      {nil, nil} -> :skip
      {nil, atom} -> [{complement, meta, [left, atom]}]
      {atom, nil} -> [{complement, meta, [atom, right]}]
      {_left, _right} -> :skip
    end
  end

  defp mutations(_node), do: :skip

  # The opposite of a written `:lt`/`:gt` — block-wrapped, as a value the analyzer offers is.
  defp opposite({:__block__, _meta, [atom]}) when is_map_key(@opposites, atom),
    do: AST.literal(Map.fetch!(@opposites, atom))

  defp opposite(_node), do: nil
end
