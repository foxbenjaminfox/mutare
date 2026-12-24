defmodule Mutare.Report.Columns do
  @moduledoc false

  # Where a source position is in its line, in bytes.
  #
  # A range's columns are not one unit. Its start is a token's, as Elixir's tokenizer counted
  # it: one column for each code point of code, and inside a string, charlist, quoted atom or
  # sigil one for each grapheme its scanner clusters, starting afresh after the opening
  # delimiter, after an interpolation, after an escaped delimiter or `\#{`, after a backslash
  # and after a heredoc line's indentation. Its end is that of its last token, which
  # `Mutare.Transform.NodeRange` has from the token's closing delimiter where it has one and
  # otherwise counts, as Sourceror does, in graphemes of the token's text from where the token
  # starts. Slicing a line by graphemes, as `Sourceror.patch_string/2` and `String.slice/3` do,
  # agrees with neither on a line that holds a grapheme of several code points: `{किताब, 1}`
  # puts the `1` at column 9, the seventh grapheme.
  #
  # So a line with such a grapheme gets *anchors*: the byte each of its tokens starts at.
  # Code is one column to the code point, which places every token after the one before it.
  # Past a literal's text that no longer holds, so the text is read as the tokenizer reads it:
  # `literal/4` is `elixir_interpolation:extract/6` replayed over the source, and it takes the
  # column of each interpolation from the tokenizer's own tokens, counting none itself but the
  # one a literal ends at. `columns_property_test.exs` checks the replay against the tokenizer
  # on generated lines.
  #
  # A start is then its token's anchor. An end is read from the last anchor before it: that many
  # graphemes on, which is how it was counted, or where that anchor is a literal's text, the
  # literal's end. A position inside a literal's text is therefore no position `offsets/2`
  # answers for on such a line; no range Mutare records has one. A line whose graphemes are all
  # single code points has no anchors and needs none: there every count is the same.

  @beyond_ascii ~r/[^\x00-\x7f]/

  @enforce_keys [:lines, :anchors]
  defstruct [:lines, :anchors]

  @typep anchor ::
           {column :: pos_integer(), byte :: non_neg_integer(),
            :token | {:literal, finish :: non_neg_integer()}}
  @typedoc "A `Sourceror.Range`, or a map with its `:start` and `:end`."
  @type range :: %{:start => keyword(), :end => keyword(), optional(atom()) => term()}

  @opaque t :: %__MODULE__{
            lines: tuple(),
            anchors: %{optional(pos_integer()) => [anchor()]}
          }

  @doc """
  Reads `source` for the positions on `lines` (1-based line numbers, or `:all`).
  """
  @spec new(String.t(), [pos_integer()] | :all) :: t()
  def new(source, lines \\ :all) do
    text = source |> String.split("\n") |> List.to_tuple()

    asked =
      case lines do
        :all -> 1..tuple_size(text)//1
        lines -> lines
      end

    # Most source is ASCII, and is not looked at line by line.
    anchors =
      if Regex.match?(@beyond_ascii, source) and Enum.any?(asked, &clustered?(elem(text, &1 - 1))),
        do: anchors(source, text),
        else: %{}

    %__MODULE__{lines: text, anchors: anchors}
  end

  @doc "The text of a 1-based line, without its line feed."
  @spec line(t(), pos_integer()) :: String.t()
  def line(%__MODULE__{lines: lines}, number), do: elem(lines, number - 1)

  @doc "How many lines the source has."
  @spec line_count(t()) :: pos_integer()
  def line_count(%__MODULE__{lines: lines}), do: tuple_size(lines)

  @doc """
  The column the tokenizer gives a token that starts at `byte` of a 1-based line: the
  inverse of a start's offset, for a position found by reading the source.
  """
  @spec column(t(), pos_integer(), non_neg_integer()) :: pos_integer()
  def column(%__MODULE__{anchors: anchors} = columns, line, byte) do
    anchors
    |> Map.get(line, [])
    |> Enum.take_while(fn {_column, start, _} -> start <= byte end)
    |> List.last({1, 0, :token})
    |> column_after(line(columns, line), byte)
  end

  # Code since the last anchor is one column to the code point, as in `place/3`.
  defp column_after({at, from, _}, text, byte) when is_integer(at),
    do: at + (text |> binary_part(from, byte - from) |> String.to_charlist() |> length())

  @doc "The byte of the source a 1-based line starts at."
  @spec line_start(t(), pos_integer()) :: non_neg_integer()
  def line_start(%__MODULE__{lines: lines}, number) do
    Enum.reduce(1..(number - 1)//1, 0, &(byte_size(elem(lines, &1 - 1)) + 1 + &2))
  end

  @doc """
  The bytes of their lines that precede a range's start and its end.
  """
  @spec offsets(t(), range()) :: {non_neg_integer(), non_neg_integer()}
  def offsets(%__MODULE__{} = columns, %{start: start, end: finish}) do
    from = start_offset(columns, start)

    # An insertion has no last token to end at.
    if start[:line] == finish[:line] and start[:column] == finish[:column] do
      {from, from}
    else
      {from, end_offset(columns, finish)}
    end
  end

  @doc """
  The range with its columns counted in UTF-16 code units of their lines, 1-based: the unit
  of a SARIF region and of the report viewer, which reads its source as a JavaScript string.
  """
  @spec utf16(t(), range()) :: %{start: keyword(), end: keyword()}
  def utf16(%__MODULE__{} = columns, %{start: start, end: finish} = range) do
    {from, to} = offsets(columns, range)

    %{
      start: [line: start[:line], column: utf16_column(columns, start[:line], from)],
      end: [line: finish[:line], column: utf16_column(columns, finish[:line], to)]
    }
  end

  defp utf16_column(columns, line, bytes) do
    prefix = columns |> line(line) |> binary_part(0, bytes)
    1 + div(byte_size(:unicode.characters_to_binary(prefix, :utf8, :utf16)), 2)
  end

  defp start_offset(columns, position) do
    column = position[:column]

    case around(columns, position, &<=/2) do
      {{^column, byte, _}, _later} -> byte
      {anchor, later} -> graphemes_on(columns, position, anchor, later)
    end
  end

  defp end_offset(columns, position) do
    case around(columns, position, &</2) do
      {{_column, _byte, {:literal, finish}}, _later} -> finish
      {anchor, later} -> graphemes_on(columns, position, anchor, later)
    end
  end

  # The last anchor of the position's line that `before?` it, and the one after that.
  defp around(%__MODULE__{anchors: anchors}, position, before?) do
    column = position[:column]

    anchors
    |> Map.get(position[:line], [])
    |> Enum.split_while(fn {at, _, _} -> before?.(at, column) end)
    |> then(fn {before, later} -> {List.last(before) || {1, 0, :token}, List.first(later)} end)
  end

  # No token starts between the two anchors, so nothing a range ends at lies past the second.
  defp graphemes_on(columns, position, {column, byte, _}, later) do
    text = line(columns, position[:line])
    rest = binary_part(text, byte, byte_size(text) - byte)
    reached = byte + clusters_size(rest, position[:column] - column, 0)

    case later do
      {_, limit, _} -> min(reached, limit)
      nil -> reached
    end
  end

  defp clusters_size(_rest, 0, size), do: size
  defp clusters_size("", _count, size), do: size

  defp clusters_size(rest, count, size) do
    {cluster, rest} = cluster(rest)
    clusters_size(rest, count - 1, size + cluster)
  end

  defp cluster(text) do
    [_cluster | rest] = :unicode_util.gc(text)
    {byte_size(text) - byte_size(rest), rest}
  end

  # A line needs anchors when some grapheme of it is several code points: only then can a
  # count of columns, of graphemes and of code points differ.
  defp clustered?(text) do
    Regex.match?(@beyond_ascii, text) and String.length(text) != length(String.to_charlist(text))
  end

  # The whole file is tokenized, for a literal that spans lines. Names stay binaries, so that
  # reading a report interns no atom of the source.
  defp anchors(source, lines) do
    opts = [unescape: false, static_atoms_encoder: fn name, _meta -> {:ok, name} end]

    {:ok, _line, _column, _warnings, tokens, _terminators} =
      :elixir_tokenizer.tokenize(String.to_charlist(source), 1, opts)

    clustered =
      for number <- 1..tuple_size(lines)//1,
          clustered?(elem(lines, number - 1)),
          into: MapSet.new(),
          do: number

    tokens
    |> Enum.reverse()
    |> Enum.reduce(%{lines: lines, clustered: clustered, anchors: %{}}, &token/2)
    |> Map.fetch!(:anchors)
    |> Map.new(fn {line, anchors} -> {line, Enum.reverse(anchors)} end)
  end

  defp token(token, state) do
    {line, column, _} = elem(token, 1)
    byte = place(state, line, column)
    state = anchor(state, line, {column, byte, :token})

    case opening(rest(state, line, byte)) do
      nil -> state
      literal -> literal(state, literal, {line, column, byte}, interpolations(token))
    end
  end

  # What the source holds where a token starts says whether it is a literal: no other token
  # begins with a quote, with a colon and a quote, or with a tilde and a letter. That reads
  # the same on every Elixir, where the token's own shape does not.
  defp opening(<<quote, quote, quote, _::binary>>) when quote in [?", ?'],
    do: %{open: 3, close: <<quote, quote, quote>>, interpolates?: true, kind: :heredoc}

  defp opening(<<quote, _::binary>>) when quote in [?", ?'],
    do: %{open: 1, close: <<quote>>, interpolates?: true, kind: :string}

  defp opening(<<?:, quote, _::binary>>) when quote in [?", ?'],
    do: %{open: 2, close: <<quote>>, interpolates?: true, kind: :atom}

  defp opening(<<?~, letter, rest::binary>>) when letter in ?a..?z,
    do: sigil(rest, 2, true)

  defp opening(<<?~, letter, rest::binary>>) when letter in ?A..?Z do
    name = run_size(rest, &(&1 in ?A..?Z or &1 in ?0..?9))
    sigil(binary_part(rest, name, byte_size(rest) - name), 2 + name, false)
  end

  defp opening(_code), do: nil

  defp sigil(<<quote, quote, quote, _::binary>>, open, interpolates?) when quote in [?", ?'] do
    %{
      open: open + 3,
      close: <<quote, quote, quote>>,
      interpolates?: interpolates?,
      kind: :sigil_heredoc
    }
  end

  defp sigil(<<delimiter, _::binary>>, open, interpolates?) do
    close =
      case delimiter do
        ?( -> ")"
        ?[ -> "]"
        ?{ -> "}"
        ?< -> ">"
        same -> <<same>>
      end

    %{open: open + 1, close: close, interpolates?: interpolates?, kind: :sigil}
  end

  # A literal's parts are its texts and its interpolations: where each starts, where its `}`
  # is, and the tokens between.
  defp interpolations(token) do
    for parts <- Tuple.to_list(token),
        is_list(parts),
        {{_, _, _}, {_, _, _}, tokens} = interpolation <- parts,
        is_list(tokens),
        do: interpolation
  end

  # A heredoc's text starts on the next line: the opening fence ends its own.
  defp literal(state, %{kind: kind} = literal, {line, _column, _byte}, interpolations)
       when kind in [:heredoc, :sigil_heredoc],
       do: next_line(state, literal, line, interpolations)

  defp literal(state, literal, {line, column, byte}, interpolations) do
    at = {line, column + literal.open, byte + literal.open}
    text(state, literal, at, at, interpolations)
  end

  # `elixir_interpolation:extract/6`, clause for clause, over the text from `at`. `run` is where
  # the text since the last delimiter, interpolation or line break started.
  defp text(state, literal, {line, column, byte} = at, run, interpolations) do
    rest = rest(state, line, byte)
    close = literal.close
    closes? = literal.kind in [:string, :atom, :sigil]
    interpolates? = literal.interpolates?

    cond do
      rest in ["", "\r", "\\", "\\\r"] ->
        state |> run(run, :token) |> next_line(literal, line, interpolations)

      closes? and String.starts_with?(rest, close) ->
        finish(state, literal, run, {line, column + 1, byte + byte_size(close)}, interpolations)

      String.starts_with?(rest, "\\" <> close) ->
        size = 1 + byte_size(close)
        text(state, literal, {line, column + size, byte + size}, run, interpolations)

      interpolates? and String.starts_with?(rest, "\\\#{") ->
        text(state, literal, {line, column + 3, byte + 3}, run, interpolations)

      interpolates? and String.starts_with?(rest, "\#{") ->
        interpolation(state, literal, at, run, interpolations)

      String.starts_with?(rest, "\\") ->
        {size, _rest} = cluster(binary_part(rest, 1, byte_size(rest) - 1))
        text(state, literal, {line, column + 2, byte + 1 + size}, run, interpolations)

      true ->
        {size, _rest} = cluster(rest)
        text(state, literal, {line, column + 1, byte + size}, run, interpolations)
    end
  end

  defp rest(state, line, byte) do
    whole = elem(state.lines, line - 1)
    binary_part(whole, byte, byte_size(whole) - byte)
  end

  # The column an interpolation starts at and the place of its `}` are the tokenizer's, in
  # the literal's token. Its line is checked against the one the replay reached.
  defp interpolation(state, literal, {line, _column, byte}, run, interpolations) do
    [{{^line, column, _}, {end_line, end_column, _}, tokens} | interpolations] = interpolations

    state =
      state
      |> run(run, :token)
      |> anchor(line, {column, byte, :token})
      |> then(&Enum.reduce(tokens, &1, fn token, state -> token(token, state) end))

    closing = place(state, end_line, end_column)
    at = {end_line, end_column + 1, closing + 1}
    state = anchor(state, end_line, {end_column, closing, :token})
    text(state, literal, at, at, interpolations)
  end

  # A heredoc ends at a fence that follows only indentation. No column of its text is counted:
  # its interpolations bring theirs, and the fence is on a line of its own.
  defp next_line(state, %{kind: kind} = literal, line, interpolations)
       when kind in [:heredoc, :sigil_heredoc] do
    indent = run_size(rest(state, line + 1, 0), &(&1 in [?\s, ?\t]))
    at = {line + 1, 1, 0}

    if String.starts_with?(rest(state, line + 1, indent), literal.close) do
      finish(state, literal, at, {line + 1, indent + 4, indent + 3}, interpolations)
    else
      text(state, literal, at, at, interpolations)
    end
  end

  defp next_line(state, literal, line, interpolations) do
    at = {line + 1, 1, 0}
    text(state, literal, at, at, interpolations)
  end

  # A literal ends past what trails its closing delimiter: a sigil's modifiers, or the colon
  # that makes a quoted string a keyword key.
  defp finish(state, literal, run, {line, column, byte}, []) do
    trailing =
      case {literal.kind, rest(state, line, byte)} do
        {kind, rest} when kind in [:sigil, :sigil_heredoc] ->
          run_size(rest, &(&1 in ?a..?z or &1 in ?A..?Z or &1 in ?0..?9))

        {:string, <<?:, space, _::binary>>} when space in [?\s, ?\t, ?\r] ->
          1

        {:string, ":"} ->
          1

        _ ->
          0
      end

    ended = {:literal, byte + trailing}
    state |> run(run, ended) |> anchor(line, {column, byte, ended})
  end

  # The bytes of the run of ASCII characters `text` starts with that `member?` takes.
  defp run_size(text, member?, size \\ 0)

  defp run_size(<<char, rest::binary>>, member?, size) do
    if member?.(char), do: run_size(rest, member?, size + 1), else: size
  end

  defp run_size("", _member?, size), do: size

  defp run(state, {line, column, byte}, tag), do: anchor(state, line, {column, byte, tag})

  # Anchors are kept for the lines that need them, in the order the source has them.
  defp anchor(state, line, {column, _byte, _tag} = anchor) do
    if MapSet.member?(state.clustered, line) do
      update_in(state.anchors, fn anchors ->
        Map.update(anchors, line, [anchor], fn
          [{^column, _, _} | earlier] -> [anchor | earlier]
          earlier -> [anchor | earlier]
        end)
      end)
    else
      state
    end
  end

  # Where the tokenizer's `column` of `line` is: code since the last anchor is one column to
  # the code point, and so is a whole line that needs no anchors.
  defp place(state, line, column) do
    text = elem(state.lines, line - 1)

    case Map.get(state.anchors, line) do
      [{at, byte, _} | _] -> code_points_on(text, byte, column - at)
      nil -> code_points_on(text, 0, column - 1)
    end
  end

  defp code_points_on(_text, byte, count) when count <= 0, do: byte

  defp code_points_on(text, byte, count) do
    case binary_part(text, byte, byte_size(text) - byte) do
      <<char::utf8, _::binary>> ->
        code_points_on(text, byte + byte_size(<<char::utf8>>), count - 1)

      _ended ->
        byte
    end
  end
end
