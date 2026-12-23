defmodule Mutare.Schema.UnparseableSourceError do
  @moduledoc """
  Raised by `Mutare.Schema.build/2` when a scanned file does not parse as Elixir.

  A file Mix compiles has to parse, so one that does not is either broken, and the project's
  own compile fails on it too, or not Elixir source: a generator template with EEx tags in a
  `.ex` file, say, reached by a `:paths` entry outside the project's `elixirc_paths`. An
  `:exclude` entry leaves the second kind out of the scan.

  `files` lists every such file of the scan, in scan order, each with the exception Elixir's
  parser raised: a `SyntaxError`, `TokenMissingError` or `MismatchedDelimiterError`, or a
  `UnicodeConversionError` for bytes that are not UTF-8.
  """

  defexception [:files]

  @type t :: %__MODULE__{files: [{String.t(), Exception.t()}]}

  @impl true
  def message(%__MODULE__{files: files}) do
    paths = Enum.map(files, &elem(&1, 0))

    """
    #{subject(paths)} not parse as Elixir, so Mutare cannot mutate #{pronoun(paths)}:

    #{Enum.map_join(files, "\n\n", &diagnostic/1)}

    Fix #{pronoun(paths)}, or where the project does not compile #{pronoun(paths)}, leave \
    #{pronoun(paths)} out of the scan: add #{Enum.map_join(paths, ", ", &inspect/1)} to \
    `exclude:` in .mutare.exs (or pass #{Enum.map_join(paths, " ", &("--exclude " <> &1))}, \
    which replaces that list for the run)\
    """
  end

  defp subject([path]), do: "#{path} does"
  defp subject(paths), do: "#{length(paths)} files do"

  defp pronoun([_path]), do: "it"
  defp pronoun(_paths), do: "them"

  # The parser's own diagnostic, naming the file as the scan spells it: the exception was
  # raised over a string, so it says `nofile`. A `UnicodeConversionError` names no file.
  defp diagnostic({path, %UnicodeConversionError{} = error}),
    do: "#{path}: #{Exception.message(error)}"

  defp diagnostic({path, error}), do: Exception.message(%{error | file: path})
end
