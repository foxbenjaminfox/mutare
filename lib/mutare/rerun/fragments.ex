defmodule Mutare.Rerun.Fragments do
  @moduledoc false

  # Correspondence within one file. The planner supplies a whole run of clauses
  # or a whole statement, including the arguments to a module-level DSL block.
  # Use the written tree, before lifting or selector emission. The resolved tree
  # carries file-wide node ids. In the written tree a rewritten pipe and
  # its stage share one id. Count every metadata-bearing position within
  # the fragment, using the id only to look up its first occurrence.
  # The hash includes the actual edit, since context outside the fragment
  # can change which replacements a mutator offers. Where the edit is a mutator's
  # own account of a larger rewrite (`Report`'s `delivered`), it includes the
  # rewrite too: the key has to name the mutant, whichever mutators are running
  # and however each is configured.
  #
  # Never pair twins by order. Count occurrences even when they produce no sites,
  # before selection, ignoring or capping. Neither of two identical fragments in
  # the same scope can supply or inherit a key. Likewise for repeated edits.
  alias Mutare.Transform.{Aliases, MetaKeys, Resolve, WrittenPipe}
  alias Mutare.Transform.Candidate.Report

  @type key :: String.t()
  @type keys :: %{optional(pos_integer()) => key()}
  @type selection :: %{keys: keys(), omitted: MapSet.t(pos_integer()), carried: non_neg_integer()}
  @typep index :: %{optional(non_neg_integer()) => non_neg_integer()}
  @type observations :: %{optional(key()) => :killed | :survived}
  @type history :: :record | observations()
  @type t :: %__MODULE__{
          previous: history(),
          ignored: MapSet.t(pos_integer()),
          current: {binary(), index()} | nil,
          occurrences: %{optional(binary()) => pos_integer()},
          edits: %{optional({binary(), key()}) => pos_integer() | :ambiguous}
        }
  @enforce_keys [:previous]
  defstruct [:previous, current: nil, occurrences: %{}, edits: %{}, ignored: MapSet.new()]

  @spec new(history() | nil) :: t() | nil
  def new(nil), do: nil
  def new(previous), do: %__MODULE__{previous: previous}

  @spec start(t(), atom() | nil, Macro.t()) :: t()
  def start(state, module, source) do
    if module == Aliases.unresolved_module() do
      %{state | current: nil}
    else
      {tree, {index, _next}} =
        source
        |> WrittenPipe.resugar()
        |> Macro.prewalk({%{}, 0}, &index_node/2)

      owner = digest({module, tree})
      occurrences = Map.update(state.occurrences, owner, 1, &(&1 + 1))
      %{state | current: {owner, index}, occurrences: occurrences}
    end
  end

  defp index_node({_, meta, _} = node, {index, position}) when is_list(meta) do
    index =
      case Resolve.nid(node) do
        nil -> index
        id -> Map.put_new(index, id, position)
      end

    {strip(node), {index, position + 1}}
  end

  defp index_node(node, acc), do: {node, acc}

  @spec claim(t(), pos_integer(), Report.t()) :: t()
  def claim(%{current: nil} = state, _id, _report), do: state

  def claim(%{current: {owner, index}} = state, id, %Report{edit: edit} = report) do
    {original, anchored?} = anchor(elem(edit, 1), index)

    if anchored? do
      replacement =
        case edit do
          {:delete, _} -> :delete
          {:replace, _, replacement} -> {:replace, syntax(replacement)}
        end

      delivered = report.delivered && syntax(report.delivered)
      key = digest({owner, original, replacement, delivered})
      edits = Map.update(state.edits, {owner, key}, id, fn _ -> :ambiguous end)
      %{state | edits: edits}
    else
      state
    end
  end

  # Number the nodes on the original side of the edit just as in the
  # enclosing fragment. A reconstructed head (`pattern when guard`, for
  # instance) can lack a stamp of its own while its children still locate it.
  # A wholly synthetic tree has no occurrence we can establish.
  defp anchor(node, index) do
    node
    |> WrittenPipe.resugar()
    |> Macro.prewalk(false, fn node, anchored? ->
      case Map.fetch(index, Resolve.nid(node)) do
        {:ok, position} ->
          {form, meta, args} = strip(node)
          {{form, [{:position, position} | meta], args}, true}

        :error ->
          {strip(node), anchored?}
      end
    end)
  end

  defp keys(state) do
    for {{owner, key}, id} <- state.edits,
        is_integer(id),
        Map.fetch!(state.occurrences, owner) == 1,
        into: %{},
        do: {id, key}
  end

  @spec select(t() | nil, [pos_integer()] | nil, Range.t()) ::
          {[pos_integer()] | nil, selection() | nil}
  def select(nil, ids, _all), do: {ids, nil}

  def select(%{previous: :record} = state, ids, _all) do
    {ids, %{keys: keys(state), omitted: MapSet.new(), carried: 0}}
  end

  def select(state, ids, all) do
    keys = Map.drop(keys(state), MapSet.to_list(state.ignored))
    selected = ids || all

    carried =
      for id <- selected,
          key = keys[id],
          state.previous[key] == :killed,
          into: MapSet.new(),
          do: id

    omitted = MapSet.union(carried, state.ignored)
    remaining = Enum.reject(selected, &MapSet.member?(omitted, &1))
    {remaining, %{keys: keys, omitted: omitted, carried: MapSet.size(carried)}}
  end

  defp syntax(node), do: node |> WrittenPipe.resugar() |> Macro.prewalk(&strip/1)

  # Apply the same normalization to the owner, the original and the
  # replacement. Metadata can change syntax (`x.value` vs `x.value()`)
  # or describe a literal. Keep unknown fields. A token location such as
  # `:closing` records both that the token exists and where it was written.
  @discard MetaKeys.all() ++
             [
               :line,
               :column,
               :newlines,
               :indentation,
               :end_of_expression,
               :leading_comments,
               :trailing_comments
             ]
  @locations [:closing, :parens, :assoc, :last, :do, :end]

  defp strip({form, meta, args}) when is_list(meta), do: {form, metadata(meta), args}
  defp strip(other), do: other

  defp metadata(meta) do
    # A sole statement in a do-block inherits a `:parens` location
    # pointing at the enclosing `do`. Only actual parentheses have a closer.
    for {key, value} <- meta,
        key not in @discard,
        field = normalize_field(key, value),
        field != {:parens, []},
        do: field
  end

  defp normalize_field(key, value) when key in @locations and is_list(value),
    do: {key, metadata(value)}

  defp normalize_field(key, value), do: {key, value}

  @spec digest(term()) :: String.t()
  def digest(term) do
    :sha256
    |> :crypto.hash(:erlang.term_to_iovec(term, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end
end
