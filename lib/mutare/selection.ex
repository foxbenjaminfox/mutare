defmodule Mutare.Selection do
  @moduledoc false

  # Which mutants a run tests: the scoping options, resolved by `Mutare.Schema` into the one
  # value that the count pass (`Mutare.Transform.ClaimState`) and the schema's site filter both
  # ask through `selects?/4`, so the ids the metamutant emits are exactly the sites the run keeps.
  #
  # The scoping options come in two kinds, which combine differently:
  #
  #   * **Selections** say what the run covers, and they add up. `:paths` selects whole files
  #     (`whole`: the files discovery found under them) and `:lines` selects lines and
  #     positions (`lines`, a `Mutare.LineScope`). A mutant either one selects is selected.
  #   * **Filters** narrow what was selected, whichever selection it came from. The file
  #     filters (`:exclude`, an umbrella's chosen apps) act at discovery,
  #     by leaving files out of `whole` and out of the scan; `:max_mutants` acts on
  #     the finished sites. The one filter that acts per line is `:within_lines` (what
  #     `--since` sets), kept here as `within`: `nil`, or the `{file, line}` pairs a selected
  #     mutant must also sit on.

  alias Mutare.LineScope

  @enforce_keys [:whole, :lines, :within]
  defstruct @enforce_keys

  @type within :: MapSet.t({String.t(), pos_integer()}) | nil

  @type t :: %__MODULE__{
          whole: MapSet.t(String.t()),
          lines: LineScope.t(),
          within: within()
        }

  @doc """
  The selection of the root-relative files in `whole` and the entries of `lines` (`nil` for
  none), filtered by `within`.
  """
  @spec new(Enumerable.t(String.t()), LineScope.t() | nil, within()) :: t()
  def new(whole, lines, within),
    do: %__MODULE__{whole: MapSet.new(whole), lines: lines || MapSet.new(), within: within}

  @doc "The files with at least one named line that passes the line filter."
  @spec named_files(t()) :: MapSet.t(String.t())
  def named_files(%__MODULE__{lines: lines, within: nil}), do: LineScope.files(lines)

  def named_files(%__MODULE__{lines: lines, within: within}) do
    for entry <- lines,
        file = elem(entry, 0),
        MapSet.member?(within, {file, elem(entry, 1)}),
        into: MapSet.new(),
        do: file
  end

  @doc "Whether `selection` selects a mutant in `file` keyed at `line`/`column`."
  @spec selects?(t(), String.t(), pos_integer() | nil, pos_integer() | nil) :: boolean()
  def selects?(%__MODULE__{} = selection, file, line, column) do
    selected? =
      MapSet.member?(selection.whole, file) or
        LineScope.selects?(selection.lines, file, line, column)

    selected? and (is_nil(selection.within) or MapSet.member?(selection.within, {file, line}))
  end

  @doc """
  The part of `selection` that speaks about each of `files`, in order, for that file's count
  worker: `nil` when it selects every mutant there (the file is selected whole and no line
  filter applies), so the count takes its unrestricted path and the file's metamutant does not
  depend on the rest of the selection.

  A worker is handed its own part rather than the whole selection, which holds every file
  selected whole: a task copies what it is given, so the whole selection, sent to each of n
  workers, would cost time quadratic in n. The line entries are grouped by file once, for
  the same reason.
  """
  @spec by_file(t(), [String.t()]) :: [t() | nil]
  def by_file(%__MODULE__{} = selection, files) do
    lines = group_by_file(selection.lines)
    within = selection.within && group_by_file(selection.within)

    for file <- files do
      whole? = MapSet.member?(selection.whole, file)

      if is_nil(within) and whole? do
        nil
      else
        %__MODULE__{
          whole: if(whole?, do: MapSet.new([file]), else: MapSet.new()),
          lines: Map.get(lines, file, MapSet.new()),
          within: within && Map.get(within, file, MapSet.new())
        }
      end
    end
  end

  defp group_by_file(entries) do
    entries
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {file, in_file} -> {file, MapSet.new(in_file)} end)
  end
end
