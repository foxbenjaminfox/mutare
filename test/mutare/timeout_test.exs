defmodule Mutare.TimeoutTest do
  @moduledoc """
  A mutation can turn a terminating loop infinite. The per-mutant wall-clock cap
  catches it — and does so portably: the mutant run halts itself (no external
  process-killing).
  """
  use ExUnit.Case, async: false

  alias Mutare.Result
  alias Mutare.Test.Project

  @moduletag :runner
  @moduletag timeout: 180_000

  test "a mutant timeout shorter than the suite does not cap the probe that stands for the baseline" do
    %{project: project, sandbox: sandbox} =
      Project.build(:slow_probe, %{
        "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
        "test/unrelated_test.exs" => """
        defmodule UnrelatedTest do
          use ExUnit.Case
          test "slow", do: Process.sleep(300)
        end
        """
      })

    # Ten such timeouts are 100 ms, less than the suite takes. A probe capped there overruns
    # and the run falls to run-all, where the mutant no test covers times out: a kill.
    owner = self()

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               timeout: 10,
               mutators: [:arithmetic],
               on_phase: &send(owner, {:phase, &1})
             )

    assert_received {:phase, :coverage_probe}
    refute_received {:phase, :baseline}
    assert_received {:phase, {:coverage_done, %{cap_ms: 10, run_all?: false}}}
    assert [%Result{status: :no_coverage}] = run.results
  end

  test "an infinite-loop mutation is capped and counts as a timeout (a kill)" do
    %{project: project, sandbox: sandbox} =
      Project.build(:loop, %{
        "lib/loop.ex" => """
        defmodule Loop do
          def count_down(0), do: :done
          def count_down(n), do: count_down(n - 1)
        end
        """,
        "test/loop_test.exs" => """
        defmodule LoopTest do
          use ExUnit.Case
          test "counts down to done", do: assert(Loop.count_down(5) == :done)
        end
        """
      })

    # Small explicit cap so the hang is caught quickly. Pin to the arithmetic
    # family so the run is the one `n - 1 → n + 1` site this test is about (the
    # default literal mutator would add more infinite-loop mutants to wait on).
    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               timeout: 2_000,
               mutators: [Mutare.Mutators.Arithmetic]
             )

    # `count_down(n - 1)` mutated to `n + 1` never reaches 0 → infinite recursion.
    hang =
      Enum.find(run.results, fn %Result{site: s} ->
        s.mutator == :arithmetic and s.original_form == :- and s.mutated_form == :+
      end)

    assert hang.status == :timeout
    # It ran roughly up to the cap, then self-halted (not a fast test failure).
    assert hang.duration_ms >= 1_500

    # A timeout is a kill: it isn't a survivor.
    refute Enum.any?(run.results, &(&1.status == :survived and &1.site.original_form == :-))
  end

  # The suite takes seconds; the tests that cover the loop, milliseconds. The run's cap is
  # scaled from the suite, the hang's from its own selection (`Mutare.Runner.Caps`).
  test "a hang is called under its selection's cap, not the whole suite's" do
    %{project: project, sandbox: sandbox} =
      Project.build(:selection_cap, %{
        "lib/loop.ex" => """
        defmodule Loop do
          def count_down(0), do: :done
          def count_down(n), do: count_down(n - 1)
        end
        """,
        "test/loop_test.exs" => """
        defmodule LoopTest do
          use ExUnit.Case
          test "counts down to done", do: assert(Loop.count_down(5) == :done)
        end
        """,
        "test/unrelated_test.exs" => """
        defmodule UnrelatedTest do
          use ExUnit.Case
          test "slow", do: Process.sleep(4_000)
        end
        """
      })

    owner = self()

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               min_timeout: 1_000,
               mutators: [Mutare.Mutators.Arithmetic],
               on_phase: &send(owner, {:phase, &1})
             )

    assert_received {:phase, {:coverage_done, %{cap_ms: run_cap}}}
    # Three times a suite that sleeps four seconds.
    assert run_cap >= 12_000

    assert [%Result{status: :timeout} = hang] = run.results
    # The selection's cap is twelve seconds of sleep short of the run's.
    assert hang.duration_ms < run_cap - 6_000
  end

  # An estimate can be short: here the covering test is fast beside the suite's other file
  # and slow alone, as a test is whose file pays first for what another's paid for in the
  # suite. The mutant's run overruns its selection's cap, and so does the same run with no
  # mutant: the selection does not fit, and the run's cap decides, as it always did.
  test "a selection that overruns its own cap with no mutant is decided under the run's" do
    %{project: project, sandbox: sandbox} =
      Project.build(:loose_selection, %{
        "lib/adder.ex" => """
        defmodule Adder do
          def add(a, b), do: a + b
        end
        """,
        "test/adder_test.exs" => """
        defmodule AdderTest do
          use ExUnit.Case

          test "adds" do
            unless Code.ensure_loaded?(WarmTest), do: Process.sleep(7_000)
            assert Adder.add(2, 2) == 4
          end
        end
        """,
        "test/warm_test.exs" => """
        defmodule WarmTest do
          use ExUnit.Case
          test "slow", do: Process.sleep(5_000)
        end
        """
      })

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               min_timeout: 1_000,
               workers: 1,
               mutators: [Mutare.Mutators.Arithmetic]
             )

    # `add(2, 2) == 0` fails once the seven seconds are up: a kill, and no timeout.
    assert [%Result{status: :killed} = kill] = run.results
    assert kill.duration_ms >= 7_000
  end

  # The control that is asked whether a selection fits its cap can itself break: here the
  # covering test, run alone, halts the VM where no mutant is active, and under the mutant
  # is slow and then fails. A run that reached no verdict has not shown the selection to
  # finish under its cap, so the mutant's overrun is not believed on its word.
  test "a control that reaches no verdict does not make a selection's cap stand" do
    %{project: project, sandbox: sandbox} =
      Project.build(:broken_control, %{
        "lib/adder.ex" => """
        defmodule Adder do
          def add(a, b), do: a + b
        end
        """,
        "test/adder_test.exs" => """
        defmodule AdderTest do
          use ExUnit.Case

          test "adds" do
            unless Code.ensure_loaded?(WarmTest) do
              if Adder.add(2, 2) == 4, do: System.halt(70)
              Process.sleep(7_000)
            end

            assert Adder.add(2, 2) == 4
          end
        end
        """,
        "test/warm_test.exs" => """
        defmodule WarmTest do
          use ExUnit.Case
          test "slow", do: Process.sleep(5_000)
        end
        """
      })

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               min_timeout: 1_000,
               workers: 1,
               harness_retries: 0,
               mutators: [Mutare.Mutators.Arithmetic]
             )

    # Under the run's cap the mutant gets through its seven seconds and fails.
    assert [%Result{status: :killed} = kill] = run.results
    assert kill.duration_ms >= 7_000
  end

  # The false-timeout side of the contract: the baseline runs alone, but mutant runs
  # share memory bandwidth, disk and any database with their siblings even when the
  # scheduler trim keeps them off each other's cores, so a slow-but-finite run can
  # overrun the cap without hanging. The fixture manufactures that deterministically:
  # the *first* mutant run drops a marker file and sleeps past the cap (a provisional
  # timeout); the sequential confirmation re-run sees the marker, finishes fast, and
  # reaches the real verdict. The baseline and coverage probe (mutant 0) never enter
  # the slow branch, so the cap they derive is honest.
  defp slow_first_run_project(app, marker) do
    Project.build(app, %{
      "lib/adder.ex" => """
      defmodule Adder do
        def add(a, b), do: a + b
      end
      """,
      "test/adder_test.exs" => """
      defmodule AdderTest do
        use ExUnit.Case

        test "adds" do
          if System.get_env("MUTARE_ACTIVE_MUTANT", "0") != "0" and
               not File.exists?(#{inspect(marker)}) do
            File.write!(#{inspect(marker)}, "ran")
            Process.sleep(5_000)
          end

          assert Adder.add(2, 2) == 4
        end
      end
      """
    })
  end

  test "a spurious timeout is confirmed without contention and records the real verdict" do
    marker = Project.tmp_dir(:confirm_marker)
    on_exit(fn -> File.rm_rf!(marker) end)

    %{project: project, sandbox: sandbox} = slow_first_run_project(:confirm, marker)

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               timeout: 2_000,
               workers: 1,
               mutators: [Mutare.Mutators.Arithmetic]
             )

    # Exactly one mutant (`a + b → a - b`). Its first run overran the cap — a
    # provisional timeout — and the confirmation re-run reached the real verdict:
    # `add(2, 2) == 0`, a failing assertion, i.e. a kill. Nothing records `:timeout`.
    assert [%Result{status: :killed}] = run.results
  end

  test "confirm_timeouts: false records the first overrun as a timeout" do
    marker = Project.tmp_dir(:noconfirm_marker)
    on_exit(fn -> File.rm_rf!(marker) end)

    %{project: project, sandbox: sandbox} = slow_first_run_project(:noconfirm, marker)

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               timeout: 2_000,
               workers: 1,
               confirm_timeouts: false,
               mutators: [Mutare.Mutators.Arithmetic]
             )

    # Opted out: the provisional timeout is recorded as-is, no re-run.
    assert [%Result{status: :timeout}] = run.results
  end
end
