defmodule Mutare.Test.ClauseLayoutGenerators do
  @moduledoc """
  How a function's clauses are written among their neighbours, for clause-drop source patches.

  A dropped clause is patched out over its own range and the `;` that follows it on its line
  (`Mutare.Transform.FunctionPlan`). Whether that leaves the rest of the module as it was
  depends on nothing but layout, so the dimensions here are layout: what separates two
  statements, what wraps one clause, how its body ends, which neighbours it has, the file's
  line ending, and whether the module's `end` shares the last line.

  Every fixture holds two clauses of `f/1`, between `g/0` and `h/0` where the recipe has them.
  Both clauses are dropped in turn, and each must leave everything else as it was.

  Only layouts whose clauses are lifted appear: a clause inside a parenthesized group of
  statements, or written as a pipe into `def`, gets no clause-drop mutant. Two separators are
  left out because their patch is known not to parse: a `;` that ends a line, which a
  separator after the last statement would also be, and one that starts the next (NOTES "A
  replacement is rendered without its context", under "A clause drop takes the `;` that
  follows it"). A fix for either adds its value to `separator` here, as any new way to write
  a clause is added as a value of its dimension.

  `all/0` is the full product of the dimensions, and every one of its layouts is checked. A
  range may be wrong only where several values line up, as it was where four did for the
  string that spans lines: a pairwise cover does not promise such a layout, and a random
  sample finds it only sometimes.
  """

  def dimensions,
    do: [
      separator: [:newline, :semicolon],
      wrap: [:bare, :parens, :double, :spread],
      body: [
        :literal,
        :parens,
        :unary,
        :call,
        :block,
        :inline_block,
        :string,
        :raw_string,
        :heredoc,
        :sigil,
        :fn,
        :pipe
      ],
      neighbours: [:both, :before, :after, :none],
      eol: [:lf, :crlf],
      closer: [:newline, :inline]
    ]

  @doc "Every layout: one recipe for each combination of the dimensions' values."
  def all do
    Enum.reduce(dimensions(), [%{}], fn {dimension, values}, recipes ->
      for recipe <- recipes, value <- values, do: Map.put(recipe, dimension, value)
    end)
  end

  @doc "The module a recipe describes, with the calls that tell its definitions apart."
  def fixture(recipe) do
    clauses = [clause("1", "10", recipe), clause("x", "x", recipe)]
    before? = recipe.neighbours in [:both, :before]
    after? = recipe.neighbours in [:both, :after]

    statements =
      if(before?, do: ["def g, do: 0"], else: []) ++
        clauses ++ if(after?, do: ["def h, do: 3"], else: [])

    closer = if recipe.closer == :inline, do: " end", else: "\nend"

    source =
      "defmodule ClauseLayoutProgram do\n  " <>
        Enum.join(statements, separator(recipe.separator)) <> closer

    %{
      source: if(recipe.eol == :crlf, do: String.replace(source, "\n", "\r\n"), else: source),
      calls:
        if(before?, do: [g: []], else: []) ++
          [f: [1], f: [2]] ++ if(after?, do: [h: []], else: []),
      mutators: [:clause_drop]
    }
  end

  defp separator(:newline), do: "\n  "
  defp separator(:semicolon), do: "; "

  defp clause(pattern, value, recipe),
    do: recipe.body |> body(value) |> definition(pattern) |> wrap(recipe.wrap)

  defp wrap(clause, :bare), do: clause
  defp wrap(clause, :parens), do: "(#{clause})"
  defp wrap(clause, :double), do: "((#{clause}))"
  defp wrap(clause, :spread), do: "(\n    #{clause}\n  )"

  # How the body ends is what a clause's range gets wrong: a parenthesis the parser does not
  # record (`:unary`), one that closes an argument of a call with no closing token of its own
  # (`:call`), a string that spans lines (with an interpolation and without), one whose last
  # line reads as a comment or whose lines start with a semicolon, a closing delimiter that is
  # escaped inside the sigil.
  defp body(:literal, value), do: {:keyword, value}
  defp body(:parens, value), do: {:keyword, "(#{value})"}
  defp body(:unary, value), do: {:keyword, "(-#{value})"}
  defp body(:call, value), do: {:keyword, "abs (#{value})"}
  defp body(:block, value), do: {:block, "\n    #{value}\n  "}
  defp body(:inline_block, value), do: {:block, " #{value} "}
  defp body(:string, value), do: {:keyword, ~s("\#{#{value}}\n#end")}
  defp body(:raw_string, value), do: {:keyword, ~s("\#{#{value}}" <> "\n  \\"z")}
  defp body(:heredoc, value), do: {:keyword, ~s("""\n  ; \#{#{value}}\n  """)}
  defp body(:sigil, value), do: {:keyword, ~s[~s(\#{#{value}}\\))]}
  defp body(:fn, value), do: {:keyword, "(fn -> #{value} end).()"}
  defp body(:pipe, value), do: {:keyword, "(#{value} |> abs())"}

  defp definition({:keyword, body}, pattern), do: "def f(#{pattern}), do: #{body}"
  defp definition({:block, body}, pattern), do: "def f(#{pattern}) do#{body}end"
end
