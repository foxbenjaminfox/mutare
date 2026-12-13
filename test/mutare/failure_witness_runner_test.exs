defmodule Mutare.FailureWitnessRunnerTest do
  @moduledoc """
  End-to-end proof that a run which crashes after a test failed is a kill: the target's own
  formatter raises at ExUnit's teardown once it has seen a failure, so `mix test` exits `1`
  instead of the failure code, and only the injected failure witness
  (`Mutare.Sandbox.Command.FailureWitness`) knows a test failed.
  """
  # Subprocess-bound: runs beside the in-process tests, one module at a time within its
  # group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_3

  import ExUnit.CaptureLog

  alias Mutare.Sandbox.Command
  alias Mutare.Test.Project
  alias Mutare.Test.Umbrella

  @moduletag :runner
  @moduletag timeout: 180_000

  # Raising from `terminate/2` crashes `ExUnit.EventManager.stop/1` deterministically, the
  # way ExUnit's CLI formatter does when it is still printing a failure it cannot print
  # (a message that is not valid UTF-8) as the suite ends.
  @helper """
  defmodule TeardownCrash do
    use GenServer

    @impl true
    def init(_opts), do: {:ok, :clean}

    @impl true
    def handle_cast({:test_finished, %{state: {:failed, _}}}, _state), do: {:noreply, :failed}
    def handle_cast(_event, state), do: {:noreply, state}

    @impl true
    def terminate(_reason, :failed), do: raise("cannot print this failure")
    def terminate(_reason, :clean), do: :ok
  end

  ExUnit.start(formatters: [ExUnit.CLIFormatter, TeardownCrash])
  """

  setup do
    Project.build(:calc, %{
      "lib/calc.ex" => """
      defmodule Calc do
        def add(a, b), do: a + b
      end
      """,
      "test/calc_test.exs" => """
      defmodule CalcTest do
        use ExUnit.Case

        test "add" do
          assert Calc.add(2, 1) == 3
        end
      end
      """,
      "test/test_helper.exs" => @helper
    })
  end

  test "a test failure followed by a crash is killed, with a warning naming the crash", %{
    project: project,
    sandbox: sandbox
  } do
    {result, log} =
      with_log(fn ->
        Mutare.run(project, sandbox: sandbox, mutators: [Mutare.Mutators.Arithmetic])
      end)

    assert {:ok, run} = result
    assert [_ | _] = run.results

    for result <- run.results do
      assert result.status == :killed
      assert result.exit_status == 1
      assert result.output =~ "cannot print this failure"
    end

    assert log =~ "a test failed with this mutation active, then the run crashed"
  end

  test "a provisional crash kill overturned by timeout confirmation emits no kill warning", %{
    project: project,
    sandbox: sandbox
  } do
    File.write!(Path.join(project, "test/calc_test.exs"), """
    defmodule CalcTest do
      use ExUnit.Case
      test "add" do
        if Calc.add(2, 1) != 3 do
          case File.read("attempt") do
            {:error, :enoent} ->
              File.write!("attempt", "timeout")
              System.halt(#{Command.Exit.timeout()})
            {:ok, "timeout"} ->
              File.write!("attempt", "crash")
              flunk("crash the formatter")
            {:ok, "crash"} ->
              :ok
          end
        end
      end
    end
    """)

    parent = self()

    {result, log} =
      with_log(fn ->
        Mutare.run(project,
          sandbox: sandbox,
          mutators: [:arithmetic],
          kill_runs: 2,
          confirm_timeouts: true,
          reporter: fn result -> send(parent, {:reported, result.status}) end
        )
      end)

    assert {:ok, %{results: [%{status: :survived}]}} = result
    assert File.read!(Path.join(sandbox, "attempt")) == "crash"
    assert_received {:reported, :survived}
    refute_received {:reported, _}
    refute log =~ "Counted as killed"
  end

  test "the witness reports a failure the exit code lost, and nothing on a pass", %{
    project: project
  } do
    assert {_, 0} = Project.compile(project)

    # The fixture's own helper is not wrapped here, so install the witness by hand, after it.
    helper = Path.join(project, "test/test_helper.exs")
    File.write!(helper, @helper <> Macro.to_string(Command.FailureWitness.install_ast()))

    assert Command.timed_test(project, :suite, Mutare.Selector.baseline(), %{"." => ["test"]}).outcome ==
             :passed

    File.write!(Path.join(project, "lib/calc.ex"), """
    defmodule Calc do
      def add(_a, _b), do: 0
    end
    """)

    assert {_, 0} = Project.compile(project)

    crashed = Command.timed_test(project, :suite, Mutare.Selector.baseline(), %{"." => ["test"]})
    assert crashed.exit_status == 1
    assert crashed.outcome == :failed_then_crashed
  end

  test "what follows the user's helper is read apart from its aliases and imports", %{
    project: project,
    sandbox: sandbox
  } do
    File.write!(Path.join(project, "lib/conditions.ex"), """
    defmodule Conditions do
      defmacro if(_, _), do: raise("called the helper's if")
      defmacro unless(_, _), do: raise("called the helper's unless")
      defmacro path(_), do: raise("called the helper's path")
    end
    """)

    File.write!(Path.join(project, "test/test_helper.exs"), """
    ExUnit.start()
    alias Example.{Application, Atom, Base, Code, Enum, ExUnit, File, GenServer, Keyword, Path, Process, System}
    import Kernel, except: [if: 2, unless: 2, ==: 2, or: 2, >: 2, -: 2, ++: 2, is_nil: 1, is_binary: 1]
    import Conditions, warn: false
    """)

    File.write!(Path.join(project, "test/calc_test.exs"), """
    defmodule CalcTest do
      use ExUnit.Case
      test "add zero", do: assert(Calc.add(1, 0) == 1)
    end
    """)

    assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
    assert [%{status: :survived, selection: :tests}] = run.results
  end

  test "a generated case is joined to the probe by its module, however its file is spelled", %{
    project: project,
    sandbox: sandbox
  } do
    # Both cases belong to this script, and ExUnit has a relative file for each, against two
    # working directories. A census keyed by file would have to resolve both.
    File.write!(Path.join(project, "test/calc_test.exs"), """
    source = ~S'''
    defmodule CalcTest do
      use ExUnit.Case
      test "add zero", do: assert(Calc.add(1, 0) == 1)
    end
    '''
    Code.compile_string(source, Path.relative_to_cwd(__ENV__.file))
    other = String.replace(source, "CalcTest", "OtherCalcTest")
    File.cd!(__DIR__, fn -> Code.compile_string(other, "calc_test.exs") end)
    """)

    for {mode, selection} <- [tests: :tests, coverage: :files] do
      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: [:arithmetic],
                 test_selection: mode
               )

      assert [%{status: :survived, selection: ^selection}] = run.results
    end
  end

  test "clearing the formatters during an unwitnessed test preserves its pass", %{
    project: project,
    sandbox: sandbox
  } do
    File.write!(Path.join(project, "mix.exs"), """
    defmodule Calc.MixProject do
      use Mix.Project
      def project do
        [app: :calc, version: "0.1.0", aliases: [test: ["test --formatter ExUnit.CLIFormatter"]]]
      end
    end
    """)

    File.write!(Path.join(project, "test/calc_test.exs"), """
    defmodule CalcTest do
      use ExUnit.Case
      test "add zero" do
        ExUnit.configure(formatters: [])
        assert Calc.add(1, 0) == 1
      end
    end
    """)

    # An alias that passes `--formatter` is one Mutare leaves in place
    # (`Mutare.Project.TestAlias`), so the run takes no probe and the mutant runs the whole
    # suite.
    assert {:ok, run} = Mutare.run(project, sandbox: sandbox, mutators: [:arithmetic])
    assert [%{status: :survived, selection: :suite}] = run.results
  end

  test "a case module no suite runs is not missed from a run of its file", %{
    project: project,
    sandbox: sandbox
  } do
    # `Standin` is a case module of the file, and ExUnit starts it in no run.
    File.write!(Path.join(project, "test/calc_test.exs"), """
    defmodule Standin do
      use ExUnit.Case, register: false
      test "never run", do: flunk()
    end

    defmodule CalcTest do
      use ExUnit.Case
      test "add zero", do: assert(Calc.add(1, 0) == 1)
    end
    """)

    for {mode, selection} <- [tests: :tests, coverage: :files] do
      assert {:ok, run} =
               Mutare.run(project,
                 sandbox: sandbox,
                 mutators: [:arithmetic],
                 test_selection: mode
               )

      assert [%{status: :survived, selection: ^selection}] = run.results
    end
  end

  test "a pass that did not load every selected file reaches no verdict" do
    # The `test` alias passes `--partitions 2`: of `a` and `b` together Mix runs `a` alone.
    %{project: project} =
      Project.build(:witness_partitions, %{
        "mix.exs" => """
        defmodule WitnessPartitions.MixProject do
          use Mix.Project

          def project do
            [app: :witness_partitions, version: "0.1.0", aliases: [test: ["test --partitions 2"]]]
          end
        end
        """,
        "test/a_test.exs" =>
          "defmodule ATest do\n  use ExUnit.Case\n  test(\"a\", do: :ok)\nend\n",
        "test/b_test.exs" =>
          "defmodule BTest do\n  use ExUnit.Case\n  test(\"b\", do: :ok)\nend\n",
        "test/test_helper.exs" =>
          "ExUnit.start()\n" <> Macro.to_string(Command.FailureWitness.install_ast())
      })

    assert {_, 0} = Project.compile(project)

    # What the probe saw in each file.
    test_modules = %{
      "test/a_test.exs" => MapSet.new(["Elixir.ATest"]),
      "test/b_test.exs" => MapSet.new(["Elixir.BTest"])
    }

    run =
      &Command.timed_test(project, {:files, &1}, Mutare.Selector.baseline(), %{"." => ["test"]},
        partition: [{"MIX_TEST_PARTITION", "1"}],
        test_modules: test_modules
      )

    assert %{outcome: :selection_unrun, exit_status: 0} =
             run.(["test/a_test.exs", "test/b_test.exs"])

    assert %{outcome: :passed} = run.(["test/b_test.exs"])
  end

  test "a named run passes only when a test of every name ran" do
    # The helper excludes `:integration`, which a name re-includes; a skipped test never runs.
    %{project: project} =
      Project.build(:witness_names, %{
        "test/a_test.exs" => """
        defmodule ATest do
          use ExUnit.Case

          test "plain", do: :ok

          @tag :integration
          test "integration", do: :ok

          @tag :skip
          test "skipped", do: :ok
        end
        """,
        "test/test_helper.exs" =>
          "ExUnit.start(exclude: [:integration])\n" <>
            Macro.to_string(Command.FailureWitness.install_ast())
      })

    assert {_, 0} = Project.compile(project)

    run =
      &Command.timed_test(
        project,
        {:tests, ["test/a_test.exs"], &1},
        Mutare.Selector.baseline(),
        %{"." => ["test"]}
      )

    assert %{outcome: :passed} = run.(["test plain"])
    assert %{outcome: :passed} = run.(["test integration", "test plain"])
    assert %{outcome: :selection_unrun, exit_status: 0} = run.(["test gone", "test plain"])
    assert %{outcome: :selection_unrun} = run.(["test plain", "test skipped"])
    assert %{outcome: :no_test_ran} = run.(["test skipped"])
  end

  test "a failure in an umbrella's earlier app outlives a later app's pass" do
    # `a` fails a test; `b` then passes one and halts at its teardown, off the exit-code
    # contract (a crash there would still exit with `a`'s failure code). The witness file is
    # shared across both apps' suites, so `b`'s pass must not overwrite `a`'s failure.
    %{umbrella: umbrella} =
      Umbrella.build(:witness_umbrella, %{
        a: %{
          files: %{
            "lib/a.ex" => "defmodule A do\n  def one, do: 1\nend\n",
            "test/a_test.exs" => """
            defmodule ATest do
              use ExUnit.Case
              test "fails", do: assert(A.one() == 2)
            end
            """,
            "test/test_helper.exs" =>
              "ExUnit.start()\n" <> Macro.to_string(Command.FailureWitness.install_ast())
          }
        },
        b: %{
          files: %{
            "lib/b.ex" => "defmodule B do\n  def one, do: 1\nend\n",
            "test/b_test.exs" => """
            defmodule BTest do
              use ExUnit.Case
              test "passes", do: assert(B.one() == 1)
            end
            """,
            "test/test_helper.exs" => """
            defmodule HaltAtTeardown do
              use GenServer
              @impl true
              def init(_opts), do: {:ok, nil}
              @impl true
              def handle_cast(_event, state), do: {:noreply, state}
              @impl true
              def terminate(_reason, _state), do: System.halt(3)
            end

            ExUnit.start(formatters: [ExUnit.CLIFormatter, HaltAtTeardown])
            #{Macro.to_string(Command.FailureWitness.install_ast())}
            """
          }
        }
      })

    assert {_, 0} = Project.compile(umbrella)

    crashed =
      Command.timed_test(umbrella, :suite, Mutare.Selector.baseline(), %{
        "apps/a" => ["test"],
        "apps/b" => ["test"]
      })

    assert crashed.outcome == :failed_then_crashed
  end

  # An umbrella app with one passing test, whose `test` alias is `aliases`.
  defp witness_app(name, aliases) do
    module = name |> to_string() |> Macro.camelize()

    %{
      files: %{
        "mix.exs" => """
        defmodule #{module}.MixProject do
          use Mix.Project

          def project do
            [
              app: #{inspect(name)},
              version: "0.1.0",
              build_path: "../../_build",
              config_path: "../../config/config.exs",
              deps_path: "../../deps",
              lockfile: "../../mix.lock",
              aliases: #{inspect(aliases)}
            ]
          end
        end
        """,
        "lib/#{name}.ex" => "defmodule #{module} do\n  def one, do: 1\nend\n",
        "test/#{name}_test.exs" => """
        defmodule #{module}Test do
          use ExUnit.Case
          test "in #{name}", do: assert(#{module}.one() == 1)
        end
        """,
        "test/test_helper.exs" =>
          "ExUnit.start()\n" <> Macro.to_string(Command.FailureWitness.install_ast())
      }
    }
  end

  test "a named selection spans an umbrella when only one app replaces the formatter" do
    # `b`'s `test` alias passes `--formatter`, which replaces the formatters its helper
    # configured, the witness's among them; and in an umbrella Mix only notes that an app's
    # filters excluded every test, where a single project's run would fail. So the
    # after-suite half of the witness is all that tells a run in which no named test ran
    # from one in which one did; and the census, which `a`'s formatter kept, is no census of
    # the run.
    %{umbrella: umbrella} =
      Umbrella.build(:witness_alias, %{
        a: witness_app(:a, []),
        b: witness_app(:b, test: ["test --formatter ExUnit.CLIFormatter"])
      })

    assert {_, 0} = Project.compile(umbrella)

    files = ["apps/a/test/a_test.exs", "apps/b/test/b_test.exs"]

    run =
      &Command.timed_test(umbrella, {:tests, files, [&1]}, Mutare.Selector.baseline(), %{
        "apps/a" => ["test"],
        "apps/b" => ["test"]
      })

    Command.RunDir.with_dir(fn dir ->
      assert {_, 0} =
               Command.Invocation.mix(umbrella, ["test" | files], Mutare.Selector.baseline(),
                 failure_witness: dir
               )

      assert Command.FailureWitness.census(dir) == :unknown
    end)

    assert %{outcome: :no_test_ran, exit_status: 0} = run.("test in neither")
    assert %{outcome: :passed} = run.("test in b")
  end

  test "an umbrella app Mix ran no test file of left its selected file out" do
    # `b`'s `test` alias passes `--partitions 2`, and its one test file is in the other
    # slice. Mix runs such a suite with no formatter at all, so that the after-suite
    # callbacks still fire: nothing displaced the witness there, and the app loaded nothing.
    # Read as an app the witness could not see, its file would count as run, and the mutant
    # as surviving tests that never ran.
    %{umbrella: umbrella} =
      Umbrella.build(:witness_empty_slice, %{
        a: witness_app(:a, []),
        b: witness_app(:b, test: ["test --partitions 2"])
      })

    assert {_, 0} = Project.compile(umbrella)

    files = ["apps/a/test/a_test.exs", "apps/b/test/b_test.exs"]

    slice = [
      partition: [{"MIX_TEST_PARTITION", "2"}],
      test_modules:
        Map.new(Enum.zip(files, [MapSet.new(["Elixir.ATest"]), MapSet.new(["Elixir.BTest"])]))
    ]

    paths = %{"apps/a" => ["test"], "apps/b" => ["test"]}
    run = &Command.timed_test(umbrella, &1, Mutare.Selector.baseline(), paths, slice)

    assert %{outcome: :selection_unrun, exit_status: 0} = run.({:files, files})
    assert %{outcome: :selection_unrun} = run.({:tests, files, ["test in a", "test in b"]})
    assert %{outcome: :passed} = run.({:files, [hd(files)]})
  end

  test "a run in which no named test ran reaches no verdict, rather than surviving" do
    # The test's name differs from one run to the next, so the name the probe recorded
    # matches nothing when the mutant runs, and every test is filtered out. The name is
    # taken from the OS process and the wall clock: the probe and the mutant run are
    # separate BEAMs started alike, so a VM-local counter can repeat between them.
    %{project: project, sandbox: sandbox} =
      Project.build(:shifting_name, %{
        "lib/calc.ex" => """
        defmodule Calc do
          def add(a, b), do: a + b
        end
        """,
        "test/calc_test.exs" => """
        defmodule CalcTest do
          use ExUnit.Case

          test "add \#{System.pid()}-\#{System.os_time()}" do
            _ = Calc.add(2, 1)
          end
        end
        """
      })

    {result, log} =
      with_log(fn ->
        Mutare.run(project,
          sandbox: sandbox,
          keep_sandbox: false,
          mutators: [Mutare.Mutators.Arithmetic],
          max_harness_error_rate: nil
        )
      end)

    assert {:ok, run} = result
    assert [_ | _] = run.results
    assert Enum.all?(run.results, &(&1.status == :harness_error))
    assert log =~ "no test ran"
  end

  for location <- [:same_file, :another_file] do
    @tag location: location
    test "another module cannot vouch for a same-named killer in #{location}", %{
      location: location
    } do
      other = """
      defmodule CalcTest do
        use ExUnit.Case
        test "covers", do: Calc.add(2, 1)
      end
      """

      killer = """
      defmodule KillerTest do
        use ExUnit.Case
        name = if System.get_env("#{Mutare.Coverage.Recorder.env_var()}"), do: "covers", else: "renamed"
        test name, do: assert(Calc.add(2, 1) == 3)
      end
      """

      tests =
        case location do
          :same_file -> %{"test/calc_test.exs" => other <> killer}
          :another_file -> %{"test/calc_test.exs" => other, "test/killer_test.exs" => killer}
        end

      %{project: project, sandbox: sandbox} =
        Project.build(
          :partly_shifting_name,
          Map.put(tests, "lib/calc.ex", """
          defmodule Calc do
            def add(a, b), do: a + b
          end
          """)
        )

      {result, log} =
        with_log(fn ->
          Mutare.run(project,
            sandbox: sandbox,
            keep_sandbox: false,
            mutators: [Mutare.Mutators.Arithmetic],
            max_harness_error_rate: nil
          )
        end)

      assert {:ok, run} = result
      assert [_ | _] = run.results
      assert Enum.all?(run.results, &(&1.status == :harness_error))
      assert log =~ "did not run every test"
    end
  end
end
