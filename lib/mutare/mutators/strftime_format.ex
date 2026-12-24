defmodule Mutare.Mutators.StrftimeFormat do
  @moduledoc """
  Mutates the directives of a `Calendar.strftime/2,3` format string. Each replacement prints the same text as the original for some dates and times and different text for others, so a mutant survives exactly when no test formats a value that tells the two apart.

  ## Replacements

    * `clock` — exchange `%H` and `%I`. The 24-hour and 12-hour clocks print the same hour from 01:00 to 12:59.
    * `field` — exchange `%m` and `%d`, or `%M` and `%S`. The pair prints the same text when the two fields hold the same number, as on the first of January or at `:00:00`.
    * `padding` — add the `-` flag to an unflagged `%d`, `%m`, `%H`, `%I` or `%j`, or remove it from a flagged one. Padding shows only on a value with fewer digits than the field's width.

  A replaced directive keeps its flag and width. A `field` exchange is offered once for each pair in a format, at the first directive of the pair: `"%Y-%m-%d"` gets `"%Y-%d-%d"` and not also `"%Y-%m-%m"`, because both survive the same fixtures.

  ## What is not offered

  `Mutare.Mutators.StringLiteral` already replaces the whole format with `""` and `"mutare"`, and any test that reads the formatted text kills both. A directive change that alters the text for every input is killed by those same tests, so it would cost a run and say nothing new. That leaves out `%Y`/`%y`, `%a`/`%A`, `%b`/`%B` (the same text only in May), `%p`/`%P`, `%z`/`%Z`, `%m`/`%M` (the same only where the month equals the minute, and `%M` raises for a `Date`), and removing a directive. Padding on `%M`, `%S`, `%y` and `%Y` is left alone too.

  ## Positions

  The family declares the format argument of `Calendar.strftime/2,3` as an argument mark, `:strftime_format`, and mutates a plain string literal there. A format held in a module attribute or a variable is not a literal at that position and gets no mutants. An interpolated string is left alone.

  Add a function of your own that takes a format with the `argument_marks:` option:

      [argument_marks: [
        {MyApp.Format, :date, 2, [1], :strftime_format}
      ]]

  The format must be one `Calendar.strftime/3` accepts. A format it rejects, such as one in another library's dialect, gets no mutants.

  ## Filterable variants

  Qualify a `# mutare:ignore` filter with `:label` to suppress one kind (`c:Mutare.Mutator.variants/0`): `clock`, `field` or `padding`. For example, `# mutare:ignore[strftime:padding]`.
  """
  @behaviour Mutare.Mutator

  alias Mutare.AST
  alias Mutare.Mutator.Mutation

  @mark :strftime_format

  # A value with every field `Calendar.strftime/3` can ask for, so formatting it raises only
  # for a format the function itself rejects.
  @sample ~U[2024-03-05 14:07:09.000123Z]

  @clock %{?H => ?I, ?I => ?H}
  @field %{?m => ?d, ?d => ?m, ?M => ?S, ?S => ?M}
  @padded ~c"dmHIj"

  @impl Mutare.Mutator
  def name, do: :strftime

  @impl Mutare.Mutator
  def variants, do: ~w(clock field padding)

  @doc """
  The mark label of a strftime format position. Declare it for your own functions with the
  `argument_marks:` option.
  """
  @spec mark() :: atom()
  def mark, do: @mark

  @impl Mutare.Mutator
  def argument_marks(_config) do
    for arity <- [2, 3], do: {Calendar, :strftime, arity, [1], @mark}
  end

  # `mutate/2` takes precedence at dispatch, so only a marked format position is mutated.
  # `mutate/1` reads any string literal as a format and stays directly callable in tests.
  @impl Mutare.Mutator
  def mutate(node, context) do
    if Mutare.Mutator.marked?(context, @mark), do: mutate(node), else: :skip
  end

  @impl Mutare.Mutator
  def mutate({:__block__, _meta, [format]}) when is_binary(format) do
    with {:ok, tokens} <- tokens(format, []),
         true <- accepted?(format),
         [_ | _] = mutations <- mutations(tokens) do
      mutations
    else
      _ -> :skip
    end
  end

  def mutate(_node), do: :skip

  # A replacement is a conversion `Calendar.strftime/3` takes with any flag and width, or
  # the `-` flag on a bare directive, so an accepted format stays accepted.
  defp mutations(tokens) do
    for {{:directive, _flag, _width, conversion} = directive, index} <- Enum.with_index(tokens),
        {label, replacement} <-
          replacements(directive, first_of_pair?(tokens, index, conversion)) do
      tokens
      |> List.replace_at(index, replacement)
      |> render()
      |> AST.literal()
      |> Mutation.tagged(label)
    end
  end

  defp replacements({:directive, flag, width, conversion}, first_of_pair?) do
    clock(flag, width, conversion) ++
      field(flag, width, conversion, first_of_pair?) ++ padding(flag, width, conversion)
  end

  defp clock(flag, width, conversion) do
    case @clock do
      %{^conversion => other} -> [{"clock", {:directive, flag, width, other}}]
      _ -> []
    end
  end

  defp field(flag, width, conversion, true),
    do: [{"field", {:directive, flag, width, Map.fetch!(@field, conversion)}}]

  defp field(_flag, _width, _conversion, false), do: []

  defp padding("", "", conversion) when conversion in @padded,
    do: [{"padding", {:directive, "-", "", conversion}}]

  defp padding("-", "", conversion) when conversion in @padded,
    do: [{"padding", {:directive, "", "", conversion}}]

  defp padding(_flag, _width, _conversion), do: []

  # Whether the directive at `index` is the first in the format of its field pair. Both
  # directions of an exchange survive the same fixtures, so one mutant asks the question.
  defp first_of_pair?(tokens, index, conversion) do
    case @field do
      %{^conversion => other} ->
        tokens
        |> Enum.take(index)
        |> Enum.all?(fn
          {:directive, _flag, _width, earlier} -> earlier not in [conversion, other]
          _text -> true
        end)

      _ ->
        false
    end
  end

  # `%`, an optional flag, an optional width, and one conversion byte. The mutable
  # conversions are letters, so reading a modifier this grammar does not know as a
  # conversion only leaves that directive unmutated. `accepted?/1` is what decides
  # whether the format is valid.
  defp tokens("", acc), do: {:ok, Enum.reverse(acc)}

  defp tokens("%" <> rest, acc) do
    {flag, rest} = flag(rest)
    {width, rest} = width(rest, "")

    case rest do
      <<conversion, rest::binary>> ->
        tokens(rest, [{:directive, flag, width, conversion} | acc])

      "" ->
        :error
    end
  end

  defp tokens(format, acc) do
    case :binary.split(format, "%") do
      [text] -> {:ok, Enum.reverse([{:text, text} | acc])}
      [text, rest] -> tokens("%" <> rest, [{:text, text} | acc])
    end
  end

  defp flag(<<flag, rest::binary>>) when flag in ~c"-0_", do: {<<flag>>, rest}
  defp flag(rest), do: {"", rest}

  defp width(<<digit, rest::binary>>, acc) when digit in ?0..?9, do: width(rest, acc <> <<digit>>)
  defp width(rest, acc), do: {acc, rest}

  defp render(tokens) do
    Enum.map_join(tokens, fn
      {:text, text} -> text
      {:directive, flag, width, conversion} -> "%" <> flag <> width <> <<conversion>>
    end)
  end

  # A rejected format raises `ArgumentError`; anything else is a defect to surface.
  defp accepted?(format) do
    is_binary(Calendar.strftime(@sample, format))
  rescue
    ArgumentError -> false
  end
end
