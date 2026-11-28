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

  test "the witness reports a failure the exit code lost, and nothing on a pass", %{
    project: project
  } do
    assert {_, 0} = Project.compile(project)

    # The fixture's own helper is not wrapped here, so install the witness by hand, after it.
    helper = Path.join(project, "test/test_helper.exs")
    File.write!(helper, @helper <> Macro.to_string(Command.FailureWitness.install_ast()))

    assert Command.timed_test(project, :suite, Mutare.Selector.baseline()).outcome == :passed

    File.write!(Path.join(project, "lib/calc.ex"), """
    defmodule Calc do
      def add(_a, _b), do: 0
    end
    """)

    assert {_, 0} = Project.compile(project)

    crashed = Command.timed_test(project, :suite, Mutare.Selector.baseline())
    assert crashed.exit_status == 1
    assert crashed.outcome == :failed_then_crashed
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

    crashed = Command.timed_test(umbrella, :suite, Mutare.Selector.baseline())
    assert crashed.outcome == :failed_then_crashed
  end

  test "whether a test ran is witnessed in an umbrella whose aliases replace the formatters" do
    # Each app's `test` alias passes `--formatter`, which replaces the formatters its helper
    # configured, the witness's among them; and in an umbrella Mix only notes that an app's
    # filters excluded every test, where a single project's run would fail. So the
    # after-suite half of the witness is all that tells a run in which no named test ran
    # from one in which one did.
    app = fn name ->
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
                aliases: [test: ["test --formatter ExUnit.CLIFormatter"]]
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

    %{umbrella: umbrella} = Umbrella.build(:witness_alias, %{a: app.(:a), b: app.(:b)})
    assert {_, 0} = Project.compile(umbrella)

    files = ["apps/a/test/a_test.exs", "apps/b/test/b_test.exs"]
    run = &Command.timed_test(umbrella, {:tests, files, [&1]}, Mutare.Selector.baseline())

    assert %{outcome: :no_test_ran, exit_status: 0} = run.("test in neither")
    assert %{outcome: :passed} = run.("test in b")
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
end
