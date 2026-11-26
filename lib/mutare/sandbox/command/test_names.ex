defmodule Mutare.Sandbox.Command.TestNames do
  @moduledoc """
  Hand a mutant's `mix test` the names of the tests to run through a file, expanding
  them into Mix arguments only after the VM has started.

  `mix test <files> --only test:<name>` is how a `:tests` selection would say it, two
  arguments per name. Every `mix` starts through Elixir's `elixir` launcher, a shell
  script whose walk over its arguments takes time quadratic in their number: 6,300
  arguments cost it 18 s before the VM started, and the 2,970 names that cover a line a
  whole Phoenix suite runs through are about that many (NOTES "A test selection's names
  travel in a file").

  So `Mutare.Sandbox.Command.timed_test/4` writes the names to a file in that run's private
  directory (`path/1`, `write!/2`, `Mutare.Sandbox.Command.RunDir`) and arms it through the
  `:test_names` run option of `Mutare.Sandbox.Command.Invocation`. For that invocation,
  `launcher/0` replaces the `mix` script's call to `Mix.CLI.main/0`: it reads the names
  and adds the `--include test:<name> --exclude test` filters of `--only` before calling
  the same entry point. Mix's own
  option parsing then preserves the names through aliases and its post-helper configuration,
  with the same filter semantics as a normal `mix test --only` command. Neither the names
  nor their number enlarge the shell launcher's argument list.

  `--only` also fails a run in which no test was executed, but not in an umbrella, where Mix
  only prints that per app. That check is the failure witness's
  (`Mutare.Sandbox.Command.FailureWitness`), for every selection and either kind of project:
  a clean run in which no test ran is `:no_test_ran`.
  """

  @env "MUTARE_TEST_NAMES"

  @doc "Env var naming the absolute path of the file that lists the tests to run."
  @spec env() :: String.t()
  def env, do: @env

  @doc "The names file's path in a run's private directory (`Mutare.Sandbox.Command.RunDir`)."
  @spec path(Path.t()) :: Path.t()
  def path(run_dir), do: Path.join(run_dir, "test_names")

  @doc "Write `names` to `path`, for `launcher/0` to read."
  @spec write!(Path.t(), nonempty_list(String.t())) :: :ok
  def write!(path, [_ | _] = names),
    do: File.write!(path, :erlang.term_to_binary(names), [:exclusive])

  @doc """
  The dependency-free Elixir launcher for a named selection. Its OS arguments are the
  ordinary Mix arguments; the names file supplies the additional filters inside the VM.
  """
  @spec launcher() :: String.t()
  def launcher do
    quote do
      names =
        unquote(@env) |> System.fetch_env!() |> File.read!() |> :erlang.binary_to_term()

      filters = Enum.flat_map(names, &["--include", "test:" <> &1])
      Mix.CLI.main(System.argv() ++ ["--exclude", "test" | filters])
    end
    |> Macro.to_string()
  end
end
