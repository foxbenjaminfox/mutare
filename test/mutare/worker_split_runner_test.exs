defmodule Mutare.WorkerSplitRunnerTest do
  @moduledoc """
  A division of the machine the user left to Mutare is widened where the suite, once timed,
  is mostly what no scheduler speeds up (`Mutare.Options.Parallelism.wider/5`). Whether a
  trial is kept hangs on its wall time, so the module is not async.

  The division is made of the schedulers this VM has online, and from eight of them the
  default already has every worker the clamp allows. So while the module runs, a VM with
  more than four keeps four online: the division every machine of two or more can then
  show widened. Nothing else runs beside a module that is not async, and the sandbox runs
  are processes of their own.
  """
  use ExUnit.Case, async: false

  alias Mutare.Options.Parallelism
  alias Mutare.Result
  alias Mutare.Test.Project

  @moduletag :runner
  @moduletag timeout: 180_000

  @budget min(System.schedulers_online(), 4)

  setup_all do
    online = System.schedulers_online()

    if online > @budget do
      :erlang.system_flag(:schedulers_online, @budget)
      on_exit(fn -> :erlang.system_flag(:schedulers_online, online) end)
    end

    :ok
  end

  defp project(app, test_body) do
    Project.build(app, %{
      "lib/calc.ex" => """
      defmodule Calc do
        def a(x), do: x + 1
        def b(x), do: x - 1
        def c(x), do: x * 2
        def d(x), do: x + 3
        def e(x), do: x - 3
        def f(x), do: x * 4
      end
      """,
      "test/calc_test.exs" => """
      defmodule CalcTest do
        use ExUnit.Case

        test "all of it" do
          #{test_body}
          assert {Calc.a(1), Calc.b(1), Calc.c(1), Calc.d(1), Calc.e(1), Calc.f(1)} ==
                   {2, 0, 2, 4, -2, 4}
        end
      end
      """
    })
  end

  defp run(project, sandbox, opts) do
    owner = self()

    assert {:ok, run} =
             Mutare.run(
               project,
               [
                 sandbox: sandbox,
                 mutators: [Mutare.Mutators.Arithmetic],
                 on_phase: &send(owner, {:phase, &1})
               ] ++ opts
             )

    assert Enum.all?(run.results, &match?(%Result{status: :killed, selection: :tests}, &1))
    assert length(run.results) == 6
    assert_received {:phase, {:run_config, config}}
    config
  end

  # With one scheduler there is nothing to divide.
  if @budget >= 2 do
    test "a suite that is nearly all boot gets a worker per scheduler, each trimmed to match" do
      %{project: project, sandbox: sandbox} = project(:boot_bound, "")
      {default_workers, _} = Parallelism.resolve(nil, nil, @budget)

      config = run(project, sandbox, [])

      assert_received {:phase, :worker_trial}
      assert @budget > default_workers
      assert %{workers: @budget, schedulers: 1} = config
    end

    # The trial changes the scheduler count the mutants run under, and what a suite
    # executes can follow that count. Here it does, by a branch: the probe under the
    # default trim runs one arm, and every mutant run of the widened division the other.
    # The trial is the probe again under the new trim, so the selection is of the arm the
    # mutants run. Selected by the first probe, the arm they run would be filed as never
    # run, and the mutants of the other would survive runs that never reach them.
    #
    # Which test reaches a function can follow the count as well: `b/1` runs under either
    # trim, from one test file under the default and from the other under one scheduler.
    # So the trial has to decide where a mutant is sent, not only whether it is covered.
    test "a widened run selects by what the suite executes under the mutants' trim" do
      %{project: project, sandbox: sandbox} =
        Project.build(:trim_bound, %{
          "lib/calc.ex" => """
          defmodule Calc do
            def a(x) do
              if System.schedulers_online() == 1 do
                x + 1
              else
                x + 2 - 1
              end
            end

            def b(x), do: x - 1
            def c(x), do: x * 2
            def d(x), do: x + 3
            def e(x), do: x - 3
            def f(x), do: x * 4
          end
          """,
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case

            test "shared checks" do
              assert {Calc.a(1), Calc.c(1), Calc.d(1), Calc.e(1), Calc.f(1)} ==
                       {2, 2, 4, -2, 4}

              if System.schedulers_online() > 1, do: assert(Calc.b(1) == 0)
            end
          end
          """,
          "test/single_test.exs" => """
          defmodule SingleTest do
            use ExUnit.Case

            test "one scheduler" do
              if System.schedulers_online() == 1, do: assert(Calc.b(1) == 0)
            end
          end
          """
        })

      owner = self()

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: [Mutare.Mutators.Arithmetic],
                 on_phase: &send(owner, {:phase, &1})
               )

      assert_received {:phase, :worker_trial}
      assert_received {:phase, {:run_config, %{workers: @budget, schedulers: 1}}}

      statuses = Enum.group_by(run.results, & &1.site.line, & &1.status)
      # The arm of one scheduler, which every mutant run takes.
      assert statuses[4] == [:killed]
      # The arm of several, which only the first probe took.
      assert statuses[6] == [:no_coverage, :no_coverage]

      # b/1 runs under both trims but changes covering files. Refreshing only the
      # aggregate would send its mutant to CalcTest, where it would survive.
      assert %Result{selection: :tests, status: :killed} =
               Enum.find(run.results, &(&1.site.line == 10))

      assert run.results |> Enum.reject(&(&1.site.line in [4, 6])) |> Enum.map(& &1.status) ==
               List.duplicate(:killed, 5)
    end

    test "a red trial keeps the original division and its selection" do
      %{project: project, sandbox: sandbox} =
        project(:red_trial, "assert System.schedulers_online() > 1")

      {workers, schedulers} = Parallelism.resolve(nil, nil, @budget)
      assert %{workers: ^workers, schedulers: ^schedulers} = run(project, sandbox, [])
      assert_received {:phase, :worker_trial}
    end
  end

  test "a suite that spends its time in its tests keeps the default division" do
    %{project: project, sandbox: sandbox} = project(:test_bound, "Process.sleep(3_000)")
    {workers, schedulers} = Parallelism.resolve(nil, nil, @budget)

    assert %{workers: ^workers, schedulers: ^schedulers} = run(project, sandbox, [])
    refute_received {:phase, :worker_trial}
  end

  test "a division the user named is theirs" do
    %{project: project, sandbox: sandbox} = project(:named_division, "")
    {workers, schedulers} = Parallelism.resolve(nil, nil, @budget)

    assert %{workers: ^workers, schedulers: ^schedulers} =
             run(project, sandbox, workers: workers)

    refute_received {:phase, :worker_trial}
  end

  test "under :partition_env the workers are the databases made for them" do
    %{project: project, sandbox: sandbox} = project(:partitioned_division, "")
    {workers, schedulers} = Parallelism.resolve(nil, nil, @budget)

    assert %{workers: ^workers, schedulers: ^schedulers} =
             run(project, sandbox, partition_env: "MIX_TEST_PARTITION")

    refute_received {:phase, :worker_trial}
  end
end
