defmodule Mutare.LineScope do
  @moduledoc false

  # The line entries of a selection (`--line`, `lines:` in `.mutare.exs`), read in one place.
  # An entry names a whole line, `{file, line}`, or one position on it,
  # `{file, line, column}`: the `line:column` a `Mutare.Site` is keyed at
  # (`Mutare.Site.position/1`), which the human report prints and a user pastes back. A
  # position selects every mutant keyed there — nested nodes that start at one character
  # share it, so it narrows a line rather than naming one mutant.
  #
  # `Mutare.Selection` combines these entries with the files selected whole and the
  # `--since` line filter; it is what the schema and the count pass ask.

  @type entry :: {String.t(), pos_integer()} | {String.t(), pos_integer(), pos_integer()}
  @type t :: MapSet.t(entry())

  @doc "The files a scope names."
  @spec files(t()) :: MapSet.t(String.t())
  def files(scope), do: MapSet.new(scope, &elem(&1, 0))

  @doc "Whether `scope` selects a mutant in `file` keyed at `line`/`column`."
  @spec selects?(t(), String.t(), pos_integer() | nil, pos_integer() | nil) :: boolean()
  def selects?(scope, file, line, column),
    do: MapSet.member?(scope, {file, line}) or MapSet.member?(scope, {file, line, column})
end
