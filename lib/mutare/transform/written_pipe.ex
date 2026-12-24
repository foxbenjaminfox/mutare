defmodule Mutare.Transform.WrittenPipe do
  @moduledoc false
  # `left |> stage(args)` is sugar for `stage(left, args)`, and `Mutare.Transform.Resolve` makes
  # ordinary Elixir stage into that direct call (`direct/2` is the stamp it leaves).
  # Routing classifies written arguments first, and raw/hosted regions are never rewritten.
  # Mutators looking into ordinary expression operands find complete calls. The inverse
  # `written/1` restores their spelling in reports, clean copies and the emitted program.
  #
  # The metamutant only has to compile, to the program the user wrote (`Mutare.Transform.Render`
  # spells each call as a pipe again). A `Mutare.Site` is held to more: it patches
  # the user's source by range and shows them a diff, so it must keep the footprint and the
  # spelling they wrote. The rest of this module is that obligation, read off the stamp
  # `direct/2` leaves.
  #
  # For an ordinary chain the stamp is the `|>` node's **meta** (`Meta.written_pipe_meta/1`). The
  # call already holds the rest of the pipe — argument 0 is its left side, the call less that
  # argument its stage — so `written/1` rebuilds the pipe from the call, and is the one inverse
  # of the rewrite that every reader of the spelling goes through (`resugar/1` here,
  # `Mutare.Transform.Render` for the metamutant). A stamp that held the pipe itself would be a
  # second copy of the left side, stale once analysis reaches argument 0, and a copy of every
  # upstream prefix down a chain.
  #
  # A grouped RHS (`x |> (a() |> b())`) must first be flattened, as Kernel does. Rotations
  # retain the original operator metadata in `@group`, so `written/1` can undo them. An
  # intermediate prefix (`a(x)`) has no complete source span of its own: replacing the text
  # `x |> (a()` would leave the closing parenthesis behind. Its `@continuation` records the
  # remaining stages, without copying the prefix, so a mutation that changes argument 0 can
  # report a replacement of the enclosing group. Stage-only changes keep their narrow span.
  #
  #   * `written/1` — the rewritten call stands where the whole `left |> stage` stood, so
  #     `Mutare.Transform.NodeRange.get/1` ranges the written pipe in its stead. The call's own
  #     meta would range only the stage (`Sourceror.get_range/1` starts a call at its head), and a
  #     return-value replacement patched over that span would leave the `left |>` behind.
  #   * `stage_attribution/2` — a whole-call mutant that left argument 0 alone is a mutation of
  #     the *stage*, and is reported there: the stage's line (where a `# mutare:ignore` sits), the
  #     stage's text on both sides of the diff. A mutant that rewrote argument 0 (an operand
  #     swap, a call removal, a binding reorder on a piped source) has no narrower home than
  #     the pipe, and takes the default.
  #   * `stage_position/1` — a mutant reported over the whole pipe is still *positioned* at the
  #     stage: its start is the line a `# mutare:ignore` or a `--line` names, and its span is
  #     the region a SARIF finding marks.
  #   * `resugar/1` — any rendered Site node shows a rewritten call as the pipe it was, with
  #     whatever operand 0 the node now holds.
  #
  # NOTES "A pipe stage is the call it is sugar for", "The rewrite is Resolve's".

  alias Mutare.Mutator.Mutation
  alias Mutare.Transform.{Meta, MetaKeys, NodeRange}

  @group MetaKeys.pipe_group_key()
  @continuation MetaKeys.pipe_continuation_key()

  @doc "Flatten a right-nested pipe, retaining its grouping for spelling and source patches."
  @spec flatten_right(keyword(), Macro.t(), Macro.t()) :: Macro.t()
  def flatten_right(meta, left, {:|>, right_meta, [first, rest]}) do
    # The continuation belongs to the live prefix, not its spelling history. Copying it
    # into both would double the enclosing context at every level of a nested group.
    spelling_meta = Keyword.delete(meta, @continuation)
    outer = Keyword.put(meta, @group, {spelling_meta, right_meta})

    prefix =
      right_meta
      |> Keyword.delete(:parens)
      |> Keyword.put(@continuation, {outer, rest})

    {:|>, outer, [{:|>, prefix, [left, first]}, rest]}
  end

  @doc """
  Record on `call` — the direct call `Kernel.|>/2`'s own desugaring (`Macro.pipe/3`) made of a
  `left |> stage(args)`, already resolved and routed — that it was written as the pipe whose
  meta is `pipe_meta` (`Meta.written_pipe_meta/1`), which is all `written/1` needs to undo it.

  The call stands where the pipe stood, so it answers to the pipe's node identity: a return
  tail recorded against the `|>` (`Mutare.Transform.Analyze.Returns` delivers by
  `:mutare_nid`) must find this node.
  """
  @spec direct(keyword(), Macro.t()) :: Macro.t()
  def direct(pipe_meta, {head, meta, [_left | _visible] = args}) when is_list(pipe_meta) do
    # A pipe a mutator wrote (`Mutare.Transform.Resolve.reroute/2`) has no node identity to
    # answer to.
    meta =
      case Keyword.fetch(pipe_meta, MetaKeys.nid_key()) do
        {:ok, nid} -> Keyword.put(meta, MetaKeys.nid_key(), nid)
        :error -> meta
      end

    {head, Meta.stamp_written_pipe(meta, pipe_meta), args}
  end

  @doc """
  The `|>` a rewritten call was written as — the inverse of `direct/2`, around whatever
  argument 0 the call now holds — or `nil` for any other node. It is what
  `Mutare.Transform.NodeRange.get/1` ranges in the call's stead, since the call stands where the
  whole `left |> stage` stood.

  The stage it rebuilds is for a range and for rendering: it still carries the direct call's
  resolution and route stamps, which describe one argument more than it holds. A stage written
  without parentheses (`x |> to_string`) comes back without them.
  """
  @spec written(Macro.t()) :: Macro.t() | nil
  def written({head, meta, [left | visible]} = call) when is_list(meta) do
    with pipe_meta when is_list(pipe_meta) <- Meta.written_pipe_meta(call),
         {_head, stage_meta, _args} = Meta.drop_written_pipe(call),
         stage = {head, stage_meta, written_args(head, meta, visible)},
         true <- stage?(left, stage) do
      regroup(pipe_meta, left, stage)
    else
      _not_a_pipe -> nil
    end
  end

  def written(_node), do: nil

  # Undo a rotation only while the upstream prefix is still a pipe. Emission or mutation
  # may replace it with a selector, variable or literal; then the flattened spelling is
  # the valid one. No operand is stored in the grouping stamp.
  defp regroup(meta, left, stage) do
    with {original_meta, right_meta} <- Keyword.get(meta, @group),
         {:|>, _prefix_meta, [input, first]} <- written(left) || left do
      regroup(original_meta, input, {:|>, right_meta, [first, stage]})
    else
      _ -> {:|>, meta, [left, stage]}
    end
  end

  @doc "The complete source expression containing a synthetic prefix of a grouped pipe."
  @spec report_node(Macro.t()) :: Macro.t()
  def report_node(node), do: continue(node, Meta.written_pipe_meta(node))

  defp continue(node, nil), do: node

  defp continue(node, meta) do
    case Keyword.get(meta, @continuation) do
      {outer, rest} -> continue(regroup(outer, node, rest), outer)
      nil -> node
    end
  end

  # Whether `stage` is something `Kernel.|>/2` pipes into. The stamp is meta, and meta is copied
  # by whoever rebuilds a node on it: a mutator that turns `div(n, 2)` into `n - 2`, `-n` or a
  # literal and keeps the call's meta has built a node that was never a stage. Spelled as one it
  # would read `n |> -2`, which does not compile — in the piped spelling alone. So the question
  # is put to `Macro.pipe/3`, which is `Kernel.|>/2`'s own answer, and an operator is refused
  # whatever its arity (`n |> *(2)` is accepted there and is not source anyone writes).
  defp stage?(_left, {head, _meta, _args}) when is_atom(head) and head in [:__block__, :fn, :&],
    do: false

  defp stage?(left, {head, _meta, _args} = stage) do
    not (is_atom(head) and (Macro.operator?(head, 1) or Macro.operator?(head, 2))) and
      pipes?(left, stage)
  end

  defp pipes?(left, stage) do
    Macro.pipe(left, stage, 0)
    true
  rescue
    ArgumentError -> false
  end

  # The parser gives every parenthesized call a `:closing`; a bare name that takes no written
  # argument and has none was written `x |> name`, whose arguments are `nil`.
  defp written_args(head, meta, []) when is_atom(head),
    do: if(Keyword.has_key?(meta, :closing), do: [], else: nil)

  defp written_args(_head, _meta, visible), do: visible

  @doc """
  The attribution that reports `mutated` — a replacement for the rewritten call `offered` — at
  the written stage, when it kept `offered`'s argument 0. A synthetic prefix of a grouped
  pipeline that changes argument 0 reports over the enclosing group instead. Otherwise `nil`.
  """
  @spec stage_attribution(Macro.t(), Macro.t()) :: Mutation.Attribution.t() | nil
  def stage_attribution({_head, _meta, [left | _visible]} = offered, mutated) do
    with pipe_meta when is_list(pipe_meta) <- Meta.written_pipe_meta(offered),
         {head, meta, [^left | visible]} <- mutated,
         mutated_stage = Meta.drop_written_pipe({head, meta, visible}),
         true <- stage?(left, mutated_stage) do
      Mutation.at(stage(offered), mutated_stage)
    else
      _whole_pipe ->
        case Meta.written_pipe_meta(offered) do
          meta when is_list(meta) ->
            if Keyword.has_key?(meta, @continuation),
              do: Mutation.at(report_node(offered), continue(mutated, meta))

          nil ->
            nil
        end
    end
  end

  def stage_attribution(_offered, _mutated), do: nil

  @doc """
  Where a mutant of the rewritten call `node` is positioned when it is reported over the whole
  pipe: the span of the written stage, or `nil` for a node not written as a pipe. In a
  multi-line chain the pipe's range starts lines above the stage, and a `# mutare:ignore` over
  the stage, or a `--line` naming it, means the stage's mutants — whether or not the mutant's
  patch needs the piped value too. The span's end is what lets a reporter mark the stage and
  no later one.
  """
  @spec stage_position(Macro.t()) :: Sourceror.Range.t() | nil
  def stage_position(node) do
    with pipe_meta when is_list(pipe_meta) <- Meta.written_pipe_meta(node),
         %{start: _, end: _} = stage_range <- NodeRange.get(stage(node)) do
      stage_range
    else
      _unpiped -> nil
    end
  end

  defp stage({head, meta, [_left | visible]} = call) do
    {_, stage_meta, _} = Meta.drop_written_pipe(call)
    {head, stage_meta, written_args(head, meta, visible)}
  end

  @doc "Render-side inverse of the rewrite: every rewritten call in `node` as the pipe it was."
  @spec resugar(Macro.t()) :: Macro.t()
  def resugar(node), do: Macro.prewalk(node, &(written(&1) || &1))
end
