defmodule Mutare.Transform.Analyze.CaptureForm do
  @moduledoc false

  # A mutant inside an expression capture is reported over the capture, as the `fn` the
  # capture stands for, where its own patch would unmake the capture.
  #
  # `&(&1 > 3)` with the comparison forced to `true` runs: the selector sits inside the
  # capture, beside a branch that still mentions `&1`, so the metamutant's capture keeps its
  # arity whichever mutant is active. The Site, though, patches `true` over `&1 > 3`, and the
  # capture operator reads its arity off the placeholders it finds:
  #
  #   * none left — `&(true)`, `&{}`, `&[]` — is not a capture at all;
  #   * a gap — `&(true and &2 < 5)` — is refused (`&2` cannot be defined without `&1`);
  #   * the highest dropped — `&foo(&1, true)` for `&foo(&1, bar(&2) > 3)` — compiles, to a
  #     function of one argument where the mutant that ran took two.
  #
  # The active branch's patch must mention every placeholder in the emitted capture.
  # A custom mutation can even introduce a higher index: Elixir sees that placeholder
  # in every run, including when the selector takes a different branch.
  #
  # `annotate/2` records the capture as written on its candidates. The narrow edit
  # remains available to import witnesses, selection, ignore matching and reruns.
  # Emission supplies the arity *after* building the body, when the branches that
  # survived selection are known. Collection builds a separate function of
  # that arity from the lowered body, including any host's wrap and splice.
  #
  # The decision is arithmetic over placeholder occurrences — the capture's, less the replaced
  # node's, plus the replacement's — so it needs to locate nothing. The restated body does:
  # the replaced node is found by its node id (`Mutare.Transform.Resolve.nid/1`), by the
  # fragment itself for a bare list or pair, or by its footprint for a node a walk rebuilt.
  # A deletion is restated too, as the capture without the deleted clause, and a replacement
  # that mentions a placeholder beyond the written arity as a `fn` of the arity it makes.
  #
  # **No mutant is withheld.** One whose replaced node is nowhere in the capture (an adapter's
  # synthetic attribution) cannot be restated; it runs as it always did and keeps its narrow
  # edit, with a note on its Site that the diff is not a capture as shown.
  #
  # A nested capture is a compile error in source, but one inside a *replacement* would
  # become legal under `fn`, with placeholders of its own; neither reader enters one.
  #
  # NOTES "A capture that loses a placeholder is reported as the `fn` it stands for".

  alias Mutare.AST
  alias Mutare.Transform.{BindingFacts, Candidate, Meta, NodeRange, Resolve}
  alias Mutare.Transform.Analyze.{CallOptions, Syntax}
  alias Mutare.Transform.Candidate.Report

  @kinds [:in_place, :case, :hosted]
  @max_arity Mutare.Reflection.max_arity()

  @type t :: {Macro.t(), %{pos_integer() => pos_integer()}}

  @doc "Keep the written capture and its placeholder counts beside each body candidate."
  @spec annotate(Macro.t(), Macro.t()) :: Macro.t()
  def annotate({:&, meta, [analyzed_body]} = analyzed, {:&, _, [body]} = capture) do
    case Enum.frequencies(placeholders(body)) do
      written when map_size(written) == 0 ->
        analyzed

      written ->
        form = {capture, written}
        {:&, meta, [Macro.prewalk(analyzed_body, &annotate_node(&1, form))]}
    end
  end

  def annotate(analyzed, _capture), do: analyzed

  defp annotate_node(node, form) do
    Enum.reduce(@kinds, node, fn kind, node ->
      Meta.update_candidates(node, kind, fn candidates ->
        Enum.map(candidates, &annotate_candidate(&1, form))
      end)
    end)
  end

  defp annotate_candidate(%Candidate.Hosted{mutants: mutants} = hosted, form),
    do: %{hosted | mutants: Enum.map(mutants, &annotate_candidate(&1, form))}

  defp annotate_candidate(%{report: report} = candidate, form),
    do: %{candidate | report: %{report | capture: form}}

  @doc "The index of a placeholder (`&2`, `&(2)` or `& 2`), or nil for any other node."
  @spec placeholder_index(Macro.t()) :: integer() | nil
  def placeholder_index({:&, _, [child]}) do
    case AST.unwrap_literal(child) do
      index when is_integer(index) -> index
      _ -> nil
    end
  end

  def placeholder_index(_node), do: nil

  @doc "The arity Elixir sees across all live branches of the emitted body."
  @spec arity(Macro.t()) :: non_neg_integer()
  def arity(body), do: body |> placeholders() |> Enum.max(fn -> 0 end)

  @doc """
  The candidate's report and where collection must rebuild the expression.
  A capture needs a function of the given arity even when a synthetic fragment
  cannot be located and the report stays narrow.
  """
  @spec patch(Candidate.t(), non_neg_integer()) ::
          {:local | {:capture, pos_integer()}, Report.t()}
  def patch(candidate, emitted_arity \\ 0)

  def patch(%{report: %Report{capture: nil} = report}, _arity), do: {:local, report}

  def patch(%{report: %Report{capture: {capture, written}} = report} = candidate, emitted_arity) do
    {original, operation} = change(candidate)
    used = used(written, placeholders(original), added(operation))
    indices = written |> Map.keys() |> Enum.sort()
    arity = max(emitted_arity, max(List.last(indices), List.last(used, 0)))

    cond do
      used == indices and arity == List.last(indices) ->
        {:local, report}

      # A macro can consume arbitrary indices. Never enumerate them as parameters.
      arity not in 1..@max_arity ->
        {:local, Report.noted(report, unrestated_note(arity))}

      true ->
        report =
          case as_fn(capture, located(original, report), operation, used, arity) do
            {:ok, range, fun} -> Report.restated(report, capture, fun, range)
            :error -> Report.noted(report, unrestated_note(arity))
          end

        {{:capture, arity}, report}
    end
  end

  defp unrestated_note(arity) when arity not in 1..@max_arity do
    "capture arity #{arity} is outside the BEAM limit, so the diff cannot be restated as a function"
  end

  defp unrestated_note(arity) do
    "shown inside a capture whose placeholders it changes, so not valid as written: " <>
      "the mutant ran as a function of #{arity} argument#{if arity == 1, do: "", else: "s"}"
  end

  # What the report writes over the offered node is not always what executes there: a
  # hoisted `if` condition's keeps the bindings the delivery lifted out
  # (`Report.preceded_by/2`), `(v = f(&1); true)` where `true` runs, and with them their
  # placeholders. Where the report names the offered node itself, its replacement is the
  # source.
  defp change(%Candidate.InPlace{
         original: original,
         report: %Report{delivered: nil, edit: {:replace, original, written}}
       }),
       do: {original, {:replace, written}}

  # An adapter's checked attribution supplies the source syntax (e.g. ^true
  # where the selected branch returns true). A relayed stage edit names
  # the stage in the host's written pipe. In a resolved capture the whole
  # call occupies the pipe's place, so substitute the complete call there.
  defp change(%Candidate.InPlace{report: %{delivered: nil}} = candidate),
    do: {candidate.original, {:replace, candidate.mutated}}

  defp change(%Candidate.MacroPattern{report: %{delivered: nil}} = candidate),
    do: {candidate.original, {:replace, candidate.mutant_expr}}

  defp change(%{report: %Report{edit: {:replace, original, mutated}}}),
    do: {original, {:replace, mutated}}

  defp change(%{report: %Report{edit: {:delete, original}}}), do: {original, :delete}

  defp added({:replace, mutated}), do: placeholders(mutated)
  defp added(:delete), do: []

  # The placeholder indices the capture still mentions under the mutant, ascending.
  defp used(written, removed, added) do
    removed
    |> Enum.reduce(written, fn index, counts -> Map.update(counts, index, -1, &(&1 - 1)) end)
    |> then(fn counts ->
      Enum.reduce(added, counts, fn index, counts -> Map.update(counts, index, 1, &(&1 + 1)) end)
    end)
    |> Enum.filter(fn {_index, count} -> count > 0 end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  # `capture` with `operation` applied where `located?` finds the replaced node, as a
  # `fn` of `arity` arguments. The substituted body must mention exactly the placeholders the
  # arithmetic predicted: anything else means the node found was not the one replaced.
  defp as_fn({:&, _meta, [body]} = capture, located?, operation, used, arity) do
    with %{} = range <- NodeRange.get(capture),
         {mutated_body, true} <- substitute(body, located?, operation, false),
         ^used <- mutated_body |> placeholders() |> Enum.uniq() |> Enum.sort() do
      {:ok, range, function(mutated_body, arity, used)}
    else
      _ -> :error
    end
  end

  @doc "Bind the placeholders in an already rebuilt capture body at the reported arity."
  @spec function(Macro.t(), pos_integer()) :: Macro.t()
  def function(body, arity) when arity in 1..@max_arity,
    do: function(body, arity, placeholders(body))

  defp function(body, arity, used) do
    names = argument_names(body, arity)

    params =
      Enum.map(1..arity, fn index ->
        if index in used, do: variable(names, index), else: {:_, [], nil}
      end)

    fn_body = body |> map_placeholders(&variable(names, &1)) |> unparenthesized()
    {:fn, [], [{:->, [], [params, fn_body]}]}
  end

  # A bare list or pair has no id of its own. Its children still carry their
  # source metadata, so match the entire fragment. Only use the report's
  # footprint for a rebuilt node when the report describes that very node.
  defp located(original, %Report{edit: edit, range: range}) do
    case Resolve.nid(original) do
      nil when tuple_size(original) == 3 and elem(edit, 1) === original ->
        &(footprint(&1) == range)

      nil ->
        &(&1 === original)

      nid ->
        &(Resolve.nid(&1) == nid)
    end
  end

  # Sourceror can raise as well as return nil for a node it cannot range.
  defp footprint({_form, meta, _args} = node) when is_list(meta) do
    NodeRange.get(node)
  rescue
    _ -> nil
  end

  defp footprint(_node), do: nil

  # `body` with the first node `located?` accepts replaced — or, for a deletion, dropped from
  # the list that holds it — and whether one was found.
  defp substitute(node, _located?, _operation, true), do: {node, true}

  defp substitute(node, located?, operation, false) do
    with {:replace, replacement} <- operation, true <- located?.(node) do
      {replacement, true}
    else
      _ -> descend(node, located?, operation)
    end
  end

  defp descend(list, located?, operation) when is_list(list) do
    Enum.flat_map_reduce(list, false, fn
      element, true ->
        {[element], true}

      element, false ->
        if operation == :delete and located?.(element) do
          {[], true}
        else
          {element, found?} = substitute(element, located?, operation, false)
          {[element], found?}
        end
    end)
  end

  defp descend({form, meta, args} = node, located?, operation) do
    # Dropping `k: &1` from `f(k: &1)` leaves `f()`. Only `f([k: &1])` leaves `f([])`.
    with :delete <- operation,
         {_, _} = pair <- CallOptions.sole_option(node),
         true <- located?.(pair) do
      {{form, meta, List.delete_at(args, -1)}, true}
    else
      _ ->
        {form, found?} = substitute(form, located?, operation, false)
        {args, found?} = substitute(args, located?, operation, found?)
        {{form, meta, args}, found?}
    end
  end

  defp descend({left, right} = pair, located?, operation) do
    case substitute(left, located?, operation, false) do
      {key, true} ->
        {Syntax.replace_key(pair, key), true}

      {_, false} ->
        {value, found?} = substitute(right, located?, operation, false)
        if found?, do: {Syntax.replace_value(pair, value), true}, else: {pair, false}
    end
  end

  defp descend(other, _located?, _operation), do: {other, false}

  # `&(a and b)` holds its parentheses on the body; a `fn` body needs none.
  defp unparenthesized({form, meta, args}) when is_list(meta),
    do: {form, Keyword.delete(meta, :parens), args}

  defp unparenthesized(node), do: node

  # Parameter names no variable of the body bears: a capture's placeholders are not names,
  # so any name chosen for one could otherwise capture a variable the body reads.
  defp argument_names(body, arity) do
    taken = body |> BindingFacts.referenced_names() |> MapSet.new(&Atom.to_string/1)

    # Each collision rules out one prefix. Numbering keeps even the last
    # choice short, and only the parameters we use become atoms.
    ["arg", "capture_arg"]
    |> Stream.concat(Stream.map(0..MapSet.size(taken), &"capture_#{&1}_arg"))
    |> Enum.find(fn prefix ->
      not Enum.any?(1..arity, &MapSet.member?(taken, "#{prefix}#{&1}"))
    end)
  end

  defp variable(prefix, index), do: {String.to_atom("#{prefix}#{index}"), [], nil}

  # Every placeholder occurrence in `node`, as its index — outside any nested capture.
  defp placeholders(node) do
    node
    |> map_reduce_placeholders([], fn index, indices -> {index, [index | indices]} end)
    |> elem(1)
  end

  defp map_placeholders(node, fun) do
    node
    |> map_reduce_placeholders(nil, fn index, nil -> {fun.(index), nil} end)
    |> elem(0)
  end

  defp map_reduce_placeholders({:&, _meta, [_child]} = node, acc, fun) do
    case placeholder_index(node) do
      nil -> {node, acc}
      index -> fun.(index, acc)
    end
  end

  defp map_reduce_placeholders({form, meta, args}, acc, fun) do
    {form, acc} = map_reduce_placeholders(form, acc, fun)
    {args, acc} = map_reduce_placeholders(args, acc, fun)
    {{form, meta, args}, acc}
  end

  defp map_reduce_placeholders({left, right}, acc, fun) do
    {left, acc} = map_reduce_placeholders(left, acc, fun)
    {right, acc} = map_reduce_placeholders(right, acc, fun)
    {{left, right}, acc}
  end

  defp map_reduce_placeholders(list, acc, fun) when is_list(list),
    do: Enum.map_reduce(list, acc, &map_reduce_placeholders(&1, &2, fun))

  defp map_reduce_placeholders(other, acc, _fun), do: {other, acc}
end
