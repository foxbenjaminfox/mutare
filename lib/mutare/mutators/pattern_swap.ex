defmodule Mutare.Mutators.PatternSwap do
  @default_max_distance 10

  @moduledoc """
  Exchanges two variables within a container in a structural pattern position:

    * `{x, y}` → `{y, x}`
    * `[x, y]` → `[y, x]`
    * `%{left: x, right: y}` → `%{left: y, right: x}`
    * `[left: x, right: y]` → `[left: y, right: x]`
    * `<<x::8, y::16>>` → `<<y::8, x::16>>`

  Structural pattern positions include `def`/`defp` heads, clause patterns, destructuring match patterns, and routed `:binding_pattern` macro arguments. Swaps occur within tuples, lists, map and keyword values, and bitstring segment values. Map and keyword keys and bitstring specifiers remain in place. A top-level pattern list, such as a function argument list or multi-pattern clause head, is not itself a swap site.

  The two variables must have distinct names. `_` and underscore-prefixed names are excluded. Pinned variables may be swapped with another pin or with a binding. Repeated same-name variables are handled by `Mutare.Mutators.PatternWildcard` instead.

  A bitstring value used by another segment as a size is not moved. For example, `n` in `<<n, rest::binary-size(n)>>` remains in place.

  ## Distance

  Two variables are exchanged only when they sit at most `max_distance` places apart, counted among the container's swappable variables in written order; a literal or an excluded variable between two of them adds no distance. The default is #{@default_max_distance}. A container of up to #{@default_max_distance + 1} variables gets every pair. A wider one gets #{@default_max_distance} more swaps for each added variable, where every pair would grow with the square of the width: a 32-byte binary head gets 265 swaps, not 496.

  The pairs left out are untested. Nothing about them follows from the ones that ran: killing the swap of `a` with `b` and of `b` with `c` says nothing about `a` with `c`. Where the default leaves any out, the scan warns once per container with its file and line, unless a `# mutare:ignore` directive covers the family there.

  Set the option to choose another distance, or `:infinity` for every pair:

      mutators: [{:builtins, except: [:pattern_swap]}, {:pattern_swap, max_distance: :infinity}]

  An explicit `max_distance`, the default's value included, also silences the notice.

  This family is enabled by default and uses the `pattern_swap` ignore name.
  """
  @behaviour Mutare.Mutator
  @behaviour Mutare.Mutator.Structural

  alias Mutare.AST
  alias Mutare.Transform.{Diagnostics, PatternStructure}

  @typedoc """
  How far apart two exchanged variables may sit, and whether that is the default — the
  default announces the pairs it withholds, a configured distance does not.
  """
  @type config :: %{max_distance: pos_integer() | :infinity, default?: boolean()}

  @impl Mutare.Mutator
  def name, do: :pattern_swap

  @doc """
  Parses the family's options: `max_distance`, a positive integer or `:infinity`.
  """
  @impl Mutare.Mutator
  @spec init(term()) :: config()
  def init(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "pattern_swap options must be a keyword list, got: #{inspect(opts)}"
    end

    case Keyword.keys(opts) -- [:max_distance] do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown pattern_swap options: #{inspect(unknown)} — the only option is :max_distance"
    end

    case Keyword.fetch(opts, :max_distance) do
      :error -> %{max_distance: @default_max_distance, default?: true}
      {:ok, distance} -> %{max_distance: max_distance!(distance), default?: false}
    end
  end

  defp max_distance!(:infinity), do: :infinity
  defp max_distance!(distance) when is_integer(distance) and distance > 0, do: distance

  defp max_distance!(other) do
    raise ArgumentError,
          "pattern_swap :max_distance must be a positive integer or :infinity, got: #{inspect(other)}"
  end

  @doc """
  Returns every single-swap variant of the structural pattern position.

  Each variant exchanges two distinct variables within the same container that sit
  within the configured distance of each other (`context.config`, from `init/1`).
  `used_outside` does not affect swaps because variable usage is unchanged.
  Returns `[]` when no eligible pair exists.
  """
  @impl Mutare.Mutator.Structural
  @spec pattern_mutations([Macro.t()], MapSet.t(), Mutare.Mutator.Structural.context()) ::
          [[Macro.t()]]
  def pattern_mutations(head_args, _used_outside, %{config: config} = context)
      when is_list(head_args) do
    # The name this instance's sites carry, which is the one an ignore directive names.
    config = Map.put(config, :family, Map.get(context, :name, name()))

    # Swap *within* each argument (containers only); never transpose the top-level
    # arguments themselves.
    for {arg, index} <- Enum.with_index(head_args),
        variant <- swaps_within(arg, config) do
      List.replace_at(head_args, index, variant)
    end
  end

  # All single-swap variants of `node`: a swap of two of its own variable siblings
  # (if it is a container), plus every swap found deeper in its children.
  defp swaps_within(node, config), do: own_swaps(node, config) ++ child_swaps(node, config)

  # --- own swaps: exchange two variable siblings of a container -------------------

  # An n-tuple `{:{}, _, elems}` (arity ≠ 2) — siblings are the elements.
  defp own_swaps({:{}, meta, elems}, config) when is_list(elems),
    do: sibling_swaps(elems, &{:{}, meta, &1}, config)

  # A bitstring pattern `<<v1::s1, v2::s2, …>>` — siblings are the segment *values* (the
  # bindable left of each `::`); each type/size spec stays pinned to its position
  # (`<<a::8, b::16>>` → `<<b::8, a::16>>`).
  defp own_swaps({:<<>>, meta, segments}, config) when is_list(segments),
    do: bitstring_value_swaps(meta, segments, config)

  # A map pattern — siblings are the *values* (keys stay fixed). Swapping values
  # across two keys: `%{a: x, b: y}` → `%{a: y, b: x}`.
  defp own_swaps({:%{}, meta, pairs}, config) when is_list(pairs),
    do: map_value_swaps(meta, pairs, config)

  # A literal 2-tuple `{a, b}` (Sourceror keeps small tuples unwrapped) — its two
  # elements are the siblings.
  defp own_swaps(node, config) when is_tuple(node) and tuple_size(node) == 2 do
    [a, b] = Tuple.to_list(node)
    sibling_swaps([a, b], fn [x, y] -> {x, y} end, config)
  end

  # A list pattern `[a, b, …]` — siblings are the elements. A cons tail (`[a, b | t]`,
  # parsed as a trailing `{:|, _, [last, t]}`) is unwrapped first: the elements *before*
  # the bar — including `last` — are all swap-symmetric, while the tail `t` (which binds
  # the *remainder*, not one element) stays pinned. So `[a, b, c | _]` swaps a/b/c but
  # never the `_`, whereas `[a, b | c]` swaps only a/b (c is the tail).
  defp own_swaps(node, config) when is_list(node) do
    {elements, rebuild} = list_shape(node)
    sibling_swaps(elements, rebuild, config) ++ keyword_value_swaps(elements, rebuild, config)
  end

  defp own_swaps(_node, _config), do: []

  # Split a list pattern into its swappable {elements, rebuild} pair. A proper list keeps
  # its elements as-is; a cons list moves the pre-bar element out of the `{:|, …}` node so
  # it joins the others, and `rebuild` re-wraps the last element back into the cons with
  # the original tail and `:|` metadata.
  defp list_shape(node) do
    case List.last(node) do
      {:|, cons_meta, [last, tail]} ->
        elements = List.replace_at(node, length(node) - 1, last)

        rebuild = fn elems ->
          {init, [new_last]} = Enum.split(elems, length(elems) - 1)
          init ++ [{:|, cons_meta, [new_last, tail]}]
        end

        {elements, rebuild}

      _ ->
        {node, & &1}
    end
  end

  # For each pair of distinct-named variable siblings near enough to swap (`pairs/2`),
  # rebuild the container with those two positions exchanged. A sibling is a plain variable
  # *or* a pin (`swap_name/1`).
  defp sibling_swaps(elements, rebuild, config) do
    for {i, j} <- elements |> siblings(& &1) |> pairs(config) do
      rebuild.(swap_at(elements, i, j))
    end
  end

  # Swap the *values* of two map pairs whose values are distinct-named variables (or
  # pins), leaving the keys in place. Every `key => value` pair qualifies.
  defp map_value_swaps(meta, pairs, config),
    do: pair_value_swaps(pairs, fn _pair -> true end, &{:%{}, meta, &1}, config)

  # The keyword-list analogue: swap the *values* of two entries (`[a: x, b: y]` →
  # `[a: y, b: x]`), labels fixed. Only entries with a real keyword label
  # (`keyword_pair?/1`) qualify, so a plain 2-tuple list element keeps its ordinary
  # element-swap behaviour and is never treated as a key/value pair. `rebuild` is
  # `list_shape/1`'s, so a keyword cons tail (rare) is preserved.
  defp keyword_value_swaps(elements, rebuild, config),
    do: pair_value_swaps(elements, &keyword_pair?/1, rebuild, config)

  # Swap the values of two `{key, value}` pairs (distinct-named variables/pins) among
  # `pairs`, keeping keys fixed; `eligible?` selects which pairs may participate and
  # `rebuild` reassembles the container from the updated pair list. Shared by the map and
  # keyword-list value swaps.
  defp pair_value_swaps(pairs, eligible?, rebuild, config) do
    values = siblings(pairs, fn pair -> if eligible?.(pair), do: elem(pair, 1) end)

    for {i, j} <- pairs(values, config) do
      {ki, vi} = Enum.at(pairs, i)
      {kj, vj} = Enum.at(pairs, j)
      rebuild.(pairs |> List.replace_at(i, {ki, vj}) |> List.replace_at(j, {kj, vi}))
    end
  end

  # A keyword-list entry: a 2-tuple whose key is an inline keyword label (`a:`), carrying
  # Sourceror's `format: :keyword` marker. Distinguishes `[a: x]` from a plain tuple
  # element `[{x, y}]` (which Sourceror wraps in a `:__block__`, not a bare 2-tuple).
  defp keyword_pair?({key, _value}), do: AST.keyword_label?(key)
  defp keyword_pair?(_), do: false

  # Swap the *values* of two bitstring segments whose values are distinct-named
  # variables, leaving each type/size spec in place. A value read as a size elsewhere in
  # the binary is excluded (`swappable_segment_var/2`) — moving its binding would strand
  # the size read (Elixir requires it bound earlier in the same binary).
  defp bitstring_value_swaps(meta, segments, config) do
    spec_reads = PatternStructure.spec_var_names(segments)
    values = siblings(segments, &swappable_segment_value(&1, spec_reads))

    for {i, j} <- pairs(values, config) do
      {:<<>>, meta, swap_segment_values(segments, i, j)}
    end
  end

  # A segment's value where it may be swapped (a plain variable or a pin), or `nil` — also
  # `nil` for a value read as a size elsewhere in the binary (`spec_reads`), which must not
  # be relocated.
  defp swappable_segment_value(seg, spec_reads) do
    value = segment_value(seg)
    if not MapSet.member?(spec_reads, swap_name(value)), do: value
  end

  defp swap_segment_values(segments, i, j) do
    vi = segment_value(Enum.at(segments, i))
    vj = segment_value(Enum.at(segments, j))

    segments
    |> List.replace_at(i, put_segment_value(Enum.at(segments, i), vj))
    |> List.replace_at(j, put_segment_value(Enum.at(segments, j), vi))
  end

  # A segment is either a bare value or `value :: spec`; read/replace only its value side.
  defp segment_value({:"::", _meta, [value, _spec]}), do: value
  defp segment_value(seg), do: seg

  defp put_segment_value({:"::", meta, [_value, spec]}, value), do: {:"::", meta, [value, spec]}
  defp put_segment_value(_seg, value), do: value

  # --- child swaps: recurse, lifting each nested variant back into place ----------

  # A map/struct field map's children are its `{key, value}` pairs — but a pair is
  # **not** a swappable 2-tuple container, so we descend only into each pair's *value*
  # (keys stay fixed, exactly as `own_swaps`' `map_value_swaps` does). Treating the pair
  # as a tuple (the generic clause below would, via the literal-2-tuple `own_swaps`) puts
  # a bound variable in key position: `%{^k => v}` → `%{v => ^k}`, an illegal pattern key
  # ("cannot use variable v as map key"). Pinned-key maps with a bound value occur in
  # `case`/`fn`/`receive` clause patterns, where this path delivers swaps. Mirrors
  # `Mutare.Transform.PatternStructure.collect_bound/2`'s map handling.
  defp child_swaps({:%{}, meta, pairs}, config) when is_list(pairs) do
    for {{key, value}, i} <- Enum.with_index(pairs), variant <- swaps_within(value, config) do
      {:%{}, meta, List.replace_at(pairs, i, {key, variant})}
    end
  end

  defp child_swaps({form, meta, args}, config) when is_list(args) do
    for {child, i} <- Enum.with_index(args), variant <- swaps_within(child, config) do
      {form, meta, List.replace_at(args, i, variant)}
    end
  end

  defp child_swaps(node, config) when is_tuple(node) and tuple_size(node) == 2 do
    [a, b] = Tuple.to_list(node)
    Enum.map(swaps_within(a, config), &{&1, b}) ++ Enum.map(swaps_within(b, config), &{a, &1})
  end

  defp child_swaps(node, config) when is_list(node) do
    for {child, i} <- Enum.with_index(node), variant <- swaps_within(child, config) do
      List.replace_at(node, i, variant)
    end
  end

  defp child_swaps(_node, _config), do: []

  # --- which siblings swap ---------------------------------------------------------

  # A container's swappable siblings in written order, as `{index, node}`: the items of
  # `items` at which `value` finds a variable or a pin (`swap_name/1`). `value` answers
  # `nil` for an item that takes no part.
  defp siblings(items, value) do
    for {item, index} <- Enum.with_index(items),
        node = value.(item),
        swap_name(node),
        do: {index, node}
  end

  # The index pairs to exchange: two distinct-named siblings at most `max_distance` places
  # apart in `siblings` — a distance in swappable siblings, so what sits between two of them
  # in the container adds none. All pairs would grow with the square of the container's
  # width; these grow by `max_distance` per sibling, and a container of up to
  # `max_distance + 1` siblings still gets every pair. Appending a sibling adds pairs and
  # removes none. NOTES "Pattern swaps reach a bounded distance".
  defp pairs(siblings, %{max_distance: max_distance} = config) do
    pairs = near_pairs(siblings, max_distance)
    announce_withheld(siblings, length(pairs), config)
    pairs
  end

  defp near_pairs(siblings, max_distance) do
    for [{i, a} | later] <- suffixes(siblings),
        {j, b} <- nearest(later, max_distance),
        swap_name(a) != swap_name(b),
        do: {i, j}
  end

  defp suffixes([]), do: []
  defp suffixes([_ | rest] = list), do: [list | suffixes(rest)]

  defp nearest(later, :infinity), do: later
  defp nearest(later, max_distance), do: Enum.take(later, max_distance)

  # Say what the default distance withheld, at the container's first sibling. A configured
  # distance is the user's decision and stays silent, and so does a line where the family is
  # ignored. Counted, not computed from the width: same-named siblings never swap, at any
  # distance.
  defp announce_withheld([{_index, first} | _] = siblings, generated, %{
         default?: true,
         max_distance: max_distance,
         family: family
       })
       when length(siblings) > max_distance + 1 do
    case length(near_pairs(siblings, :infinity)) do
      ^generated ->
        :ok

      all ->
        Diagnostics.warn_at(elem(first, 1)[:line], family, fn ->
          "#{family} exchanged only variables at most #{max_distance} places apart: " <>
            "#{generated} of the #{all} swaps among the #{length(siblings)} variables matched " <>
            "together here. To generate every swap, configure `mutators: [{:builtins, " <>
            "except: [:pattern_swap]}, {:pattern_swap, max_distance: :infinity}]`; any " <>
            "`max_distance:` silences this notice."
        end)
    end
  end

  defp announce_withheld(_siblings, _generated, _config), do: :ok

  # --- helpers --------------------------------------------------------------------

  defp swap_at(list, i, j) do
    a = Enum.at(list, i)
    b = Enum.at(list, j)
    list |> List.replace_at(i, b) |> List.replace_at(j, a)
  end

  # The swap identity of a node, or `nil`. A swappable sibling is either a plain variable
  # or a **pinned** variable `^name` (`{:^, _, [var]}`); both swap as whole nodes keyed by
  # `name`, so `{^a, ^b}` → `{^b, ^a}`, and a pin can trade places with a distinct-named
  # plain binding (`{^a, b}` → `{b, ^a}`). Reordering pins is safe — a pin only
  # *references* an outer binding (it cannot bind), so the original could only have
  # compiled if that binding already exists, and a swap never unbinds it. `swap_name/1` is
  # used everywhere a swappable position is collected; `PatternStructure.var_name/1` is
  # the strict plain-variable notion used to read names *inside* a node (e.g. specs).
  defp swap_name({:^, _meta, [var]}), do: PatternStructure.var_name(var)
  defp swap_name(node), do: PatternStructure.var_name(node)
end
