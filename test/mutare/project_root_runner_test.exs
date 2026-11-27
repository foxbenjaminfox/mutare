defmodule Mutare.ProjectRootRunnerTest do
  @moduledoc """
  End-to-end check that every sandbox `mix` names the directory the sandbox copies
  under `MUTARE_PROJECT_ROOT` (`Mutare.Sandbox.Command.Invocation.project_root_env/0`).

  The fixture's `config/config.exs` raises unless the variable is the fixture
  project's own path. Mix evaluates that config in every sandbox `mix` — the one
  compile, the baseline, the coverage probe, each mutant run — so a run that missed
  it fails to boot:

    * a finished run proves the compile, baseline and probe saw it;
    * the relational `>= -> >` mutant *surviving* proves the per-mutant runs saw it:
      a mutant run that fails to boot records as a kill, so a missing variable
      would turn it into a false one.

  The expected path is the fixture's, written after it is built, so neither the
  sandbox's own path nor a value inherited from an outer Mutare run can satisfy it.
  """
  # Subprocess-bound: runs beside the in-process tests, one module at a time within its
  # group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_3

  alias Mutare.Result
  alias Mutare.Sandbox.Command.Invocation
  alias Mutare.Test.Project

  @moduletag :runner
  # compile + baseline + probe + one subprocess per mutant
  @moduletag timeout: 180_000

  test "every sandbox mix is told the original project root" do
    %{project: project, sandbox: sandbox} =
      Project.build(:project_root, %{
        "lib/calc.ex" => """
        defmodule Calc do
          def add(a, b), do: a + b
          def gte?(a, b), do: a >= b
        end
        """,
        "test/calc_test.exs" => """
        defmodule CalcTest do
          use ExUnit.Case

          test "add sums its arguments" do
            assert Calc.add(2, 3) == 5
          end

          # No boundary test, so the relational `>= -> >` mutant survives.
          test "gte? is true well above the threshold" do
            assert Calc.gte?(10, 5) == true
          end
        end
        """
      })

    var = Invocation.project_root_env()
    expected = Path.expand(project)

    File.mkdir_p!(Path.join(project, "config"))

    File.write!(Path.join(project, "config/config.exs"), """
    import Config

    nil = System.get_env("MIX_EXS")
    case System.get_env(#{inspect(var)}) do
      #{inspect(expected)} -> :ok
      other -> raise "#{var} is \#{inspect(other)}, not #{expected}"
    end
    """)

    assert {:ok, run} =
             Mutare.run(project,
               sandbox: sandbox,
               mutators: [Mutare.Mutators.Arithmetic, Mutare.Mutators.Relational],
               workers: 2
             )

    assert length(run.results) == 3
    assert Enum.count(run.results, &(&1.status == :killed)) == 2

    assert [%Result{site: %{mutator: :relational, original_form: :>=, mutated_form: :>}}] =
             Enum.filter(run.results, &(&1.status == :survived))
  end

  test "every sandbox mix reads the project file MIX_EXS names" do
    # The fixture's only project file is ci/mix.ci.exs, so a sandbox mix that missed MIX_EXS
    # finds no project. A mutant run that cannot boot records as a kill, so the surviving
    # `>= -> >` mutant proves the per-mutant runs read it too.
    %{project: project, sandbox: sandbox} =
      Project.build(:project_file, %{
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

    File.mkdir!(Path.join(project, "settings"))
    File.ln_s!("settings", Path.join(project, "ci"))
    File.rename!(Path.join(project, "mix.exs"), Path.join(project, "settings/mix.ci.exs"))
    File.write!(Path.join(project, "settings/version"), "0.1.0")

    File.write!(
      Path.join(project, "ci/mix.ci.exs"),
      """

      "ci/mix.ci.exs" = System.fetch_env!("MIX_EXS")
      "0.1.0" = File.read!(Path.join(__DIR__, "version"))
      """,
      [:append]
    )

    assert {:ok, run} =
             Mutare.run(project,
               project: Mutare.Project.resolve(project, project_file: "ci/mix.ci.exs"),
               sandbox: sandbox,
               mutators: [Mutare.Mutators.Arithmetic, Mutare.Mutators.Relational],
               keep_sandbox: true
             )

    assert Enum.count(run.results, &(&1.status == :killed)) == 2

    assert [%Result{site: %{mutator: :relational, original_form: :>=, mutated_form: :>}}] =
             Enum.filter(run.results, &(&1.status == :survived))

    # Its bootstrap prefixes the project file Mix loads, not a mix.exs nothing reads.
    assert File.read_link!(Path.join(sandbox, "ci")) == "settings"
    assert File.read!(Path.join(sandbox, "ci/mix.ci.exs")) =~ "injected by Mutare"
    refute File.exists?(Path.join(sandbox, "mix.exs"))
  end
end
