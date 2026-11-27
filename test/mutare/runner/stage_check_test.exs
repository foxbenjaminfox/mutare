defmodule Mutare.Runner.StageCheckTest do
  use ExUnit.Case, async: true

  alias Mutare.{Options, Result, Site, TestSelection}
  alias Mutare.Runner.{MutantRun, RunCtx, StageCheck}

  setup do
    %{checks: StageCheck.new(), asker: self()}
  end

  defp ask(%{checks: checks, asker: asker}, stage, answer) do
    StageCheck.green?(checks, stage, fn ->
      send(asker, {:checked, stage})
      answer
    end)
  end

  @stage {{:files, ["test/a_test.exs"]}, 3_000, 1}

  test "a stage is checked once, and its answer kept", ctx do
    refute ask(ctx, @stage, false)
    assert_received {:checked, @stage}

    refute ask(ctx, @stage, true)
    refute_received {:checked, _stage}
  end

  test "a stage is known to fail alone only once a check said so", ctx do
    refute StageCheck.failed?(ctx.checks, @stage)

    refute ask(ctx, @stage, false)
    assert StageCheck.failed?(ctx.checks, @stage)

    {selection, cap, partition} = @stage
    passing = {selection, cap, partition + 1}
    assert ask(ctx, passing, true)
    refute StageCheck.failed?(ctx.checks, passing)
  end

  test "a concurrent green check cannot overwrite a failure", ctx do
    parent = self()

    checking =
      Task.async(fn ->
        StageCheck.green?(ctx.checks, @stage, fn ->
          send(parent, :checking)

          receive do
            :pass -> true
          end
        end)
      end)

    assert_receive :checking, 2_000
    refute ask(ctx, @stage, false)
    send(checking.pid, :pass)
    refute Task.await(checking)
    refute ask(ctx, @stage, true)
    assert StageCheck.failed(ctx.checks) == MapSet.new([@stage])
  end

  test "only kills decided by the failed invocation, cap and partition are in doubt", ctx do
    {files, cap, slot} = @stage
    refute ask(ctx, @stage, false)

    staged = TestSelection.staged(files)

    selections = %{
      1 => files,
      2 => staged,
      3 => staged,
      4 => files,
      5 => files,
      6 => :no_coverage
    }

    run = %RunCtx{
      options: Options.new([]),
      sandbox: "unused",
      project_root: "unused",
      project_file: "mix.exs",
      test_paths: %{"." => ["test"]},
      selection: {:selective, selections},
      cap: cap,
      scopes: %{},
      partitions: :disabled,
      deadline: nil,
      stage_checks: ctx.checks,
      test_modules: %{},
      on_start: fn _ -> :ok end,
      reporter: fn _ -> :ok end,
      on_phase: fn _ -> :ok end
    }

    result = fn id, status, shape, partition ->
      %Result{
        site: %Site{id: id, file: "lib/calc.ex", line: id},
        status: status,
        selection: shape,
        partition: partition
      }
    end

    results = [
      result.(1, :killed, :files, slot),
      result.(2, :timeout, :files, slot),
      result.(3, :killed, :suite, slot),
      result.(4, :killed, :files, slot + 1),
      result.(5, :survived, :files, slot),
      result.(6, :no_coverage, nil, nil)
    ]

    assert MutantRun.contradicted_kills(run, results) == MapSet.new([1, 2])
    assert MutantRun.contradicted_kills(%{run | cap: cap + 1}, results) == MapSet.new()
  end

  test "an answer holds for its selection, cap and partition alone", ctx do
    {selection, cap, partition} = @stage
    assert ask(ctx, @stage, true)

    # A stage that passes alone on one partition may fail alone on another, and one that
    # overran a cap may finish under a raised one.
    for other <- [
          {{:files, ["test/b_test.exs"]}, cap, partition},
          {selection, cap + 1, partition},
          {selection, cap, partition + 1},
          {selection, cap, nil}
        ] do
      refute ask(ctx, other, false)
      assert_received {:checked, ^other}
    end

    assert ask(ctx, @stage, false)
  end
end
