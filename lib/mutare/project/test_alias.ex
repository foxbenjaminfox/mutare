defmodule Mutare.Project.TestAlias do
  @moduledoc """
  What a project's `test` alias does, read as data, so that a sandbox `mix test` runs the
  `test` task and nothing else.

  A `test` alias is the project's own program around its suite: tasks that prepare the
  environment (`ecto.create`, `ecto.migrate`), fixed arguments (`test --no-start`), or a
  function that does anything at all. Mutare runs `mix test` once per mutant with a
  selection of its own, and a selection is only sound when the run does what the coverage
  probe saw the suite do. So an alias is taken apart once, where it can be:

      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test --no-start"]

  The entries before `test` are the alias's **setup**, and the `test` entry is what the
  alias becomes in the sandbox. `Mutare.Sandbox.CompilerOptions` writes both into the
  `aliases:` the project's `project/0` returns there: `test` keeps only its own entry, so
  Mix still joins its arguments to Mutare's as it would the alias's own, and the setup
  moves to an alias of its own that ends in a task doing nothing. `Mutare.Runner` runs
  that alias once for each database partition, with no mutant active, before the
  baseline. Mix runs it as it would have run the `test` alias up to its tests: the root's
  entries, then each umbrella app's in the order Mix recurses. A task that Mix runs at the
  root for several apps' aliases runs once, as it does under `mix test`.

  An alias Mutare cannot take apart is **opaque**, for the whole project: a function, no
  `test` entry or several, tasks after `test`, or an argument to `test` outside the short
  list that cannot change which tests a selection runs (`@flags`, `@valued`). Two more
  arguments are accepted and left out of the sandbox's entry, `--warnings-as-errors` and
  `--color`: neither decides what a test does, and each gets in a sandbox run's way
  (`@dropped`). The run then
  keeps the alias, takes no coverage, and runs every mutant on the invocation the baseline
  ran. `.mutare.exs` can state the alias instead (`from_option/2`, `test_alias:`), in the
  same grammar, for the project as a whole.

  Taking an alias apart moves its setup out of the VM the tests run in: under `mix test` a
  setup task and the tests share one VM, and here the setup has a `mix` of its own, which
  exits before the baseline starts. A suite that needs what a setup task leaves in that VM
  (application env, a started process, loaded code) fails its baseline, and
  `red_baseline_note/1` says so beside the failure. `test_alias: :keep` in `.mutare.exs`
  is the way out: the alias stays whole, and opaque (`:kept`).

  NOTES "The `test` alias is read, not run".
  """

  @typedoc """
  One project's alias, taken apart: the task strings before `test`, and the `test` entry.
  """
  @type steps :: {setup :: [String.t()], test :: String.t()}

  @typedoc """
  A readable alias: the steps of each project whose alias is replaced, keyed by the
  project's directory (`"."` for the root, and for a single app). A project with no
  `test` alias has no entry, and keeps none.
  """
  @type t :: %__MODULE__{projects: %{String.t() => steps()}}

  defstruct projects: %{}

  @typedoc """
  Why an alias is opaque: `:unread` when it was not read from a `mix.exs` and
  `.mutare.exs` states none (a `test_paths:` override, where the read of the alias alone
  then failed: `Mutare.Project.TestLayout.settle_alias/4`), `:kept` when `.mutare.exs`
  says to leave it whole (`test_alias: :keep`), `{:unwrapped, file, reason}` when the
  sandbox could not rewrite a project file, or the directory of the project whose alias it
  is with what `classify/1` found.
  """
  @type reason ::
          :unread
          | :kept
          | {:unwrapped, Path.t(), String.t()}
          | {String.t(), why()}

  @type why ::
          :function
          | :no_test
          | :several_tests
          | :after_test
          | {:test_argument, String.t()}

  @type read :: t() | {:opaque, reason()}

  @typedoc "A project's `aliases[:test]` as discovery reports it."
  @type reported :: nil | [String.t()] | :opaque

  # Arguments to `test` that leave alone which files Mix loads, which tests of them a
  # filter of Mutare's selects, the formatters, and the exit status.
  @flags ~w(--no-start --trace --no-color --preload-modules --no-compile --no-deps-check
            --no-archives-check --no-elixir-version-check)
  @valued ~w(--include --exclude --seed --max-cases --timeout)

  # Arguments the sandbox's `test` entry leaves out, since a sandbox run is better off
  # without them and no verdict rests on either. `--warnings-as-errors` fails a run whose
  # tests pass: the code is compiled once, before any mutant is selected, so its warnings
  # say nothing about a mutant, and a warning about a path Mutare hands Mix would count
  # as a kill. `--color` dresses the output Mutare reads.
  @dropped ~w(--warnings-as-errors --color)

  @doc """
  Take one project's alias apart: `:none` where it has none, the setup tasks and the
  `test` entry, or why it cannot be read.
  """
  @spec classify(reported()) :: :none | {:steps, [String.t()], String.t()} | {:opaque, why()}
  def classify(nil), do: :none
  def classify(:opaque), do: {:opaque, :function}

  def classify(entries) when is_list(entries) do
    {setup, rest} = Enum.split_while(entries, &(task(&1) != "test"))

    case rest do
      [] ->
        {:opaque, :no_test}

      [test] ->
        with {:ok, test} <- test_entry(test), do: {:steps, setup, test}

      [_test | after_test] ->
        if Enum.any?(after_test, &(task(&1) == "test")),
          do: {:opaque, :several_tests},
          else: {:opaque, :after_test}
    end
  end

  defp task(entry), do: entry |> OptionParser.split() |> List.first()

  # The `test` entry as the sandbox keeps it: as written, or without its `@dropped`
  # arguments.
  defp test_entry(entry) do
    [task | arguments] = OptionParser.split(entry)

    case kept(arguments, []) do
      {:ok, ^arguments} -> {:ok, entry}
      {:ok, kept} -> {:ok, spell([task | kept])}
      {:unreadable, argument} -> {:opaque, {:test_argument, argument}}
    end
  end

  defp kept([], kept), do: {:ok, Enum.reverse(kept)}
  defp kept([flag | rest], kept) when flag in @flags, do: kept(rest, [flag | kept])
  defp kept([flag | rest], kept) when flag in @dropped, do: kept(rest, kept)

  defp kept([option, value | rest], kept) when option in @valued do
    if String.starts_with?(value, "-"),
      do: {:unreadable, option},
      else: kept(rest, [value, option | kept])
  end

  defp kept([argument | rest], kept) do
    case String.split(argument, "=", parts: 2) do
      [option, _value] when option in @valued -> kept(rest, [argument | kept])
      _ -> {:unreadable, argument}
    end
  end

  @doc false
  # A task string that `OptionParser.split/1`, which is how Mix reads an alias entry,
  # splits into `argv`. Outside quotes a backslash escapes a space or a quote and nothing
  # else, so those are the characters to escape. An empty argument is a pair of quotes,
  # which the reader counts only once a space follows them, so one that comes last takes
  # a trailing space. Exact for what `test_entry/1` gives it, some of the arguments a
  # task string was split into, in order: such an argument ends in a backslash only
  # where the string did. The match holds it to that.
  @spec spell([String.t()]) :: String.t()
  def spell(argv) do
    spelled = Enum.map_join(argv, " ", &spell_argument/1)
    spelled = if List.last(argv) == "", do: spelled <> " ", else: spelled

    ^argv = OptionParser.split(spelled)
    spelled
  end

  defp spell_argument(""), do: ~s("")

  defp spell_argument(argument),
    do: String.replace(argument, [" ", "'", "\""], fn c -> "\\" <> c end)

  @doc """
  The alias of a project as discovery read it: the root's, and each umbrella app's beside
  the app's directory. Opaque when any one of them is.
  """
  @spec from_project(reported(), [{String.t(), reported()}]) :: read()
  def from_project(root, apps \\ []) do
    Enum.reduce_while([{".", root} | apps], %__MODULE__{}, fn {dir, reported}, acc ->
      case classify(reported) do
        :none -> {:cont, acc}
        {:steps, setup, test} -> {:cont, put_in(acc.projects[dir], {setup, test})}
        {:opaque, why} -> {:halt, {:opaque, {dir, why}}}
      end
    end)
  end

  @doc """
  The alias a `.mutare.exs` states (`test_alias:`, already checked by `Mutare.Options`),
  standing for the alias of every project file under `dirs`: its setup and its `test`
  entry are the root's, and every other project runs the bare task.
  """
  @spec from_option([String.t()], [String.t()]) :: t()
  def from_option(entries, dirs) do
    {:steps, setup, test} = classify(entries)

    %__MODULE__{
      projects: Map.new(dirs, &{&1, if(&1 == ".", do: {setup, test}, else: {[], "test"})})
    }
  end

  @doc "Whether any project's alias has tasks to run before `test`."
  @spec setup?(t()) :: boolean()
  def setup?(%__MODULE__{projects: projects}),
    do: Enum.any?(projects, fn {_dir, {setup, _test}} -> setup != [] end)

  @doc """
  What a red baseline may owe to the setup having run apart from the tests, as a
  paragraph to put after the suite's output, or `nil` where no alias had setup to move.

  The baseline is the first `mix test` after the setup's own `mix`, so it is where a suite
  that needs a setup task's effect on the VM fails, and its output alone (an application
  env unset, a process not started) does not point at the alias.
  """
  @spec red_baseline_note(t()) :: String.t() | nil
  def red_baseline_note(%__MODULE__{projects: projects} = test_alias) do
    if setup?(test_alias) do
      tasks =
        for {_dir, {setup, _test}} <- Enum.sort(projects), task <- setup, uniq: true, do: task

      "Mutare ran the tasks this project's `test` alias lists before `test` " <>
        "(#{Enum.map_join(tasks, ", ", &inspect/1)}) once, in a `mix` of their own, before " <>
        "this run; `mix test` runs them in the VM its tests then run in. If a test needs " <>
        "what one of them leaves in that VM (application env, a started process, loaded " <>
        "code), have test_helper.exs do it, or keep the alias whole in .mutare.exs, which " <>
        "costs test selection: test_alias: :keep"
    end
  end

  @doc "How a `.mutare.exs` states the alias: the text the messages quote."
  @spec override_example() :: String.t()
  def override_example,
    do: ~s|test_alias: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]|

  @doc "What restores test selection for an opaque alias, as a sentence."
  @spec remedy(reason()) :: String.t()
  def remedy(:unread),
    do:
      "State the alias beside test_paths: in .mutare.exs (test_alias: [\"test\"] for a " <>
        "project that has none)."

  def remedy(:kept),
    do:
      "Selection needs the alias taken apart: have test_helper.exs do what the tests need " <>
        "done in their own VM, and take test_alias: :keep out of .mutare.exs."

  def remedy({:unwrapped, _file, _reason}),
    do: "Selection needs a mix.exs that defines its project module in a form Mutare can wrap."

  def remedy({_dir, {:test_argument, argument}}),
    do:
      "Take #{argument} out of the alias, or state the alias without it in .mutare.exs " <>
        "(test_alias:, a list of the alias's own task strings)."

  def remedy({_dir, _why}),
    do:
      "Write the alias as task strings ending in `test`, or state one in .mutare.exs: " <>
        override_example() <> "."

  @doc "Why an alias is opaque, as a clause that ends a sentence beginning \"because\"."
  @spec describe(reason()) :: String.t()
  def describe(:unread),
    do:
      "Mutare could not evaluate mix.exs to read the `test` alias, and .mutare.exs, " <>
        "which names the test paths, states none"

  def describe(:kept),
    do: ".mutare.exs says to keep the project's `test` alias whole (test_alias: :keep)"

  def describe({:unwrapped, file, reason}),
    do: "Mutare could not rewrite #{file} in the sandbox to replace its `test` alias (#{reason})"

  def describe({dir, why}), do: "the `test` alias of #{project(dir)} #{why(why)}"

  defp project("."), do: "the project"
  defp project(dir), do: dir

  defp why(:function), do: "holds a function"
  defp why(:no_test), do: "runs no task named `test`"
  defp why(:several_tests), do: "runs `test` more than once"
  defp why(:after_test), do: "runs tasks after `test`"

  defp why({:test_argument, argument}),
    do: "gives `test` the argument #{argument}, which can change what a selection of tests runs"
end
