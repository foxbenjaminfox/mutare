defmodule Mutare.Transform.Candidate.Report do
  @moduledoc false

  # The reporting description every candidate carries, built once where the candidate is
  # constructed and independent of how the candidate executes: the textual edit, the source
  # range it patches, the position its Site is keyed at (a span inside that range or the
  # insertion point), the pair its variant label is classified from, and the producer's
  # optional note and production-time variant tag.
  # `Candidate.Delivery.site/4` reads the mutation from here alone, so a candidate's struct
  # holds only what its delivery executes. Consumers never reconstruct a range.
  #
  # Two ways in. `replace/4` and `delete/3` describe an edit the constructing walk located
  # itself, such as a return value, a clause pattern or a dropped clause. The position is
  # the patch range. `new/5` describes a mutator's result, including a tagged guard call.
  # It checks an adapter's attribution once and falls back to the offered edit if it cannot
  # place it. A pipe stage is positioned as written but classified as the complete call
  # the mutator saw. Deletions never ask a replacement classifier.
  #
  # An attribution is the one edit core takes on a mutator's word: nothing checks that the
  # clause it names changes as the returned node does. `delivered` keeps that node beside
  # such an edit for `Mutare.Rerun.Fragments`. The tag lets CaptureForm distinguish
  # an adapter attributing a literal `nil` from an edit without an adapter attribution.
  alias Mutare.AST
  alias Mutare.Mutator.Mutation
  alias Mutare.Mutator.Mutation.Attribution
  alias Mutare.Transform.{Diagnostics, NodeRange, WrittenPipe}

  @enforce_keys [:edit, :range, :position, :classification]
  # Keep the edit intact for ImportWitness. Only after emission can the reporting
  # side read the enclosing capture's arity and decide whether to widen the patch.
  defstruct @enforce_keys ++ [note: nil, variant: nil, delivered: nil, capture: nil]

  @type edit :: {:replace, Macro.t(), Macro.t()} | {:delete, Macro.t()}
  @type t :: %__MODULE__{
          edit: edit(),
          range: Sourceror.Range.t(),
          position: Sourceror.Range.t(),
          classification: {:replace, Macro.t(), Macro.t()} | :delete,
          note: String.t() | nil,
          variant: Mutation.variant(),
          delivered: {:attributed, Macro.t()} | nil,
          capture: Mutare.Transform.Analyze.CaptureForm.t() | nil
        }

  @typedoc "The producer's `:note` and production-time `:variant` tag, both optional."
  @type labels :: [note: String.t() | nil, variant: Mutation.variant()]

  @doc "An edit replacing `original` (spanning `range`) with `mutated`, reported where it starts."
  @spec replace(Macro.t(), Macro.t(), Sourceror.Range.t(), labels()) :: t()
  def replace(original, mutated, range, labels \\ []) do
    true = valid_span?(range)
    replace(original, mutated, range, range, {original, mutated}, labels)
  end

  @doc "An edit deleting `original` (spanning `range`), reported where it starts."
  @spec delete(Macro.t(), Sourceror.Range.t(), labels()) :: t()
  def delete(original, range, labels \\ []) do
    true = valid_span?(range)
    delete(original, range, range, labels)
  end

  @doc """
  A mutator's replacement of the offered `original` (spanning `range`) with `mutated`,
  reported at its `attribution` when that is placeable inside `range`. `opts` carries the
  `t:labels/0` and `:stage?`, set when the attribution is the written pipe stage core
  derived rather than one the mutator supplied.
  """
  @spec new(Macro.t(), Macro.t(), Sourceror.Range.t(), Attribution.t() | nil, keyword()) :: t()
  def new(original, mutated, range, attribution \\ nil, opts \\ []) do
    true = valid_range?(range)
    {stage?, labels} = Keyword.pop(opts, :stage?, false)

    case checked_attribution(attribution, original, range) do
      nil ->
        position =
          if insertion?(range), do: range, else: WrittenPipe.stage_position(original) || range

        replace(original, mutated, range, position, {original, mutated}, labels)

      {%Attribution{operation: :replace} = at, checked} ->
        position =
          at.position || (stage? && WrittenPipe.stage_position(original)) || checked

        classified = if stage?, do: {original, mutated}, else: {at.original, at.mutated}

        at.original
        |> replace(at.mutated, checked, position, classified, labels)
        |> standing_for(mutated, stage?)

      {%Attribution{operation: :delete} = at, checked} ->
        at.original
        |> delete(checked, at.position || checked, labels)
        |> standing_for(mutated, stage?)
    end
  end

  @doc """
  The same mutation, reported as `original` (spanning `range`) replaced by `mutated` — a
  wider edit that says what the report's own could not say where it stands
  (`Mutare.Transform.Analyze.CaptureForm`). The position the Site is keyed at, what its
  variant is classified from (a deletion stays one) and the producer's labels stay those of
  the edit it restates.
  """
  @spec restated(t(), Macro.t(), Macro.t(), Sourceror.Range.t()) :: t()
  def restated(%__MODULE__{} = report, original, mutated, range) do
    true = valid_range?(range)
    %{report | edit: {:replace, original, mutated}, range: range}
  end

  @doc "The report with `note` added to whatever note its producer left."
  @spec noted(t(), String.t()) :: t()
  def noted(%__MODULE__{note: nil} = report, note), do: %{report | note: note}

  def noted(%__MODULE__{note: existing} = report, note),
    do: %{report | note: "#{existing}; #{note}"}

  @doc """
  `report`, its replacement written after `statements`, as one sequence over the same range.

  For a delivery that runs part of the replaced node ahead of the mutated one — the bindings
  an `if` condition's hoist lifts out — so the source edit keeps them where the replacement
  alone would drop them. The mutant is still classified by the replacement itself.
  """
  @spec preceded_by(t(), [Macro.t()]) :: t()
  def preceded_by(%__MODULE__{} = report, []), do: report

  def preceded_by(%__MODULE__{edit: {:replace, original, mutated}} = report, statements),
    do: %{report | edit: {:replace, original, {:__block__, [], statements ++ [mutated]}}}

  # Core derives a written stage's attribution from the node itself, so that edit is the
  # delivery too.
  defp standing_for(report, _mutated, true), do: report
  defp standing_for(report, mutated, false), do: %{report | delivered: {:attributed, mutated}}

  @doc "The source nodes the edit names: the original and its replacement, or the deleted node."
  @spec nodes(t()) :: [Macro.t()]
  def nodes(%__MODULE__{edit: {:replace, original, mutated}}), do: [original, mutated]
  def nodes(%__MODULE__{edit: {:delete, original}}), do: [original]

  defp replace(original, mutated, range, position, {classified, classified_as}, labels) do
    %__MODULE__{
      edit: {:replace, original, mutated},
      range: range,
      position: position,
      classification: {:replace, classified, classified_as},
      note: labels[:note],
      variant: labels[:variant]
    }
  end

  defp delete(original, range, position, labels) do
    %__MODULE__{
      edit: {:delete, original},
      range: range,
      position: position,
      classification: :delete,
      note: labels[:note],
      variant: labels[:variant]
    }
  end

  # Collection relays a checked report through the public mutation boundary. A host may
  # enlarge its carrier, so attachment checks containment again in that new carrier.
  @spec attribution(t()) :: Attribution.t() | nil
  def attribution(%__MODULE__{} = report) do
    at =
      case report.edit do
        {:replace, original, mutated} -> Mutation.at(original, mutated)
        {:delete, original} -> Mutation.at_drop(original)
      end

    # Without source a standalone AST can give a plausible but truncated
    # range. The rebuild still stands, but callers cannot patch that span.
    if NodeRange.known_range?(at.original) do
      # An insertion has no span to override. Its range alone locates it on the next relay.
      position = unless insertion?(report.range), do: report.position
      %{at | range: report.range, position: position}
    end
  end

  @point_inside "Point Mutation.at/2 (or at_drop/1) at a clause inside the returned node."
  @leave_position "Relay the :position a collected mutation carries, or leave it unset."

  defp checked_attribution(nil, _original, _range), do: nil

  defp checked_attribution(%Attribution{} = at, original, range) do
    inner = at.range || safe_range(at.original)

    cond do
      not valid_patch?(inner, at.operation) ->
        warn(original, "its clause is not rangeable", @point_inside)
        nil

      not within?(inner, range) ->
        warn(original, "its clause escapes the mutated node's span", @point_inside)
        nil

      not (is_nil(at.position) or (valid_span?(at.position) and within?(at.position, inner))) ->
        warn(original, "its position is not a span inside its clause", @leave_position)
        nil

      true ->
        {at, inner}
    end
  end

  # Sourceror can raise as well as return nil for synthetic, unlocated adapter ASTs.
  defp safe_range(node) do
    NodeRange.get(node)
  rescue
    _ -> nil
  end

  # A host can insert text between two tokens. A deletion or an explicit attribution
  # position must always name some source text.
  defp valid_patch?(range, :replace), do: valid_range?(range)
  defp valid_patch?(range, :delete), do: valid_span?(range)

  defp valid_span?(range), do: valid_range?(range) and not insertion?(range)
  defp insertion?(range), do: pos(range.start) == pos(range.end)

  defp valid_range?(%{start: start, end: finish}) do
    valid_position?(start) and valid_position?(finish) and pos(start) <= pos(finish)
  end

  defp valid_range?(_), do: false

  defp valid_position?(position) when is_list(position) do
    is_integer(position[:line]) and position[:line] > 0 and
      is_integer(position[:column]) and position[:column] > 0
  end

  defp valid_position?(_), do: false

  defp within?(inner, outer),
    do: pos(inner.start) >= pos(outer.start) and pos(inner.end) <= pos(outer.end)

  defp pos(position), do: {position[:line], position[:column]}

  defp warn(original, why, remedy) do
    Diagnostics.warn(fn ->
      "ignoring a mutation :attribution because #{why}; the site will be reported at " <>
        "`#{AST.to_string(original)}` instead. #{remedy}"
    end)
  end
end
