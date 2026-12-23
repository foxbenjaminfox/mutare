defmodule Mutare.Runner.BaselineRunnerTest do
  @moduledoc """
  `Mutare.run/2` against a deterministically flaky suite: the baseline decision
  (`Mutare.Runner.Baseline.classify/1`, unit-tested in baseline_test.exs) driven end to end
  through a real `mix test` in a sandbox.
  """
  # Subprocess-bound: runs beside the in-process tests, one module at a time within its
  # group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_2

  alias Mutare.Test.Project

  describe "run/2 (flaky baseline, end to end)" do
    @tag :runner
    @tag timeout: 180_000
    test "a suite that passes one run and fails another aborts :baseline_flaky even with retries" do
      # The test reads a counter file (persisted in the reused sandbox cwd across
      # the two baseline runs): red on the first run, green on the second → mixed
      # → flaky. `lib/flaky.ex` gives Schema something to mutate (so the run
      # reaches the baseline rather than aborting :nothing_to_mutate first).
      %{project: project, sandbox: sandbox} =
        Project.build(:flaky_baseline, %{
          "lib/flaky.ex" => "defmodule Flaky do\n  def add(a, b), do: a + b\nend\n",
          "test/flaky_test.exs" => """
          defmodule FlakyTest do
            use ExUnit.Case

            test "passes only after the first run" do
              counter = "flaky_counter.txt"

              runs =
                case File.read(counter) do
                  {:ok, n} -> String.to_integer(n)
                  _ -> 0
                end

              File.write!(counter, Integer.to_string(runs + 1))
              assert runs >= 1
            end
          end
          """
        })

      assert {:error, :baseline_flaky, detail} =
               Mutare.run(
                 project,
                 sandbox: sandbox,
                 baseline_runs: 2,
                 baseline_retries: 3,
                 mutators: [:arithmetic]
               )

      assert detail =~ "flaky_test.exs"
    end

    @tag :runner
    @tag timeout: 180_000
    test "baseline_retries retries an all-red attempt and proceeds after a later green run" do
      # Default baseline_runs: 1: the first baseline attempt is red, then the retry
      # is green. Later coverage/mutant runs stay green at baseline and exercise the
      # arithmetic mutant normally.
      %{project: project, sandbox: sandbox} =
        Project.build(:retry_baseline, %{
          "lib/flaky.ex" => "defmodule Flaky do\n  def add(a, b), do: a + b\nend\n",
          "test/flaky_test.exs" => """
          defmodule FlakyTest do
            use ExUnit.Case

            test "passes after the first run" do
              counter = "retry_counter.txt"

              runs =
                case File.read(counter) do
                  {:ok, n} -> String.to_integer(n)
                  _ -> 0
                end

              File.write!(counter, Integer.to_string(runs + 1))
              assert runs >= 1
              assert Flaky.add(1, 2) == 3
            end
          end
          """
        })

      assert {:ok, run} =
               Mutare.run(
                 project,
                 sandbox: sandbox,
                 baseline_retries: 1,
                 mutators: [:arithmetic]
               )

      assert Enum.map(run.results, & &1.status) == [:killed]
    end
  end

  describe "run/2 (the probe as the baseline)" do
    # Every suite run logs whether it captured coverage and which mutant it ran, so a test can
    # read back the sequence of runs the sandbox saw.
    defp logging_project(name) do
      Project.build(name, %{
        "lib/flaky.ex" => "defmodule Flaky do\n  def add(a, b), do: a + b\nend\n",
        "test/flaky_test.exs" => """
        defmodule FlakyTest do
          use ExUnit.Case

          test "adds" do
            run = {
              System.get_env("#{Mutare.Coverage.Recorder.env_var()}") != nil,
              System.get_env("#{Mutare.Selector.env_var()}")
            }

            File.write!("runs.log", inspect(run) <> "\\n", [:append])
            assert Flaky.add(1, 2) == 3
          end
        end
        """
      })
    end

    defp runs(sandbox) do
      sandbox
      |> Path.join("runs.log")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&(&1 |> Code.eval_string() |> elem(0)))
    end

    @probe {true, "0"}
    @baseline {false, "0"}

    @tag :runner
    @tag timeout: 180_000
    test "a green probe is the only run before the mutants" do
      %{project: project, sandbox: sandbox} = logging_project(:probe_is_baseline)

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])

      assert Enum.map(run.results, & &1.status) == [:killed]
      assert run.baseline_ms > 0
      assert [@probe | mutants] = runs(sandbox)
      refute @baseline in mutants
    end

    @tag :runner
    @tag timeout: 180_000
    test "a whole-suite selection also runs the plain baseline, which times its cap" do
      %{project: project, sandbox: sandbox} = logging_project(:probe_then_baseline)

      assert {:ok, _run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 test_selection: :full,
                 mutators: [:arithmetic]
               )

      assert [@probe, @baseline | _mutants] = runs(sandbox)
    end

    @tag :runner
    @tag timeout: 180_000
    test "an uncapped probe that exits with the watcher's code failed, and is probed again" do
      %{project: project, sandbox: sandbox} = logging_project(:uncapped_exit)

      File.write!(Path.join(project, "test/test_helper.exs"), """
      if System.get_env("MUTARE_COVERAGE") && is_nil(System.get_env("MUTARE_TIMEOUT")) do
        System.halt(124)
      end
      ExUnit.start()
      """)

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
      assert [@baseline, @probe | _mutants] = runs(sandbox)
      assert [%{status: :killed, selection: :tests}] = run.results
    end

    @tag :runner
    @tag timeout: 180_000
    test "a probe following several plain baselines gets its own cap" do
      %{project: project, sandbox: sandbox} = logging_project(:baseline_runs_first)

      # Read the actual watcher budget without making this test wait for a timeout.
      File.write!(Path.join(project, "test/test_helper.exs"), """
      if System.get_env("MUTARE_COVERAGE") do
        File.write!("probe_cap", System.fetch_env!("MUTARE_TIMEOUT"))
      end
      ExUnit.start()
      """)

      owner = self()

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 baseline_runs: 2,
                 min_timeout: 1_000,
                 workers: 1,
                 mutators: [:arithmetic],
                 on_phase: &send(owner, {:phase, &1})
               )

      assert [@baseline, @baseline, @probe | _mutants] = runs(sandbox)
      assert_received {:phase, {:coverage_done, %{cap_ms: mutant_cap, run_all?: false}}}
      assert mutant_cap == max(3 * run.baseline_ms, 1_000)

      assert File.read!(Path.join(sandbox, "probe_cap")) ==
               to_string(Mutare.Runner.CoverageProbe.cap(run.baseline_ms, nil))
    end
  end
end
