defmodule Mutare.CoverageRunnerTest do
  @moduledoc """
  Coverage end to end: the probe's recording drives `:no_coverage` and test selection in real
  `mix` runs. The in-process recorder and helper tests are in `coverage_test.exs`.
  """
  # Subprocess-bound: runs beside the in-process tests, one module at a time within its
  # group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_3

  import Mutare.Test.ExUnitSummary, only: [tests_run: 1]

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Mutare.{Coverage, Result}
  alias Mutare.Coverage.Recorder
  alias Mutare.Test.Project

  @moduletag :runner
  @moduletag timeout: 180_000

  # Pin the end-to-end runs to the operator-swap families: these tests assert
  # coverage classification and test-file selection, not mutant volume, so the
  # higher-volume default mutators (literals) are excluded for determinism/speed.
  @probe [Mutare.Mutators.Arithmetic, Mutare.Mutators.Relational]

  test "the probe's dump stays in the sandbox reached through nested links and .." do
    %{base: base, project: project} =
      Project.build(:linked_probe, %{
        "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
        "test/calc_test.exs" => """
        defmodule CalcTest do
          use ExUnit.Case
          test "adds", do: assert(Calc.add(1, 2) == 3)
        end
        """
      })

    # `link` reaches `real/parent`: its target's `..` is taken from where `sub` leads, not
    # from where `sub` is written. Read as written, it names `parent`, another directory.
    File.mkdir_p!(Path.join(base, "real/inside"))
    File.mkdir_p!(Path.join(base, "real/parent"))
    File.ln_s!("real/inside", Path.join(base, "sub"))
    File.ln_s!("sub/../parent", Path.join(base, "link"))
    sandbox = Path.join(base, "link/sandbox")

    outside = Path.join([base, "parent/sandbox", Recorder.dump_file()])
    File.mkdir_p!(Path.dirname(outside))
    File.write!(outside, "keep")

    assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
    assert File.read!(outside) == "keep"
    assert {:ok, coverage} = Coverage.read_dump(Path.join(sandbox, Recorder.dump_file()))
    assert coverage.loaded_files == %{"test/calc_test.exs" => "."}
    assert [%Result{status: :killed, selection: :tests}] = run.results
  end

  describe "no-coverage skipping (end to end)" do
    test "selecting only uncovered code skips it even when the probe records no hits" do
      %{project: project, sandbox: sandbox} =
        Project.build(:focused_cov, %{
          "lib/nc.ex" => """
          defmodule NC do
            def covered(x), do: x + 1
            def dead(x), do: x - 1
          end
          """,
          "test/nc_test.exs" => """
          defmodule NCTest do
            use ExUnit.Case
            test "covered", do: assert(NC.covered(2) == 3)
          end
          """
        })

      for lines <- [[3], nil, [2, 3]] do
        selected = if lines, do: MapSet.new(lines, &{"lib/nc.ex", &1})

        assert {:ok, run} =
                 Mutare.run(project,
                   sandbox: sandbox,
                   mutators: [Mutare.Mutators.Arithmetic],
                   lines: selected
                 )

        assert %Result{status: :no_coverage, duration_ms: 0, output: nil, exit_status: nil} =
                 Enum.find(run.results, &(&1.site.line == 3))

        if lines == [3] do
          assert length(run.results) == 1

          assert {:ok, %{aggregate: aggregate}} =
                   Coverage.read_dump(Path.join(sandbox, Recorder.dump_file()))

          assert MapSet.size(aggregate) == 0
        else
          assert [%Result{status: :killed}, %Result{status: :no_coverage}] = run.results
        end

        assert Mutare.Score.score(run.results) == 100.0
      end
    end

    test "a project Mix finds no test directory in is refused, with the option to name one" do
      # Mix would run nothing, no helper could be wrapped, and every mutant would boot
      # `mix test` for an empty suite. The run stops before the sandbox instead.
      %{project: project, sandbox: sandbox} =
        Project.build(:untested_cov, %{
          "lib/untested.ex" => "defmodule Untested do\n  def f(x), do: x + 1\nend\n"
        })

      File.rm_rf!(Path.join(project, "test"))

      error =
        assert_raise Mutare.Project.TestPathsError, fn ->
          Mutare.run(project, sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic])
        end

      assert Exception.message(error) =~ "Mix finds no test directory in the project at"

      assert Exception.message(error) =~
               ~s|name their directory in .mutare.exs: test_paths: ["test"]|

      refute File.exists?(sandbox)

      # The compile-only preflight needs no suite.
      assert {:ok, _checked} =
               Mutare.Runner.check_with_schema(
                 Mutare.Schema.build(project, mutators: [Mutare.Mutators.Arithmetic]),
                 project,
                 sandbox: sandbox
               )

      # Named, the directory gets a helper, Mix finds it and runs its empty suite under
      # that helper, and the empty dump files every mutant :no_coverage with no run.
      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: [Mutare.Mutators.Arithmetic],
                 test_paths: ["test"],
                 test_alias: ["test"]
               )

      assert [_ | _] = run.results

      assert Enum.all?(
               run.results,
               &match?(%Result{status: :no_coverage, duration_ms: 0, output: nil}, &1)
             )
    end

    test "a suite a test alias writes before mix test runs is run, not skipped" do
      # Discovery finds no test/, so the project names it. The alias holds a function, so it
      # stays in place and writes the suite before each run: no probe, and every mutant runs
      # the whole suite through the alias.
      %{project: project, sandbox: sandbox} =
        Project.build(:alias_suite, %{
          "lib/alias_suite.ex" => "defmodule AliasSuite do\n  def f(x), do: x + 1\nend\n",
          "mix.exs" => ~S"""
          defmodule AliasSuite.MixProject do
            use Mix.Project

            def project,
              do: [
                app: :alias_suite,
                version: "0.1.0",
                elixir: "~> 1.15",
                aliases: [test: [&write_suite/1, "test"]]
              ]

            def application, do: []

            defp write_suite(_args) do
              File.mkdir_p!("test")
              File.write!("test/test_helper.exs", "ExUnit.start()\n")

              File.write!(
                "test/gen_test.exs",
                "defmodule GenTest do\n  use ExUnit.Case\n  test \"f\", do: assert(AliasSuite.f(1) == 2)\nend\n"
              )
            end
          end
          """
        })

      File.rm_rf!(Path.join(project, "test"))

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, run} =
                 Mutare.run(project,
                   sandbox: sandbox,
                   mutators: [Mutare.Mutators.Arithmetic],
                   test_paths: ["test"]
                 )

        assert [_ | _] = run.results
        assert Enum.all?(run.results, &match?(%Result{status: :killed, selection: :suite}, &1))
      end)
    end

    test "an alias holding a function stays, and every mutant runs the suite through it" do
      # The alias excludes the :wip test after whatever arguments Mutare passes. Mutare
      # cannot take a function apart, so it takes no coverage and selects nothing: each
      # mutant runs what the baseline ran. Stated in the option, the alias is replaced, and
      # the selection is back.
      %{project: project, sandbox: sandbox} =
        Project.build(:alias_options, %{
          "lib/alias_options.ex" => "defmodule AliasOptions do\n  def f(x), do: x + 1\nend\n",
          "test/alias_options_test.exs" => """
          defmodule AliasOptionsTest do
            use ExUnit.Case
            test "covers", do: assert(is_integer(AliasOptions.f(1)))

            @tag :wip
            test "wip", do: assert(AliasOptions.f(1) == 2)
          end
          """,
          "mix.exs" => ~S"""
          defmodule AliasOptions.MixProject do
            use Mix.Project

            def project,
              do: [
                app: :alias_options,
                version: "0.1.0",
                elixir: "~> 1.15",
                aliases: [test: &test/1]
              ]

            def application, do: []

            defp test(args), do: Mix.Task.run("test", args ++ ["--exclude", "wip"])
          end
          """
        })

      test_pid = self()
      opts = [sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic]]

      for mode <- [:coverage, :tests] do
        assert {:ok, run} =
                 Mutare.run(
                   project,
                   opts ++ [test_selection: mode, on_phase: &send(test_pid, {:phase, &1})]
                 )

        assert [%Result{status: :survived, selection: :suite}] = run.results

        assert_received {:phase,
                         {:coverage_done,
                          %{
                            run_all?: true,
                            degrade: %{cause: :test_alias, reason: {".", :function}}
                          }}}

        refute_received {:phase, :coverage_probe}
      end

      assert {:ok, run} =
               Mutare.run(
                 project,
                 opts ++
                   [test_alias: ["test --exclude wip"], on_phase: &send(test_pid, {:phase, &1})]
               )

      assert [%Result{status: :survived, selection: :tests}] = run.results
      assert_received {:phase, :coverage_probe}
    end

    test "an alias's setup tasks run once per partition, and no mix test runs them again" do
      # The task before `test` appends its partition to a log. Every `mix test` once ran it:
      # the baseline, the probe, and each mutant. Now only the setup does, and the sandbox's
      # alias keeps the `test` entry with its arguments, but for `--warnings-as-errors`:
      # kept, it would fail every run on the test file's unused variable.
      log =
        ~S|File.write!(~c(setup.log), System.get_env(~s(MIX_TEST_PARTITION), ~s(none)) <> ~s(,), [:append])|

      %{project: project, sandbox: sandbox} =
        Project.build(:alias_setup, %{
          "mix.exs" => """
          defmodule AliasSetup.MixProject do
            use Mix.Project

            def project do
              [app: :alias_setup, version: "0.1.0",
               aliases: [test: [#{inspect(~s(run --no-start -e "#{log}"))},
                                "test --warnings-as-errors --exclude wip"]]]
            end
          end
          """,
          "lib/calc.ex" =>
            "defmodule Calc do\n  def add(a, b), do: a + b\n  def sub(a, b), do: a - b\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "loose add" do
              unused = 1
              assert(is_integer(Calc.add(2, 3)))
            end

            test "loose sub", do: assert(is_integer(Calc.sub(2, 3)))

            @tag :wip
            test "exact", do: assert(Calc.add(2, 3) == 5 and Calc.sub(2, 3) == -1)
          end
          """
        })

      test_pid = self()
      opts = [sandbox: sandbox, mutators: @probe, on_phase: &send(test_pid, {:phase, &1})]

      assert {:ok, run} = Mutare.run(project, opts)
      assert [%Result{selection: :tests}, %Result{selection: :tests}] = run.results
      # The alias's `--exclude wip` still applies: the only test that kills is not run.
      assert Enum.all?(run.results, &(&1.status == :survived))
      assert File.read!(Path.join(sandbox, "setup.log")) == "none,"
      assert_received {:phase, :test_setup}

      File.rm!(Path.join(sandbox, "setup.log"))

      assert {:ok, run} =
               Mutare.run(project, opts ++ [partition_env: "MIX_TEST_PARTITION", workers: 2])

      assert Enum.all?(run.results, &(&1.status == :survived))
      assert File.read!(Path.join(sandbox, "setup.log")) == "1,2,"
    end

    test "a setup task that fails stops the run before the baseline" do
      %{project: project, sandbox: sandbox} =
        Project.build(:alias_setup_fails, %{
          "mix.exs" => """
          defmodule AliasSetupFails.MixProject do
            use Mix.Project

            def project do
              [app: :alias_setup_fails, version: "0.1.0",
               aliases: [test: ["no.such.task --quiet", "test"]]]
            end
          end
          """,
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "add", do: assert(Calc.add(2, 3) == 5)
          end
          """
        })

      assert {:error, :test_setup_failed, detail} =
               Mutare.run(project, sandbox: sandbox, mutators: @probe)

      # The tasks are named as the project wrote them, beside Mix's own complaint.
      assert detail =~ "exited with status"
      assert detail =~ ~s|mix.exs: "no.such.task --quiet"|
      assert detail =~ ~s|The task "no.such.task" could not be found|
    end

    test "a baseline that fails after the setup ran apart says so, and :keep runs the alias whole" do
      # Under `mix test` the setup task and the tests share a VM, and this suite relies on
      # it: the task sets the application env its test reads. Taken apart, the setup runs
      # in a `mix` of its own, so the baseline is red where `mix test` is green.
      %{project: project, sandbox: sandbox} =
        Project.build(:alias_setup_in_vm, %{
          "mix.exs" => """
          defmodule AliasSetupInVm.MixProject do
            use Mix.Project

            def project do
              [app: :alias_setup_in_vm, version: "0.1.0",
               aliases: [test: ["in_vm.prep", "test"]]]
            end
          end
          """,
          "lib/mix/tasks/in_vm.prep.ex" => """
          defmodule Mix.Tasks.InVm.Prep do
            use Mix.Task
            def run(_args), do: Application.put_env(:alias_setup_in_vm, :ready, true)
          end
          """,
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case

            test "add, in the VM the alias prepared" do
              assert Application.get_env(:alias_setup_in_vm, :ready)
              assert Calc.add(2, 3) == 5
            end
          end
          """
        })

      test_pid = self()
      opts = [sandbox: sandbox, mutators: @probe, on_phase: &send(test_pid, {:phase, &1})]

      assert {:error, :baseline_failed, detail} = Mutare.run(project, opts)
      assert_received {:phase, :test_setup}
      # The probe was red first, and left the verdict to the baseline.
      assert_received {:phase, :coverage_probe}

      # After the suite's own output, where the report shows its tail.
      assert [output, note] = String.split(detail, "\n\nMutare ran the tasks", parts: 2)
      assert output =~ "Expected truthy, got nil"
      assert note =~ ~s|("in_vm.prep") once, in a `mix` of their own|
      assert note =~ "test_alias: :keep"
      refute note =~ "\n"

      # Kept whole, the alias runs in every `mix test`, as the project wrote it: no setup
      # of Mutare's, no probe, and the whole suite for the mutant.
      assert {:ok, run} = Mutare.run(project, [{:test_alias, :keep} | opts])
      assert [%Result{status: :killed, selection: :suite}] = run.results
      refute_received {:phase, :test_setup}
      refute_received {:phase, :coverage_probe}

      assert_received {:phase, {:coverage_done, %{degrade: %{cause: :test_alias, reason: :kept}}}}
    end

    test "a mutant on an unexecuted line is :no_coverage and is not run" do
      %{project: project, sandbox: sandbox} =
        Project.build(:cov, %{
          "lib/cov.ex" => """
          defmodule Cov do
            def classify(x) do
              if x > 0 do
                x + 1
              else
                x - 1
              end
            end
          end
          """,
          "test/cov_test.exs" => """
          defmodule CovTest do
            use ExUnit.Case

            # Only the positive branch is ever exercised.
            test "classify positive" do
              assert Cov.classify(5) == 6
            end
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      by_op = Map.new(run.results, &{&1.site.original_form, &1})

      # `x - 1` lives in the else branch, which no test executes → skipped.
      assert %Result{status: :no_coverage, duration_ms: 0, output: nil} = by_op[:-]

      # `x + 1` is in the executed then-branch → actually run (and killed here).
      assert by_op[:+].status == :killed

      # no-coverage mutants are excluded from the denominator
      assert Enum.count(run.results, &(&1.status == :no_coverage)) == 1
    end

    test "a covered mutant in a relative nested module is run" do
      %{project: project, sandbox: sandbox} =
        Project.build(:nested, %{
          "lib/outer.ex" => """
          defmodule Outer do
            defmodule Inner do
              def add(a, b), do: a + b
            end
          end
          """,
          "test/outer_test.exs" => """
          defmodule OuterTest do
            use ExUnit.Case
            test "nested add", do: assert(Outer.Inner.add(2, 3) == 5)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)
      assert [%Result{status: :killed}] = run.results
    end

    test "coverage tracking includes code reached from test_helper setup" do
      %{project: project, sandbox: sandbox} =
        Project.build(:helper_cov, %{
          "lib/startup.ex" => """
          defmodule Startup do
            def touch, do: 1 + 1
          end
          """,
          "test/test_helper.exs" => """
          Startup.touch()
          ExUnit.start()
          """,
          "test/startup_test.exs" => """
          defmodule StartupTest do
            use ExUnit.Case
            test "unrelated green test", do: assert(true)
          end
          """
        })

      assert {:ok, run} =
               Mutare.run(project, sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic])

      # The only execution of Startup.touch/0 happens in test_helper.exs before
      # any test process is labeled. That is covered-but-unattributed, so it must
      # run the whole suite rather than being skipped as :no_coverage.
      assert [%Result{status: :survived, duration_ms: ms, output: output}] = run.results
      assert ms > 0
      # The whole (1-test) suite ran rather than being skipped as :no_coverage.
      assert tests_run(output) == 1
    end

    test "a target lib/mutare_cov.ex is preserved and can still host mutants" do
      %{project: project, sandbox: sandbox} =
        Project.build(:cov_name_collision, %{
          "lib/mutare_cov.ex" => """
          defmodule MutareCov do
            def value, do: 40 + 2
          end
          """,
          "test/mutare_cov_test.exs" => """
          defmodule MutareCovTest do
            use ExUnit.Case
            test "value", do: assert(MutareCov.value() == 42)
          end
          """
        })

      assert {:ok, run} =
               Mutare.run(project, sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic])

      assert [%Result{status: :killed}] = run.results
      assert File.read!(Path.join(sandbox, "lib/mutare_cov.ex")) =~ "def value"
      assert File.regular?(Path.join(sandbox, "lib/__mutare__/coverage_helper.ex"))
    end
  end

  # A single file with TWO tests, only one of which touches the mutated line. This is the case that
  # distinguishes `:tests` (narrow to the covering test) from `:coverage` (run the whole file): the
  # file-granular tests can't, since each of their files holds a single test. The lone mutant
  # *survives* (the covering test asserts only that the result stays an integer), so the run always
  # executes its full selected set — no `--max-failures 1` early abort — making the test count in
  # the output deterministic (a killing mutant's count would be order-dependent; see the setup_all
  # test below).
  defp two_test_project(name) do
    Project.build(name, %{
      "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
      "test/calc_test.exs" => """
      defmodule CalcTest do
        use ExUnit.Case
        test "covers add loosely", do: assert(is_integer(Calc.add(2, 3)))
        test "unrelated", do: assert(1 == 1)
      end
      """
    })
  end

  describe "custom :test_paths (end to end)" do
    test "an alias that may partition keeps every mutant on the baseline's worker" do
      %{project: project, sandbox: sandbox} =
        Project.build(:singleton_partition, %{
          "mix.exs" => """
          defmodule SingletonPartition.MixProject do
            use Mix.Project
            def project, do: [app: :singleton_partition, version: "0.1.0",
                              aliases: [test: "test --partitions 2"]]
          end
          """,
          "lib/calc.ex" => "defmodule Calc do\n  def f(x), do: x * 2 + 1\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "exact", do: assert(Calc.f(3) == 7)
          end
          """
        })

      test_pid = self()

      # `--partitions` deals each worker of a pool that varies MIX_TEST_PARTITION a different
      # slice of the suite, so the alias is opaque and the run keeps the baseline's slot.
      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: @probe,
                 partition_env: "MIX_TEST_PARTITION",
                 workers: 2,
                 harness_retries: 0,
                 on_phase: &send(test_pid, &1)
               )

      assert [
               %Result{status: :killed, selection: :suite, partition: 1},
               %Result{status: :killed, selection: :suite, partition: 1}
             ] = run.results

      assert_received {:run_config, %{workers: 1}}

      assert_received {:coverage_done,
                       %{
                         degrade: %{
                           cause: :test_alias,
                           reason: {".", {:test_argument, "--partitions"}}
                         }
                       }}
    end

    test "using MIX_TEST_PARTITION for database isolation still selects covering tests" do
      %{project: project, sandbox: sandbox} = two_test_project(:partitioned_database)
      test_pid = self()

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: @probe,
                 partition_env: "MIX_TEST_PARTITION",
                 workers: 2,
                 on_phase: &send(test_pid, &1)
               )

      assert_received {:run_config, %{workers: 2}}
      assert [%Result{status: :survived, selection: :tests}] = run.results
    end

    test "a helper required before the first wrapped helper can cover a mutant" do
      assert_early_helper_detected("")
    end

    test "a helper still running when it requires the first wrapped helper can cover a mutant" do
      assert_early_helper_detected(~s|Code.require_file("spec/test_helper.exs")\n|)
    end

    defp assert_early_helper_detected(after_sum) do
      %{project: project, sandbox: sandbox} =
        Project.build(:early_helper, %{
          "mix.exs" => """
          defmodule EarlyHelper.MixProject do
            use Mix.Project
            def project do
              paths = if File.dir?(".git"), do: ["spec"], else: ["test", "spec"]
              [app: :early_helper, version: "0.1.0", test_paths: paths]
            end
          end
          """,
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/test_helper.exs" => ":persistent_term.put(:sum, Calc.add(2, 3))\n" <> after_sum,
          "spec/test_helper.exs" => "ExUnit.start()\n",
          "spec/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "sum", do: assert(:persistent_term.get(:sum) == 5)
          end
          """
        })

      File.mkdir!(Path.join(project, ".git"))

      log =
        capture_log(fn ->
          assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)
          assert [%Result{status: :killed, selection: :suite}] = run.results
        end)

      assert log =~ "test/test_helper.exs before any test helper Mutare wrapped"
    end

    test "the probe records through every configured test path's helper" do
      %{project: project, sandbox: sandbox} =
        Project.build(:custom_test_paths, %{
          "mix.exs" => """
          defmodule CustomTestPaths.MixProject do
            use Mix.Project

            def project,
              do: [
                app: :custom_test_paths,
                version: "0.1.0",
                elixir: "~> 1.15",
                test_paths: ["spec", "integration/test"]
              ]
          end
          """,
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "spec/test_helper.exs" => "ExUnit.start()\n",
          "spec/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "covers add loosely", do: assert(is_integer(Calc.add(2, 3)))
          end
          """,
          "integration/test/test_helper.exs" => "ExUnit.start()\n",
          "integration/test/other_test.exs" => """
          defmodule OtherTest do
            use ExUnit.Case
            test "one dump per suite" do
              if System.get_env("MUTARE_COVERAGE") do
                callbacks = ExUnit.configuration()[:after_suite]
                finished = &:mutare_cov.suite_finished/1
                assert Enum.count(callbacks, &(&1 == finished)) == 1
              end
            end
          end
          """
        })

      File.rm_rf!(Path.join(project, "test"))

      # Named in the option, or read from the mix.exs (the default). With the paths named,
      # the alias is stated beside them, or asked of Mix alone.
      for {test_paths, test_alias} <- [
            {["spec", "integration/test"], ["test"]},
            {["spec", "integration/test"], nil},
            {nil, nil}
          ] do
        assert {:ok, run} =
                 Mutare.run(project,
                   sandbox: sandbox,
                   mutators: @probe,
                   test_paths: test_paths,
                   test_alias: test_alias
                 )

        assert [%Result{status: :survived} = result] = run.results
        assert result.selection == :tests
        assert tests_run(result.output) == 1
      end
    end
  end

  describe "test-case selection (:tests default, end to end)" do
    test "the default narrows to the covering test case within a multi-test file" do
      %{project: project, sandbox: sandbox} = two_test_project(:tests_narrow)

      # No :test_selection given ⇒ the :tests default.
      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      assert [%Result{status: :survived} = result] = run.results
      # Narrowed to `--only test:"test covers add loosely"` → ExUnit runs 1 test, not the 2-test
      # file.
      assert tests_run(result.output) == 1
      assert result.selection == :tests
    end

    test "a case compiled without its source still runs for the mutants it covers" do
      # `@compile :deterministic` leaves the module no compile source. Dropped from the
      # attribution, its test would leave the mutant to `CalcTest`, which cannot kill it.
      %{project: project, sandbox: sandbox} =
        Project.build(:deterministic_case, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "covers", do: assert(is_integer(Calc.add(1, 2)))
          end
          defmodule DeterministicTest do
            use ExUnit.Case
            @compile :deterministic
            test "checks", do: assert(Calc.add(1, 2) == 3)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
      assert [%Result{status: :killed, selection: :tests}] = run.results
      assert {:ok, coverage} = Coverage.read_dump(Path.join(sandbox, Recorder.dump_file()))
      assert [tests] = Map.values(coverage.test_names["test/calc_test.exs"])
      assert {"Elixir.DeterministicTest", "test checks"} in tests
      assert {"Elixir.CalcTest", "test covers"} in tests
    end

    test "the covering tests' names reach the run whatever they contain" do
      # Names travel in a file, not on the command line (`Command.TestNames`), so a colon,
      # quotes, a flag-like word or a newline in one is nothing to escape; and the filters
      # are added to the helper's own excludes, as `--only` adds them.
      %{project: project, sandbox: sandbox} =
        Project.build(:tests_names_file, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/test_helper.exs" => "ExUnit.start(exclude: [:helper_excluded])\n",
          "test/calc_test.exs" => ~S"""
          defmodule CalcTest do
            use ExUnit.Case
            test "covers: add, \"quoted\" --only", do: assert(is_integer(Calc.add(2, 3)))
            test "covers\nacross lines", do: assert(is_integer(Calc.add(4, 5)))
            test "unrelated", do: assert(1 == 1)
            @tag :helper_excluded
            test "excluded by the helper", do: assert(Calc.add(1, 1) > 100)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      assert [%Result{status: :survived, selection: :tests} = result] = run.results
      assert tests_run(result.output) == 2
    end

    test "group filters exclude exactly the test ExUnit left out, even when counts agree" do
      # ExUnit 1.18 gives a test no group tag, and excludes the integration test. From 1.19
      # the group filters re-include it and exclude the other. Either way one test is
      # excluded, so the count the helper checks itself against cannot tell the two apart.
      %{project: project, sandbox: sandbox} =
        Project.build(:async_exclusions, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/test_helper.exs" => """
          ExUnit.start(exclude: [:integration, test_group: :one], include: [test_group: :two])
          """,
          "test/groups_test.exs" => """
          defmodule FirstTest do
            use ExUnit.Case, async: true, group: :one
            test "first", do: assert(is_integer(Calc.add(1, 2)))
          end
          defmodule SecondTest do
            use ExUnit.Case, async: true, group: :two
            @tag :integration
            test "second", do: assert(is_integer(Calc.add(1, 2)))
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
      assert {:ok, coverage} = Coverage.read_dump(Path.join(sandbox, Recorder.dump_file()))
      assert [ran] = Map.values(coverage.by_test)
      assert MapSet.size(ran) == 1
      expected = MapSet.difference(MapSet.new(["test first", "test second"]), ran)
      assert coverage.excluded["test/groups_test.exs"] == expected
      assert [%Result{status: :survived, selection: :tests}] = run.results
    end

    test "a covering name shared with an excluded test keeps the file's tag filters" do
      %{project: project, sandbox: sandbox} =
        Project.build(:excluded_name, %{
          "mix.exs" => """
          defmodule ExcludedName.MixProject do
            use Mix.Project
            def project, do: [app: :excluded_name, version: "0.1.0", test_paths: ["spec"],
                              aliases: [test: "test --exclude wip"]]
          end
          """,
          "lib/calc.ex" => """
          defmodule Calc do
            def add(a, b), do: a + b
            def subtract(a, b), do: a - b
          end
          """,
          "spec/test_helper.exs" => "ExUnit.start()\n",
          "spec/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "add", do: assert(is_integer(Calc.add(2, 3)))
            test "subtract", do: assert(is_integer(Calc.subtract(2, 3)))
          end

          defmodule ExactCalcTest do
            use ExUnit.Case
            @tag :wip
            test "add", do: assert(Calc.add(2, 3) == 5)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      assert [
               %Result{status: :survived, selection: :files} = add,
               %Result{status: :survived, selection: :tests} = subtract
             ] = run.results

      assert tests_run(add.output) == 2
      assert tests_run(subtract.output) == 1
    end

    test "a helper can explicitly include the only covering test that kills" do
      %{project: project, sandbox: sandbox} =
        Project.build(:include_skip, %{
          "mix.exs" => """
          defmodule IncludeSkip.MixProject do
            use Mix.Project
            def project, do: [app: :include_skip, version: "0.1.0", test_paths: ["spec"]]
          end
          """,
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "spec/test_helper.exs" => "ExUnit.start(include: [:skip])\n",
          "spec/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "loose", do: assert(is_integer(Calc.add(2, 3)))
            @tag :skip
            test "exact", do: assert(Calc.add(2, 3) == 5)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)
      assert [%Result{status: :killed, selection: :files}] = run.results
    end

    test "a test alias's includes cannot replace the covering test names" do
      %{project: project, sandbox: sandbox} =
        Project.build(:tests_alias_includes, %{
          "mix.exs" => """
          defmodule TestsAliasIncludes.MixProject do
            use Mix.Project
            def project do
              [app: :tests_alias_includes, version: "0.1.0",
               aliases: [test: ["test --include extra --exclude alias_excluded"]]]
            end
          end
          """,
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "covers add", do: assert(Calc.add(2, 3) == 5)
            @tag :extra
            test "unrelated included test", do: assert(true)
            @tag :alias_excluded
            test "excluded by the alias", do: flunk("alias exclusion was lost")
          end
          """
        })

      for selection <- [:coverage, :tests] do
        assert {:ok, run} =
                 Mutare.run(project,
                   sandbox: sandbox,
                   mutators: @probe,
                   test_selection: selection
                 )

        assert [%Result{status: :killed}] = run.results
      end
    end

    test "a name that matches nothing is no verdict" do
      # The test's name differs from one run to the next (it is taken from the OS process and
      # the wall clock: a VM-local counter can repeat between two BEAMs started alike), so the
      # name the probe recorded matches nothing in the mutant's run: no verdict, never a
      # survivor. With or without an alias of the readable shape.
      for alias_args <- ["", " --trace"] do
        app = if alias_args == "", do: :tests_stale_name, else: :tests_stale_name_alias

        %{project: project, sandbox: sandbox} =
          Project.build(app, %{
            "mix.exs" => """
            defmodule #{Macro.camelize(to_string(app))}.MixProject do
              use Mix.Project
              def project do
                [app: #{inspect(app)}, version: "0.1.0",
                 aliases: [test: ["test#{alias_args}"]]]
              end
            end
            """,
            "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
            "test/calc_test.exs" => ~S"""
            defmodule CalcTest do
              use ExUnit.Case
              test "covers add #{System.pid()}-#{System.os_time()}",
                do: assert(Calc.add(2, 3) == 5)
            end
            """
          })

        assert {:ok, run} =
                 Mutare.run(project,
                   sandbox: sandbox,
                   mutators: [Mutare.Mutators.Arithmetic],
                   test_selection: :tests,
                   max_harness_error_rate: nil
                 )

        # A clean exit: nothing broke, and no test ran.
        assert [%Result{status: :harness_error, exit_status: 0}] = run.results, alias_args
      end
    end

    test "--per-file (:coverage) opts out, running the whole covering file" do
      %{project: project, sandbox: sandbox} = two_test_project(:tests_optout)

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: @probe,
                 test_selection: :coverage
               )

      assert [%Result{status: :survived} = result] = run.results
      # The whole covering file runs — both tests, no per-test narrowing.
      assert tests_run(result.output) == 2
      assert result.selection == :files
    end
  end

  describe "test-file selection (end to end)" do
    test "a mutant runs only the test files that cover it" do
      %{project: project, sandbox: sandbox} =
        Project.build(:sel, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "lib/greeter.ex" => "defmodule Greeter do\n  def shout(n), do: n * 2\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "add", do: assert(Calc.add(2, 3) == 5)
          end
          """,
          "test/greeter_test.exs" => """
          defmodule GreeterTest do
            use ExUnit.Case
            test "shout", do: assert(Greeter.shout(3) == 6)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      by_op = Map.new(run.results, &{&1.site.original_form, &1})

      # Calc.add's `+` mutant is covered only by calc_test.exs → that file alone
      # runs (1 test), not the whole 2-test suite — and it's killed.
      calc = by_op[:+]
      assert calc.status == :killed
      assert tests_run(calc.output) == 1

      # Greeter.shout's `*` mutant likewise runs only greeter_test.exs, killed.
      greeter = by_op[:*]
      assert greeter.status == :killed
      assert tests_run(greeter.output) == 1
    end

    test "a mutant covered only via a test body's on_exit is attributed to that file (not the whole suite)" do
      %{project: project, sandbox: sandbox} =
        Project.build(:on_exit_cov, %{
          "lib/cleanup.ex" => "defmodule Cleanup do\n  def verify(x), do: x + 1\nend\n",
          # Cleanup.verify runs *only* inside an `on_exit` registered in the test body. The
          # callback runs in ExUnit's per-test runner process (no label, caller already dead) —
          # attributed via its `:"-test …"` closure frame. An `on_exit` failure fails the owning
          # test, so this file alone kills the mutant.
          "test/on_exit_test.exs" => """
          defmodule OnExitTest do
            use ExUnit.Case
            test "verifies in cleanup" do
              on_exit(fn -> assert Cleanup.verify(1) == 2 end)
              assert true
            end
          end
          """,
          "test/other_test.exs" => """
          defmodule OtherTest do
            use ExUnit.Case
            test "unrelated", do: assert(1 == 1)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      # Killed by on_exit_test.exs *alone* (1 test, not the 2-test whole suite): the closure-frame
      # recovery attributed the id instead of dropping it to the unlabeled (run-everything) bucket.
      assert [result] = run.results
      assert result.status == :killed
      assert tests_run(result.output) == 1
    end

    test "a mutant covered via another file's setup_all is attributed to both files (no false survivor)" do
      %{project: project, sandbox: sandbox} =
        Project.build(:setup_all_cov, %{
          "lib/shared.ex" => "defmodule Shared do\n  def calc(x), do: x + 1\nend\n",
          # This file *touches the line* in its test body, so the id is attributed
          # here — but the test asserts nothing about the value, so it can never kill
          # the mutant. Under the old "attributed file wins" rule this masked the
          # killing file below and produced a false survivor.
          "test/touch_test.exs" => """
          defmodule TouchTest do
            use ExUnit.Case
            test "touches Shared.calc without asserting its value" do
              _ = Shared.calc(5)
              assert true
            end
          end
          """,
          # The killing test reaches Shared.calc only through `setup_all`. That runs
          # in an unlabeled process, but inside this module's `__ex_unit__/2`
          # dispatch, so the id is attributed to setup_all_test.exs via the
          # stacktrace recovery — the only test that distinguishes the mutation.
          "test/setup_all_test.exs" => """
          defmodule SetupAllTest do
            use ExUnit.Case
            setup_all do
              %{value: Shared.calc(5)}
            end
            test "asserts the exact value", %{value: value} do
              assert value == 6
            end
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      # Every `+` mutant is killed (not a false survivor). Both files attribute the
      # id — touch_test.exs via its body, setup_all_test.exs via the `__ex_unit__/2`
      # stacktrace recovery — so the run includes the killing file. Here the two
      # covering files happen to be the whole 2-file suite.
      assert run.results != []
      assert Enum.all?(run.results, &(&1.status == :killed))

      # The kill is driven by setup_all_test's `assert value == 6` (touch_test asserts
      # nothing it could fail on), so a killed mutant proves the recovery-attributed
      # killing file was selected and run — touch_test's body attribution did not mask
      # it. We do *not* assert the subprocess test *count* ("2 tests"): the runner forces
      # `--max-failures 1` (`Mutare.Sandbox.Command`), so when ExUnit happens to run the
      # failing setup_all_test before touch_test the suite aborts after one test, making
      # the count order-dependent. The kill (and its source below) is not.
      assert Enum.all?(run.results, &(&1.output =~ "value == 6"))
    end

    test "a mutant covered only via setup_all is attributed to its own file (not the whole suite)" do
      %{project: project, sandbox: sandbox} =
        Project.build(:setup_all_only_cov, %{
          "lib/shared.ex" => "defmodule Shared do\n  def calc(x), do: x + 1\nend\n",
          # The mutated line runs only through this module's `setup_all`. The
          # `__ex_unit__/2` stacktrace recovery attributes it to setup_all_test.exs,
          # so selection runs *only* this file — not the whole suite — and its own
          # test (which asserts the setup_all value) still kills the mutant.
          "test/setup_all_test.exs" => """
          defmodule SetupAllOnlyTest do
            use ExUnit.Case
            setup_all do
              %{value: Shared.calc(5)}
            end
            test "asserts the exact value", %{value: value} do
              assert value == 6
            end
          end
          """,
          # An unrelated file that never touches the line. Before the recovery the id
          # was unlabeled → whole suite, so this file would have run too (2 tests).
          "test/idle_test.exs" => """
          defmodule IdleTest do
            use ExUnit.Case
            test "unrelated", do: assert(true)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      assert run.results != []
      assert Enum.all?(run.results, &(&1.status == :killed))
      # Tight selection: only setup_all_test.exs runs (1 test), not the idle file.
      assert Enum.all?(run.results, &(tests_run(&1.output) == 1))
    end

    test "a mutant covered only via a spawned Task is attributed to the spawning test's file" do
      %{project: project, sandbox: sandbox} =
        Project.build(:task_cov, %{
          "lib/worker.ex" => "defmodule Worker do\n  def work(x), do: x + 1\nend\n",
          # The line runs only inside a Task spawned by this test. Option 2 recovers
          # the test label via the Task's `$callers` chain, so the id is attributed
          # to worker_test.exs and selection stays tight (1 test, not whole suite).
          "test/worker_test.exs" => """
          defmodule WorkerTest do
            use ExUnit.Case
            test "work via a spawned task" do
              task = Task.async(fn -> Worker.work(5) end)
              assert Task.await(task) == 6
            end
          end
          """,
          "test/idle_test.exs" => """
          defmodule IdleTest do
            use ExUnit.Case
            test "unrelated", do: assert(true)
          end
          """
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: @probe)

      assert run.results != []
      assert Enum.all?(run.results, &(&1.status == :killed))
      # Attributed to worker_test.exs (via the Task caller chain), so only that file
      # runs — not the whole suite.
      assert Enum.all?(run.results, &(tests_run(&1.output) == 1))
    end

    test "a mutant also covered from a bare spawn runs its covering test first" do
      %{project: project, sandbox: sandbox} =
        Project.build(:staged_cov, %{
          "lib/calc.ex" => """
          defmodule Calc do
            def add(a, b), do: a + b
            def double(x), do: x * 2
          end
          """,
          # Both lines also run in a bare spawn, which no test owns, so both mutants need the
          # whole suite unless a test kills them. The test checks `add` and not `double`.
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "adds, in the foreground and the background" do
              assert Calc.add(1, 2) == 3
              _ = Calc.double(2)
              {pid, ref} = spawn_monitor(fn -> {Calc.add(5, 5), Calc.double(4)} end)
              assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
            end
          end
          """,
          # A first stage is tried only when it is at most a quarter of the suite's files.
          "test/idle_1_test.exs" => idle_test(1),
          "test/idle_2_test.exs" => idle_test(2),
          "test/idle_3_test.exs" => idle_test(3)
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
      {adds, doubles} = Enum.split_with(run.results, &(&1.site.line == 2))

      # Killed by the covering test, which is all that ran.
      assert [_ | _] = adds
      assert Enum.all?(adds, &match?(%Result{status: :killed, selection: :files}, &1))
      assert Enum.all?(adds, &(tests_run(&1.output) == 1))

      # Not killed by it, so the whole suite decided.
      assert [_ | _] = doubles
      assert Enum.all?(doubles, &match?(%Result{status: :survived, selection: :suite}, &1))
      assert Enum.all?(doubles, &(tests_run(&1.output) == 4))
    end

    test "a staged per-file run preserves a sibling test's initialization" do
      %{project: project, sandbox: sandbox} =
        Project.build(:staged_file_state, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/test_helper.exs" => "ExUnit.start(seed: 0)\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case

            test "initializes state" do
              :persistent_term.put(:initialized, true)
            end

            test "covers without detecting the mutation" do
              assert :persistent_term.get(:initialized, false)
              _ = Calc.add(1, 2)
              {pid, ref} = spawn_monitor(fn -> Calc.add(3, 4) end)
              assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
            end
          end
          """,
          "test/idle_1_test.exs" => idle_test(1),
          "test/idle_2_test.exs" => idle_test(2),
          "test/idle_3_test.exs" => idle_test(3)
        })

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: [:arithmetic],
                 test_selection: :coverage
               )

      assert [%Result{status: :survived, selection: :suite, output: output}] = run.results
      assert tests_run(output) == 5
    end

    test "a first stage that fails alone with no mutant leaves the verdict to the suite" do
      # The covering file's `setup_all` needs a module another test file defines: the whole
      # suite passes, the covering file alone does not. Its failure is no kill.
      %{project: project, sandbox: sandbox} =
        Project.build(:staged_needs_sibling, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case

            setup_all do
              {:ok, shared: Shared.value()}
            end

            test "covers without detecting the mutation" do
              _ = Calc.add(1, 2)
              {pid, ref} = spawn_monitor(fn -> Calc.add(3, 4) end)
              assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
            end
          end
          """,
          "test/shared_test.exs" => "defmodule Shared do\n  def value, do: 1\nend\n",
          "test/idle_1_test.exs" => idle_test(1),
          "test/idle_2_test.exs" => idle_test(2),
          "test/idle_3_test.exs" => idle_test(3)
        })

      for selection <- [:coverage, :tests] do
        assert {:ok, run} =
                 Mutare.run(project,
                   sandbox: sandbox,
                   mutators: [:arithmetic],
                   test_selection: selection
                 )

        assert [_ | _] = run.results
        assert Enum.all?(run.results, &match?(%Result{status: :survived, selection: :suite}, &1))
      end
    end

    test "a first stage that hangs alone leaves the verdict to the suite, and is skipped after" do
      # The covering file's `setup_all` waits for a module another test file defines: the
      # whole suite passes, the covering file alone runs into the cap. Its timeout is no kill.
      %{project: project, sandbox: sandbox} =
        Project.build(:staged_waits_for_sibling, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b + 1\nend\n",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case

            setup_all do
              unless Code.ensure_loaded?(Shared), do: File.write!("alone", "x", [:append])

              wait = fn wait ->
                unless Code.ensure_loaded?(Shared) do
                  Process.sleep(50)
                  wait.(wait)
                end
              end

              wait.(wait)
              :ok
            end

            test "covers without detecting the mutation" do
              _ = Calc.add(1, 2)
              {pid, ref} = spawn_monitor(fn -> Calc.add(3, 4) end)
              assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
            end
          end
          """,
          "test/shared_test.exs" => "defmodule Shared do\n  def value, do: 1\nend\n",
          "test/idle_1_test.exs" => idle_test(1),
          "test/idle_2_test.exs" => idle_test(2),
          "test/idle_3_test.exs" => idle_test(3)
        })

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: [:arithmetic],
                 test_selection: :coverage,
                 workers: 1,
                 timeout: 2_000
               )

      assert [_, _] = run.results
      assert Enum.all?(run.results, &match?(%Result{status: :survived, selection: :suite}, &1))
      # The stage ran alone twice: under the first mutant, and with none. The second mutant
      # went straight to the suite.
      assert File.read!(Path.join(sandbox, "alone")) == "xx"
    end

    test "a first stage that is only slow alone keeps its kills" do
      # The covering test fails at once under a mutant, and with none goes on to pay alone
      # for what another file's test paid for in the suite. The stage's own cap is scaled
      # from the probe, which never saw that, so the stage with no mutant overruns it. That
      # is a short estimate, not a stage that fails alone: the control is made again under
      # the run's cap, passes, and the kills stand where they were made.
      %{project: project, sandbox: sandbox} =
        Project.build(:staged_slow_alone, %{
          "lib/calc.ex" => """
          defmodule Calc do
            def add(a, b), do: a + b
            def sub(a, b), do: a - b
          end
          """,
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case

            test "detects, then pays alone for what the suite paid elsewhere" do
              for covered <- [fn -> Calc.add(3, 4) end, fn -> Calc.sub(3, 4) end] do
                {pid, ref} = spawn_monitor(covered)
                assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
              end

              assert {Calc.add(1, 2), Calc.sub(5, 2)} == {3, 3}

              unless Code.ensure_loaded?(WarmTest) do
                File.write!("alone", "x", [:append])
                Process.sleep(7_000)
              end
            end
          end
          """,
          "test/warm_test.exs" => """
          defmodule WarmTest do
            use ExUnit.Case
            test "slow", do: Process.sleep(5_000)
          end
          """,
          "test/idle_1_test.exs" => idle_test(1),
          "test/idle_2_test.exs" => idle_test(2),
          "test/idle_3_test.exs" => idle_test(3)
        })

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: [:arithmetic],
                 test_selection: :coverage,
                 workers: 1,
                 min_timeout: 1_000
               )

      assert [_, _] = run.results
      assert Enum.all?(run.results, &match?(%Result{status: :killed, selection: :files}, &1))
      assert MapSet.size(run.uncertain_kills) == 0
      # The stage ran to its sleep twice, both times with no mutant: under its own cap, and
      # under the run's. The second mutant's kill asked for neither again.
      assert File.read!(Path.join(sandbox, "alone")) == "xx"
    end

    test "a staged run preserves exclusions when two modules share a test name" do
      %{project: project, sandbox: sandbox} =
        Project.build(:staged_excluded_name, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(a, b), do: a + b\nend\n",
          "test/test_helper.exs" => "ExUnit.start(exclude: [:integration])",
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "adds" do
              _ = Calc.add(1, 2)
              {pid, ref} = spawn_monitor(fn -> Calc.add(3, 4) end)
              assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
            end
          end

          defmodule IntegrationTest do
            use ExUnit.Case
            @tag :integration
            test "adds", do: assert(Calc.add(1, 2) == 3)
          end
          """,
          "test/idle_1_test.exs" => idle_test(1),
          "test/idle_2_test.exs" => idle_test(2),
          "test/idle_3_test.exs" => idle_test(3)
        })

      assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
      assert [%Result{status: :survived, selection: :suite}] = run.results
    end

    defp idle_test(n) do
      """
      defmodule Idle#{n}Test do
        use ExUnit.Case
        test "unrelated", do: assert(true)
      end
      """
    end

    test "a coverage-attribution extension's declarations narrow selection to the owner's test" do
      # The fixture project has no Mutare dependency, so it defines the extension module itself
      # (in its test helper, which runs before Mutare's call to it), and its "request" writes
      # the key `Mutare.CoverageAttribution.attribute_to/1` writes (`coverage_attribution_test.exs`
      # pins that). Mutare's own VM validates the `test/support` module of the same name.
      anchor_key = inspect(Recorder.runtime(:harness).anchor_key)

      %{project: project, sandbox: sandbox} =
        Project.build(:attribution_cov, %{
          "lib/page.ex" => "defmodule Page do\n  def render(x), do: x + 1\nend\n",
          "test/test_helper.exs" => """
          defmodule Mutare.Test.AttributionExtension do
            def attach_attribution(opts) do
              :persistent_term.put(:fixture_attribution, opts)
              :ok
            end
          end

          ExUnit.start()
          """,
          # The line runs only in a bare spawn — no label, `$callers` or `$ancestors` link to the
          # test, like a web request's process — which declares as its owner an unlinked Agent the
          # test started (the shape of a SQL sandbox owner), but only once the extension has been
          # attached with its options. Without the declaration the id is unlabeled and runs the
          # whole suite.
          "test/browser_test.exs" => """
          defmodule BrowserTest do
            use ExUnit.Case, async: true

            test "renders through a request process" do
              test_pid = self()
              {:ok, owner} = Agent.start(fn -> :ok end)

              spawn(fn ->
                if :persistent_term.get(:fixture_attribution, nil) == [declare: true] do
                  Process.put(#{anchor_key}, owner)
                end

                send(test_pid, {:rendered, Page.render(5)})
              end)

              assert_receive {:rendered, 6}
            end
          end
          """,
          "test/idle_test.exs" => """
          defmodule IdleTest do
            use ExUnit.Case
            test "unrelated", do: assert(true)
          end
          """
        })

      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: @probe,
                 extensions: [{Mutare.Test.AttributionExtension, [declare: true]}]
               )

      assert run.results != []
      assert Enum.all?(run.results, &(&1.status == :killed))
      # Narrowed to the covering test, where an unlabeled id would run the whole suite.
      assert Enum.all?(run.results, &(&1.selection == :tests))
    end

    test "a late hit after a caller-attributing process exits forces whole-suite selection" do
      %{project: project, sandbox: sandbox} =
        Project.build(:late_dead_caller_cov, %{
          "lib/shared.ex" => "defmodule Shared do\n  def calc(x), do: x + 1\nend\n",
          "test/spawner_test.exs" => """
          defmodule SpawnerTest do
            use ExUnit.Case, async: true

            test "covers through a long-lived caller-attributed worker" do
              parent = self()

              holder =
                spawn(fn ->
                  Process.set_label({__MODULE__, :spawning_test})
                  send(parent, :holder_ready)

                  receive do
                    :stop -> :ok
                  end
                end)

              assert_receive :holder_ready
              holder_ref = Process.monitor(holder)

              worker =
                spawn(fn ->
                  Process.put(:"$callers", [holder])
                  Shared.calc(5)
                  send(parent, :first_done)

                  receive do
                    :late -> :ok
                  end

                  :persistent_term.put(:late_dead_caller_value, Shared.calc(5))
                  send(parent, :late_done)
                end)

              assert_receive :first_done
              send(holder, :stop)
              assert_receive {:DOWN, ^holder_ref, :process, ^holder, _}

              send(worker, :late)
              assert_receive :late_done
            end
          end
          """,
          "test/killer_test.exs" => """
          defmodule KillerTest do
            use ExUnit.Case, async: true

            test "kills through the late side effect without covering the source line" do
              assert wait_value(200) == 6
            end

            defp wait_value(0), do: flunk("late worker did not publish")

            defp wait_value(attempts) do
              case :persistent_term.get(:late_dead_caller_value, :missing) do
                :missing ->
                  Process.sleep(10)
                  wait_value(attempts - 1)

                value ->
                  value
              end
            end
          end
          """
        })

      assert {:ok, run} =
               Mutare.run(project, sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic])

      assert [%{status: :killed, output: output}] = run.results
      # Whole-suite selection ran both files (the kill aborts at `--max-failures 1`, so the
      # summary counts one failure among the two).
      assert tests_run(output) == 2
    end

    test "a probe-only flake is retried, preserving coverage selection" do
      # The baseline is green, but the first probe attempt hits a flake (simulated with a
      # marker file: fail once under MUTARE_COVERAGE, pass ever after). Without the retry
      # this degrades to run-all — under which `uncovered/0`'s mutant would run the whole
      # suite and *survive*; with the retry the probe succeeds and classifies it
      # `:no_coverage`, proving selection quality survived the flake.
      %{project: project, sandbox: sandbox} =
        Project.build(:probe_retry, %{
          "lib/probe_retry.ex" => """
          defmodule ProbeRetry do
            def covered, do: 1 + 1
            def uncovered, do: 3 + 4
          end
          """,
          "test/probe_retry_test.exs" => """
          defmodule ProbeRetryTest do
            use ExUnit.Case

            test "covers only covered/0, flaking on the first probe attempt" do
              if System.get_env("MUTARE_COVERAGE") && !File.exists?("probe_retry_marker") do
                File.write!("probe_retry_marker", "")
                flunk("first probe attempt")
              end

              assert ProbeRetry.covered() == 2
            end
          end
          """
        })

      assert {:ok, run} =
               Mutare.run(project, sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic])

      by_status = Enum.group_by(run.results, & &1.status)
      assert [%{site: killed_site}] = by_status[:killed]
      assert [%{site: skipped_site}] = by_status[:no_coverage]
      assert killed_site.line != skipped_site.line
      refute Map.has_key?(by_status, :survived)
    end

    test "a non-zero coverage probe falls back to running every mutant" do
      %{project: project, sandbox: sandbox} =
        Project.build(:probe_failure, %{
          "lib/probe_failure.ex" => """
          defmodule ProbeFailure do
            def first, do: 1 + 1
            def second, do: 3 + 4
          end
          """,
          "test/test_helper.exs" => "ExUnit.start(seed: 0, max_failures: 1)\n",
          "test/probe_failure_test.exs" => """
          defmodule ProbeFailureTest do
            use ExUnit.Case

            test "first then probe-only failure" do
              assert ProbeFailure.first() == 2

              if System.get_env("MUTARE_COVERAGE") do
                flunk("probe-only failure")
              end
            end

            test "second" do
              assert ProbeFailure.second() == 7
            end
          end
          """
        })

      assert {:ok, run} =
               Mutare.run(project, sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic])

      assert length(run.results) == 2
      assert Enum.all?(run.results, &(&1.status == :killed))
      refute Enum.any?(run.results, &(&1.status == :no_coverage))
    end

    test "a green probe with a missing capture table falls back to running every mutant" do
      %{project: project, sandbox: sandbox} =
        Project.build(:missing_capture, %{
          "lib/calc.ex" => "defmodule Calc do\n  def add(x), do: x + 1\nend\n",
          "test/test_helper.exs" => """
          ExUnit.start()
          if System.get_env("MUTARE_COVERAGE"), do: :ets.delete(:mutare_cov_agg)
          """,
          "test/calc_test.exs" => """
          defmodule CalcTest do
            use ExUnit.Case
            test "add", do: assert(Calc.add(2) == 3)
          end
          """
        })

      assert capture_log(fn ->
               assert {:ok, run} =
                        Mutare.run(project,
                          sandbox: sandbox,
                          mutators: [Mutare.Mutators.Arithmetic]
                        )

               assert [%Result{status: :killed}] = run.results
             end) =~ "missing_coverage_table"
    end
  end
end
