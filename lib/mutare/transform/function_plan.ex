defmodule Mutare.Transform.FunctionPlan do
  @moduledoc false

  # The plan for one *lifted* clause group: a function whose guard, head-pattern
  # literal, and/or clause-structure mutations are delivered behind a dispatcher. A
  # `case` can't live in a guard or a pattern, and guards drive dispatch *across*
  # clauses, so none of these can be mutated in place — gating clauses by the active
  # id is the only way.
  #
  # This is the discovery half of lifting — pure, id-free. `Mutare.Transform` owns
  # the emission half (assigning ids, building the dispatcher and the gated
  # clauses) because that shares the `Ctx` id-threading discipline with the in-place
  # path. What lives here is the *vocabulary*: which mutants a group admits, and —
  # per candidate — *which one clause* it mutates and *how* (`variant/2`).
  #
  # ## The shared tagged clause group
  #
  # Each guard / pattern candidate is "this one clause with this one node swapped."
  # An earlier design stored that materialized clause group on each candidate — N
  # near-identical copies for N mutants. Instead the plan holds the group *once*,
  # with every mutatable guard operator *and* head-pattern literal tagged by a
  # unique `meta[:mutare_tag]` (`tagged_clauses`); each `Candidate.LiftedGuard` /
  # `Candidate.Lifted` carries only its `tag`, its `clause_index`, and the replacement
  # node. `variant/2` reconstructs *just the one tagged clause* — or, for a guard, just
  # its guards — on demand by replacing the tagged node. Tags are stripped before rendering, so a
  # leftover tag on a sibling node is harmless. Guards and pattern literals share one
  # tag counter (`build_lifted/2`) so their tags are unique group-wide.
  #
  # ## Why node-level head swaps must be literals
  #
  # A scalar node in a head is a pattern literal, so its replacement must also be a
  # literal (a swapped operator or a selector `case` is not legal there).
  # `Tag.pattern_literal_targets/3` therefore offers
  # a node to the mutators only when it is a scalar literal and keeps only the
  # mutations whose replacement is *also* a literal — which selects exactly the
  # literal families (and any future literal mutator) and guarantees the mutant
  # clause compiles. Bitstring type specifiers and keyword-label keys are skipped
  # (a `unit(0)` would not compile; a label is not a value). Arrow-style map keys
  # are value positions: scalar-key mutations are filtered against sibling keys
  # to avoid duplicate-key compile errors (`Mutare.Transform.Tag`).

  alias Mutare.Mutator
  alias Mutare.Mutator.Spec
  alias Mutare.Transform.{Candidate, ClauseAST, NodeRange, PatternStructure, Tag}
  alias Mutare.Transform.Candidate.Report

  # A plain-identifier function name (the only kind that can be spelled as a lifted base name
  # `__mutare_<name>_…`). Compiled once at module load, not per `liftable?/1` call.
  @liftable_name_regex ~r/\A[a-z_][a-zA-Z0-9_]*[?!]?\z/

  @type signature :: {:def | :defp, atom(), non_neg_integer()}

  @type t :: %__MODULE__{
          signature: signature(),
          clauses: [Macro.t()],
          tagged_clauses: [Macro.t()],
          lifted: [Candidate.LiftedGuard.t() | Candidate.Lifted.t()],
          pattern_structures: [Candidate.PatternStructure.t()],
          guard_drops: [Candidate.GuardDrop.t()],
          drops: [Candidate.Drop.t()]
        }

  defstruct [
    :signature,
    :clauses,
    :tagged_clauses,
    :lifted,
    :pattern_structures,
    :guard_drops,
    :drops
  ]

  @doc """
  Plan a consecutive same-signature clause group.

  Returns `{:lift, plan}` when the group both *admits* a lifted mutant (a guard
  swap, a head-pattern literal swap, or a droppable clause) and *can host* a
  dispatcher (`liftable?/1`), else `:in_place` — its clauses stay where they are
  and only their bodies mutate.
  """
  @spec plan(signature(), [Macro.t()], [Mutator.Spec.t()]) :: {:lift, t()} | :in_place
  def plan({_vis, name, _arity} = signature, clauses, mutators) do
    {tagged_clauses, lifted, inert_guards} = build_lifted(clauses, mutators)
    pattern_structures = build_pattern_structures(clauses, mutators)
    guard_drops = build_guard_drops(clauses, inert_guards, mutators)
    drops = build_drops(clauses, mutators)

    if (lifted != [] or pattern_structures != [] or guard_drops != [] or drops != []) and
         liftable?(name) do
      plan = %__MODULE__{
        signature: signature,
        clauses: clauses,
        tagged_clauses: tagged_clauses,
        lifted: lifted,
        pattern_structures: pattern_structures,
        guard_drops: guard_drops,
        drops: drops
      }

      {:lift, plan}
    else
      :in_place
    end
  end

  @doc """
  The lifted candidates of this group: guard swaps, then head-pattern literal
  swaps, then head-pattern structure rewrites (variable swaps / wildcards), then
  guard removals, then clause drops.

  Emission walks these in order to assign ids, so the order fixes id assignment
  within a lifted function. Eligible guard variants share a gated `defp` clause;
  head-pattern variants get separate clauses, and drops only exclude the original.
  """
  @spec candidates(t()) :: [Candidate.t()]
  def candidates(%__MODULE__{
        lifted: lifted,
        pattern_structures: pattern_structures,
        guard_drops: guard_drops,
        drops: drops
      }),
      do: lifted ++ pattern_structures ++ guard_drops ++ drops

  @typedoc """
  What one lifted candidate does to its source clause (`clause_index` first):

    * `{:guard, index, guards}` — the clause with its guard list replaced by `guards` (`[]`:
      the `when` removed) and **nothing else changed**. Only the two guard-resident candidates
      yield it, so a consumer may rely on the head patterns and the body being the source
      clause's own — which is what lets emission deliver several of them as alternatives of
      one clause.
    * `{:clause, index, clause}` — a whole mutated clause, its head patterns changed.
    * `{:drop, index}` — no clause; the original is gated off while this mutant is active.
  """
  @type variant ::
          {:guard, non_neg_integer(), [Macro.t()]}
          | {:clause, non_neg_integer(), Macro.t()}
          | {:drop, non_neg_integer()}

  @doc """
  What a candidate does to the *single* clause it mutates (`t:variant/0`).

  Each lifted candidate touches exactly one source clause, so emission needs only that
  clause's change, not a copy of the group. A mutated clause carries a **raw body** (no
  in-place selectors); `Mutare.Transform.LiftedEmit` assembles it into the shared lifted
  function as a gated mutant clause, while the *unchanged* clauses are emitted once as the
  lifted function's originals.

    * `Candidate.LiftedGuard` — `:guard`: the tagged clause's guards with the tagged operator
      replaced by `mutated`. Only the guards are rewritten; the body is never walked.
    * `Candidate.GuardDrop` — `:guard` with no guards: the mutant clause is gated only by
      `mutare_active === <id>` and matches unconditionally when active.
    * `Candidate.Lifted` — `:clause`: the tagged clause with the tagged head literal replaced.
    * `Candidate.PatternStructure` — `:clause`: the clause with its head args replaced by
      `mutated_args`.
    * `Candidate.Drop` — `:drop`.
  """
  @spec variant(t(), Candidate.t()) :: variant()
  def variant(%__MODULE__{tagged_clauses: tagged}, %Candidate.LiftedGuard{
        clause_index: index,
        tag: tag,
        mutated: mutated
      }) do
    guards = tagged |> Enum.at(index) |> ClauseAST.guards()
    {:guard, index, Enum.map(guards, &Tag.replace_tag(&1, tag, mutated))}
  end

  def variant(%__MODULE__{}, %Candidate.GuardDrop{clause_index: index}), do: {:guard, index, []}

  def variant(%__MODULE__{tagged_clauses: tagged}, %Candidate.Lifted{
        clause_index: index,
        tag: tag,
        mutated: mutated
      }),
      do: {:clause, index, Tag.replace_tag(Enum.at(tagged, index), tag, mutated)}

  def variant(%__MODULE__{clauses: clauses}, %Candidate.PatternStructure{
        clause_index: index,
        mutated_args: mutated_args
      }),
      do: {:clause, index, ClauseAST.put_head_args(Enum.at(clauses, index), mutated_args)}

  def variant(%__MODULE__{}, %Candidate.Drop{clause_index: index}), do: {:drop, index}

  @doc """
  The whole clause a `{:guard, index, guards}` variant stands for: source clause `index` with
  its guard list replaced (`[]`: the `when` removed). For a guard variant delivered on its
  own — the only one of its clause, or one that may not share a clause.
  """
  @spec guard_clause(t(), non_neg_integer(), [Macro.t()]) :: Macro.t()
  def guard_clause(%__MODULE__{clauses: clauses}, index, []),
    do: clauses |> Enum.at(index) |> ClauseAST.drop_clause_guard()

  def guard_clause(%__MODULE__{clauses: clauses}, index, guards),
    do: clauses |> Enum.at(index) |> ClauseAST.put_guards(guards)

  # === lifted candidates (guards + head-pattern literals) ====================

  # Discover both head-resident lifted kinds over one shared tagged clause group,
  # threading a single tag counter so guard and pattern tags never collide. Guards
  # are tagged first (so their tags — and the ids derived from them — are unchanged
  # by adding pattern literals), then head-pattern literals on the already-tagged
  # clauses. The two passes touch disjoint parts of a clause — its `when` vs its
  # head args — so neither disturbs the other's tags.
  #
  # The guard pass also reports the **inert-guard set** (clause indices whose guard
  # produced no target), so `build_guard_drops/3` learns which guards are removable
  # without re-walking them (the guard tagger ran here already).
  defp build_lifted(clauses, mutators) do
    {guard_tagged, guards, next_tag, inert_guards} = build_guards(clauses, mutators, 0)
    {tagged, patterns, _next_tag} = build_pattern_literals(guard_tagged, mutators, next_tag)
    {tagged, guards ++ patterns, inert_guards}
  end

  # === guard candidates ======================================================

  # Tag every mutatable guard operator across the group with a unique
  # `meta[:mutare_tag]`, returning the once-tagged clause group, a `Candidate.LiftedGuard`
  # per mutation, the next free tag, and the inert-guard set (clause indices whose
  # guard produced no target — fed to `build_guard_drops/3`). Clauses are visited in
  # order and, within a clause, targets in post-order DFS (matching the in-place emit
  # ordering), so ids land in source order. The tag counter is threaded across clauses
  # (from `start_tag`) so tags are unique group-wide — that uniqueness is what lets the
  # group be stored once.
  defp build_guards(clauses, mutators, start_tag) do
    {tagged_rev, cand_groups_rev, next_tag, inert_guards} =
      clauses
      |> Enum.with_index()
      |> Enum.reduce({[], [], start_tag, MapSet.new()}, fn {clause, index},
                                                           {tagged_acc, cand_acc, next_tag, inert} ->
        {tagged_clause, new_cands, next_tag, inert?} =
          guard_candidates_for(clause, index, next_tag, mutators)

        inert = if inert?, do: MapSet.put(inert, index), else: inert
        {[tagged_clause | tagged_acc], [new_cands | cand_acc], next_tag, inert}
      end)

    {Enum.reverse(tagged_rev), concat_groups(cand_groups_rev), next_tag, inert_guards}
  end

  # Transform one clause: returns its tagged copy, its guard candidates, the advanced
  # tag, and whether its guard is **inert** (it has a `when` but no mutator targeted
  # any alternative). A guardless clause is `inert?: false` — only a present-but-inert
  # guard is removable, which `build_guard_drops/3` re-confirms via `clause_when/1`.
  defp guard_candidates_for(clause, index, next_tag, mutators) do
    case ClauseAST.guards(clause) do
      [] ->
        {clause, [], next_tag, false}

      guards ->
        {tagged_guards, {next_tag, targets}} =
          Enum.map_reduce(guards, {next_tag, []}, fn guard, acc ->
            Tag.guard_targets(guard, acc, mutators)
          end)

        tagged_clause = ClauseAST.put_guards(clause, tagged_guards)

        {tagged_clause, lifted_candidates(Candidate.LiftedGuard, targets, index), next_tag,
         targets == []}
    end
  end

  # Guard-operator tagging (the explicit-descent walk that keeps a remote call's
  # *form* opaque and a bitstring spec raw) lives in `Mutare.Transform.Tag` — shared
  # with the `case`/`receive`/`fn` clause-guard discovery in `Mutare.Transform.Analyze`.
  # The clause-shape navigation (`ClauseAST.guards/1`/`put_guards/2`) lives in
  # `Mutare.Transform.ClauseAST`.

  # === head-pattern literal candidates =======================================

  # Tag every mutatable literal in each clause *head* with a unique
  # `meta[:mutare_tag]`, returning the (further) tagged clause group, a
  # `Candidate.Lifted` per mutation, and the next free tag. Mirrors `build_guards/3`
  # but walks head args (the patterns) rather than guards, and only literal-valued
  # mutations survive (`Tag.pattern_literal_targets/3`). The tag counter continues from
  # `start_tag` so pattern tags never collide with guard tags.
  defp build_pattern_literals(clauses, mutators, start_tag) do
    {tagged_rev, cand_groups_rev, next_tag} =
      clauses
      |> Enum.with_index()
      |> Enum.reduce({[], [], start_tag}, fn {clause, index}, {tagged_acc, cand_acc, next_tag} ->
        {tagged_clause, new_cands, next_tag} =
          pattern_candidates_for(clause, index, next_tag, mutators)

        {[tagged_clause | tagged_acc], [new_cands | cand_acc], next_tag}
      end)

    {Enum.reverse(tagged_rev), concat_groups(cand_groups_rev), next_tag}
  end

  defp pattern_candidates_for(clause, index, next_tag, mutators) do
    {tagged_args, {next_tag, targets}} =
      clause
      |> ClauseAST.head_args()
      |> Enum.map_reduce({next_tag, []}, &Tag.pattern_literal_targets(&1, &2, mutators))

    case targets do
      # No literal in this head (or a 0-arity head): leave the clause untouched —
      # in particular don't rebuild a `nil`-context head into an empty arg list.
      [] ->
        {clause, [], next_tag}

      _ ->
        {ClauseAST.put_head_args(clause, tagged_args),
         lifted_candidates(Candidate.Lifted, targets, index), next_tag}
    end
  end

  # Expand a clause's tagged `targets` into candidates, one per mutator result (a literal
  # can admit several — an integer → `n+1`, `n-1`, `0`). Guard and
  # head-literal targets carry the same fields (both are a tagged-node replacement in one
  # lifted clause), so this serves `build_guards` and `build_pattern_literals` alike, each
  # naming its own `struct` — `Candidate.LiftedGuard` or `Candidate.Lifted` — because the
  # caller is where the target's position is known (`variant/2` dispatches on it).
  # `Tag.expand_targets/2` owns the source-order + range-skip contract and builds each report,
  # whose variant tag is a value family's production-time `# mutare:ignore` tag (a head
  # literal — a swapped float/int/string), `nil` for a guard operator (derived).
  defp lifted_candidates(struct, targets, index) do
    Tag.expand_targets(targets, fn tag, result, report ->
      struct!(struct,
        tag: tag,
        clause_index: index,
        mutator: result.spec,
        mutated: result.node,
        report: report
      )
    end)
  end

  # Pattern-literal tagging (the explicit-descent walk that skips keyword-label keys
  # and bitstring specs, with arrow-key collision filtering) lives in
  # `Mutare.Transform.Tag` — shared with the `case`/`receive`/`fn` clause-pattern
  # discovery in `Mutare.Transform.Analyze`.

  # Flatten per-clause candidate groups accumulated newest-first (prepended in the
  # fold to keep accumulation O(n) rather than O(n²) with `++`) back into one
  # source-order list: reverse to clause order, then concat one level.
  defp concat_groups(groups_rev), do: groups_rev |> Enum.reverse() |> Enum.concat()

  # === head-pattern structure candidates =====================================

  # Discover whole-head pattern restructurings (variable swaps, duplicate-variable
  # wildcards) for each clause. Unlike guards/literals these don't tag a single node:
  # the rewrite spans sibling positions or repeated variables (and a 2-tuple/list has
  # no taggable meta), so each candidate carries the mutated head args and is applied by
  # whole-clause rebuild (`variant/2`, like a `Drop`). A clause is indexed
  # so the rebuild targets the right one.
  #
  # The participating mutators are the enabled ones exporting `pattern_mutations/2`
  # (`PatternSwap`/`PatternWildcard`, or any custom mutator), so this needs no hard-coded
  # list — toggling them off via `:mutators` simply drops them from `mutators`.
  defp build_pattern_structures(clauses, mutators) do
    case PatternStructure.mutators(mutators) do
      [] ->
        []

      structural ->
        clauses
        |> Enum.with_index()
        |> Enum.flat_map(&pattern_structures_for(&1, structural))
    end
  end

  defp pattern_structures_for({clause, index}, structural) do
    case ClauseAST.head_args(clause) do
      [] ->
        []

      raw_args ->
        call = ClauseAST.clause_head_call(clause)

        # A default arg `pattern \\ default` is offered as just its `pattern`: the
        # default is not part of the match, and swapping/wildcarding *across* it
        # (or treating `\\` as a swappable container) would be illegal. Strip
        # before the mutators run, then re-attach each `\\ default` to its (same)
        # position afterwards — swaps/wildcards never move top-level args, so the
        # default lands back where it belongs and the base clause (which strips
        # `\\` anyway) and the diff both stay correct.
        args = strip_defaults(raw_args)

        # A head with no rangeable call can't be diffed; skip rather than emit a site
        # the report would crash on (mirrors the return-value `get_range` guard).
        case NodeRange.get(call) do
          %{} = range ->
            used = clause_used_outside(clause)
            original = ClauseAST.put_call_args(call, raw_args)

            Enum.flat_map(structural_unless_skipped(structural, raw_args), fn mutator ->
              mutator
              |> Mutare.Mutator.Dispatch.pattern_mutations(args, used)
              |> Enum.map(fn mutated_args ->
                mutated_args = reattach_defaults(mutated_args, raw_args)

                %Candidate.PatternStructure{
                  clause_index: index,
                  mutator: mutator,
                  mutated_args: mutated_args,
                  report:
                    Report.replace(original, ClauseAST.put_call_args(call, mutated_args), range)
                }
              end)
            end)

          _ ->
            []
        end
    end
  end

  # A head whose patterns hold a `:skip`-routed form is not restructured (the same gate
  # `PatternStructure.node_mutations/3` applies to a single pattern): the skipped form is an inert
  # leaf, and a swap or wildcard across the head could mutate inside it.
  defp structural_unless_skipped(structural, raw_args),
    do: if(Mutare.Transform.Meta.contains_skipped?(raw_args), do: [], else: structural)

  # Drop each arg's `\\ default` down to its bare pattern (a no-op for a plain arg).
  defp strip_defaults(args), do: Enum.map(args, &strip_default/1)
  defp strip_default({:\\, _meta, [pattern, _default]}), do: pattern
  defp strip_default(arg), do: arg

  # Re-wrap the positions that originally carried a default. A structural mutation
  # never changes the arg-list length or reorders top-level positions, so a
  # positional zip restores `\\ default` exactly where the source had it.
  defp reattach_defaults(mutated_args, raw_args) do
    Enum.zip_with(mutated_args, raw_args, fn
      pattern, {:\\, meta, [_pattern, default]} -> {:\\, meta, [pattern, default]}
      pattern, _raw -> pattern
    end)
  end

  # The variable names read in a clause's guard(s) and body — the `used_outside` set a
  # structural pattern mutator needs to know a variable stays bound after wildcarding.
  defp clause_used_outside({_vis, _meta, [head | rest]}) do
    guards =
      case head do
        {:when, _, [_call | gs]} -> gs
        _ -> []
      end

    PatternStructure.used_names(guards ++ rest)
  end

  # === guard-removal candidates ==============================================

  # Offer to drop a clause's whole `when` guard, but only for an **inert** guard —
  # one no *other* enabled mutator already mutates. The guard tagger
  # (`Tag.guard_targets/3`) reports every mutatable guard node; an empty result
  # means the guard is untouched by every family (`is_binary(x)`, `x`, a custom
  # `defguard`), so removing it is the only signal there. A guard with any target
  # (`x > 0`, `Integer.is_even(x)`, `a and b`) is already covered, so no removal is
  # offered — keeping guard swaps and guard removals mutually exclusive per clause.
  #
  # The inert set is computed by `build_guards/3` (which already walked every guard
  # to find swap targets), so this pass just consults it — no second guard walk.
  # Gated on `Mutare.Mutators.GuardDrop` being enabled.
  defp build_guard_drops(clauses, inert_guards, mutators) do
    case Spec.find(mutators, Mutare.Mutators.GuardDrop) do
      nil ->
        []

      spec ->
        clauses
        |> Enum.with_index()
        |> Enum.flat_map(&guard_drop_for(&1, spec, inert_guards))
    end
  end

  defp guard_drop_for({clause, index}, spec, inert_guards) do
    with true <- MapSet.member?(inert_guards, index),
         {:when, _wm, [call | _guards]} = when_node <- ClauseAST.clause_when(clause),
         %{} = range <- NodeRange.get(when_node) do
      [
        %Candidate.GuardDrop{
          clause_index: index,
          mutator: spec,
          report: Report.replace(when_node, call, range)
        }
      ]
    else
      _ -> []
    end
  end

  # === clause-drop candidates ================================================

  # Drop one clause of a multi-clause function. Inputs the dropped clause handled
  # now fall to a later clause (or raise FunctionClauseError) — killed if tested.
  #
  # Gated on the `clause_drop` family being enabled. Like `GuardDrop`, `ClauseDrop` is
  # transform-managed: it has no producing callback, so it is discovered by module identity
  # (`Spec.find/2`) rather than invoked, and narrowing `:mutators` switches it off like any
  # other family.
  #
  # Count implementations before deciding which can be dropped. A bodiless
  # header cannot stand alone. A clause with inline defaults can, but deleting
  # it would remove arities that the dispatcher still provides. The
  # `clause_index` stays the position in the *full* clause list (what
  # `drop_clause/2` deletes by).
  defp build_drops(clauses, mutators) do
    implementations =
      for {clause, index} <- Enum.with_index(clauses),
          ClauseAST.body_bearing?(clause),
          do: {clause, index}

    if Spec.find(mutators, Mutare.Mutators.ClauseDrop) && length(implementations) >= 2 do
      for {clause, index} <- implementations, is_nil(ClauseAST.defaults(clause)) do
        %Candidate.Drop{clause_index: index, report: Report.delete(clause, drop_range(clause))}
      end
    else
      []
    end
  end

  # The clause's footprint, and the `;` after it when another statement follows on the same
  # line: left behind, that `;` would stand next to the previous statement's separator. A
  # separator with no newline after it can only be a `;`. A clause in parentheses of its own
  # keeps them, and with them the `;`, which follows the `)`: `(def f(1), do: 1); def …`
  # becomes `(); def …`.
  defp drop_range({_vis, meta, _args} = clause) do
    range = NodeRange.get(clause)

    case meta[:end_of_expression] do
      [_ | _] = separator ->
        if separator[:newlines] == 0 and not Keyword.has_key?(meta, :parens),
          do: %{range | end: [line: separator[:line], column: separator[:column] + 1]},
          else: range

      nil ->
        range
    end
  end

  # === liftability ===========================================================

  # We can only lift functions whose name is a plain identifier (operator names
  # like `<>` can't be spelled as `__mutare_<>_2_g1(...)`). Default arguments are
  # supported: their `\\ default` annotations ride on the public dispatcher (which
  # keeps the original multi-arity contract), while the lifted base function takes
  # the full arity with the defaults stripped — see `Mutare.Transform`.
  defp liftable?(name) do
    Regex.match?(@liftable_name_regex, Atom.to_string(name))
  end
end
