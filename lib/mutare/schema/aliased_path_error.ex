defmodule Mutare.Schema.AliasedPathError do
  @moduledoc """
  Raised by `Mutare.Schema.build/2` when a file `:lines` (`--line`) names is one the scan
  already reads under another spelling: in other letter case on a case-insensitive filesystem
  (`LIB/a.ex` beside `lib/a.ex`), or through a hard link.

  Mutare compares paths as spelled, so it would scan that file twice and write one metamutant
  over the other. `files` lists the spellings, sorted.
  """

  defexception [:files]

  @impl true
  def message(%__MODULE__{files: files}) do
    "#{Enum.map_join(files, " and ", &inspect/1)} name the same file, which Mutare would " <>
      "scan once per spelling; spell each --line/:lines file as the report prints it"
  end
end
