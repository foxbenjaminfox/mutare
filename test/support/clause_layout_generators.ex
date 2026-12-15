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
  separator after the last statement would also be, and one that starts the next (NOTES "A replacement is rendered without its context", under "A clause
  drop takes the `;` that follows it"). A fix for either adds its value to `separator` here,
  as any new way to write a clause is added as a value of its dimension, so that the
  pairwise cover crosses it with all the others.
  """
  use PropCheck

  alias Mutare.Test.Pairwise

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
        :heredoc,
        :sigil,
        :fn,
        :pipe
      ],
      neighbours: [:both, :before, :after, :none],
      eol: [:lf, :crlf],
      closer: [:newline, :inline]
    ]

  @doc "Recipes that together contain every pair of values from two different dimensions."
  def pairwise, do: Pairwise.recipes(dimensions())

  @doc "The cross-dimension value pairs one recipe contains."
  def pairs(recipe), do: Pairwise.pairs(recipe, dimensions())

  def recipe do
    let values <- Enum.map(dimensions(), fn {_dimension, values} -> elements(values) end) do
      dimensions() |> Keyword.keys() |> Enum.zip(values) |> Map.new()
    end
  end

  @doc """
  Whether a recipe is the one layout known to be ranged wrongly: the last clause of the
  module, its body a string that spans lines, with the module's `end` on the string's last
  line. The clause has no separator, so Sourceror ends it at the string, whose end column it
  counts from the string's first line (NOTES "A replacement is rendered without its
  context", Known limits).
  """
  def known_limit?(recipe) do
    recipe.body == :string and recipe.closer == :inline and recipe.wrap == :bare and
      recipe.neighbours in [:before, :none]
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
  # (`:call`), a string whose last line reads as a comment or whose lines start with a
  # semicolon, a closing delimiter that is escaped inside the sigil.
  defp body(:literal, value), do: {:keyword, value}
  defp body(:parens, value), do: {:keyword, "(#{value})"}
  defp body(:unary, value), do: {:keyword, "(-#{value})"}
  defp body(:call, value), do: {:keyword, "abs (#{value})"}
  defp body(:block, value), do: {:block, "\n    #{value}\n  "}
  defp body(:inline_block, value), do: {:block, " #{value} "}
  defp body(:string, value), do: {:keyword, ~s("\#{#{value}}\n#end")}
  defp body(:heredoc, value), do: {:keyword, ~s("""\n  ; \#{#{value}}\n  """)}
  defp body(:sigil, value), do: {:keyword, ~s[~s(\#{#{value}}\\))]}
  defp body(:fn, value), do: {:keyword, "(fn -> #{value} end).()"}
  defp body(:pipe, value), do: {:keyword, "(#{value} |> abs())"}

  defp definition({:keyword, body}, pattern), do: "def f(#{pattern}), do: #{body}"
  defp definition({:block, body}, pattern), do: "def f(#{pattern}) do#{body}end"
end
