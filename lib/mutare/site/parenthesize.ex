defmodule Mutare.Site.Parenthesize do
  @moduledoc false
  # A Site's `mutated_code` is patched over its node's range (`Mutare.Report.patch/2`, and
  # whatever reads the JSON/SARIF range), so it must parse *there* as the one expression the
  # original was. A rendering that is right on its own may not:
  #
  #   * it binds looser than what it replaced — `!(a == b)` → `a == b` beside a `|>` reads
  #     `a == (b |> …)`; `to_string(a + b) <> "!"` → `a + b <> "!"`;
  #   * it starts with a sign right after one — the `0.75` of `-0.75` → `-0.25` reads `--0.25`;
  #   * it is, or holds, a call the renderer writes without call parentheses and the user had
  #     parenthesized, and the renderer, judging the text alone, dropped the parentheses —
  #     `case 0 + (if … end) do` → `0 - if … end`, which does not parse before the `case`'s own
  #     `do`, nor before a clause's `->`; `f(a > -(if c, do: 1, else: 2), b)` →
  #     `a >= -if c, do: 1, else: 2`, whose `do:` and `else:` the argument list after it takes.
  #   * it is a multi-expression block whose parentheses belonged to a wrapper that the mutation
  #     removed — `identity(!(t = b; b))` → `identity(t = b\nb)`, which does not parse.
  #
  # The first two depend on where the node stands, and are decided by asking the parser rather
  # than a precedence table: write the bare replacement in the operator position the original
  # was written in (`Mutare.Transform.Resolve.OperandPositions`), beside a placeholder, and see
  # whether it parses to that operator applied to the replacement. So a statement, a call
  # argument, and a replacement that already fits (`a - b` for `a + b`, `x - -1`) stay bare.
  #
  # The third does not: the places such a call cannot stand bare are many (a block call's head,
  # a clause head, an argument list, either side of an operator inside one), and the user's
  # parentheses say they were in one. So the parentheses are kept where the user wrote them,
  # wherever the node stands: inside the text by `keep_written/1`, before it is rendered — which
  # the original's text needs as much as the replacement's — and around it by `in_position/3`,
  # when the replacement is itself such a call.
  #
  # The fourth is the replacement itself: a multi-expression `__block__` renders as bare
  # statements, but can occupy one expression slot only inside parentheses. Parenthesizing it is
  # harmless even where a bare sequence could stand.
  #
  # A slot the user already parenthesized needs nothing: a node's range stops inside its own
  # parentheses (`Mutare.Transform.NodeRange`), so they are still there after the patch.
  #
  # Limit: a binary operator is modelled with spaces around it, as `mix format` writes it.
  # `a-0` → `a--1` in unformatted source is not caught.

  alias Mutare.AST
  alias Mutare.Transform.Resolve.OperandPositions
  alias Mutare.Transform.WrittenPipe

  @placeholder "mutare_operand"

  @doc """
  `node`, to be rendered, with the parentheses the user wrote around each call *beneath* it
  that the renderer would otherwise write bare.

  The node itself is left to `in_position/3`: its own parentheses lie outside its range.
  """
  @spec keep_written(Macro.t()) :: Macro.t()
  def keep_written({form, meta, args}),
    do: {keep_beneath(form), meta, keep_beneath(args)}

  def keep_written(node), do: keep_beneath(node)

  defp keep_beneath(node) do
    Macro.postwalk(node, fn child ->
      if written_bare?(child), do: grouped(child), else: child
    end)
  end

  # A local call with an empty name is written as its argument in parentheses. Only the
  # renderer sees it.
  defp grouped(node), do: {:"", [], [node]}

  @doc """
  `code` — the rendering of `mutated`, which replaces `original` — parenthesized if it would
  otherwise be read differently where `original` stands.
  """
  @spec in_position(String.t() | nil, Macro.t(), Macro.t()) :: String.t() | nil
  def in_position(nil, _original, _mutated), do: nil

  def in_position(code, original, mutated) do
    # A routed call written as a pipe stands where the pipe stood.
    written = WrittenPipe.written(original) || original

    if not parenthesized?(written) and
         (misread_in_position?(code, written) or written_bare?(mutated) or
            exposed_expression_block?(mutated)),
       do: "(" <> code <> ")",
       else: code
  end

  defp parenthesized?({_form, meta, _args}), do: Keyword.has_key?(meta, :parens)

  defp parenthesized?(_node), do: false

  # --- the operator position ------------------------------------------------------------

  defp misread_in_position?(code, written) do
    with position when position != nil <- OperandPositions.get(written),
         {:ok, replacement} <- parse(code) do
      parse(write(position, code)) != {:ok, expected(position, replacement)}
    else
      _unconstrained -> false
    end
  end

  defp write({:not, 1, 0}, code), do: "not #{code}"
  defp write({operator, 1, 0}, code), do: "#{operator}#{code}"
  defp write({operator, 2, 0}, code), do: "#{code} #{operator} #{@placeholder}"
  defp write({operator, 2, 1}, code), do: "#{@placeholder} #{operator} #{code}"
  defp write(:dot_receiver, code), do: "#{code}.#{@placeholder}"

  defp expected({operator, 1, 0}, replacement), do: {operator, [], [replacement]}
  defp expected({operator, 2, 0}, replacement), do: {operator, [], [replacement, placeholder()]}
  defp expected({operator, 2, 1}, replacement), do: {operator, [], [placeholder(), replacement]}

  defp expected(:dot_receiver, replacement),
    do: {{:., [], [replacement, String.to_atom(@placeholder)]}, [], []}

  defp placeholder, do: {String.to_atom(@placeholder), [], nil}

  # The probe is a question, not output: what the parser would warn about in it (`not a in b`
  # is deprecated spelling) is not the user's to read. The probe that draws the warning is
  # the one that gets parenthesized.
  defp parse(code) do
    with {:ok, ast} <- Code.string_to_quoted(code, emit_warnings: false),
         do: {:ok, Macro.prewalk(ast, &Macro.update_meta(&1, fn _meta -> [] end))}
  end

  # --- a call the user parenthesized, which the renderer writes bare -----------------------

  # The parentheses are the user's (`:parens`); whether the renderer writes the call bare is
  # the renderer's to say. A call with a `do` block it always does, local or remote, and the
  # call records the block in its own meta. A call with no block it does for the names the
  # formatter knows as written so — `if c, do: a`, `with … , do: …`, `raise E, "…"` — which is
  # asked of the renderer rather than listed here: such a call starts with its name and a
  # space. `(foo 1, 2)` comes back `foo(1, 2)`, and needs nothing.
  defp written_bare?({form, meta, args} = call) when is_list(args) and args != [] do
    Keyword.has_key?(meta, :parens) and
      (Keyword.has_key?(meta, :do) or (local_name?(form, args) and rendered_bare?(form, call)))
  end

  defp written_bare?(_node), do: false

  # A word that is no operator (`not`, `in`), and none of the forms that are no call.
  defp local_name?(form, args) when is_atom(form) do
    Macro.classify_atom(form) == :identifier and not Macro.operator?(form, length(args)) and
      form not in [:__block__, :__aliases__, :fn]
  end

  defp local_name?(_form, _args), do: false

  defp rendered_bare?(name, call),
    do: call |> AST.to_string() |> String.starts_with?("#{name} ")

  # --- a multi-expression block whose wrapper owned its parentheses -------------------------

  # A sequence is an expression only while parenthesized. Sourceror records `(a; b)` as a
  # multi-child `__block__`, but renders that node alone as two bare statements. When a mutation
  # unwraps it (`!(a; b)` → `(a; b)`), the wrapper's range consumes the original parentheses, so
  # the report must restore them around the replacement. A single-child `__block__` is the
  # ordinary Sourceror wrapper for literals and explicit containers, not a statement sequence.
  defp exposed_expression_block?({:__block__, _meta, [_first, _second | _rest]}), do: true
  defp exposed_expression_block?(_node), do: false
end
