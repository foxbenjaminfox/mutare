defmodule Mutare.Report.SarifTest do
  use ExUnit.Case, async: true

  alias Mutare.{Report.Sarif, Result, Site}
  alias Mutare.Run.BrokenPartition

  defp site(id, file \\ "lib/a.ex") do
    %Site{
      id: id,
      file: file,
      line: 3,
      column: 5,
      position_end: [line: 3, column: 11],
      range: %{start: [line: 3, column: 5], end: [line: 3, column: 11]},
      mutator: :relational,
      kind: :in_place,
      operation: :replace,
      original_code: "a >= b",
      mutated_code: "a > b"
    }
  end

  # The source every fixture site is in: its third line holds the site's `a >= b` at column 5.
  @fixture_source "defmodule A do\n  def f(a, b) do\n    a >= b\n  end\nend\n"

  defp decode(results), do: decode(results, Map.new(results, &{&1.site.file, @fixture_source}))
  defp decode(results, sources), do: results |> Sarif.render(sources) |> JSON.decode!()

  defmodule InsertOption do
    @behaviour Mutare.Mutator
    @behaviour Mutare.Mutator.MacroHost
    @behaviour Mutare.CallRouting

    alias Mutare.Mutator.MacroHost.Target

    def name, do: :insert_option
    def hosted_macros, do: [{:*, :opts, 1}]
    def call_routes, do: [{:*, :opts, 1, :hosted}]

    def host(%{arguments: [{:__block__, meta, [[]]}]}, _context) do
      point = meta[:closing]
      empty = {:__block__, [], []}

      wrap = fn
        ^empty -> []
        option -> [option]
      end

      splice = fn {head, meta, _}, selector -> {head, meta, [selector]} end

      [Target.new(empty, [:foo], splice, wrap: wrap, range: Sourceror.Range.new(point, point))]
    end
  end

  test "a host inserts between the brackets and reports the insertion point" do
    source = """
    defmodule Options do
      def run do
        opts([])
      end
      defp opts(list), do: list
    end
    """

    assert [_] = Mutare.Test.SourcePatch.assert_patches(source, [InsertOption], run: [])
    [{site, region}] = regions(source, mutators: [InsertOption])
    assert Mutare.Report.patch(site, source) == String.replace(source, "opts([])", "opts([:foo])")
    assert site.range.start == site.range.end
    assert Site.position(site) == "3:11"
    # A region of no length is the specification's insertion point. With no end it would
    # run to the end of the line.
    assert region == %{"startLine" => 3, "startColumn" => 11, "endLine" => 3, "endColumn" => 11}
  end

  test "emits a SARIF 2.1.0 log envelope with a tool driver and rule" do
    log = decode([%Result{site: site(1), status: :survived}])

    assert log["version"] == "2.1.0"
    assert log["$schema"] =~ "sarif-schema-2.1.0.json"
    assert [run] = log["runs"]
    assert run["tool"]["driver"]["name"] == "Mutare"
    assert [%{"id" => "surviving-mutant"}] = run["tool"]["driver"]["rules"]
    # A run with results states the unit of its columns: the specification has no default.
    assert run["columnKind"] == "utf16CodeUnits"
  end

  test "emits one warning-level result per surviving mutant; killed/other are omitted" do
    results = [
      %Result{site: site(1), status: :survived},
      %Result{site: site(2), status: :killed},
      %Result{site: site(3), status: :survived}
    ]

    [run] = decode(results)["runs"]
    assert length(run["results"]) == 2
    assert Enum.all?(run["results"], &(&1["ruleId"] == "surviving-mutant"))
    assert Enum.all?(run["results"], &(&1["level"] == "warning"))
  end

  test "a result locates the mutant with a 1-based region and describes the mutation" do
    [run] = decode([%Result{site: site(1), status: :survived}])["runs"]
    [result] = run["results"]

    assert result["message"]["text"] =~ "relational"
    location = hd(result["locations"])["physicalLocation"]
    assert location["artifactLocation"]["uri"] == "lib/a.ex"

    assert location["region"] == %{
             "startLine" => 3,
             "startColumn" => 5,
             "endLine" => 3,
             "endColumn" => 11
           }
  end

  test "a multi-line negation mutant's endColumn is clamped to the operand, not past it" do
    # Regression: Sourceror over-counts a multi-line prefix `not`/`!` end column, and the raw value
    # used to flow verbatim into the SARIF region — pointing a few columns past the closing
    # delimiter (here into ` do`). `Mutare.Transform.NodeRange` now clamps it to the operand's real
    # end, so the machine reporter locates the real span.
    src = """
    defmodule M do
      def run(x) do
        if not valid?(
             long(x)
           ) do
          :ok
        end
      end
    end
    """

    %{sites: [site]} =
      Mutare.Transform.transform_string_with_sites(src, mutators: [Mutare.Mutators.Logical])

    [run] = decode([%Result{site: site, status: :survived}], %{"nofile" => src})["runs"]
    region = hd(hd(run["results"])["locations"])["physicalLocation"]["region"]

    # The `)` closes on line 5 column 8, so the exclusive end is column 9 (the over-count was 12).
    assert region["endLine"] == 5
    assert region["endColumn"] == 9
  end

  describe "a region is where the mutant is, not the span its replacement patches" do
    # Removing or transposing a stage rewrites the piped value too, so its replacement spans
    # the pipe from its first line. The finding is still the stage's: the annotation belongs
    # on the line a `# mutare:ignore` covers, at the `line:column` a `--line` selects.
    @pipes """
    defmodule Chain do
      def run(xs, ys) do
        xs
        |> Enum.map(&(&1 * 2))
        |> Enum.uniq()
        |> Kernel.--(ys)
      end

      def one_line(xs), do: xs |> Enum.uniq() |> Enum.reverse() |> Enum.take(2)

      def grouped(xs) do
        xs
        |> (Enum.uniq()
            |> Enum.reverse()
            |> Enum.take(2))
      end
    end
    """

    defp regions(source, opts) do
      sites = Mutare.Transform.transform_string_with_sites(source, opts).sites
      results = Enum.map(sites, &%Result{site: &1, status: :survived})
      [run] = decode(results, %{"nofile" => source})["runs"]

      regions =
        for result <- run["results"],
            do: hd(result["locations"])["physicalLocation"]["region"]

      Enum.zip(sites, regions)
    end

    # In the ASCII fixture, one grapheme is one UTF-16 code unit.
    defp text(source, region) do
      lines =
        source
        |> String.split("\n")
        |> Enum.slice((region["startLine"] - 1)..(region["endLine"] - 1))

      last = length(lines) - 1

      lines
      |> List.update_at(last, &String.slice(&1, 0, region["endColumn"] - 1))
      |> List.update_at(0, &String.slice(&1, (region["startColumn"] - 1)..-1//1))
      |> Enum.join("\n")
    end

    test "a whole-pipe mutant's region is its stage" do
      marked =
        for {site, region} <-
              regions(@pipes,
                mutators: [Mutare.Mutators.CallRemoval, Mutare.Mutators.OperandSwap]
              ),
            do: {site.mutator, region["startLine"], text(@pipes, region)}

      assert marked == [
               {:call_removal, 5, "Enum.uniq()"},
               {:operand_swap, 6, "Kernel.--(ys)"},
               {:call_removal, 9, "Enum.uniq()"},
               {:call_removal, 9, "Enum.reverse()"},
               {:call_removal, 13, "Enum.uniq()"},
               {:call_removal, 14, "Enum.reverse()"}
             ]
    end

    test "a call removed from a guard marks the stage and patches the whole pipe" do
      source = """
      defmodule Guarded do
        def run(x) when (x
                         |> abs()) > 1, do: true
        def run(_), do: false
      end
      """

      assert [site] = Mutare.Test.SourcePatch.assert_patches(source, [:call_removal], run: [-2])
      assert site.range.start[:line] == 2
      assert site.range.end[:line] == 3
      assert [{_, region}] = regions(source, mutators: [:call_removal])
      assert region["startLine"] == 3
      assert text(source, region) == "abs()"
    end

    test "a stage containing or following a multi-unit grapheme uses UTF-16 columns" do
      source = """
      defmodule Chain do
        def run(s) do
          s
          |> (String.replace("a", "b")
              |> String.trim("👍🏽") |> String.downcase()
              |> String.trim(
                   "🙂"))
        end
      end
      """

      assert [{_, trim}, {site, downcase}, {_, multiline}] =
               regions(source, mutators: [Mutare.Mutators.CallRemoval])

      # 👍🏽 occupies one column for selection and four in SARIF.
      assert Site.position(site) == "5:32"
      assert trim == %{"startLine" => 5, "startColumn" => 12, "endLine" => 5, "endColumn" => 31}

      assert downcase == %{
               "startLine" => 5,
               "startColumn" => 35,
               "endLine" => 5,
               "endColumn" => 52
             }

      assert multiline == %{
               "startLine" => 6,
               "startColumn" => 12,
               "endLine" => 7,
               "endColumn" => 19
             }
    end

    test "identifiers and strings with combining marks use their own tokenizer widths" do
      source = """
      defmodule Words do
        def run(किताब) do
          {किताब, 1}
          {"किताब", किताब, "👍🏽", 1}
        end
      end
      """

      assert [{_, first}, {_, first}, {_, mixed}, {_, mixed}] =
               regions(source, mutators: [:integer])

      assert first == %{"startLine" => 3, "startColumn" => 13, "endLine" => 3, "endColumn" => 14}
      assert mixed == %{"startLine" => 4, "startColumn" => 30, "endLine" => 4, "endColumn" => 31}
    end

    test "a combining mark at the start of a string counts separately from its quote" do
      source = """
      defmodule Mark do
        def run, do: {"\u0301", 1}
      end
      """

      assert [{_, region}, {_, region}] = regions(source, mutators: [:integer])
      assert region == %{"startLine" => 2, "startColumn" => 22, "endLine" => 2, "endColumn" => 23}
    end

    test "every region starts at the site's position and lies inside its range" do
      for {site, region} <- regions(@pipes, []) do
        assert "#{region["startLine"]}:#{region["startColumn"]}" == Site.position(site)

        start = {region["startLine"], region["startColumn"]}
        finish = {region["endLine"], region["endColumn"]}
        assert {site.range.start[:line], site.range.start[:column]} <= start
        assert start < finish
        assert finish <= {site.range.end[:line], site.range.end[:column]}
      end
    end
  end

  test "no survivors still yields a valid log with an empty results array" do
    [run] = decode([%Result{site: site(1), status: :killed}])["runs"]
    assert run["results"] == []
  end

  test "a broken partition becomes a warning notification on the run's invocation" do
    broken = %BrokenPartition{
      partition: 2,
      mutant: 7,
      failure: :tests_failed,
      reason: "** (RuntimeError) no db"
    }

    results = [
      %Result{site: site(1), status: :killed, partition: 2},
      %Result{site: site(2), status: :killed, partition: 2},
      %Result{site: site(3), status: :killed, partition: 1}
    ]

    [run] =
      results
      |> Sarif.render(%{}, broken_partitions: [broken])
      |> JSON.decode!()
      |> Map.fetch!("runs")

    assert [%{"executionSuccessful" => true, "toolExecutionNotifications" => [notification]}] =
             run["invocations"]

    assert notification["level"] == "warning"
    assert notification["descriptor"] == %{"id" => "broken-partition"}

    assert [%{"id" => "broken-partition"}] = run["tool"]["driver"]["notifications"]

    assert notification["message"]["text"] ==
             "Partition 2's kills may be false: with no mutant active, the tests that killed " <>
               "mutant 7 failed: ** (RuntimeError) no db. Some of the 2 mutants killed there " <>
               "may be survivors missing from these results."

    [plain] = decode(results)["runs"]
    refute Map.has_key?(plain, "invocations")
    refute Map.has_key?(plain["tool"]["driver"], "notifications")

    [one_kill] =
      results
      |> Enum.drop(1)
      |> Sarif.render(%{}, broken_partitions: [broken])
      |> JSON.decode!()
      |> Map.fetch!("runs")

    assert [%{"toolExecutionNotifications" => [%{"message" => %{"text" => text}}]}] =
             one_kill["invocations"]

    assert text =~ ~r/\. The mutant killed there may be a survivor missing from these results\.$/
  end
end
