defmodule Mutare.Mutators.TemporalOrder do
  @moduledoc """
  Mutates the temporal ordering predicates `before?/2` and `after?/2` of `Date`, `Time`, `DateTime`, and `NaiveDateTime` — each to its direction flip and to its boundary neighbour:

      Date.before?(a, b)  →  Date.after?(a, b),   not Date.after?(a, b)
      Date.after?(a, b)   →  Date.before?(a, b),  not Date.before?(a, b)

  These calls are `<` and `>` for calendar/time structs, and they take the pair of mutants `Mutare.Mutators.Relational` gives those operators. The direction flip (`<` → `>`) tests whether a suite covers the ordering direction. The boundary neighbour (`<` → `<=`, written as the negated opposite predicate) differs from the original only when the two values are equal, so it survives exactly where no test compares equal values — the inclusive-or-exclusive question a deadline, an expiry, or a range end has to answer. Neither mutant stands in for the other: a test of unequal values kills the flip and cannot kill the neighbour, and a test of equal values does the reverse.

  The boundary neighbour keeps both operands in their written order, so they are evaluated as written. Under a written negation it composes to the neighbour of the whole: in `not Date.after?(a, b)` (`a <= b`) it yields `not not Date.before?(a, b)`, which is `a < b`.

  Not mutated: in a capture (`&Date.before?/2`) the boundary neighbour is dropped — it is not a call, so there is no capture of it. The direction flip stays.

  Direct, aliased, and imported calls are supported. An alias that resolves to another module does not match. This family is enabled by default.

  Filterable variants — qualify a `# mutare:ignore` filter with `:label` to suppress just one kind (`c:Mutare.Mutator.variants/0`): `direction`, `boundary`. Two timestamps of microsecond precision are rarely equal, so where a comparison against the current time leaves the tie unspecified, `# mutare:ignore[temporal_order:boundary]` says so.
  """
  @behaviour Mutare.Mutator

  alias Mutare.Mutator.Mutation
  alias Mutare.Transform.Calls

  @modules [[:Date], [:Time], [:DateTime], [:NaiveDateTime]]

  @opposites for module <- @modules,
                 {from, to} <- [before?: :after?, after?: :before?],
                 into: %{},
                 do: {{module, from}, to}

  @impl Mutare.Mutator
  def name, do: :temporal_order

  @impl Mutare.Mutator
  def mutate(node) do
    case Calls.resolved_call(node) do
      {module, fun, args, rebuild} when is_map_key(@opposites, {module, fun}) ->
        opposite = rebuild.(Map.fetch!(@opposites, {module, fun}), args)

        # `a < b` is `not (a > b)` exactly where the two are unequal, so negating the opposite
        # predicate moves only the tie. A fresh-meta `not`, as `Mutare.Mutators.Relational`
        # builds `not in`: both predicates return booleans, which is all `not` accepts.
        [
          Mutation.tagged(opposite, "direction"),
          Mutation.tagged({:not, [], [opposite]}, "boundary")
        ]

      _other ->
        :skip
    end
  end

  @impl Mutare.Mutator
  def variants, do: ~w(direction boundary)
end
