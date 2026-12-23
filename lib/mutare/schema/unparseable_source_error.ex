defmodule Mutare.Schema.UnparseableSourceError do
  @moduledoc """
  Raised by `Mutare.Schema.build/2` or `Mutare.Schema.from_files/5` when a scanned
  file does not parse as Elixir.

  A file Mix compiles has to parse, so one that does not is either broken, and the project's
  own compile fails on it too, or not Elixir source: a generator template with EEx tags in a
  `.ex` file, say, reached by a `:paths` entry outside the project's `elixirc_paths`.
  Leave such a file out with `:exclude` during discovery or omit it from the explicit list.

  `files` lists every such file of the scan, in scan order, each with the exception Elixir's
  parser raised: a `SyntaxError`, `TokenMissingError` or `MismatchedDelimiterError`, or a
  `UnicodeConversionError` for bytes that are not UTF-8.
  """

  defexception [:files, entry_point: :build]

  @type t :: %__MODULE__{
          files: [{String.t(), Exception.t()}],
          entry_point: :build | :from_files
        }

  @impl true
  def message(%__MODULE__{files: files, entry_point: entry_point}) do
    paths = Enum.map(files, &elem(&1, 0))

    """
    #{subject(paths)} not parse as Elixir, so Mutare cannot mutate #{pronoun(paths)}:

    #{Enum.map_join(files, "\n\n", &diagnostic/1)}

    #{remedy(entry_point, paths)}\
    """
  end

  defp remedy(:from_files, paths) do
    "Fix #{pronoun(paths)} or remove #{pronoun(paths)} from the file list passed to `Schema.from_files/5`."
  end

  defp remedy(:build, paths) do
    patterns = Enum.map(paths, &Mutare.Schema.Glob.escape/1)

    """
    Fix #{pronoun(paths)}. If the project does not compile #{pronoun(paths)}, \
    add #{Enum.map_join(patterns, ", ", &config_entry/1)} to `exclude:` in .mutare.exs \
    (or pass #{Enum.map_join(patterns, " ", &exclude_flag/1)}, which replaces that list for the run).\
    """
  end

  # inspect/2 can spell a C1 control character as a single byte (e.g. \x85).
  defp config_entry(pattern), do: pattern |> Mutare.AST.literal() |> Mutare.AST.to_string()

  # Keep the glob escapes intact through the shell and a leading dash inside the option value.
  defp exclude_flag(pattern), do: "--exclude='" <> String.replace(pattern, "'", "'\\''") <> "'"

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
