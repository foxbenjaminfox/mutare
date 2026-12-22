defmodule Mutare.AST.Formatter do
  @moduledoc false
  # The two renderers feed the same Elixir formatter. These adaptations belong at that
  # boundary only, after analysis, attribution and emission. Work from the children up so
  # call options see the final spelling of their keys.
  @spec prepare(Macro.t(), :metamutant | :snippet) :: Macro.t()
  def prepare(ast, mode), do: Macro.postwalk(ast, &prepare_node(&1, mode))

  # The normalizer rewrites a printable charlist to a sigil and treats other
  # charlists as lists of numbers, even when the source still has a quote
  # delimiter. Use the parser's charlist form with one static segment instead.
  defp prepare_node({:__block__, meta, [chars]} = node, _mode) when is_list(chars) do
    cond do
      meta[:delimiter] in ["'", "'''"] ->
        {{:., [], [List, :to_charlist]}, meta, [[List.to_string(chars)]]}

      # A generated list of integers can look printable too. The text of
      # [91, 92] would end in a backslash that escapes the sigil's quote.
      chars != [] and List.ascii_printable?(chars) ->
        {:__block__, meta, [Enum.map(chars, &Mutare.AST.literal/1)]}

      true ->
        node
    end
  end

  # A fresh literal holds its value, and says so (`AST.literal/1`). Every other string and
  # quoted atom holds source text, which the formatter prints as it stands. Spell the value
  # as source here, at the one place that knows which it has. The atom form is the
  # formatter's quoted-atom syntax with one static segment, so no atom is made of the
  # spelling.
  defp prepare_node({:__block__, meta, [value]} = node, _mode)
       when is_binary(value) or is_atom(value) do
    if meta[:unescaped] && meta[:delimiter] == ~s(") do
      meta = Keyword.delete(meta, :unescaped)

      if is_binary(value),
        do: {:__block__, meta, [spelling(value)]},
        else:
          {{:., [], [:erlang, :binary_to_atom]}, meta,
           [{:<<>>, [], [spelling(Atom.to_string(value))]}, :utf8]}
    else
      node
    end
  end

  # Code.Normalizer treats an atom key in a block as evidence that the entire pair is
  # already normalized. The metamutant can have a new selector inside the value, so it
  # normally unwraps the key. But an atom such as :"Elixir.Post" would then become the
  # alias Post, and a quoted backslash would become the two-character operator. A second
  # block preserves the literal's delimiter while letting the formatter visit the value.
  defp prepare_node({{:__block__, meta, [key]} = block, value} = pair, mode)
       when is_atom(key) do
    cond do
      key == :\\ and meta[:delimiter] != nil -> {wrap(block), value}
      mode == :snippet and (meta[:format] == :keyword or meta[:line] != nil) -> pair
      mode == :snippet -> {wrap(block), value}
      Macro.classify_atom(key) == :alias -> {wrap(Mutare.AST.literal(key)), value}
      true -> {key, value}
    end
  end

  defp prepare_node({{:__block__, _meta, [key]}, value}, :metamutant), do: {key, value}

  # A mutator may supply a bare pair. It holds the actual atom, unlike a key
  # parsed from source whose text still includes the user's escapes.
  defp prepare_node({key, value} = pair, mode) when is_atom(key) do
    if Macro.classify_atom(key) in [:alias, :quoted],
      do: {wrap(prepare_node(Mutare.AST.literal(key), mode)), value},
      else: pair
  end

  defp prepare_node({form, meta, [_ | _] = args} = node, _mode) when form != :__block__ do
    case List.last(args) do
      [{:do, _} | rest] = opts ->
        if anonymous?(form) or Enum.any?(rest, &ordinary_option?/1),
          do: options_call(form, meta, args, opts),
          else: node

      [{{:__block__, _, [:do]}, _} | _] = opts ->
        if anonymous?(form) and Keyword.has_key?(meta, :do) do
          keys = Enum.map(opts, fn {k, v} -> {Mutare.AST.key_atom(k), v} end)
          options_call(form, meta, args, keys)
        else
          node
        end

      _ ->
        group_operand(node)
    end
  end

  defp prepare_node(other, _mode), do: other

  # A leading do: invites block syntax, which strands ordinary options or a second do:
  # inside the body. It can also render f.(x) as f. x, a remote call. Keep the list as
  # an argument, in its original order, even for a quoted comprehension.
  defp options_call(form, meta, args, opts) do
    {form, Keyword.drop(meta, [:do, :end]), List.replace_at(args, -1, wrap(opts))}
  end

  defp anonymous?({:., _, [_]}), do: true
  defp anonymous?(_form), do: false

  defp ordinary_option?({key, _}), do: key not in [:else, :rescue, :catch, :after]
  defp ordinary_option?(_other), do: false

  # On affected Elixir versions -case ... end + a reparses as -(case ... end + a).
  # Only an operand followed by another operator needs grouping. Leave standalone
  # pins alone, including pinned selectors in macro arguments.
  defp group_operand({op, meta, [left, right]} = node) when is_atom(op) do
    if Macro.operator?(op, 2), do: {op, meta, [group_trailing(left), right]}, else: node
  end

  defp group_operand({:..//, meta, [first, last, step]}),
    do: {:..//, meta, [group_trailing(first), group_trailing(last), step]}

  defp group_operand(node), do: node

  defp group_trailing({:__block__, meta, [arg]}), do: {:__block__, meta, [group_trailing(arg)]}

  # The unary may end a higher-precedence expression, as in x * -3 + a.
  defp group_trailing({op, meta, [left, right]} = node) when is_atom(op) do
    if Macro.operator?(op, 2), do: {op, meta, [left, group_trailing(right)]}, else: node
  end

  # Group the operand itself. Grouping the whole unary instead would add a block
  # around ! and not in the syntax a macro receives. A local call with an empty
  # name prints just its argument in parentheses. Only the formatter sees it.
  defp group_trailing({op, meta, [arg]} = node) when is_atom(op) and op != :@ do
    cond do
      not Macro.operator?(op, 1) -> node
      block_call?(arg) -> {op, meta, [{:"", [], [arg]}]}
      true -> {op, meta, [group_trailing(arg)]}
    end
  end

  defp group_trailing(node), do: node

  defp block_call?({:__block__, _, [arg]}), do: block_call?(arg)

  defp block_call?({_form, meta, args}) when is_list(args),
    do: Keyword.has_key?(meta, :do) or match?([{:do, _} | _], List.last(args))

  defp block_call?(_other), do: false

  defp wrap(node), do: {:__block__, [], [node]}

  # The text between the quotes that reads back as `text`, apart from the quote itself:
  # the formatter escapes a closing delimiter, and would escape an escaped one again.
  #
  # `inspect/2` is not that text. It writes a C1 control character (U+0080 to U+009F) as
  # `\xNN`, which the tokenizer reads back as the single byte. So each character is
  # decided here: a backslash and an interpolation marker are escaped, a character the
  # tokenizer would not read back is written by number (`written_raw?/1`), a byte that
  # belongs to no character as `\xNN`, and every other character as itself.
  @doc false
  @spec spelling(binary()) :: String.t()
  def spelling(text) when is_binary(text), do: spell(text, [])

  defp spell(<<?\\, rest::binary>>, acc), do: spell(rest, [acc, "\\\\"])
  defp spell(<<?#, ?{, rest::binary>>, acc), do: spell(rest, [acc, "\\\#{"])
  defp spell(<<?\n, rest::binary>>, acc), do: spell(rest, [acc, "\\n"])
  defp spell(<<?\r, rest::binary>>, acc), do: spell(rest, [acc, "\\r"])
  defp spell(<<?\t, rest::binary>>, acc), do: spell(rest, [acc, "\\t"])

  defp spell(<<char::utf8, rest::binary>>, acc) do
    if written_raw?(char),
      do: spell(rest, [acc, <<char::utf8>>]),
      else: spell(rest, [acc, "\\u{", Integer.to_string(char, 16), ?}])
  end

  defp spell(<<byte, rest::binary>>, acc),
    do: spell(rest, [acc, "\\x", byte |> Integer.to_string(16) |> String.pad_leading(2, "0")])

  defp spell(<<>>, acc), do: IO.iodata_to_binary(acc)

  # What the tokenizer does not read back as written, checked against Elixir over every
  # code point in `ast_test.exs`:
  #
  #   * the bidirectional formatting characters and the line breaks other than `\n`,
  #     which it refuses inside a string;
  #   * a character that forms one grapheme with what follows it (Unicode's "prepend"
  #     characters, such as U+0605): before the closing quote it swallows the quote,
  #     and the string never ends. The grapheme rules asked are the running Elixir's.
  #
  # The control characters would be read back, and are unreadable. Printable ASCII, which
  # is most of what is spelled (a file's namespace, at every coverage record), is answered
  # without asking the grapheme rules.
  defp written_raw?(char) when char in 0x20..0x7E, do: true
  defp written_raw?(char) when char < 0x20 or char in 0x7F..0x9F, do: false
  defp written_raw?(char) when char in 0x2028..0x202E or char in 0x2066..0x2069, do: false

  defp written_raw?(char) do
    text = <<char::utf8>>
    String.printable?(text) and String.next_grapheme(<<text::binary, ?">>) == {text, ~s(")}
  end
end
