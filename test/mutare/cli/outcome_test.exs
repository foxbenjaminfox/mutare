defmodule Mutare.CLI.OutcomeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Mutare.{Options, Result, Run, Schema, Site}
  alias Mutare.CLI.Outcome
  alias Mutare.Run.BrokenPartition

  @moduletag :tmp_dir

  @site %Site{
    id: 1,
    file: "lib/a.ex",
    line: 1,
    range: %{start: [line: 1, column: 1], end: [line: 1, column: 2]},
    mutator: :arithmetic,
    operation: :replace,
    original_code: "+",
    mutated_code: "-"
  }

  @broken %BrokenPartition{partition: 2, mutant: 1, failure: :app_start, reason: nil}

  defp run(broken_partitions) do
    %Run{
      schema: %Schema{sites: [@site], sources: %{"lib/a.ex" => "a + b"}},
      results: [%Result{site: @site, status: :killed, partition: 2, duration_ms: 1}],
      sandbox: "unused",
      baseline_ms: 1,
      stopped: :complete,
      broken_partitions: broken_partitions
    }
  end

  describe "scope/2" do
    test "is nil for a run over the whole project" do
      assert Outcome.scope([min_score: 80], Options.new([])) == nil
    end

    test "names each scoping flag as written, in a fixed order" do
      flags = [line: "lib/a.ex:3", only: "lib/a", since: "main", exclude: "lib/a/gen_*.ex"]

      assert Outcome.scope(flags, Options.new(max_mutants: 50)) ==
               "--since main --only lib/a --exclude lib/a/gen_*.ex --line lib/a.ex:3 " <>
                 "--max-mutants 50"
    end

    test "counts a repeatable flag's values past the third" do
      flags = for line <- 1..5, do: {:line, "lib/a.ex:#{line}"}

      assert Outcome.scope(flags, Options.new([])) ==
               "--line lib/a.ex:1 --line lib/a.ex:2 --line lib/a.ex:3 (+2 more --line)"
    end

    test "names a configured lines: as the --line flags it stands for, unless --line replaced it" do
      options = Options.new(lines: [{"lib/b.ex", 9}, {"lib/a.ex", 10}, {"lib/a.ex", 9, 4}])

      assert Outcome.scope([], options) ==
               "--line lib/a.ex:9:4 --line lib/a.ex:10 --line lib/b.ex:9"

      assert Outcome.scope([line: "lib/c.ex:1"], options) == "--line lib/c.ex:1"
      assert Outcome.scope([only: "lib/web"], options) == "--only lib/web"
    end

    test "names a configured paths: beside a configured lines:, as the --only it stands for" do
      options = Options.new(paths: ["lib/web"], lines: [{"lib/a.ex", 3}])

      assert Outcome.scope([], options) == "--only lib/web --line lib/a.ex:3"
      assert Outcome.scope([], Options.new(paths: ["lib/web"])) == nil
    end
  end

  test "a finished run's broken partitions reach the reports and fail the score gate", %{
    tmp_dir: tmp_dir
  } do
    json = Path.join(tmp_dir, "r.json")
    options = Options.new(reporters: [{:human, nil}, {:json, json}], min_score: 50)

    stdout =
      capture_io(fn ->
        assert_raise Mix.Error, ~r/cannot be checked against the required minimum/, fn ->
          Outcome.report(run([@broken]), options, nil)
        end
      end)

    assert stdout =~ "partition 2  BROKEN"

    %{"files" => %{"lib/a.ex" => %{"mutants" => [mutant]}}} =
      json |> File.read!() |> JSON.decode!()

    assert mutant["statusReason"] =~ "This kill may be false"
  end

  test "without one, the same run passes the gate", %{tmp_dir: tmp_dir} do
    options = Options.new(reporters: [{:json, Path.join(tmp_dir, "r.json")}], min_score: 50)
    capture_io(fn -> assert Outcome.report(run([]), options, nil) == :ok end)
  end

  # The note names the cause the run recorded. With both caps set, neither the survivor count
  # nor the configured budget says which one stopped it.
  describe "the note of a run that stopped early" do
    @both [reporters: [], max_survivors: 1, time_budget: "10m"]

    defp stopped_run(stopped, statuses, mutants) do
      sites = for id <- 1..mutants, do: %{@site | id: id}

      results =
        for {site, status} <- Enum.zip(sites, statuses) do
          %Result{site: site, status: status, partition: 1, duration_ms: 1}
        end

      %Run{
        schema: %Schema{sites: sites, sources: %{"lib/a.ex" => "a + b"}},
        results: results,
        sandbox: "unused",
        baseline_ms: 1,
        stopped: stopped
      }
    end

    defp note(run, options) do
      capture_io(:stderr, fn -> assert Outcome.report(run, Options.new(options), nil) == :ok end)
    end

    test "a survivor cap reached at the last mutant does not blame the time budget" do
      note = note(stopped_run(:max_survivors, [:killed, :survived], 2), @both)

      assert note =~ "stopped after finding 1 survivor (--max-survivors 1); evaluated 2 of 2"
      refute note =~ "time budget"
    end

    test "a budget that ran out during confirmation is named, however many survived" do
      note = note(stopped_run(:time_budget, [:survived, :timeout], 2), @both)

      assert note =~ "stopped on reaching the time budget (--time-budget 10m); evaluated 2 of 2"
      assert note =~ "may include unconfirmed timeouts"
      refute note =~ "--max-survivors"
    end

    test "a budget that stopped the stream leaves a partial set" do
      note = note(stopped_run(:time_budget, [:killed], 3), @both)

      assert note =~ "stopped on reaching the time budget (--time-budget 10m); evaluated 1 of 3"
      assert note =~ "over this partial set"
    end

    test "a skipped gate is named only where one is configured" do
      run = stopped_run(:max_survivors, [:survived], 3)

      assert note(run, @both) =~ "over this partial set.\n"
      assert note(run, [min_score: 80] ++ @both) =~ ", so CI gates were not applied."
    end

    test "a complete run has no note" do
      assert note(stopped_run(:complete, [:killed, :survived], 2), @both) == ""
    end
  end

  # `--no-keep-sandbox` runs in a different directory, so it cannot reset the kept one: the
  # messages that suspect it name it for deletion instead.
  describe "format_error/4 and a kept sandbox" do
    @sandbox "/tmp/mutare_sandbox_abc"

    test "names the kept sandbox to delete when the baseline fails" do
      kept = Outcome.format_error(:baseline_failed, "1 test, 1 failure", "/proj", @sandbox)
      fresh = Outcome.format_error(:baseline_failed, "1 test, 1 failure", "/proj", nil)

      assert kept =~ "kept sandbox at:\n  #{@sandbox}\n"
      assert kept =~ "delete that directory"
      assert kept =~ "1 test, 1 failure"
      refute fresh =~ "kept sandbox"
      refute kept =~ "--no-keep-sandbox"
    end

    test "names the kept sandbox to delete when harness errors abort the run" do
      detail = "3 mutant run(s) failed at the harness level"
      kept = Outcome.format_error(:too_many_harness_errors, detail, "/proj", @sandbox)

      assert String.starts_with?(kept, detail)
      assert kept =~ "If this persists across runs, a stale or corrupted build artifact"
      assert kept =~ @sandbox
      assert Outcome.format_error(:too_many_harness_errors, detail, "/proj", nil) == detail
    end
  end
end
