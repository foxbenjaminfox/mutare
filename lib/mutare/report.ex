defmodule Mutare.Report do
  @moduledoc """
  Renders mutation results for the human report.

  Diffs are patched against the original source via `Sourceror.patch_string` at the site's recorded range, so untouched source stays byte-identical and a survivor reads as a precise source-range change. A replacement is parenthesized where its position would otherwise reread it (`!(a == b)` → `(a == b)` beside a `|>`, a `-1` for the `0.75` of `-0.75`), on the assumption that binary operators are spaced as `mix format` writes them: in unformatted `a-0`, a `-1` replacement is patched as `a--1`.

  The mutation score and tallies in the report come from `Mutare.Score`, which also implements the CI gates; this module only renders.
  """

  alias Mutare.{Result, Score, Site}
  alias Mutare.Report.HarnessDiagnostic
  alias Mutare.Result.Status
  alias Mutare.Run.BrokenPartition
  alias Mutare.Transform.NodeRange

  @doc "Apply a single mutation to the original source string."
  @spec patch(Site.t(), String.t()) :: String.t()
  def patch(%Site{} = site, source), do: patch_range(source, site.range, site.mutated_code)

  @doc false
  @spec patch_range(String.t(), map(), String.t()) :: String.t()
  def patch_range(source, range, change) do
    if String.contains?(source, "\r\n") do
      # Sourceror.patch_string counts CRLF as two line breaks. Give it only
      # the affected lines, keeping the first line's indentation. Every
      # newline inside that window is replaced anyway. Leave the original
      # line endings on either side intact, even in a mixed file.
      span = range.end[:line] - range.start[:line] + 1
      {before, tail} = Enum.split(String.split(source, "\n"), range.start[:line] - 1)
      {lines, rest} = Enum.split(tail, span)
      window = lines |> Enum.join("\n") |> String.replace("\r\n", "\n")

      local = %{
        start: [line: 1, column: range.start[:column]],
        end: [line: span, column: range.end[:column]]
      }

      Enum.join(before ++ [patch_lines(window, local, change) | rest], "\n")
    else
      patch_lines(source, range, change)
    end
  end

  defp patch_lines(text, range, change) do
    change = indented(change, text, range)
    Sourceror.patch_string(text, [Sourceror.Patch.new(range, change, false)])
  end

  # A replacement that spans lines is rendered from column 1, so the lines after its first
  # take the indentation of the line it lands on, as `Sourceror.patch_string/2` would give
  # them. A line that continues a string or sigil is that literal's text, though, and is left
  # as it is: indented, the patch would show a string the mutant never held.
  defp indented(change, text, range) do
    case String.split(change, "\n") do
      [_one_line] ->
        change

      [first | rest] ->
        landing = text |> String.split("\n") |> Enum.at(range.start[:line] - 1)

        [indentation] =
          Regex.run(~r/^(?:  )*/, String.slice(landing, 0, range.start[:column] - 1))

        literal = literal_continuations(change)

        rest
        |> Enum.with_index(2)
        |> Enum.map(fn {line, number} ->
          if number in literal, do: line, else: indentation <> line
        end)
        |> then(&Enum.join([first | &1], "\n"))
    end
  end

  # The lines of `code` that begin inside a quote- or sigil-delimited literal. A heredoc's
  # lines are not among them: its text is counted from its closing fence, which is indented
  # with them. A replacement that does not parse alone (a clause, a keyword key) has every
  # line indented.
  defp literal_continuations(code) do
    case Sourceror.parse_string(code, emit_warnings: false) do
      {:ok, quoted} ->
        {_quoted, lines} = Macro.prewalk(quoted, MapSet.new(), &{&1, continuations(&1, &2)})
        lines

      {:error, _reason} ->
        MapSet.new()
    end
  end

  defp continuations({_form, meta, _args} = node, lines) when is_list(meta) do
    with delimiter when is_binary(delimiter) <- meta[:delimiter],
         false <- delimiter in [~S/"""/, ~S/'''/],
         %{start: start, end: finish} <- NodeRange.get(node) do
      Enum.into((start[:line] + 1)..finish[:line]//1, lines)
    else
      _ -> lines
    end
  end

  defp continuations(_node, lines), do: lines

  @doc """
  Header line for a surviving mutant, e.g.
  `lib/x.ex:42:7  [relational, in-place]  SURVIVED`.

  A mutation with a note appends it as a trailing `— note`, matching the ignored
  mutant reason format.
  """
  @spec header(Site.t()) :: String.t()
  def header(%Site{} = site) do
    "#{Site.location(site)}  [#{site.mutator}, #{kind(site.kind)}]  SURVIVED#{optional_suffix(site.note)}"
  end

  # The trailing "  — <text>" appended to a SURVIVED/IGNORED line for a Site's note or ignore
  # reason; empty when the field is absent.
  defp optional_suffix(nil), do: ""
  defp optional_suffix(text), do: "  — #{text}"

  defp kind(:in_place), do: "in-place"
  defp kind(:lifted), do: "lifted"

  @doc """
  A `-`/`+` diff of the lines touched by the mutation.

  The diff is line-based within the site's source range. Changed lines are shown
  as deletions and insertions; unchanged lines inside a multi-line fragment are
  shown as context. This keeps multi-line replacements aligned when a mutation adds
  or removes a line in the middle of the fragment.
  """
  @spec diff(Site.t(), String.t()) :: String.t()
  def diff(%Site{} = site, source) do
    original_lines = String.split(source, "\n")
    patched_lines = String.split(patch(site, source), "\n")

    first = site.range.start[:line]
    last = site.range.end[:line]
    # The patch replaces only the bytes within the site range, so every line after
    # `last` shifts by the change in total line count: the patched fragment occupies
    # the same first line through `last + delta`. Diffing the two windows against each
    # other (rather than pairing line `n` with line `n`) keeps the unchanged tail aligned.
    patched_last = last + (length(patched_lines) - length(original_lines))
    patched = window(patched_lines, first, patched_last)

    # A clause drop often leaves just indentation. A neighbouring statement
    # on the same line, however, must still appear on the added side.
    patched =
      if site.operation == :delete,
        do: Enum.reject(patched, &(String.trim(&1) == "")),
        else: patched

    window(original_lines, first, last)
    |> List.myers_difference(patched)
    |> Enum.flat_map(&diff_lines/1)
    |> Enum.join("\n")
  end

  # The lines `first..last` (1-based, inclusive) of an already-split source.
  defp window(lines, first, last), do: Enum.slice(lines, (first - 1)..(last - 1)//1)

  # Render one Myers edit chunk: kept lines as ` ` context, removed as `-`, added as `+`.
  defp diff_lines({:eq, lines}), do: Enum.map(lines, &(" " <> &1))
  defp diff_lines({:del, lines}), do: Enum.map(lines, &("-" <> &1))
  defp diff_lines({:ins, lines}), do: Enum.map(lines, &("+" <> &1))

  @doc "Full diff block (header + diff) for one survivor."
  @spec survivor(Site.t(), String.t()) :: String.t()
  def survivor(%Site{} = site, source) do
    header(site) <> "\n" <> diff(site, source)
  end

  @doc """
  The lines holding mutants no test ran, one line per file, with runs of
  consecutive lines collapsed into a range. Files keep the order of `results`.
  Returns `""` when every mutant was covered.

  Listing each uncovered mutant would flood a large run, since a line can hold
  many; collapsing to lines keeps the section proportional to the untested
  regions. Only strictly consecutive lines merge: a line with no uncovered
  mutant between two that have one may be covered or outside the run's scope,
  so a range never spans it.

      iex> results = [
      ...>   %Mutare.Result{status: :no_coverage, site: %Mutare.Site{file: "lib/a.ex", line: 13}},
      ...>   %Mutare.Result{status: :no_coverage, site: %Mutare.Site{file: "lib/a.ex", line: 12}},
      ...>   %Mutare.Result{status: :killed, site: %Mutare.Site{file: "lib/a.ex", line: 20}},
      ...>   %Mutare.Result{status: :no_coverage, site: %Mutare.Site{file: "lib/a.ex", line: 30}},
      ...>   %Mutare.Result{status: :no_coverage, site: %Mutare.Site{file: "lib/b.ex", line: 7}}
      ...> ]
      iex> Mutare.Report.no_coverage(results)
      "no test ran the mutants on:\\n  lib/a.ex:12-13, 30\\n  lib/b.ex:7"
  """
  @spec no_coverage([Result.t()]) :: String.t()
  def no_coverage(results) do
    case Enum.filter(results, &(&1.status == :no_coverage)) do
      [] ->
        ""

      uncovered ->
        files =
          uncovered
          |> Enum.group_by(& &1.site.file, & &1.site.line)
          |> Map.new(fn {file, lines} -> {file, line_ranges(lines)} end)

        lines =
          uncovered
          |> Enum.map(& &1.site.file)
          |> Enum.uniq()
          |> Enum.map(&"  #{&1}:#{Map.fetch!(files, &1)}")

        Enum.join(["no test ran the mutants on:" | lines], "\n")
    end
  end

  # Sorted, deduplicated lines as `12-13, 30`.
  defp line_ranges(lines) do
    lines
    |> Enum.sort()
    |> Enum.dedup()
    |> Enum.chunk_while(
      nil,
      fn
        line, nil -> {:cont, {line, line}}
        line, {first, last} when line == last + 1 -> {:cont, {first, line}}
        line, run -> {:cont, run, {line, line}}
      end,
      fn run -> {:cont, run, nil} end
    )
    |> Enum.map_join(", ", fn
      {line, line} -> "#{line}"
      {first, last} -> "#{first}-#{last}"
    end)
  end

  @doc """
  One line for an ignored mutant, e.g.
  `lib/x.ex:42:7  [arithmetic]  IGNORED  — off-by-one is intentional`.

  The trailing `— reason` is present only when the directive carried one, so a
  bare `# mutare:ignore` reads as `… IGNORED` with nothing after it.
  """
  @spec ignored(Site.t()) :: String.t()
  def ignored(%Site{} = site) do
    "#{Site.location(site)}  [#{site.mutator}]  IGNORED#{optional_suffix(site.ignore_reason)}"
  end

  @doc """
  One line for a harness-errored mutant, including a compact diagnostic.
  """
  @spec harness_error(Result.t()) :: String.t()
  def harness_error(%Result{site: %Site{} = site} = result) do
    "#{Site.location(site)}  [#{site.mutator}]  HARNESS_ERROR  — " <>
      HarnessDiagnostic.summary(result)
  end

  @doc """
  One line for a partition whose environment failed the run's tests with no mutant
  active (`Mutare.Run.BrokenPartition`), e.g.
  `partition 2  BROKEN  — with no mutant active, the tests that killed mutant 12 failed: ** (RuntimeError) no database`.
  """
  @spec broken_partition(BrokenPartition.t()) :: String.t()
  def broken_partition(%BrokenPartition{partition: partition} = broken) do
    "partition #{partition}  BROKEN  — with no mutant active, " <>
      BrokenPartition.rerun_failure(broken)
  end

  @doc """
  Render the whole report from results and a `%{file => original_source}` map.

  The report lists each survivor as a diff, then the lines holding mutants no
  test ran (`no_coverage/1`), then ignored mutants and harness errors, one per
  line, then the partitions whose kills may be false, and ends with the
  `summary/2` tally.
  """
  @spec render([Result.t()], %{optional(String.t()) => String.t()}) :: String.t()
  def render(results, sources), do: render(results, sources, [])

  @doc """
  Renders the human report with the same arity as machine reporters.

  `opts[:scope]` is the `summary/2` scope note, and `opts[:broken_partitions]`
  (`Mutare.Run`'s) the partitions whose kills may be false; the other options are
  ignored (score gating is handled by the caller).
  """
  @spec render([Result.t()], %{optional(String.t()) => String.t()}, keyword()) :: String.t()
  def render(results, sources, opts) do
    survivors = Enum.filter(results, &(&1.status == :survived))

    blocks =
      Enum.map_join(survivors, "\n\n", fn %Result{site: site} ->
        survivor(site, Map.fetch!(sources, site.file))
      end)

    [
      survivor_section(survivors, blocks),
      no_coverage(results),
      ignored_section(results),
      harness_error_section(results),
      broken_partition_section(Keyword.get(opts, :broken_partitions, []), results),
      summary(results, opts[:scope])
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  @doc """
  One-line tally, e.g. `mutation score: 66.7%  (2 killed, 1 survived, 3 total)`.

  A run that tested only part of the project (`--since`, `--line`, …) passes the
  flags that chose that part as `scope`, appended as a trailing `— scoped by …`:
  its score is over those mutants alone, not the project's.

      iex> Mutare.Report.summary([
      ...>   %Mutare.Result{status: :killed},
      ...>   %Mutare.Result{status: :survived}
      ...> ])
      "mutation score: 50.0%  (1 killed, 1 survived, 2 total)"

      iex> Mutare.Report.summary([%Mutare.Result{status: :killed}], "--since main")
      "mutation score: 100.0%  (1 killed, 0 survived, 1 total)  — scoped by --since main"
  """
  @spec summary([Result.t()], String.t() | nil) :: String.t()
  def summary(results, scope \\ nil) do
    counts = Enum.frequencies_by(results, & &1.status)

    # One labelled count per status, in the registry's render order; the unusual
    # statuses (everything but `:killed`/`:survived`, which are `always_in_summary?`)
    # appear only when nonzero. Driven by `Mutare.Result.Status` so a new status is
    # tallied without editing this list (CLAUDE.md "Result statuses").
    tally =
      Status.all()
      |> Enum.flat_map(fn descriptor ->
        n = Map.get(counts, descriptor.name, 0)

        if descriptor.always_in_summary? or n > 0,
          do: ["#{n} #{descriptor.summary_label}"],
          else: []
      end)
      |> Kernel.++(["#{length(results)} total"])
      |> Enum.join(", ")

    "mutation score: #{Score.percent(Score.score(results))}%  (#{tally})" <>
      optional_suffix(scope && "scoped by #{scope}")
  end

  # --- internals -----------------------------------------------------------

  # Equivalent mutant: dropping this clause changes nothing. With no survivors,
  # `blocks` is already "" (an empty `Enum.map_join`), so the general clause
  # returns "" too. Unkillable — scoped to the clause-drop so the `"" -> "mutare"`
  # string sibling (killed by the no-survivors render test) still counts.
  # mutare:ignore[clause_drop] the general clause already returns "" for no survivors
  defp survivor_section([], _blocks), do: ""
  defp survivor_section(_survivors, blocks), do: blocks

  # The `# mutare:ignore` roll-call: one line per ignored mutant, each carrying
  # its reason (when given), so an exclusion documents itself in the output. Empty
  # when nothing was ignored — `render/2` then drops the blank section.
  defp ignored_section(results) do
    results
    |> Enum.filter(&(&1.status == :ignored))
    |> Enum.map_join("\n", fn %Result{site: site} -> ignored(site) end)
  end

  # Harness errors are infrastructure failures, not survivor diffs. List them so
  # the final report carries the same triage clue the live warning did.
  defp harness_error_section(results) do
    results
    |> Enum.filter(&(&1.status == :harness_error))
    |> Enum.map_join("\n", &harness_error/1)
  end

  # A broken partition's kills stand as recorded, so the summary's score counts them;
  # say how many there are on each.
  defp broken_partition_section([], _results), do: ""

  defp broken_partition_section(broken_partitions, results) do
    lines =
      Enum.map(broken_partitions, fn %BrokenPartition{partition: partition} = broken ->
        kills = BrokenPartition.kills(broken, results)

        broken_partition(broken) <>
          "\n  #{kills} kill#{if kills != 1, do: "s"} on partition #{partition} may be false"
      end)

    Enum.join(
      lines ++
        ["The mutation score below counts these kills; fix the partitions and rerun."],
      "\n"
    )
  end
end
