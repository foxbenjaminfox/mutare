defmodule Mutare.Report.ColumnsPropertyTest do
  @moduledoc """
  `Mutare.Report.Columns` checked against Elixir's tokenizer, over generated source.

  `Columns` places a token by replaying the tokenizer's reading of every literal before it
  on the line. The tokenizer is the authority on what that reading is, and it says where it
  put each token: so for every integer and every name the tokenizer finds, at any depth of
  interpolation, the bytes `Columns` gives for the token's range must hold the token's text.
  A column the replay counted differently from the tokenizer moves a token after a literal
  off its text.

  The generated lines put what the tokenizer counts specially where it counts it: a
  combining mark after an opening delimiter, after an interpolation, after an escaped
  delimiter, after `\\\#{`, after a backslash and after a heredoc's indentation; names
  written decomposed; graphemes of several code points; literals that span lines.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias Mutare.Report.Columns

  @moduletag :property
  @numtests 1500

  property "a token's range holds the token's text", numtests: @numtests, max_shrinks: 200 do
    forall program <- program() do
      source = render(program)

      case tokens(source) do
        {:ok, tokens} ->
          columns = Columns.new(source)
          misplaced = Enum.reject(tokens, &placed?(&1, columns))

          when_fail(
            misplaced == [],
            IO.puts("\n#{source}\n\n#{inspect(source)}\n\n#{inspect(misplaced, pretty: true)}")
          )

        :invalid ->
          true
      end
    end
  end

  test "the generator's programs tokenize" do
    {:ok, programs} = produce(vector(200, program()), 7)
    valid = Enum.count(programs, &match?({:ok, _}, tokens(render(&1))))
    assert valid >= 180, "only #{valid} of 200 generated programs tokenize"
  end

  # --- The oracle -----------------------------------------------------------------------------

  defp tokens(source) do
    opts = [unescape: false, static_atoms_encoder: fn name, _meta -> {:ok, name} end]

    case :elixir_tokenizer.tokenize(String.to_charlist(source), 1, opts) do
      {:ok, _line, _column, _warnings, tokens, _terminators} -> {:ok, known(tokens)}
      {:error, _reason, _rest, _warnings, _tokens} -> :invalid
    end
  end

  # The tokens whose text is known from the token: integers, and names not written in quotes.
  defp known(tokens) when is_list(tokens), do: Enum.flat_map(tokens, &known/1)

  defp known({:int, {line, column, _}, digits}),
    do: [{line, column, length(digits), List.to_string(digits)}]

  defp known({:identifier, {line, column, written}, name}) when is_list(written),
    do: [{line, column, String.length(name), name}]

  defp known(token) when is_tuple(token) do
    for parts <- Tuple.to_list(token),
        is_list(parts),
        {{_, _, _}, {_, _, _}, nested} <- parts,
        is_list(nested),
        known <- known(nested),
        do: known
  end

  # A name is ended as Sourceror ends one: its length in graphemes past its start.
  defp placed?({line, column, length, text}, columns) do
    range = %{start: [line: line, column: column], end: [line: line, column: column + length]}
    {from, to} = Columns.offsets(columns, range)

    to >= from and
      columns |> Columns.line(line) |> binary_part(from, to - from) |> String.normalize(:nfc) ==
        text
  end

  # --- The programs ---------------------------------------------------------------------------

  defp program, do: some(statement(), 6)

  defp statement do
    frequency([
      {4, {:line, some(expression(2), 4)}},
      {1, {:heredoc, oneof(["\"", "'"]), indent(), some(heredoc_line(), 3), sentinel()}},
      {1, {:sigil_heredoc, indent(), some(heredoc_line(), 3), sentinel()}}
    ])
  end

  # Lists of a bounded length: a literal in an interpolation in a literal would otherwise grow
  # with the cube of the size.
  defp few(generator, most), do: let(count <- integer(0, most), do: vector(count, generator))
  defp some(generator, most), do: let(count <- integer(1, most), do: vector(count, generator))

  defp indent, do: oneof(["", "  ", "    ", "\t"])

  defp heredoc_line, do: few(part(:heredoc, 1), 5)

  defp expression(0), do: oneof([sentinel(), name()])

  defp expression(depth) do
    frequency([
      {3, expression(0)},
      {4, literal(depth - 1)},
      {1, {:tuple, few(expression(depth - 1), 3)}},
      {1, {:keyword, quoted(depth - 1), expression(depth - 1)}}
    ])
  end

  defp sentinel, do: {:int, integer(10, 99)}

  # Plain, precomposed, decomposed (two code points to the grapheme), and a script whose
  # graphemes have no precomposed form.
  defp name, do: {:name, oneof(["v", "ñ", "e\u0301x", "किताब", "ते"])}

  defp literal(depth) do
    let {open, close, interpolates?} <- delimiters() do
      let parts <- few(part({close, interpolates?}, depth), 5) do
        {:literal, open, parts, close}
      end
    end
  end

  defp quoted(depth) do
    let parts <- some(part({"\"", true}, depth), 4) do
      {:literal, "\"", parts, "\""}
    end
  end

  defp delimiters do
    oneof([
      {"\"", "\"", true},
      {"'", "'", true},
      {":\"", "\"", true},
      {"~s(", ")", true},
      {"~s[", "]", true},
      {"~s|", "|", true},
      {"~r/", "/u", true},
      {"~S(", ")", false},
      {"~S\"", "\"", false},
      {"~HTML<", ">", false}
    ])
  end

  # A piece of a literal's text, or an interpolation. `close` is the delimiter the text must
  # escape, with any modifiers that follow it.
  defp part(:heredoc, depth) do
    frequency([
      {6, {:text, oneof(texts() ++ ["\"", "'", "\\\"\"\"", "\\\"\u0301", "\\\#{"])}},
      {2, {:interpolation, expression(depth)}}
    ])
  end

  defp part({close, true}, depth) do
    escaped = "\\" <> String.first(close)

    frequency([
      {6,
       {:text, oneof(texts() ++ [escaped, escaped <> "\u0301", "\\\#{", "\\\#{\u0301", "\n"])}},
      {2, {:interpolation, expression(depth)}}
    ])
  end

  defp part({close, false}, _depth) do
    escaped = "\\" <> String.first(close)
    {:text, oneof(texts() ++ [escaped, escaped <> "\u0301", "\#{", "\n"])}
  end

  defp texts do
    [
      "a",
      " ",
      "é",
      "e\u0301",
      "\u0301",
      "\u0301\u0302",
      "👍🏽",
      "🇮🇳",
      "कि",
      "\\\\",
      "\\n",
      "\\\u0301",
      "\\é"
    ]
  end

  # --- Rendering ------------------------------------------------------------------------------

  defp render(program) do
    program
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {statement, index} -> "x#{index} = " <> statement(statement) end)
  end

  defp statement({:line, expressions}),
    do: "{" <> Enum.map_join(expressions, ", ", &code/1) <> "}"

  defp statement({:heredoc, quote, indent, lines, after_it}),
    do: "{" <> heredoc(String.duplicate(quote, 3), indent, lines) <> ", " <> code(after_it) <> "}"

  defp statement({:sigil_heredoc, indent, lines, after_it}),
    do: "{~s" <> heredoc(~s("""), indent, lines) <> "u, " <> code(after_it) <> "}"

  defp heredoc(fence, indent, lines) do
    body = Enum.map_join(lines, "\n", &(indent <> Enum.map_join(&1, fn part -> text(part) end)))
    fence <> "\n" <> body <> "\n" <> indent <> fence
  end

  defp code({:int, number}), do: Integer.to_string(number)
  defp code({:name, name}), do: name
  defp code({:tuple, expressions}), do: "{" <> Enum.map_join(expressions, ", ", &code/1) <> "}"
  defp code({:keyword, key, value}), do: "[" <> code(key) <> ": " <> code(value) <> "]"

  defp code({:literal, open, parts, close}),
    do: open <> Enum.map_join(parts, &text/1) <> close

  defp text({:text, text}), do: text
  defp text({:interpolation, expression}), do: "\#{" <> code(expression) <> "}"
end
