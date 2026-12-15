defmodule Mutare.Transform.NodeRange do
  @moduledoc """
  `Sourceror.get_range/1`, corrected where its answer would corrupt a survivor's reported
  location or diff: surrounding parentheses, a leading parenthesized callee, a bitstring's
  over-counted end, and an escaped-delimiter under-count.

  **Surrounding parentheses.** Sourceror extends a parenthesized node's range over the
  parentheses written around it. The text a `Mutare.Site` renders for that node never includes
  them — `(a + b) * c` records `a + b` → `a - b` — so patched over the wider span the report
  would show `a - b * c`, a different program from the mutant that ran, and `&(&1 > 2)` would
  become the unparseable `&&1 >= 2`. The parentheses belong to the context the node sits in, so
  `get/1` ranges the node without them, however many layers or however spaced.

  **A leading call on a parenthesized callee.** Sourceror ranges `(fn x -> x end).(1)` and
  `(a).b` from *inside* the callee's parentheses, and with them every node that begins with
  one. A whole-expression replacement over that span leaves the `(` behind —
  `(fn … end).(1) |> f()` → `nil` patched to the unparseable `(nil`. `get/1` starts the range at
  the earliest start down the node's left spine — and, for the mirror image
  (`0 == (if x do … end)`, ranged to inside the `)`), ends it at the latest end down the right
  spine.

  **The escaped-delimiter under-count in sigils and interpolated strings.**
  Sourceror computes a sigil's end column from the **stored** content length
  (`range.ex` `get_end_pos_for_interpolation_segments/3`, `String.length` of the
  `<<>>` segments). The tokenizer keeps a sigil's content raw — `\\n`/`\\\\`/`\\t`
  stay two-character sequences — *except* it collapses an escaped **closing**
  delimiter (`\\/` → `/` in `~r/…/`, `\\}` → `}` in `~r{…}`), so the stored content
  is one byte shorter per such escape and the range falls short by that many
  columns. A textual patch over the short range leaves the sigil's tail in place —
  and when the mutation only drops a trailing flag (`~r/…/u` → `~r/…/`,
  RegexLiteral), the patch lands *exactly* on the dropped `u` and the diff shows
  **no change at all** (a survivor with an empty diff). `get/1` adds back one
  column per collapsed closing delimiter. (Escaped delimiters *before* the last
  interpolation are already accounted for — their absolute `closing` position is
  baked into the segment metadata — so only the trailing binary segments are
  counted; an opening delimiter escape `\\{` keeps its backslash and never
  collapses, so only the *closing* char is counted.)

  The same collapse hits the interpolated string family — `"a\\"\#{x}\\"b"` and
  its charlist / quoted-atom cousins also range from segment lengths, and the
  tokenizer collapses `\\"` → `"` (or `\\'` → `'`) there too, so an escaped quote
  after the last interpolation shortens the range and the patch leaves the
  original closing quote behind (`toast("…\\"\#{x}\\".")` mutated to `""` renders
  as `toast(\""")`). `get/1` applies the same trailing-segment count to those
  three container shapes. Non-interpolated strings are immune (their raw content
  keeps the backslash), and heredocs never escape their fence, so only the
  quote-delimited (non-heredoc), single-line, interpolated forms are corrected.

  Only `Mutare.Report` reads the range, so the quirk is invisible at runtime:
  the metamutant is built from the AST, never the range. It corrupts only a
  surviving mutant's rendered location — the human diff, and the `endColumn` the
  machine reporters emit (`Mutare.Report.Json` / `Mutare.Report.Sarif`).
  See NOTES "Sourceror range".
  """

  @doc "Like `Sourceror.get_range/1`, correcting the sigil/interpolated-string under-count."
  @spec get(Macro.t()) :: Sourceror.Range.t() | nil
  def get(node) do
    # A call written as a pipe stands where the whole `left |> stage` stood, and so does every
    # such call down the node's spines (`Mutare.Transform.WrittenPipe`); read as the call, each
    # would range from its head, leaving the `left |>` out.
    node = Mutare.Transform.WrittenPipe.resugar(node)

    node
    |> own_range()
    |> from_leading_parenthesis(node)
    |> to_trailing_parenthesis(node)
    |> correct(node)
  end

  # The node's range inside the parentheses written around it (`unparenthesized/1`).
  # Dropping the `:parens` meta is not enough for a call that is a statement: Sourceror ends
  # it at its `:end_of_expression`, which lies past the `)`. `(abs(x))` on a line of its own
  # was ranged `abs(x))`, so a replacement took the closing parenthesis and left the opening
  # one. The end is therefore held before the node's innermost `)`.
  defp own_range(node),
    do: node |> unparenthesized() |> Sourceror.get_range() |> before_own_closing(node)

  defp before_own_closing(%Sourceror.Range{} = range, {_form, meta, _args}) when is_list(meta) do
    closings =
      for parens <- Keyword.get_values(meta, :parens),
          closing = parens[:closing],
          do: [line: closing[:line], column: closing[:column]]

    %{range | end: Enum.min_by([range.end | closings], &position/1)}
  end

  defp before_own_closing(range, _node), do: range

  # A node begins where its leftmost piece begins, that piece's own parentheses included.
  # Sourceror gets this right for an operator's left operand and wrong for a dot's: it ranges
  # `(fn x -> x end).(1)` and `(a).b` from the callee's own position, *inside* the parentheses,
  # and so every node that begins with one (`(fn … end).(1) |> f()`). The start is therefore
  # taken as the earliest start found down the node's left spine.
  defp from_leading_parenthesis(%Sourceror.Range{} = range, node) do
    case leading_start(left_child(node)) do
      nil -> range
      start -> %{range | start: Enum.min_by([range.start, start], &position/1)}
    end
  end

  defp from_leading_parenthesis(nil, _node), do: nil

  defp leading_start({_form, meta, _args} = node) when is_list(meta) do
    own =
      case Sourceror.get_range(node) do
        %Sourceror.Range{start: start} -> start
        nil -> nil
      end

    # Sourceror extends some parenthesized nodes over their parentheses and not others (an
    # `fn`), so the node's own layers are read from its meta — one `:parens` entry per layer.
    [own, leading_start(left_child(node)) | Keyword.get_values(meta, :parens)]
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(&position/1, fn -> nil end)
  end

  defp leading_start(_node), do: nil

  # The child a node's source text begins with, where that is not the node's own head.
  defp left_child({{:., _dot_meta, [left | _name]}, _meta, args}) when is_list(args), do: left

  # `left not in right` is parsed as `not(in(left, right))`, but the `not`
  # metadata starts after the left operand. Its source begins at the membership.
  # For prefix `not (left in right)`, the earlier prefix still wins.
  defp left_child({:not, _meta, [{:in, _, _} = membership]}), do: membership

  defp left_child({operator, _meta, [left, _right]}) when is_atom(operator),
    do: if(Macro.operator?(operator, 2), do: left)

  defp left_child(_node), do: nil

  defp position(start), do: {start[:line], start[:column]}

  # The mirror image, at the other end: a node ends where its rightmost piece ends, that piece's
  # own parentheses included. `0 == (if x do … end)` is ranged to the `end`, inside the `)`, so a
  # replacement of the comparison left it behind (`if false) do`). The end is the latest end
  # found down the node's right spine, including its children's parentheses.
  defp to_trailing_parenthesis(%Sourceror.Range{} = range, node) do
    case trailing_end(right_child(node)) do
      nil -> range
      finish -> %{range | end: Enum.max_by([range.end, finish], &position/1)}
    end
  end

  defp to_trailing_parenthesis(nil, _node), do: nil

  defp trailing_end({_form, meta, _args} = node) when is_list(meta) do
    # A string or sigil that spans lines is left out: Sourceror counts its end column from
    # the start line (`interpolated_range/3`), and that wrong end must not move its parent's.
    own =
      case node |> own_range() |> correct(node) do
        %Sourceror.Range{start: start, end: finish} ->
          unless meta[:delimiter] && start[:line] != finish[:line], do: finish

        nil ->
          nil
      end

    # A range's end is exclusive: one column past the `)`.
    closings =
      for parens <- Keyword.get_values(meta, :parens),
          closing = parens[:closing],
          do: [line: closing[:line], column: closing[:column] + 1]

    [own, trailing_end(right_child(node)) | closings]
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&position/1, fn -> nil end)
  end

  defp trailing_end(_node), do: nil

  # Operators and calls with no closing token end with their final
  # argument, including its parentheses. Follow a trailing keyword
  # list to its last value, e.g. the do: body in def f(1), do: abs (1).
  # Parentheses around an enclosing statement block belong to neither.
  defp right_child({_form, meta, [_ | _] = args}) do
    unless meta[:closing] || meta[:end] || meta[:delimiter] do
      last_argument(List.last(args))
    end
  end

  defp right_child(_node), do: nil

  defp last_argument(args) when is_list(args) do
    case List.last(args) do
      {_key, value} -> value
      _ -> nil
    end
  end

  defp last_argument(node), do: node

  # The node without the parentheses written *around* it. `Sourceror.get_range/1` extends a
  # parenthesized node's range over its parentheses, but the text a Site renders for the node
  # never includes them (`(a + b) * c` records `a + b` → `a - b`). Patched over the wider span,
  # the report would show `a - b * c` — a different program from the mutant that ran — and
  # `&(&1 > 2)` would become the unparseable `&&1 >= 2`. The parentheses belong to the context
  # the node sits in, so the range stops inside them, however many layers or however spaced.
  defp unparenthesized({form, meta, args}), do: {form, Keyword.delete(meta, :parens), args}
  defp unparenthesized(node), do: node

  # A sigil: `{:sigil_x, meta, [{:<<>>, _, segments}, modifiers]}`. The head also
  # admits a plain `call(<<…>>, [..])` of the same shape, so `sigil_range/3`
  # re-checks the `sigil_` atom name and returns the range untouched otherwise.
  defp correct(%Sourceror.Range{} = range, {sigil, meta, [{:<<>>, _, segments}, modifiers]})
       when is_atom(sigil) and is_list(modifiers) do
    sigil_range(range, Atom.to_string(sigil), meta, segments)
  end

  # An interpolated string: `{:<<>>, meta, segments}` carrying a `delimiter` meta
  # key. A real `<<…>>` bitstring has none, and ends just past its `>>`: Sourceror ranges one
  # that carries `end_of_expression` meta (the last expression of a clause body) one column
  # further, over the line break, so a patch there joined the next line onto this one.
  defp correct(%Sourceror.Range{} = range, {:<<>>, meta, segments}) when is_list(segments) do
    case {meta[:delimiter], meta[:closing]} do
      {nil, [_ | _] = closing} ->
        %{range | end: [line: closing[:line], column: closing[:column] + 2]}

      {delimiter, _closing} ->
        interpolated_range(range, delimiter, segments)
    end
  end

  # An interpolated charlist: `'a#{x}b'` parses to a `List.to_charlist` call whose
  # single argument is the segment list.
  defp correct(%Sourceror.Range{} = range, {{:., _, [List, :to_charlist]}, meta, [segments]})
       when is_list(segments) do
    interpolated_range(range, meta[:delimiter], segments)
  end

  # An interpolated quoted atom: `:"a#{x}b"` parses to an `:erlang.binary_to_atom`
  # call wrapping the segments in a `<<>>`; the delimiter rides on the call meta.
  # Written keyword-shorthand (`"k#{x}": v`, `format: :keyword`) it carries a trailing
  # colon that Sourceror's range stops short of — unlike a plain keyword key (`foo:`),
  # whose range includes it — so the colon is covered here and `Mutare.Site` renders
  # both diff sides in keyword form.
  defp correct(
         %Sourceror.Range{} = range,
         {{:., _, [:erlang, :binary_to_atom]}, meta, [{:<<>>, _, segments}, _encoding]}
       )
       when is_list(segments) do
    range = interpolated_range(range, meta[:delimiter], segments)

    if meta[:format] == :keyword,
      do: %{range | end: Keyword.update!(range.end, :column, &(&1 + 1))},
      else: range
  end

  defp correct(range, _node), do: range

  # The string-family analogue of `sigil_range/4`: the closing delimiter is the
  # quote itself, and the tokenizer collapses only its escape (`\"` → `"`), so the
  # trailing-segment count is exact for the same reason as in a sigil. A heredoc
  # fence (`"""`/`'''`) never needs an escaped quote at the tail and falls through,
  # as does a delimiter-less node (a real bitstring). Single-line only: Sourceror's
  # own end-column arithmetic for a multi-line tail is start-relative and off on its
  # own, so there is no stable base to correct against.
  defp interpolated_range(range, delimiter, segments) when delimiter in ["\"", "'"] do
    if range.start[:line] == range.end[:line] do
      case collapsed_closing_count(segments, delimiter) do
        0 -> range
        n -> %{range | end: Keyword.update!(range.end, :column, &(&1 + n))}
      end
    else
      range
    end
  end

  defp interpolated_range(range, _delimiter, _segments), do: range

  defp sigil_range(range, "sigil_" <> _, meta, segments) do
    close = close_delimiter(meta[:delimiter])

    # Single-line only: a multiline/heredoc sigil never escapes its delimiter, and
    # the end-column arithmetic below assumes the close sits on the start line.
    if close && range.start[:line] == range.end[:line] do
      case collapsed_closing_count(segments, close) do
        0 -> range
        n -> %{range | end: Keyword.update!(range.end, :column, &(&1 + n))}
      end
    else
      range
    end
  end

  defp sigil_range(range, _name, _meta, _segments), do: range

  # The character that *closes* a sigil, per delimiter. Elixir allows exactly these
  # eight single-char delimiters (the four paired ones plus four symmetric); a
  # heredoc `"""`/`'''` (or anything unexpected) returns `nil`, skipping correction.
  defp close_delimiter("("), do: ")"
  defp close_delimiter("["), do: "]"
  defp close_delimiter("{"), do: "}"
  defp close_delimiter("<"), do: ">"
  defp close_delimiter(d) when d in ["/", "|", "\"", "'"], do: d
  defp close_delimiter(_), do: nil

  # How many closing-delimiter escapes the tokenizer collapsed in the part of the
  # literal whose length feeds the end column: the binary (literal) segments after
  # the last interpolation — or all of them when there is none. In a *parseable*
  # sigil or string every bare closing-delimiter char in that text came from a
  # `\<close>` (an unescaped one would have ended the literal; Sourceror rejects
  # unescaped balanced pairs), so counting them is exact.
  defp collapsed_closing_count(segments, close) do
    segments
    |> Enum.reverse()
    |> Enum.take_while(&is_binary/1)
    |> Enum.reduce(0, fn part, acc -> acc + occurrences(part, close) end)
  end

  defp occurrences(string, char), do: length(String.split(string, char)) - 1
end
