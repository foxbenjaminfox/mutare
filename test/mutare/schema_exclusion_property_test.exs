defmodule Mutare.SchemaExclusionPropertyTest do
  @moduledoc """
  The exclusions `Mutare.Schema.UnparseableSourceError` suggests, over generated file names.

  For any files that do not parse beside any that do, the `exclude:` entries the message
  spells and the `--exclude` flags it spells are the same patterns, and a build under them
  scans every file that parses and none that does not. The names are drawn mostly from the
  characters a glob reads (`\\ * ? [ ] { } ,`), and each unparseable file gets the
  neighbours an unescaped or misread pattern would take with it (`a1.ex` beside `a[1].ex`,
  `a@eb.ex` beside `a\\b.ex`), so an exclusion that reaches too far drops a file that parses.

  Each case writes a handful of files and reads the flags back through `sh`; nothing is
  compiled, so this runs in the normal suite and not under `:property`.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias Mutare.Schema
  alias Mutare.Schema.UnparseableSourceError

  @numtests 150
  @max_size 12

  @mutators [Mutare.Mutators.Arithmetic]
  @parses "defmodule A do\n  def f(x), do: x + 1\nend\n"
  @unparseable "["

  # What a glob reads, with the letters its misreadings produce. One letter case only: a
  # case-insensitive filesystem would fold two names into one file.
  @glob_chars ~w(a b 1 @ e \\ * ? [ ] { } ,)
  # What a shell or an Elixir string reads. The remedy is found in the message by the
  # words around it, so no backtick, parenthesis or newline.
  @quoting_chars ["'", "\"", "$", " ", "\t", "-", "^", "!", ".", "~", "#", ";", "&", "\u0085"]

  property "the suggested exclusions leave out the unparseable files and no other",
    numtests: @numtests,
    max_size: @max_size do
    forall {bad, good} <- files() do
      root = project(bad, good)

      try do
        error = assert_raise UnparseableSourceError, fn -> build(root, []) end
        message = Exception.message(error)
        entries = config_entries(message)

        named = Enum.map(error.files, &elem(&1, 0))
        scanned = build(root, exclude: entries).files

        (named == bad and shell_flags(message) == entries and scanned == good)
        |> when_fail(
          IO.puts(
            "exclusion: " <>
              inspect(%{named: named, entries: entries, scanned: scanned, good: good})
          )
        )
      after
        File.rm_rf!(root)
      end
    end
  end

  # --- generators -----------------------------------------------------------

  # Root-relative paths, sorted as the scan orders them: at least one file that does not
  # parse, and the files that do.
  defp files do
    let {bad, good} <- {non_empty(list(name())), list(name())} do
      bad = Enum.uniq(bad)
      good = Enum.uniq(good ++ Enum.flat_map(bad, &neighbours/1)) -- bad
      {paths(bad), paths(good)}
    end
  end

  defp name do
    such_that(
      name <-
        let(
          chars <-
            non_empty(list(frequency([{4, oneof(@glob_chars)}, {1, oneof(@quoting_chars)}]))),
          do: Enum.join(chars)
        ),
      when: scannable?(name)
    )
  end

  # Discovery hides a dot file from a wildcard, so the scan would never meet one.
  defp scannable?(name), do: name != "" and not String.starts_with?(name, ".")

  # The names a pattern for `name` matches when it is not escaped, or is escaped and misread.
  defp neighbours(name) do
    [
      String.replace(name, "\\", "@e"),
      String.replace(name, "\\", ""),
      String.replace(name, ["[", "]", "{", "}"], ""),
      String.replace(name, "?", "a"),
      String.replace(name, "*", ""),
      String.replace(name, "*", "ab")
    ]
    |> Enum.filter(&scannable?/1)
  end

  defp paths(names), do: names |> Enum.map(&"lib/#{&1}.ex") |> Enum.sort()

  # --- the project and the two spellings ------------------------------------

  defp project(bad, good) do
    name = "mutare_exclusion_#{System.pid()}_#{System.unique_integer([:positive])}"
    root = Path.join(System.tmp_dir!(), name)
    File.mkdir_p!(Path.join(root, "lib"))

    for file <- bad, do: File.write!(Path.join(root, file), @unparseable)
    for file <- good, do: File.write!(Path.join(root, file), @parses)
    root
  end

  defp build(root, opts), do: Schema.build(root, [mutators: @mutators] ++ opts)

  # The `exclude:` entries, read as `.mutare.exs` would read them.
  defp config_entries(message) do
    [_, entries] = Regex.run(~r/add (.+) to `exclude:` in \.mutare\.exs/s, message)
    {patterns, _binding} = Code.eval_string("[" <> entries <> "]")
    patterns
  end

  # The `--exclude` flags, read as a shell would read them.
  defp shell_flags(message) do
    [_, flags] = Regex.run(~r/or pass (.+), which replaces that list/s, message)
    {argv, 0} = System.cmd("sh", ["-c", ~S(printf '%s\0' ) <> flags])

    argv
    |> String.split("\0", trim: true)
    |> Enum.map(fn "--exclude=" <> pattern -> pattern end)
  end
end
