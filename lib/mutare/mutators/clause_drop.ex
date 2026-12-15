defmodule Mutare.Mutators.ClauseDrop do
  @moduledoc """
  Removes one clause of a multi-clause function, so inputs it handled fall through to a later clause (or raise `FunctionClauseError`):

      def f(0), do: :zero      →      def f(n), do: n + 1
      def f(n), do: n + 1

  This tests whether the suite depends on a clause's behaviour or would accept the behaviour of a later matching clause.

  A `def` or `defp` group needs at least two clauses with bodies so that one implementation remains after a drop.

  A bodiless header and any clause declaring default arguments stay in place. Deleting the defaults would also remove the shorter arities. Put defaults on a separate header to allow each implementation to be dropped in turn.

  `rescue` clause removal is a separate concern and belongs to the `rescue_type` family.

  This family is enabled by default and uses the `clause_drop` ignore name.
  """

  # A **transform-managed** family (`Mutare.Mutators.transform_managed/0`): its mutation logic
  # lives in `Mutare.Transform` (`FunctionPlan.build_drops/2`), not in a `Mutare.Mutator`
  # producing callback — a dropped clause is a *whole-clause* structural edit delivered by
  # lifting, decided over a clause group rather than at any single node, so there is no
  # `node -> [mutation]` shape to implement. Like `GuardDrop` and `RescueType`, this module
  # deliberately does **not** implement `Mutare.Mutator` (`implemented_by?/1` is false for it);
  # it is just the family's name + enablement token: registered in `Mutare.Mutators`,
  # discovered by module identity (`Spec.find/2`), and named for reports and
  # `# mutare:ignore[clause_drop]`.
  def name, do: :clause_drop
end
