defmodule Mutare.Runner.Setup do
  @moduledoc false
  # Runs the setup tasks of the project's `test` alias: the entries before `test`, which
  # the sandbox's `test` alias no longer holds (`Mutare.Project.TestAlias`). The sandbox
  # keeps them under an alias of their own, which ends where the tests would begin
  # (`Mutare.Sandbox.CompilerOptions.setup_task/0`), so one `mix` runs them as `mix test`
  # did: Mix's own alias runner decides the order across an umbrella's apps, and what
  # runs once. It runs once for each partition the mutants may run on, since a task like
  # `ecto.create` prepares the database that partition names, and with no mutant active,
  # before the baseline. The partitions run one after another: a setup task may write
  # files, which every partition shares.

  alias Mutare.{Options, Selector}
  alias Mutare.Project.TestAlias
  alias Mutare.Runner.Partitions
  alias Mutare.Sandbox.CompilerOptions
  alias Mutare.Sandbox.Command.{Exit, Invocation, Output}

  @doc """
  Run the setup of `test_alias` in `sandbox`, on each partition. `opts` are the run
  options every one of them takes; the partition entry is added here. Returns `:ok`, or
  `{:error, :test_setup_failed, detail}` at the first run that fails.
  """
  @spec run(Path.t(), TestAlias.t(), Options.t(), Invocation.run_opts()) ::
          :ok | {:error, :test_setup_failed, String.t()}
  def run(sandbox, %TestAlias{} = test_alias, %Options{} = options, opts) do
    if TestAlias.setup?(test_alias) do
      Enum.reduce_while(partitions(options), :ok, fn partition, :ok ->
        {output, status} =
          Invocation.mix(
            sandbox,
            [CompilerOptions.setup_task()],
            Selector.baseline(),
            [{:partition, partition} | opts]
          )

        if Exit.success?(status),
          do: {:cont, :ok},
          else: {:halt, {:error, :test_setup_failed, detail(test_alias, status, output)}}
      end)
    else
      :ok
    end
  end

  # The partition entry of each slot the pool hands out, or one run with none.
  defp partitions(%Options{partition_env: nil}), do: [[]]

  defp partitions(%Options{partition_env: env, workers: workers}),
    do: for(n <- 1..workers, do: Partitions.entry(env, n))

  # The tasks are named as the project wrote them: the task Mutare ran them through
  # (`setup_task/0`) is one no project file shows.
  defp detail(%TestAlias{projects: projects}, status, output) do
    tasks =
      for {dir, {setup, _test}} <- Enum.sort(projects), setup != [] do
        "  #{if dir == ".", do: "mix.exs", else: Path.join(dir, "mix.exs")}: " <>
          Enum.map_join(setup, ", ", &inspect/1)
      end

    "The setup tasks (run in the sandbox as `mix #{CompilerOptions.setup_task()}`) " <>
      "exited with status #{status}:\n" <>
      Enum.join(tasks, "\n") <> "\n\n" <> Output.output_tail(output, 25)
  end
end
