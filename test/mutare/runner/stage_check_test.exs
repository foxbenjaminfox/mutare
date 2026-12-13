defmodule Mutare.Runner.StageCheckTest do
  use ExUnit.Case, async: true

  alias Mutare.Runner.StageCheck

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
