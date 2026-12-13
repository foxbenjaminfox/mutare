defmodule Mutare.ProjectMixTargetEnvTest do
  @moduledoc """
  The remedy `Mutare.Project.MixEval` names for a project that chooses its Mix target per
  task: with `MIX_TARGET` set, Mix gives that target to every task, and every `mix` Mutare
  runs inherits the variable.

  The fixture's `def cli` gives `compile` and `test` different targets, its test paths
  are `test/` only under `:board`, and its config raises under any other target. So a
  finished run with coverage-selected mutants proves discovery, the one compile, the
  baseline, the probe and each mutant run all ran under `:board`.
  """
  # Not async: `MIX_TARGET` is VM-wide, and every sandbox `mix` inherits it.
  use ExUnit.Case, async: false

  alias Mutare.Project.{MixEval, TestLayout, TestPathsError}
  alias Mutare.Result
  alias Mutare.Test.Project

  @moduletag :runner
  # compile + baseline + probe + one subprocess per mutant
  @moduletag timeout: 180_000

  setup do
    saved = System.get_env("MIX_TARGET")

    on_exit(fn ->
      if saved, do: System.put_env("MIX_TARGET", saved), else: System.delete_env("MIX_TARGET")
    end)
  end

  test "MIX_TARGET names the target for discovery and every sandbox mix" do
    %{project: project, sandbox: sandbox} =
      Project.build(:cli_target, %{
        "mix.exs" => """
        defmodule CliTarget.MixProject do
          use Mix.Project

          def cli, do: [default_target: :device, preferred_targets: [test: :board]]

          def project do
            paths = if Mix.target() == :board, do: ["test"], else: ["host_spec"]
            [app: :cli_target, version: "0.1.0", elixir: "~> 1.15", test_paths: paths]
          end

          def application, do: []
        end
        """,
        "config/config.exs" => """
        import Config

        if Mix.target() != :board,
          do: raise("config evaluated under the target \#{inspect(Mix.target())}")
        """,
        "lib/calc.ex" => """
        defmodule Calc do
          def add(a, b), do: a + b
          def gte?(a, b), do: a >= b
        end
        """,
        "test/calc_test.exs" => """
        defmodule CalcTest do
          use ExUnit.Case
          test "add", do: assert(Calc.add(2, 3) == 5)
          test "gte?", do: assert(Calc.gte?(10, 5) == true)
        end
        """
      })

    System.delete_env("MIX_TARGET")
    resolved = Mutare.Project.resolve(project)

    error = assert_raise TestPathsError, fn -> MixEval.read(resolved) end
    assert Exception.message(error) =~ "MIX_TARGET=board mix mutare"

    System.put_env("MIX_TARGET", "board")

    assert MixEval.read(resolved) == %TestLayout{
             test_alias: %Mutare.Project.TestAlias{},
             paths: %{"." => ["test"]}
           }

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               mutators: [Mutare.Mutators.Arithmetic, Mutare.Mutators.Relational]
             )

    # Selected by test, so the probe recorded through the helper it wrapped.
    assert Enum.all?(run.results, &(&1.selection == :tests))
    assert Enum.count(run.results, &(&1.status == :killed)) == 2

    assert [%Result{site: %{mutator: :relational, original_form: :>=, mutated_form: :>}}] =
             Enum.filter(run.results, &(&1.status == :survived))
  end
end
