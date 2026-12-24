defmodule Mutare.Report.Sarif do
  @moduledoc """
  Renders surviving mutants as a SARIF 2.1.0 log.

  A surviving mutant is a gap in the suite at a specific location, which is exactly what SARIF models — so GitHub code scanning (and other SARIF consumers) surface each survivor as an inline annotation on the PR diff. Only `:survived` results become findings; killed/skipped mutants are not actionable and are omitted. The mutation description (`Mutare.Site.describe/1`) is reused verbatim as the finding message.

  A finding's `region` marks the mutant's position (`Mutare.Site.position_range/1`). Usually that is the span the mutation replaces. Removing a pipe stage rewrites the whole pipe, and its region is the stage. An insertion's region is an insertion point: its end is its start. The run declares `columnKind: utf16CodeUnits` and its columns count UTF-16 code units of the line. The human report and `--line` keep Elixir's source columns.

  Under `:partition_env` (`--partition-db` or `--partition-env`), a partition whose environment failed the tests with no mutant active (`Mutare.Run`'s `:broken_partitions`) becomes a warning-level tool execution notification on the run's invocation, whose descriptor the driver declares among its `notifications`: its kills may be false, so survivors may be missing from the findings.

  Emitted by `mix mutare --report sarif` or `mix mutare --report sarif:path.sarif`.
  """

  alias Mutare.{Result, Site}
  alias Mutare.Report.Columns
  alias Mutare.Run.BrokenPartition

  @schema "https://docs.oasis-open.org/sarif/sarif/v2.1.0/errata01/os/schemas/sarif-schema-2.1.0.json"
  @rule_id "surviving-mutant"
  @broken_partition_id "broken-partition"

  @doc """
  Render the survivors in `results` as a SARIF 2.1.0 log string. `sources` holds the original
  source of every file with a survivor: a region's columns are counted in it.
  `opts[:broken_partitions]` (`Mutare.Run`'s) become notifications on the run's invocation.
  """
  @spec render([Result.t()], %{optional(String.t()) => String.t()}, keyword()) :: String.t()
  def render(results, sources, opts \\ []) do
    survivors = Enum.filter(results, &(&1.status == :survived))
    columns = columns(sources, survivors)
    broken_partitions = Keyword.get(opts, :broken_partitions, [])

    %{
      "$schema" => @schema,
      "version" => "2.1.0",
      "runs" => [
        broken_partitions
        |> invocation(results)
        |> Map.merge(%{
          "tool" => %{"driver" => driver(broken_partitions)},
          "columnKind" => "utf16CodeUnits",
          "results" => Enum.map(survivors, &result(&1, columns))
        })
      ]
    }
    |> JSON.encode!()
  end

  # A notification's `descriptor` names one of the driver's `notifications`, so the
  # driver declares the broken-partition descriptor whenever a notification uses it.
  defp driver([]), do: %{"name" => "Mutare", "rules" => [rule()]}

  defp driver(_broken_partitions),
    do: Map.put(driver([]), "notifications", [broken_partition_descriptor()])

  # The run completed either way; the notifications say its kills on those partitions
  # may be false.
  defp invocation([], _results), do: %{}

  defp invocation(broken_partitions, results) do
    %{
      "invocations" => [
        %{
          "executionSuccessful" => true,
          "toolExecutionNotifications" =>
            Enum.map(broken_partitions, &broken_partition(&1, results))
        }
      ]
    }
  end

  defp broken_partition(%BrokenPartition{partition: partition} = broken, results) do
    %{
      "level" => "warning",
      "descriptor" => %{"id" => @broken_partition_id},
      "message" => %{
        "text" =>
          "Partition #{partition}'s kills may be false: with no mutant active, " <>
            "#{BrokenPartition.rerun_failure(broken)}. " <>
            missing_survivors(BrokenPartition.kills(broken, results))
      }
    }
  end

  defp missing_survivors(1),
    do: "The mutant killed there may be a survivor missing from these results."

  defp missing_survivors(kills),
    do: "Some of the #{kills} mutants killed there may be survivors missing from these results."

  defp broken_partition_descriptor do
    %{
      "id" => @broken_partition_id,
      "name" => "BrokenPartition",
      "shortDescription" => %{"text" => "A partition's kills may be false."},
      "fullDescription" => %{
        "text" =>
          "With no mutant active, the tests behind one of the partition's kills failed " <>
            "there, or the application would not start, while the same tests passed on " <>
            "partition 1, so its environment, not the mutation, may have killed every " <>
            "mutant run there."
      }
    }
  end

  defp rule do
    %{
      "id" => @rule_id,
      "name" => "SurvivingMutant",
      "shortDescription" => %{"text" => "A mutant survived the test suite."},
      "fullDescription" => %{
        "text" =>
          "The suite still passed when this code was mutated, so no test " <>
            "distinguishes the original behaviour from the mutation."
      }
    }
  end

  # Each file with a finding is read once, for all its regions.
  defp columns(sources, survivors) do
    for file <- survivors |> Enum.map(& &1.site.file) |> Enum.uniq(), into: %{} do
      {file, Columns.new(Map.fetch!(sources, file))}
    end
  end

  defp result(%Result{site: site}, columns) do
    %{
      "ruleId" => @rule_id,
      "level" => "warning",
      "message" => %{"text" => Site.describe(site)},
      "locations" => [location(site, Map.fetch!(columns, site.file))]
    }
  end

  defp location(%Site{} = site, columns) do
    %{
      "physicalLocation" => %{
        "artifactLocation" => %{"uri" => site.file},
        "region" => region(Site.position_range(site), columns)
      }
    }
  end

  # Columns are 1-based and the end is exclusive, as in the range, and count UTF-16 code
  # units, as the run's `columnKind` declares. An insertion is the region of no length the
  # specification calls an insertion point: its end is its start.
  defp region(range, columns) do
    %{start: start, end: finish} = Columns.utf16(columns, range)

    %{
      "startLine" => start[:line],
      "startColumn" => start[:column],
      "endLine" => finish[:line],
      "endColumn" => finish[:column]
    }
  end
end
