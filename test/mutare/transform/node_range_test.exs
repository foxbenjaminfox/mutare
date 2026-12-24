defmodule Mutare.Transform.NodeRangeTest do
  use ExUnit.Case, async: true

  alias Mutare.Test.SourcePatch
  alias Mutare.Transform.NodeRange
  alias Mutare.Transform.Resolve.OperandPositions

  # The first arg's literal node from `foo(<literal>)`, so each atom is followed by
  # a `)` — the character the over-wide range used to eat.
  defp arg_node(literal) do
    {_, _, [arg]} = Sourceror.parse_string!("foo(#{literal})")
    arg
  end

  defp end_col(literal), do: NodeRange.get(arg_node(literal)).end[:column]

  # `foo(` is 4 chars, so an arg starting at column 5 of length n ends (exclusive) at
  # column 5 + n.
  test "bare true/false/nil report a range matching their written width (no phantom colon)" do
    assert end_col("true") == 9
    assert end_col("false") == 10
    assert end_col("nil") == 8
  end

  test "a written atom :foo keeps Sourceror's (correct) colon-inclusive width" do
    # `:foo` is 4 chars (5..8), end 9 — unchanged from `Sourceror.get_range/1`.
    assert end_col(":foo") == 9
    assert NodeRange.get(arg_node(":foo")) == Sourceror.get_range(arg_node(":foo"))
  end

  test "a true:/false:/nil: keyword key keeps the trailing colon (not trimmed)" do
    {_, _, [[pair]]} = Sourceror.parse_string!("foo(nil: 1)")
    {key, _value} = pair
    # `nil:` is 4 chars (5..8), end 9 — the +1 is the *real* trailing colon here,
    # so the keyword-key guard leaves it intact.
    assert NodeRange.get(key) == Sourceror.get_range(key)
    assert NodeRange.get(key).end[:column] == 9
  end

  test "is a passthrough for a non-atom node" do
    node = arg_node("1 + 2")
    assert NodeRange.get(node) == Sourceror.get_range(node)
  end

  test "a written placeholder and each enclosing negation end before the next argument" do
    for token <- ~w[&1 &01 &0_1 &0x01 &0b01 &0o01 &(1)] ++ ["& 1"],
        depth <- 0..4 do
      operand = Enum.reduce(1..depth//1, token, fn _, inner -> "(!#{inner})" end)
      capture = "& &2 > 0 and " <> operand
      source = "foo(#{capture}, next)"
      {:foo, _, [node, _]} = source |> Sourceror.parse_string!() |> OperandPositions.stamp(source)

      assert NodeRange.get(node).end == [line: 1, column: 5 + String.length(capture)]
    end
  end

  test "a leading negation starts after the previous argument, even across comments" do
    for newline <- ["\n", "\r\n"],
        gap <- ["", " ; ", "\\\n", " # comment (\n # another (\n "],
        operand <- ["!x", "not x", "(!x) not in xs"] do
      source = ~s|foo("(#", (#{gap}#{operand}) == y, next)| |> String.replace("\n", newline)

      {:foo, _, [_, node, _]} =
        source |> Sourceror.parse_string!() |> OperandPositions.stamp(source)

      assert Mutare.Report.patch_range(source, NodeRange.get(node), "v") == ~s|foo("(#", v, next)|
    end
  end

  test "a quoted field ends after its closing quote, independently of how the atom inspects" do
    for field <- [
          ~S("Active"),
          "'Active'",
          ~S("a\"b"),
          ~S("a\nb"),
          "\"a\nb\"",
          "\"👍🏽\"",
          "\"\u0301\""
        ] do
      source = "foo(x.#{field}, next)"
      {:foo, _, [node, _]} = source |> Sourceror.parse_string!() |> OperandPositions.stamp(source)
      assert Mutare.Report.patch_range(source, NodeRange.get(node), "v") == "foo(v, next)"
    end
  end

  test "combining marks in names and at string boundaries shift later parser columns" do
    name = "cafe\u0301"

    for prefix <- [
          name,
          "q\u0301",
          "#{name}.#{name}()",
          "[#{name}: :#{name}]",
          ~s(["#{name}": "#{name}"]),
          ~s(#{name} = "👍🏽"),
          ~s(#{name} = "\u0301\#{#{name}}\u0301"),
          ~s(["\u0301": :"\u0301"]),
          ~s|~s(\u0301#{name})|,
          ~s|~s("\u0301}\u0301)|,
          ~s|~s(\u0301a\\)\u0301\\)\u0301)|,
          ~s|"a\nb\\"\u0301"|,
          ~s|"\#{\n#{name}}\u0301"|
        ] do
      capture = "&(!&0x01)"
      start = "foo(#{prefix}, "
      source = start <> capture <> ", next)"

      {:foo, _, [_, node, _]} =
        source |> Sourceror.parse_string!() |> OperandPositions.stamp(source)

      assert Mutare.Report.patch_range(source, NodeRange.get(node), "v") == start <> "v, next)"
    end
  end

  test "a missing placeholder token leaves the parser's node alone" do
    node = Sourceror.parse_string!("&01")
    assert {^node, _} = NodeRange.restore_positions(node, {"abc", fn -> node end})
  end

  # A sigil whose body escapes its closing delimiter (`\/` in `~r/…/`) is stored
  # with that escape collapsed, so `Sourceror.get_range/1` ends one column short
  # per escape. `get/1` adds it back. The range starts at the `~`, so for a sigil
  # of length n starting at column c it ends (exclusive) at column c + n.
  defp literal_end_col(literal) do
    node = Sourceror.parse_string!(literal)
    NodeRange.get(node).end[:column]
  end

  describe "a call with no closing token" do
    defp first_statement(source) do
      {:__block__, _, [first | _]} = Sourceror.parse_string!(source <> "\nnext")
      first
    end

    test "ends where its last argument's parentheses end" do
      # `abs (y)` is `abs((y))`: the `)` is the argument's, and the call has none of its own.
      assert NodeRange.get(first_statement("x + abs (y)")).end == [line: 1, column: 12]
      assert NodeRange.get(first_statement("x + max y, (z)")).end == [line: 1, column: 15]
    end

    test "ends where the last value of its trailing keywords ends" do
      assert NodeRange.get(first_statement("x + f y, a: 1, b: (z)")).end == [line: 1, column: 22]
    end

    test "ends where a last argument that spans lines ends" do
      # Sourceror counts such a string's end column from its first line, far past the `"`
      # that ends it at (2, 3). Nothing else fixes the end of a call that is no statement.
      clause = first_statement(~s[def f(1), do: "a\nb"])
      assert NodeRange.get(clause).end == [line: 2, column: 3]

      {:__block__, _, [[inner]]} = Sourceror.parse_string!(~s([abs "a\nb"]))
      assert NodeRange.get(inner).end == [line: 2, column: 3]
    end
  end

  describe "a clause with parenthesized arguments" do
    # The parser keeps the arguments' parentheses under the clause's own `:parens` key.
    defp clause_range(source) do
      {:fn, _, [clause]} = Sourceror.parse_string!(source)
      range = NodeRange.get(clause)
      {range.start, range.end}
    end

    test "begins at their `(` and ends where its body ends" do
      assert clause_range("fn (a, b) -> a + b end") ==
               {[line: 1, column: 4], [line: 1, column: 19]}

      assert clause_range("fn () -> 1 end") == {[line: 1, column: 4], [line: 1, column: 11]}

      assert clause_range("fn (a, b) when a > b -> 1 end") ==
               {[line: 1, column: 4], [line: 1, column: 26]}
    end

    test "is not ended at their `)` by a body that spans lines" do
      assert clause_range(~s[fn (a, b) -> "x\ny" end]) ==
               {[line: 1, column: 4], [line: 2, column: 3]}
    end
  end

  describe "a node whose last argument the parser made up" do
    test "a clause with no body ends at its arrow" do
      # Its body is a `nil` placed at the arrow.
      assert clause_range("fn a -> end") == {[line: 1, column: 4], [line: 1, column: 8]}
    end

    test "an interpolation ends at its `}`" do
      # `to_string(i) :: binary`, the `binary` standing at the `#{` and six columns long.
      {:f, _, [{:<<>>, _, [_text, interpolation]}]} = Sourceror.parse_string!(~S|f("n-#{i}")|)
      range = NodeRange.get(interpolation)
      assert {range.start, range.end} == {[line: 1, column: 6], [line: 1, column: 10]}
    end
  end

  describe "a delimited literal" do
    use PropCheck

    # What may stand inside a literal: text, a line break, an escape of the closing delimiter
    # (collapsed by the tokenizer), other escapes (kept raw), and interpolations.
    defp piece(close) do
      frequency([
        {4, elements(["a", "bc", " ", "é", ";", ~S(\\), ~S(\n)])},
        {3, "\n"},
        {2, "\\" <> close},
        {2, elements([~S(#{x}), "\#{\n x}", ~S(#{y["z"]})])}
      ])
    end

    # `{opening, closing, modifiers}` of every quote- or sigil-delimited literal form.
    defp delimiters do
      elements([
        {~S("), ~S("), ""},
        {"'", "'", ""},
        {~S(:"), ~S("), ""},
        {"~s(", ")", ""},
        {"~s(", ")", "ab"},
        {"~S(", ")", ""},
        {"~r/", "/", "u"},
        {"~s{", "}", ""},
        {~S(~c"), ~S("), ""},
        {"~w[", "]", "a"}
      ])
    end

    defp delimited_literal do
      let {opening, close, modifiers} <- delimiters() do
        let pieces <- list(piece(close)) do
          opening <> Enum.join(pieces) <> close <> modifiers
        end
      end
    end

    # A heredoc's lines and its closing fence stand at the heredoc's indentation.
    defp heredoc do
      let {opening, indentation, lines} <-
            {elements([~S("""), ~S('''), ~S(~s"""), ~S(~S""")]), elements(["", "  ", "      "]),
             list(elements(["a", ~S(a#{x}b), "", ~S(\"), "  b"]))} do
        fence = String.slice(opening, -3, 3)
        body = Enum.map_join(lines, &(indentation <> &1 <> "\n"))
        opening <> "\n" <> body <> indentation <> fence
      end
    end

    # The position one past `text`, written from `{line, column}`.
    defp past(text, {line, column}) do
      case String.split(text, "\n") do
        [only] -> [line: line, column: column + String.length(only)]
        lines -> [line: line + length(lines) - 1, column: String.length(List.last(lines)) + 1]
      end
    end

    # Sourceror ranges no empty single-quoted charlist (`''`, or a `'''` heredoc with no
    # lines), so there is nothing to correct.
    defp unranged?({:__block__, _meta, [[]]}), do: true
    defp unranged?(_node), do: false

    property "is ranged over exactly its text, wherever it starts", numtests: 500 do
      forall {literal, lead} <-
               {oneof([delimited_literal(), heredoc()]), elements(["", "       "])} do
        prefix = lead <> "f("
        {:f, _, [node]} = Sourceror.parse_string!(prefix <> literal <> ")")
        start = [line: 1, column: String.length(prefix) + 1]
        range = NodeRange.get(node)

        (unranged?(node) and is_nil(range)) or
          {range.start, range.end} == {start, past(literal, {1, start[:column]})} or
          (IO.puts("#{inspect(literal)} after #{inspect(prefix)}: #{inspect(range)}") && false)
      end
    end

    test "a quoted keyword key ends just past its colon, before the following space" do
      for spelling <- [~S|"Elixir.Post":|, ~S|"a\"b":|] do
        {:f, _, [[{key, _value}]]} = Sourceror.parse_string!("f(#{spelling} 1)")
        assert NodeRange.get(key).end == [line: 1, column: 3 + String.length(spelling)]
      end
    end

    test "a quoted keyword key that spans lines keeps its colon" do
      {:f, _, [[{key, _value}]]} = Sourceror.parse_string!(~s|f("ab\nc\\"d": 1)|)
      assert NodeRange.get(key).end == [line: 2, column: 7]

      {:f, _, [[{key, _value}]]} = Sourceror.parse_string!(~s|f("a\n\#{x}b": 1)|)
      assert NodeRange.get(key).end == [line: 2, column: 8]
    end
  end

  describe "a parenthesized call that is a statement" do
    test "ends before its own closing parenthesis" do
      # Sourceror ends a statement call at its `:end_of_expression`, past the `)`.
      range = NodeRange.get(first_statement("(abs(x))"))
      assert {range.start, range.end} == {[line: 1, column: 2], [line: 1, column: 8]}

      range = NodeRange.get(first_statement("((abs x))"))
      assert {range.start, range.end} == {[line: 1, column: 3], [line: 1, column: 8]}
    end
  end

  describe "quoted literal boundaries" do
    test "a patch covers a whole atom, keyword key or enclosing comparison" do
      source = ~S"""
      defmodule Fixture do
        def run(x) do
          {x == :"a\"b", x == ((:"c\"d")), %{"k\"a": x}, [{:"a\"b", x}]}
        end
      end
      """

      sites = SourcePatch.assert_patches(source, [:atom, :relational], run: [:"a\"b"])
      assert Enum.count(sites, &(&1.mutator == :atom)) == 4
      assert Enum.count(sites, &(&1.mutator == :relational)) == 2
    end

    test "operators and unparenthesized calls end with their last written operand" do
      for literal <- [~S|:"a\"b"|, ~S|:'a\'b'|, ~S|"a#{x}\"b"|, ~S|~r/a\/b/u|],
          prefix <- ["x == ", "x == y + ", "f ", "Map.get x, ", "f v: "],
          expression = prefix <> literal do
        assert literal_end_col(expression) == String.length(expression) + 1
      end
    end
  end

  # Sourceror has no range for `''`, nor for a node that begins or ends with it.
  describe "an empty single-quoted charlist" do
    test "spans its quotes" do
      assert NodeRange.get(arg_node("''")) == %Sourceror.Range{
               start: [line: 1, column: 5],
               end: [line: 1, column: 7]
             }

      {:=, _, [_a, heredoc]} = Sourceror.parse_string!("  a = '''\n  '''")
      assert NodeRange.get(heredoc).start == [line: 1, column: 7]
      assert NodeRange.get(heredoc).end == [line: 2, column: 6]
    end

    test "ends the nodes it is the last operand of" do
      for prefix <- ["x == ", "x == y ++ ", "f ", "Map.get x, ", "f v: ", "a = "],
          expression = prefix <> "''" do
        assert literal_end_col(expression) == String.length(expression) + 1
      end
    end

    test "begins the nodes it is the first operand of" do
      for expression <- ["'' ++ x", "'' == x and y", "'' |> f()"] do
        assert %{start: [line: 1, column: 1], end: [line: 1, column: column]} =
                 NodeRange.get(Sourceror.parse_string!(expression))

        assert column == String.length(expression) + 1
      end
    end

    test "is the body of a clause" do
      {:fn, _, [clause]} = Sourceror.parse_string!("fn x -> '' end")
      assert NodeRange.get(clause).end == [line: 1, column: 11]
    end

    # `run/1` begins with a statement that ends in the charlist, so its clean copy has a span
    # only if the manifest can range that too (the invariant checks `assert_patches/4` runs).
    test "a patch covers the charlist and each node around it" do
      source = ~S'''
      defmodule Fixture do
        def run(x) do
          empty = ''
          last = fn _ -> '' end
          {x == empty, x == '', '' ++ x, x ++ '', last.(x)}
        end

        def other(x), do: x + 1
      end
      '''

      sites =
        SourcePatch.assert_patches(
          source,
          [:charlist, :relational, :list, :operand_swap, :arithmetic],
          run: [~c""],
          run: [~c"a"],
          other: [1]
        )

      assert Enum.count(sites, &(&1.mutator == :charlist)) == 5
      assert Enum.count(sites, &(&1.mutator == :relational)) == 2
    end
  end

  describe "sigil closing-delimiter under-count" do
    test "a regex with one escaped delimiter spans its full written width" do
      # `~r/a\/b/u` is 9 chars (1..9), so the corrected end is column 10 — one wider
      # than Sourceror's content-length count (the `\/` stored as `/`).
      assert literal_end_col(~S|~r/a\/b/u|) == 10
      assert literal_end_col(~S|~r/a\/b/u|) == String.length(~S|~r/a\/b/u|) + 1
    end

    test "the count scales with the number of escaped delimiters" do
      # Two `\/`: ~r/\/\//  → 8 chars, end 9. (Only `\/` collapses; `\\` etc. don't.)
      assert literal_end_col(~S|~r/\/\//|) == String.length(~S|~r/\/\//|) + 1
      assert literal_end_col(~S|~r/a\/b\/c/u|) == String.length(~S|~r/a\/b\/c/u|) + 1
    end

    test "a paired delimiter counts only the collapsed closing escape" do
      # `~r{a\}b}u` — the `\}` collapses (off by one); a `\{` would keep its backslash.
      assert literal_end_col(~S|~r{a\}b}u|) == String.length(~S|~r{a\}b}u|) + 1
      assert literal_end_col(~S|~r{a\{b\}c}u|) == String.length(~S|~r{a\{b\}c}u|) + 1
    end

    test "non-regex sigils with an escaped delimiter are corrected too" do
      assert literal_end_col(~S|~s/a\/b/|) == String.length(~S|~s/a\/b/|) + 1
      assert literal_end_col(~S|~w/a\/b c/|) == String.length(~S|~w/a\/b c/|) + 1
    end

    test "a sigil with no escaped delimiter is unchanged from Sourceror" do
      for literal <- [~S|~r/abc/u|, ~S|~r/a\\b/u|, ~S|~r/a\tb/u|, "~D[2020-01-01]"] do
        node = Sourceror.parse_string!(literal)
        assert NodeRange.get(node) == Sourceror.get_range(node)
      end
    end

    test "an interpolated sigil is unchanged (get_range already correct) except for a trailing escape" do
      # Sourceror is already right when the escape sits before the last interpolation
      # (its absolute `closing` position is baked in); only a *trailing* escaped
      # delimiter is under-counted, so only that one is added back.
      before = ~S|~r/a\/b#{x}c/u|

      assert NodeRange.get(Sourceror.parse_string!(before)) ==
               Sourceror.get_range(Sourceror.parse_string!(before))

      trailing = ~S|~r/a#{x}b\/c/u|
      assert literal_end_col(trailing) == String.length(trailing) + 1
    end

    test "an angle-bracket delimiter is corrected like the other paired ones" do
      # Exercises the `<`→`>` close_delimiter clause; the escaped `>` collapses, so the range
      # widens by one just like the `{`/`(`/`[` cases.
      assert literal_end_col(~S|~r<a\>b>u|) == String.length(~S|~r<a\>b>u|) + 1
      # with no escape, close_delimiter(<) still runs but the range is unchanged
      node = Sourceror.parse_string!(~S|~r<abc>|)
      assert NodeRange.get(node) == Sourceror.get_range(node)
    end

    test "a heredoc sigil (delimiter \"\"\") has no single-char close → left unchanged" do
      # `close_delimiter/1` returns nil for the heredoc fence, so the correction is skipped
      # entirely (the else branch), leaving Sourceror's range untouched.
      node = Sourceror.parse_string!(~s|~s"""\nhi\n"""|)
      assert NodeRange.get(node) == Sourceror.get_range(node)
    end

    # ...and the range it passes through is *right*, which is what makes the passthrough
    # safe. Sourceror < 1.12.3 sized a heredoc sigil's end as the sigil's own start column
    # plus three, so a sigil that did not open in the closing fence's column (`x = ~s"""`,
    # `@moduledoc ~S"""` — the ordinary shapes) ranged past the end of the fence line by the
    # offset between the two. The `~> 1.12.3` floor is what this asserts against; the
    # corresponding survivor diff is pinned in `report_test`.
    test "a heredoc sigil offset from its closing fence ends at the fence" do
      {:=, _, [_var, sigil]} = Sourceror.parse_string!(~s|x = ~s"""\nhi\n"""|)

      # The sigil opens at column 5 of line 1; the fence occupies columns 1..3 of line 3,
      # so the exclusive end is 3:4 — not 3:8, the pre-1.12.3 `start_column + 3`.
      assert NodeRange.get(sigil) == %Sourceror.Range{
               start: [line: 1, column: 5],
               end: [line: 3, column: 4]
             }
    end
  end

  # The same tokenizer collapse (`\"` stored as `"`) hits interpolated strings,
  # charlists, and quoted atoms — their ranges are also sized from stored segment
  # lengths, so an escaped quote after the last interpolation leaves the range one
  # column short per escape and a report patch leaves the closing quote behind
  # (`toast("…\"#{x}\".")` → `toast(""")`).
  describe "interpolated-string escaped-quote under-count" do
    test "an escaped quote after the last interpolation spans its full written width" do
      literal = ~S|"set to \"#{status}\"."|
      assert literal_end_col(literal) == String.length(literal) + 1
    end

    test "the count scales with the number of trailing escaped quotes" do
      literal = ~S|"a#{x}\"b\"c"|
      assert literal_end_col(literal) == String.length(literal) + 1
    end

    test "only the quote collapses — other escapes in the tail keep their backslash" do
      # `\\`, `\n`, `\t` are stored raw (two chars), so only the `\"` is added back.
      literal = ~S|"a#{x}\"b\nc\\d"|
      assert literal_end_col(literal) == String.length(literal) + 1
    end

    test "an escaped quote before the last interpolation is already correct" do
      # Its absolute `closing` position is baked into the interpolation metadata,
      # so Sourceror's range is right and the correction leaves it alone.
      node = Sourceror.parse_string!(~S|"a\"b#{x}c"|)
      assert NodeRange.get(node) == Sourceror.get_range(node)
    end

    test "an interpolated string with no escaped quote is unchanged from Sourceror" do
      node = Sourceror.parse_string!(~S|"a#{x}b"|)
      assert NodeRange.get(node) == Sourceror.get_range(node)
    end

    test "a plain (non-interpolated) string keeps its raw escapes → left unchanged" do
      # No interpolation → no `<<>>` node; the literal's stored content keeps the
      # backslash, so Sourceror's count is already right.
      literal = ~S|"a\"b"|
      node = Sourceror.parse_string!(literal)
      assert NodeRange.get(node) == Sourceror.get_range(node)
      assert NodeRange.get(node).end[:column] == String.length(literal) + 1
    end

    test "a real <<…>> bitstring (no delimiter meta) is a passthrough" do
      node = Sourceror.parse_string!(~S|<<1, x::binary>>|)
      assert NodeRange.get(node) == Sourceror.get_range(node)
    end

    test "an interpolated charlist with a trailing escaped quote is corrected too" do
      literal = ~S|'a#{x}b\'c'|
      assert literal_end_col(literal) == String.length(literal) + 1
    end

    test "an interpolated quoted atom with a trailing escaped quote is corrected too" do
      literal = ~S|:"a#{x}b\"c"|
      assert literal_end_col(literal) == String.length(literal) + 1
    end

    test "a keyword-shorthand interpolated atom key covers its trailing colon" do
      # `%{"k#{x}": 1}` — Sourceror's range stops before the written colon (a plain
      # `foo:` key includes it), so a key swap would patch `:mutare` and strand the
      # colon (`%{:mutare: 1}`). The correction covers it; `Mutare.Site` renders both
      # diff sides in keyword form to match.
      {:%{}, _, [{key, _value}]} = Sourceror.parse_string!(~S|%{"k#{x}": 1}|)
      # `"k#{x}":` spans columns 3..10 — the corrected end is one past the colon.
      assert NodeRange.get(key).end[:column] == Sourceror.get_range(key).end[:column] + 1
      assert NodeRange.get(key).end[:column] == 11
    end

    test "a value-form interpolated atom (no keyword shorthand) gets no colon bump" do
      node = Sourceror.parse_string!(~S|:"a#{x}b"|)
      assert NodeRange.get(node) == Sourceror.get_range(node)
    end

    test "an interpolated heredoc (fence delimiter) is left unchanged" do
      # The fence never needs an escaped quote at the tail; `interpolated_range/3`
      # falls through for the `"""` delimiter.
      node = Sourceror.parse_string!(~s|"""\na\#{x}b\n"""|)
      assert NodeRange.get(node) == Sourceror.get_range(node)
    end
  end
end
