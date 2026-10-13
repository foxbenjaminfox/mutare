defmodule Mutare.Sandbox.Command.TestNames do
  @moduledoc """
  Hand a mutant's `mix test` the names of the tests to run through a file, not its
  command line.

  `mix test <files> --only test:<name>` is how a `:tests` selection would say it, two
  arguments per name. Every `mix` starts through Elixir's `elixir` launcher, a shell
  script whose walk over its arguments takes time quadratic in their number: 6,300
  arguments cost it 18 s before the VM started, and the 2,970 names that cover a line a
  whole Phoenix suite runs through are about that many (NOTES "A test selection's names
  travel in a file").

  So `Mutare.Sandbox.Command.timed_test/4` writes the names to a file only that run uses
  (`fresh_path/0`, `write!/2`), arms it through the `:test_names` run option of
  `Mutare.Sandbox.Command.Invocation`, and removes it afterwards. The test bootstrap reads
  it (`filter_ast/0`, rendered by `Mutare.Sandbox` after the user's helper) and sets the
  filters `--only` sets: the names are the includes, in place of any the helper configured,
  and `:test` joins the helper's excludes. `mix test` then re-applies only the excludes of
  its own command line, which has none, so the filters stand. Inert unless `env/0` is set,
  so a manual `mix test` in a kept sandbox is unaffected.

  `--only` also fails a run in which no test was executed. That check is the failure
  witness's (`Mutare.Sandbox.Command.FailureWitness`), for every selection: a clean run in
  which no test ran is `:no_test_ran`.
  """

  @env "MUTARE_TEST_NAMES"

  @doc "Env var naming the absolute path of the file that lists the tests to run."
  @spec env() :: String.t()
  def env, do: @env

  @doc """
  A path no other run uses, outside the sandbox (so neither mode's materialisation ever
  sees it). Unique across concurrent Mutare processes by the OS pid, within one by the
  integer.
  """
  @spec fresh_path() :: Path.t()
  def fresh_path do
    Path.join(
      System.tmp_dir!(),
      "mutare_test_names_#{System.pid()}_#{System.unique_integer([:positive])}"
    )
  end

  @doc "Write `names` to `path`, for `filter_ast/0` to read."
  @spec write!(Path.t(), nonempty_list(String.t())) :: :ok
  def write!(path, [_ | _] = names), do: File.write!(path, :erlang.term_to_binary(names))

  @doc """
  The dependency-free snippet that makes the named tests ExUnit's includes and adds `:test`
  to its excludes, as `mix test --only test:<name>` does. An umbrella evaluates every app's
  helper in one VM, so the excludes are kept free of repeats.
  """
  @spec filter_ast() :: Macro.t()
  def filter_ast do
    quote do
      case System.get_env(unquote(@env)) do
        nil ->
          :ok

        "" ->
          :ok

        path ->
          names = path |> File.read!() |> :erlang.binary_to_term()

          ExUnit.configure(
            include: Enum.map(names, &{:test, &1}),
            exclude: Enum.uniq([:test | Keyword.get(ExUnit.configuration(), :exclude, [])])
          )
      end
    end
  end
end
