defmodule Mutare.Runner.StreamTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Mutare.{Options, Result, Site}
  alias Mutare.Runner.{MutantRun, Partitions, RunCtx, StageCheck, Stream}

  test "an expired budget accepts each provisional kill with its warning" do
    ctx = %RunCtx{
      options: Options.new(kill_runs: 2, confirm_timeouts: true),
      sandbox: "unused",
      project_root: "unused",
      project_file: "mix.exs",
      test_paths: %{"." => ["test"]},
      selection: {:selective, %{}},
      cap: 1000,
      scopes: %{},
      partitions: Partitions.new(nil, 1),
      deadline: System.monotonic_time(:millisecond) - 1,
      stage_checks: StageCheck.new(),
      test_modules: %{},
      on_start: fn _ -> flunk("started a run past the deadline") end,
      on_phase: fn _ -> flunk("announced a confirmation past the deadline") end,
      reporter: fn result -> send(self(), {:reported, result.site.id}) end
    }

    pending =
      for {id, outcome} <- [{1, :failed_then_crashed}, {2, :app_start_failure}] do
        result = %Result{
          site: %Site{id: id, file: "lib/calc.ex", line: 2},
          status: :killed,
          earlier_timeout?: true,
          exit_status: 1,
          output: ""
        }

        %MutantRun{result: result, outcome: outcome}
      end

    {{results, stopped}, log} = with_log(fn -> Stream.confirm_timeouts(ctx, pending) end)
    StageCheck.stop(ctx.stage_checks)
    assert stopped
    assert results == Enum.map(pending, & &1.result)
    assert_received {:reported, 1}
    assert_received {:reported, 2}
    refute_received {:reported, _}
    assert log =~ "mutant 1 — a test failed"
    assert log =~ "mutant 2 — the target's application would not start"
  end
end
