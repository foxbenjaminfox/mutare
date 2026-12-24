defmodule Mutare.Transform.NodeRange do
  @moduledoc """
  `Sourceror.get_range/1`, corrected where its answer would corrupt a survivor's reported
  location or diff: surrounding parentheses, a leading parenthesized callee, a last argument
  that ends its node, a field, a clause's parenthesized arguments, a literal that
  spans lines, a bitstring's over-counted end, an escaped-delimiter under-count, and an
  empty single-quoted charlist, for which it has no answer.

  **Surrounding parentheses.** Sourceror extends a parenthesized node's range over the
  parentheses written around it. The text a `Mutare.Site` renders for that node never includes
  them — `(a + b) * c` records `a + b` → `a - b` — so patched over the wider span the report
  would show `a - b * c`, a different program from the mutant that ran, and `&(&1 > 2)` would
  become the unparseable `&&1 >= 2`. The parentheses belong to the context the node sits in, so
  `get/1` ranges the node without them, however many layers or however spaced. A parenthesized
  call that is a statement, `(abs(x))` on a line of its own, Sourceror ends at the statement's
  end, past the `)`; `get/1` ends it before its own innermost `)`.

  **A leading call on a parenthesized callee.** Sourceror ranges `(fn x -> x end).(1)` and
  `(a).b` from *inside* the callee's parentheses, and with them every node that begins with
  one. A whole-expression replacement over that span leaves the `(` behind —
  `(fn … end).(1) |> f()` → `nil` patched to the unparseable `(nil`. `get/1` starts the range at
  the earliest start down the node's left spine.

  **A last argument that ends its node.** An operator, and a call with no closing token of its
  own (`abs (x)`, `max a, (b)`, `def f(x), do: (x)`), end where their last argument ends, that
  argument's parentheses included. Sourceror stops inside them: `0 == (if x do … end)` is
  ranged to the `end`, and a replacement leaves the `)` behind. `get/1` takes the node's end
  from its last argument, down the right spine and through a trailing keyword list to its
  last value, until it meets a node that has a closing token. That end replaces Sourceror's,
  so a correction made to the argument reaches every node the argument ends.

  Two forms require the source. The parser discards the token of a placeholder
  like `&0x1` and, before Elixir 1.21, the innermost parentheses around a negation
  like `(!x)`.
  `Resolve.OperandPositions` recovers both in post-order so each operand's
  extent is known when looking for the next pair of parentheses.

  **A field.** Sourceror measures a field by inspecting its atom and deducting
  the colon. That loses a character in `row.true`, `row.false` and `row.nil`,
  whose atoms inspect without a colon. It can also lose the quotes in
  `row."Active"` or add escapes the author never wrote.

  **A clause's parenthesized arguments.** The parser records the parentheses around a `->`
  clause's arguments (`fn (a, b) -> a end`, `fn () -> 1 end`) under the key it uses for
  parentheses around a node, and none around a clause. They are part of the clause, which
  `get/1` begins at their `(`.

  **A literal that spans lines.** For a string, charlist, quoted atom or sigil whose text
  breaks after its last interpolation, Sourceror adds the last line's length to the column
  the literal *started* at: `"a⏎b"` written at column 9 is ended at column 11 of a line two
  characters long, and a patch over that range takes whatever follows the literal, or the
  line break. The closing delimiter stands on the last line, so `get/1` counts the end from
  column 1 there. An interpolated heredoc Sourceror ends at column 4, as if its closing fence
  were never indented; `get/1` ends it past the fence.

  **An empty single-quoted charlist.** Sourceror has no range for `''`, so none for a node
  that begins or ends with it (`x == ''`, `'' ++ rest`), and it raises for a clause whose
  body it is. `get/1` ranges it over its two quotes, as Sourceror ranges every other quoted
  charlist, and an empty `'''` heredoc to its closing fence.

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
  three container shapes, and to a quoted atom with no interpolation. Sourceror
  counts the escaped quotes of a non-interpolated string itself, and a heredoc
  never escapes its fence. Where the literal spans lines the count covers the
  text of its last line.

  Only `Mutare.Report` reads the range, so the quirk is invisible at runtime:
  the metamutant is built from the AST, never the range. It corrupts only a
  surviving mutant's rendered location — the human diff, and the `endColumn` the
  machine reporters emit (`Mutare.Report.Json` / `Mutare.Report.Sarif`).
  See NOTES "A replacement is rendered without its context" and "Report diff fidelity for
  interpolated strings that escape the quote".
  """

  alias Mutare.Report.Columns

  @written_end Mutare.Transform.MetaKeys.written_end_key()
  # The source's columns and the parser's comments are each read on first use.
  # Only positions survive on the AST.
  @typep source ::
           {String.t() | Columns.t() | nil, (-> Macro.t()) | %{pos_integer() => String.t()}}

  @doc false
  @spec restore_positions(Macro.t(), source()) :: {Macro.t(), source()}
  def restore_positions(node, {nil, _} = source), do: {node, source}

  def restore_positions(node, {text, comments} = source) do
    case lost_position(node) do
      :placeholder ->
        columns = columns(text)
        {restore_placeholder(node, columns), {columns, comments}}

      {:negation, negation} ->
        restore_parens(node, negation, {columns(text), comments})

      nil ->
        {node, source}
    end
  end

  # A position's column is the tokenizer's, which is no offset into its line: the source
  # is read at one through `Mutare.Report.Columns`, in bytes, and a position found there
  # is recorded as the column the tokenizer gives it.
  defp columns(source) when is_binary(source), do: Columns.new(source)
  defp columns(columns), do: columns

  # A standalone collector may have only the AST. Follow the same spines
  # that supply the range, stopping at a recorded pair of parentheses.
  @doc false
  @spec known_range?(Macro.t()) :: boolean()
  def known_range?(node), do: known_start?(node) and known_end?(node)

  defp known_start?(node) do
    case left_child(Mutare.Transform.WrittenPipe.written(node) || node) do
      nil ->
        true

      child ->
        surrounding_parens(child) != [] or
          (not match?({:negation, _}, lost_position(child)) and known_start?(child))
    end
  end

  defp known_end?({_, meta, _} = node) when is_list(meta) do
    cond do
      meta[@written_end] ->
        true

      lost_position(node) ->
        false

      child = right_child(Mutare.Transform.WrittenPipe.written(node) || node) ->
        Enum.any?(surrounding_parens(child), & &1[:closing]) or known_end?(child)

      true ->
        true
    end
  end

  defp known_end?(_node), do: true

  defp lost_position({:&, _, [index]}) when is_integer(index), do: :placeholder

  # A synthetic block around `!`, `not` or `not in` stands for one pair of
  # parentheses. Further layers already have their own positions.
  defp lost_position({:__block__, meta, [{op, _, [_]} = negation]}) when op in [:not, :!] do
    unless meta[:line] || meta[:parens], do: {:negation, negation}
  end

  defp lost_position(_node), do: nil

  # The parser has already read one integer adjacent to the ampersand.
  # Measure its token (base prefix and separators included) without parsing
  # it again. A spaced or parenthesized integer keeps its own :token.
  defp restore_placeholder({_, meta, _} = node, columns) do
    with line when is_integer(line) <- meta[:line],
         start = [line: line, column: meta[:column]],
         {from, from} = Columns.offsets(columns, %{start: start, end: start}),
         [{0, width}] <-
           Regex.run(~r/\A&[0-9][0-9a-zA-Z_]*/, rest(columns, line, from), return: :index) do
      put_end(node, line, meta[:column] + width)
    else
      _ -> node
    end
  end

  # Restore the parser's usual :parens entry so both spines see the same
  # pair. A comparison such as (!a) == (!b) needs both outer edges.
  defp restore_parens(node, negation, {columns, _} = source) do
    with [_ | _] = start <- leading_start(negation),
         [_ | _] = finish <- trailing_end(negation),
         {from, to} = Columns.offsets(columns, %{start: start, end: finish}),
         {:ok, closing} <- closing_paren(columns, finish[:line], to),
         prefix = binary_part(Columns.line(columns, start[:line]), 0, from),
         {:ok, opening, source} <- opening_paren(source, start[:line], prefix) do
      parens = [closing: position(columns, closing)] ++ position(columns, opening)
      {Macro.update_meta(node, &Keyword.put(&1, :parens, parens)), source}
    else
      _ -> {node, source}
    end
  end

  defp position(columns, {line, byte}),
    do: [line: line, column: Columns.column(columns, line, byte)]

  defp rest(columns, line, byte) do
    text = Columns.line(columns, line)
    binary_part(text, byte, byte_size(text) - byte)
  end

  defp put_end({form, meta, args}, line, column),
    do: {form, [{@written_end, [line: line, column: column]} | meta], args}

  # `prefix` is what its line holds before the operand. The parenthesis is the last thing
  # before it but whitespace, a statement terminator, comments and escaped line breaks.
  defp opening_paren({columns, comments} = source, line, prefix) do
    trimmed =
      prefix |> String.trim_trailing() |> String.replace_suffix(";", "") |> String.trim_trailing()

    cond do
      String.ends_with?(trimmed, "(") ->
        {:ok, {line, byte_size(trimmed) - 1}, source}

      trimmed == "" and line > 1 ->
        previous = columns |> Columns.line(line - 1) |> String.replace_suffix("\r", "")
        {code, comments} = before_comment(previous, line - 1, comments)
        opening_paren({columns, comments}, line - 1, String.replace_suffix(code, "\\", ""))

      true ->
        :error
    end
  end

  # Only when crossing a line with a possible comment do we need the
  # parser's reading of '#'. It may be inside a string before the opener.
  defp before_comment(text, line, comments) when is_map(comments) do
    {String.replace_suffix(text, Map.get(comments, line, ""), ""), comments}
  end

  defp before_comment(text, line, tree) do
    if String.contains?(text, "#") do
      {_, comments} = Sourceror.Comments.extract_comments(tree.())
      before_comment(text, line, Map.new(comments, &{&1.line, &1.text}))
    else
      {text, tree}
    end
  end

  # Skip whitespace, a statement terminator, comments and escaped line
  # breaks. A parenthesis in a comment is never a delimiter.
  defp closing_paren(columns, line, byte) do
    if line > Columns.line_count(columns) do
      :error
    else
      rest = rest(columns, line, byte)
      trimmed = rest |> String.trim_leading() |> String.replace_prefix(";", "")
      trimmed = String.trim_leading(trimmed)

      cond do
        String.starts_with?(trimmed, ")") ->
          {:ok, {line, byte + byte_size(rest) - byte_size(trimmed)}}

        trimmed in ["", "\\", "\\\r"] or String.starts_with?(trimmed, "#") ->
          closing_paren(columns, line + 1, 0)

        true ->
          :error
      end
    end
  end

  @doc "Like `Sourceror.get_range/1`, with the corrections the moduledoc lists."
  @spec get(Macro.t()) :: Sourceror.Range.t() | nil
  def get(node) do
    # A call written as a pipe stands where the whole `left |> stage` stood, and so does every
    # such call down the node's spines (`Mutare.Transform.WrittenPipe`); read as the call, each
    # would range from its head, leaving the `left |>` out. The same walk gives an empty
    # charlist a form Sourceror ranges (`rangeable/1`).
    node = Macro.prewalk(node, &rangeable(Mutare.Transform.WrittenPipe.written(&1) || &1))

    node
    |> own_range()
    |> from_leading_parenthesis(node)
    |> to_trailing_parenthesis(node)
    |> correct(node)
  end

  @doc false
  # An empty single-quoted charlist: `''`, or a `'''` heredoc with no line. Sourceror ranges
  # a quoted charlist as the string of its characters between the same quotes, and leaves out
  # the one with no characters. It answers `nil` for that node and for every node that begins
  # or ends with it (`x == ''`), and raises for a clause whose body it is (`_ -> ''`). So the
  # node is ranged as the empty string between its quotes, which is Sourceror's own rule.
  # `Mutare.Manifest` parses the metamutant's through here too.
  @spec rangeable(Macro.t()) :: Macro.t()
  def rangeable({:__block__, meta, [[]]} = node) do
    if meta[:delimiter] in ["'", "'''"], do: {:__block__, meta, [""]}, else: node
  end

  def rangeable(node), do: node

  # The node's range inside the parentheses written around it (`unparenthesized/1`).
  # Dropping the `:parens` meta is not enough for a call that is a statement: Sourceror ends
  # it at its `:end_of_expression`, which lies past the `)`. `(abs(x))` on a line of its own
  # was ranged `abs(x))`, so a replacement took the closing parenthesis and left the opening
  # one. The end is therefore held before the node's innermost `)`.
  defp own_range(node) do
    node
    |> unparenthesized()
    |> Sourceror.get_range()
    |> from_argument_parenthesis(node)
    |> before_own_closing(node)
  end

  defp before_own_closing(%Sourceror.Range{} = range, node) do
    closings =
      for parens <- surrounding_parens(node), closing = parens[:closing], do: position_of(closing)

    %{range | end: Enum.min_by([range.end | closings], &position/1)}
  end

  defp before_own_closing(nil, _node), do: nil

  # The parentheses written around a node: one `:parens` entry per layer. A `->` is the
  # exception. The parser records no parentheses around a clause (`(a -> b)` in a typespec
  # has none), and keeps the ones around its *arguments* under the same key:
  # `fn (a, b) -> a end`, `fn () -> 1 end`. Read as the clause's own, they would end it at
  # the arguments' `)`.
  defp surrounding_parens({:->, _meta, _args}), do: []

  defp surrounding_parens({_form, meta, _args}) when is_list(meta),
    do: Keyword.get_values(meta, :parens)

  defp surrounding_parens(_node), do: []

  # A clause begins at the `(` of its parenthesized arguments. Sourceror starts it at the
  # first argument, inside them, or at the `->` where there is none.
  defp from_argument_parenthesis(%Sourceror.Range{} = range, {:->, meta, _args}) do
    openings = meta |> Keyword.get_values(:parens) |> Enum.map(&position_of/1)
    %{range | start: Enum.min_by([range.start | openings], &position/1)}
  end

  defp from_argument_parenthesis(range, _node), do: range

  defp position_of(meta), do: [line: meta[:line], column: meta[:column]]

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
    # `fn`), so the node's own layers are read from its meta.
    openings = node |> surrounding_parens() |> Enum.map(&position_of/1)

    [own, leading_start(left_child(node)) | openings]
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(&position/1, fn -> nil end)
  end

  defp leading_start(_node), do: nil

  # The child a node's source text begins with, where that is not the node's own head.
  # In `receiver[key]` the parser supplies Access.get and puts the receiver in argument 0.
  defp left_child({{:., _, [Access, :get]}, _, [receiver, _key]}), do: receiver

  defp left_child({{:., _dot_meta, [left | _name]}, _meta, args}) when is_list(args), do: left

  # `left not in right` is parsed as `not(in(left, right))`, but the `not`
  # metadata starts after the left operand. Its source begins at the membership.
  # For prefix `not (left in right)`, the earlier prefix still wins.
  defp left_child({:not, _meta, [{:in, _, _} = membership]}), do: membership

  defp left_child({:..//, _meta, [first, _last, _step]}), do: first

  defp left_child({operator, _meta, [left, _right]}) when is_atom(operator),
    do: if(Macro.operator?(operator, 2), do: left)

  defp left_child(_node), do: nil

  defp position(start), do: {start[:line], start[:column]}

  # The mirror image, at the other end: a node ends where its rightmost piece ends, that piece's
  # own parentheses included. `0 == (if x do … end)` is ranged to the `end`, inside the `)`, so a
  # replacement of the comparison left it behind (`if false) do`).
  #
  # A node with no closing token of its own *is* ended by its last argument, so that
  # argument's end replaces Sourceror's and is not merely allowed to extend it: Sourceror
  # derives the node's end from the same argument, and where it ends that argument too far
  # right (a literal that spans lines, `closing_end/4`) the node inherits the excess.
  defp to_trailing_parenthesis(%Sourceror.Range{} = range, node) do
    case trailing_end(right_child(node)) do
      nil -> range
      finish -> %{range | end: finish}
    end
  end

  defp to_trailing_parenthesis(nil, _node), do: nil

  defp trailing_end({_form, meta, _args} = node) when is_list(meta) do
    inner =
      with nil <- meta[@written_end],
           nil <- trailing_end(right_child(node)),
           %Sourceror.Range{end: finish} <- node |> own_range() |> correct(node) do
        finish
      end

    # A range's end is exclusive: one column past the `)`.
    closings =
      for parens <- surrounding_parens(node),
          closing = parens[:closing],
          do: [line: closing[:line], column: closing[:column] + 1]

    [inner | closings]
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&position/1, fn -> nil end)
  end

  defp trailing_end(_node), do: nil

  # The argument that ends a node: the last one of an operator or of a call with no closing
  # token, through a trailing keyword list to its last value (the `do:` body of
  # `def f(1), do: abs (1)`). A node with a closing token ends there, whatever it holds.
  #
  # Three nodes are ended by no argument, because the parser made their last one up. A clause
  # with no body (`a ->`) is given a `nil` at the arrow's own position. An interpolation is
  # `to_string(x) :: binary`, the `binary` standing where the `#{` does, and ends at its `}`.
  # The segments of a quoted atom or a sigil are a `<<>>` with no delimiter of its own.
  defp right_child({:->, meta, [_arguments, {:__block__, body_meta, [nil]}]} = clause) do
    if position(meta) == position(body_meta), do: nil, else: last_child(clause)
  end

  defp right_child({:"::", _meta, [{{:., _, [Kernel, :to_string]}, _, _}, {:binary, _, _}]}),
    do: nil

  defp right_child({:<<>>, _meta, _segments}), do: nil
  defp right_child(node), do: last_child(node)

  defp last_child({_form, meta, [_ | _] = args}) do
    unless meta[:closing] || meta[:end] || meta[:delimiter] do
      last_argument(List.last(args))
    end
  end

  defp last_child(_node), do: nil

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

  defp correct(%Sourceror.Range{} = range, {:&, meta, [index]}) when is_integer(index),
    do: %{range | end: meta[@written_end] || range.end}

  defp correct(%Sourceror.Range{} = range, {{:., _, [_, field]}, meta, []}) when is_atom(field) do
    if meta[:no_parens] do
      %{range | end: field_end(meta, Atom.to_string(field), meta[:delimiter])}
    else
      range
    end
  end

  # A sigil: `{:sigil_x, meta, [{:<<>>, _, segments}, modifiers]}`. The head also
  # admits a plain `call(<<…>>, [..])` of the same shape, so `sigil_range/4`
  # re-checks the `sigil_` atom name and returns the range untouched otherwise.
  defp correct(%Sourceror.Range{} = range, {sigil, meta, [{:<<>>, _, segments}, modifiers]})
       when is_atom(sigil) and is_list(modifiers) do
    sigil_range(range, Atom.to_string(sigil), meta, {segments, length(modifiers)})
  end

  # An interpolated string: `{:<<>>, meta, segments}` carrying a `delimiter` meta
  # key. A real `<<…>>` bitstring has none, and ends just past its `>>`: Sourceror ranges one
  # that carries `end_of_expression` meta (the last expression of a clause body) one column
  # further, over the line break, so a patch there joined the next line onto this one.
  defp correct(%Sourceror.Range{} = range, {:<<>>, meta, segments}) when is_list(segments) do
    case {meta[:delimiter], meta[:closing]} do
      {nil, [_ | _] = closing} ->
        %{range | end: [line: closing[:line], column: closing[:column] + 2]}

      {_delimiter, _closing} ->
        interpolated_range(range, meta, segments)
    end
  end

  # An interpolated charlist: `'a#{x}b'` parses to a `List.to_charlist` call whose
  # single argument is the segment list.
  defp correct(%Sourceror.Range{} = range, {{:., _, [List, :to_charlist]}, meta, [segments]})
       when is_list(segments) do
    interpolated_range(range, meta, segments)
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
    range |> interpolated_range(meta, segments) |> keyword_colon(meta)
  end

  # A string, charlist or quoted atom with no interpolation. Sourceror ranges a string or
  # charlist on one line rightly, counting its escaped quotes itself. It does not count a
  # quoted atom's, nor range any of the three rightly over several lines (`closing_end/4`).
  defp correct(%Sourceror.Range{} = range, {:__block__, meta, [literal]})
       when is_binary(literal) or is_atom(literal) or is_list(literal) do
    with quote when quote in ["\"", "'"] <- meta[:delimiter],
         text = literal_text(literal),
         true <- is_atom(literal) or String.contains?(text, "\n") do
      # Sourceror already counts a static key's colon on one line. Only the
      # last column rebuilt after a line break needs to include it again.
      suffix = if meta[:format] == :keyword, do: 1, else: 0
      closing_end(range, text, quote, suffix)
    else
      _ -> range
    end
  end

  defp correct(range, _node), do: range

  defp field_end(meta, name, nil),
    do: [line: meta[:line], column: meta[:column] + String.length(name)]

  # As in a quoted atom, the tokenizer has collapsed each escaped delimiter.
  defp field_end(meta, name, quote) do
    lines = String.split(name, "\n")
    last = List.last(lines)
    line = meta[:line] + length(lines) - 1

    start = if line == meta[:line], do: meta[:column] + 1, else: 1

    [line: line, column: start + String.length(last) + occurrences(last, quote) + 1]
  end

  defp literal_text(literal) when is_binary(literal), do: literal
  defp literal_text(literal) when is_atom(literal), do: Atom.to_string(literal)
  defp literal_text(literal) when is_list(literal), do: List.to_string(literal)

  # Only a quoted atom is written in keyword form, and its colon follows the closing quote.
  defp keyword_colon(range, meta) do
    if meta[:format] == :keyword,
      do: %{range | end: Keyword.update!(range.end, :column, &(&1 + 1))},
      else: range
  end

  # The string-family analogue of `sigil_range/4`: the closing delimiter is the quote itself,
  # and the tokenizer collapses only its escape (`\"` → `"`). A heredoc never needs an
  # escaped quote at its tail, and ends at its closing fence, which stands alone on its line
  # after the heredoc's indentation: Sourceror ends an interpolated one at column 4, as if
  # it were never indented. A delimiter-less node (a real bitstring) falls through.
  defp interpolated_range(range, meta, segments) do
    case meta[:delimiter] do
      quote when quote in ["\"", "'"] ->
        closing_end(range, tail(segments), quote, 0)

      fence when fence in [~S/"""/, ~S/'''/] ->
        column = (meta[:indentation] || 0) + String.length(fence) + 1
        %{range | end: [line: range.end[:line], column: column]}

      _other ->
        range
    end
  end

  defp sigil_range(range, "sigil_" <> _, meta, {segments, modifiers}) do
    # A heredoc sigil never escapes its fence, and Sourceror ends it rightly.
    case close_delimiter(meta[:delimiter]) do
      nil -> range
      close -> closing_end(range, tail(segments), close, modifiers)
    end
  end

  defp sigil_range(range, _name, _meta, _contents), do: range

  # The text whose length decides where a literal ends: what stands between its last
  # interpolation (or, with none, its opening delimiter) and its closing one. An
  # interpolation records where its `}` stands, so nothing before it is needed.
  defp tail(segments) do
    segments
    |> Enum.reverse()
    |> Enum.take_while(&is_binary/1)
    |> Enum.reverse()
    |> Enum.join()
  end

  # Where a literal ends, given its `tail/1`, the character that closes it and how many
  # characters follow that (a sigil's modifiers or a static keyword key's colon).
  #
  # The tokenizer stores the tail raw, except that it collapses an escaped closing delimiter
  # (`\"` → `"`, `\/` → `/`, `\}` → `}`), one character for two in the source. In a
  # *parseable* literal every bare closing character in the tail came from such an escape
  # (an unescaped one would have ended the literal), so counting them is exact.
  #
  # With the tail on one line, Sourceror's end is right but for those escapes: it starts
  # from the last interpolation's recorded `}`, or from the literal's own start. With a line
  # break in the tail it is not: Sourceror adds the last line's length to the *start*
  # column, so `"a⏎b"` written at column 9 was ended at column 11 of a line two characters
  # long. The closing delimiter stands on that last line, after its text, so the end is
  # counted from column 1 there and owes nothing to where the literal began.
  defp closing_end(range, tail, close, suffix) do
    case String.split(tail, "\n") do
      [line] ->
        %{range | end: Keyword.update!(range.end, :column, &(&1 + occurrences(line, close)))}

      lines ->
        last = List.last(lines)
        # 1-based, past the closing delimiter, and exclusive.
        column = String.length(last) + occurrences(last, close) + 2 + suffix
        %{range | end: [line: range.end[:line], column: column]}
    end
  end

  # The character that *closes* a sigil, per delimiter. Elixir allows exactly these
  # eight single-char delimiters (the four paired ones plus four symmetric); a
  # heredoc `"""`/`'''` (or anything unexpected) returns `nil`, skipping correction.
  defp close_delimiter("("), do: ")"
  defp close_delimiter("["), do: "]"
  defp close_delimiter("{"), do: "}"
  defp close_delimiter("<"), do: ">"
  defp close_delimiter(d) when d in ["/", "|", "\"", "'"], do: d
  defp close_delimiter(_), do: nil

  defp occurrences(string, char), do: length(String.split(string, char)) - 1
end
