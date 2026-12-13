defmodule Mutare.TestSelection do
  @moduledoc """
  Which tests to run for one mutant, before command-line serialization.

  `:suite` runs everything; `{:files, paths}` runs whole files;
  `{:tests, paths, names}` narrows those files to the named tests; and
  `{:app, dirs}` runs an umbrella app and its dependents' test directories.
  `{:staged, first, broad}` runs `first`, the whole covering files, and the
  broad one (`:suite` or an app) only when `first` does not kill the mutant: a
  mutant that must run the whole suite but that some tests are known to cover
  is usually killed by them, in a fraction of the time. Its shape is the broad
  one's. `:no_coverage` launches no run. File, directory, and name lists are
  nonempty: an empty attribution must be resolved explicitly to a broader
  selection, never passed along as an accidental whole-suite command.

  Until app narrowing, `{:suite, files}` retains the files known to cover a
  mutant that needs a broad run. The declared umbrella graph can omit a
  sibling that actually called the code. A scope must cover all those files,
  as it must the files of a staged selection's first stage.

  The constructors enforce nonemptiness and sort for deterministic execution.
  Coverage summaries and result labels read `shape/1`; only
  `Mutare.Sandbox.Command` serializes a runnable selection to Mix arguments.
  """

  @type files :: {:files, nonempty_list(Path.t())}
  @typedoc "A test, by its ExUnit module and name, each spelled as `Atom.to_string/1` spells it."
  @type test_id :: {String.t(), String.t()}
  @type names :: nonempty_list(String.t()) | nonempty_list({Path.t(), [test_id()]})
  @type tests :: {:tests, nonempty_list(Path.t()), names()}
  @type app :: {:app, nonempty_list(Path.t())}
  @type suite_with_files :: {:suite, nonempty_list(Path.t())}
  @type narrow :: files() | tests()
  @type broad :: :suite | app()
  @type staged :: {:staged, files(), broad()}
  @type runnable :: broad() | narrow()
  @type covered :: runnable() | suite_with_files() | staged()
  @type t :: covered() | :no_coverage
  @type shape :: :suite | :files | :tests | :app

  @spec suite([Path.t()]) :: :suite | suite_with_files()
  def suite([]), do: :suite
  def suite([_ | _] = paths), do: {:suite, Enum.sort(paths)}

  @spec files(nonempty_list(Path.t())) :: files()
  def files([_ | _] = paths), do: {:files, Enum.sort(paths)}

  @spec tests(nonempty_list(Path.t()), nonempty_list(String.t())) :: tests()
  def tests([_ | _] = paths, [_ | _] = names),
    do: {:tests, Enum.sort(paths), Enum.sort(names)}

  @doc """
  Select the tests that covered a mutant, by module and name, in each file. An empty group
  still names a file to load.
  Without a runnable test, run the covering files whole.
  """
  @spec covering_tests(nonempty_list({Path.t(), [test_id()]})) :: files() | tests()
  def covering_tests([_ | _] = groups) do
    groups = Enum.sort(Enum.map(groups, fn {file, tests} -> {file, Enum.sort(tests)} end))
    paths = Enum.map(groups, &elem(&1, 0))

    if Enum.any?(groups, fn {_, tests} -> tests != [] end),
      do: {:tests, paths, groups},
      else: {:files, paths}
  end

  @doc "The union of names Mix should include across the selected files."
  @spec names(tests()) :: nonempty_list(String.t())
  def names({:tests, _, [{_, _} | _] = groups}) do
    names = for {_file, tests} <- groups, {_module, name} <- tests, uniq: true, do: name
    Enum.sort(names)
  end

  def names({:tests, _, names}), do: names

  @doc """
  Identify the invocation that a runnable selection asks Mix to execute.

  Mix applies the union of names to *every* selected file. Keep the per-file
  groups on the actual selection for checking what ran against its census.
  """
  @spec invocation_key(runnable()) ::
          broad() | files() | {:tests, nonempty_list(Path.t()), nonempty_list(String.t())}
  def invocation_key({:tests, paths, _} = selection),
    do: {:tests, paths, Enum.uniq(names(selection))}

  def invocation_key(selection), do: selection

  @spec app(nonempty_list(Path.t())) :: app()
  def app([_ | _] = dirs), do: {:app, Enum.sort(dirs)}

  @doc "The whole suite, after the covering files run with the suite's configured exclusions."
  @spec staged(narrow()) :: staged()
  def staged({:files, [_ | _]} = first), do: {:staged, first, :suite}
  def staged({:tests, [_ | _] = paths, [_ | _]}), do: staged(files(paths))

  @doc """
  The runnable selection of `selection` whose run decided a result of `shape`: for a staged
  selection, the broad stage when `shape` is its shape, else the first; any other selection
  is its own.
  """
  @spec decided_by(runnable() | staged(), shape()) :: runnable()
  def decided_by({:staged, first, broad}, shape),
    do: if(shape(broad) == shape, do: broad, else: first)

  def decided_by(selection, _shape), do: selection

  @spec shape(t()) :: shape() | :no_coverage
  def shape(:suite), do: :suite
  def shape({:suite, [_ | _]}), do: :suite
  def shape({:files, [_ | _]}), do: :files
  def shape({:tests, [_ | _], [_ | _]}), do: :tests
  def shape({:app, [_ | _]}), do: :app
  def shape({:staged, _first, broad}), do: shape(broad)
  def shape(:no_coverage), do: :no_coverage

  @doc """
  Narrow a whole-suite run to the source file's owning app and its dependents.

  `scopes` comes from `Mutare.Project.app_test_scopes/5` only after the probe
  confirmed that each file ran in the app whose test directory holds it.
  Unknown apps, empty scopes and scopes missing any covering file retain
  the whole suite. Other selections pass through unchanged.
  """
  @spec narrow_to_app(t(), Path.t(), %{atom() => [Path.t()]}) ::
          runnable() | staged() | :no_coverage
  def narrow_to_app({:suite, files}, file, scopes) do
    case narrow_to_app(:suite, file, scopes) do
      {:app, dirs} = scope ->
        if Enum.all?(files, &within_scope?(&1, dirs)), do: scope, else: :suite

      :suite ->
        :suite
    end
  end

  def narrow_to_app(:suite, file, scopes) do
    # Match known app atoms by name; never mint an atom from a source path.
    owner =
      case Path.split(file) do
        ["apps", name | _] -> Enum.find(Map.keys(scopes), &(to_string(&1) == name))
        _ -> nil
      end

    case Map.get(scopes, owner, []) do
      [] -> :suite
      [_ | _] = dirs -> app(dirs)
    end
  end

  # A first stage's files are the ones known to cover the mutant.
  def narrow_to_app({:staged, {:files, files} = first, :suite}, file, scopes),
    do: {:staged, first, narrow_to_app({:suite, files}, file, scopes)}

  def narrow_to_app(selection, _file, _scopes), do: selection

  defp within_scope?(file, dirs), do: Enum.any?(dirs, &Mutare.RelativePath.within?(file, &1))
end
