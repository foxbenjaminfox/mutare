defmodule Mutare.Project.TestLayout do
  @moduledoc """
  What Mutare reads of a project's test task before it builds the sandbox: each app's
  test directories as reported by Mix, relative to the project root and keyed by the
  app's directory (`"."` for a single app), and what the project's `test` alias does
  (`Mutare.Project.TestAlias`).

  The runner reads it once there are sites to run, before it builds
  the sandbox (`Mutare.Runner`), and hands it on explicitly: to `Mutare.Sandbox.prepare/4`,
  which wraps the `test_helper.exs` in each test directory and replaces a readable alias,
  to the umbrella narrowing
  (`Mutare.Project.app_test_scopes/5`), and to the decoder that counts a broken test script
  as a kill (`Mutare.Sandbox.Command.outcome/6`).
  """

  alias Mutare.Project
  alias Mutare.Project.TestAlias

  @type t :: %__MODULE__{
          paths: %{String.t() => [String.t()]},
          test_alias: TestAlias.read()
        }

  @enforce_keys [:paths, :test_alias]
  defstruct [:paths, :test_alias]

  @typedoc """
  The `:test_paths` option as `Mutare.Options` parsed it: `nil` to ask Mix, a single
  app's directories, or an umbrella's, per app and relative to each app. An app is named
  by its directory under `apps/`, as in `Mutare.Project` and `--app`.
  """
  @type option :: nil | [String.t()] | %{atom() => [String.t()]}

  @doc """
  Read `project`'s test layout per the `:test_paths` option, `option`:

    * `nil` (the default) — ask Mix (`Mutare.Project.MixEval`): each app's `test_paths:`
      in its `mix.exs`, or Mix's own default. `opts` are passed to the Mix invocation.
    * a list (already parsed by `Mutare.Options`) — a single app's test directories,
      without asking Mix: the way out for a `mix.exs` Mutare cannot evaluate, or one it
      misreads.
    * a map from app to a list — an umbrella's test directories, without asking Mix.
      The key is the name of the app's directory under `apps/` (`apps/web_ui` is
      `:web_ui`, whatever `app:` its `mix.exs` sets), which is how `Mutare.Project` and
      `--app` name an app. Each list is relative to that directory, as the app's
      `mix.exs` would give it. An app the map leaves out gets Mix's default: `test/` when the app has that
      directory, otherwise none. So the map need name only the apps whose tests live
      elsewhere.

  The two override shapes are not interchangeable: one list could not say which app of
  an umbrella it meant, and a single app has no apps to name.

  Only Mix says what the `test` alias is, so a layout read from an override has an
  opaque one (`:unread`) until `settle_alias/4` states it or reads it.

  Raises `Mutare.Project.TestPathsError` when the paths cannot be read.
  """
  @spec read(Project.t(), option(), Mutare.Sandbox.Command.Invocation.run_opts()) :: t()
  def read(project, option, opts \\ [])

  def read(%Project{} = project, nil, opts), do: Mutare.Project.MixEval.read(project, opts)

  def read(%Project{umbrella?: false}, paths, _opts) when is_list(paths),
    do: %__MODULE__{paths: %{"." => paths}, test_alias: {:opaque, :unread}}

  def read(%Project{umbrella?: true} = project, per_app, _opts) when is_map(per_app) do
    by_name = Map.new(project.apps, &{&1.app, &1.dir})

    case Enum.sort(Map.keys(per_app) -- Map.keys(by_name)) do
      [] ->
        :ok

      unknown ->
        raise Mutare.Project.TestPathsError,
              ":test_paths names #{inspect(unknown)}, which this umbrella does not hold. " <>
                "An app is named by its directory under apps/, and these are " <>
                inspect(Enum.sort(Map.keys(by_name)))
    end

    paths =
      Map.new(by_name, fn {app, dir} ->
        case Map.fetch(per_app, app) do
          {:ok, paths} -> {dir, paths |> Enum.map(&from_app!(app, dir, &1)) |> Enum.uniq()}
          :error -> {dir, mix_default(project.copy_root, dir)}
        end
      end)

    %__MODULE__{paths: paths, test_alias: {:opaque, :unread}}
  end

  def read(%Project{umbrella?: true}, paths, _opts) when is_list(paths) do
    raise Mutare.Project.TestPathsError,
          "a :test_paths list names a single app's test directories, and this project is " <>
            "an umbrella, got: #{inspect(paths)}. Name them per app, by the app's " <>
            "directory under apps/ and each relative to it, as in #{override_example(true)}"
  end

  def read(%Project{umbrella?: false}, per_app, _opts) when is_map(per_app) do
    raise Mutare.Project.TestPathsError,
          ":test_paths names test directories per app, and this project is a single " <>
            "app, got: #{inspect(per_app)}. Give one list, as in #{override_example(false)}"
  end

  @typedoc """
  The `:test_alias` option as `Mutare.Options` checked it: `nil` to read the alias from
  Mix, `:keep` to leave the project's alias whole, or the alias stated as its task strings.
  """
  @type alias_option :: nil | :keep | [String.t()]

  @doc """
  `layout` with its `test` alias settled per the `:test_alias` option, `option`:

    * a list — the alias `.mutare.exs` states, in place of what was read, for every
      project file of `project`;
    * `:keep` — the project's own alias stays whole in the sandbox, so it is opaque
      (`:kept`), whatever was read;
    * `nil` — the alias Mix reported with the test paths. A layout whose paths
      `.mutare.exs` names came with none (`:unread`), so the alias alone is asked of Mix
      (`Mutare.Project.MixEval.read_alias/2`, with `opts`): naming the test paths of a
      `mix.exs` Mutare misreads should not cost the project its test selection. Where
      that read fails, as it does for a `mix.exs` Mutare cannot evaluate, the alias stays
      `:unread`.

  So no `mix.exs` is evaluated before the sandbox only when `.mutare.exs` says both where
  the tests are and what the alias is.
  """
  @spec settle_alias(
          t(),
          Project.t(),
          alias_option(),
          Mutare.Sandbox.Command.Invocation.run_opts()
        ) :: t()
  def settle_alias(layout, project, option, opts \\ [])

  def settle_alias(%__MODULE__{} = layout, %Project{} = project, entries, _opts)
      when is_list(entries),
      do: %{layout | test_alias: TestAlias.from_option(entries, Project.project_dirs(project))}

  def settle_alias(%__MODULE__{} = layout, _project, :keep, _opts),
    do: %{layout | test_alias: {:opaque, :kept}}

  def settle_alias(%__MODULE__{test_alias: {:opaque, :unread}} = layout, project, nil, opts),
    do: %{layout | test_alias: Mutare.Project.MixEval.read_alias(project, opts)}

  def settle_alias(%__MODULE__{} = layout, _project, nil, _opts), do: layout

  @doc """
  How a `.mutare.exs` names the test directories itself, for an umbrella or a single
  app: the text the errors and warnings that recommend the override quote.
  """
  @spec override_example(boolean()) :: String.t()
  def override_example(true), do: ~s|test_paths: [my_app: ["test"]]|
  def override_example(false), do: ~s|test_paths: ["test"]|

  # A path as an app's `mix.exs` would give it, relative to the app, made relative to the
  # project root. Lexical, like every reading before the sandbox's own.
  defp from_app!(app, dir, path) do
    Mutare.RelativePath.fold(Path.join(dir, path)) ||
      raise Mutare.Project.TestPathsError,
            "the test path #{inspect(path)} that :test_paths gives #{inspect(app)} " <>
              "leaves the project"
  end

  # Mix's default for an app that sets no `test_paths:`.
  defp mix_default(root, dir) do
    test = Mutare.RelativePath.fold(Path.join(dir, "test"))
    if File.dir?(Path.join(root, test)), do: [test], else: []
  end

  @doc """
  Every test directory of `layout`, relative to the project root, each once and in order.
  """
  @spec dirs(t()) :: [String.t()]
  def dirs(%__MODULE__{paths: paths}) do
    paths |> Enum.sort() |> Enum.flat_map(fn {_dir, dirs} -> dirs end) |> Enum.uniq()
  end

  @doc """
  The test files the probe ran somewhere other than where `layout` places them, in order,
  each as `{file, ran_by, owners}`. `loaded_files` maps each test file (root-relative, or
  absolute for one outside the root) to the directory of the app whose suite loaded it,
  `ran_by`, as the probe recorded it (`Mutare.Coverage`'s `loaded_files`); `owners` are
  the apps whose test directories hold the file. A file is misplaced when an app outside
  `owners` ran it: the layout then misreads where some app's tests live. Mix requires a
  file once per VM, so a file several apps' directories hold runs under the first of them
  only, which is where the layout says.
  """
  @spec misplaced(t(), %{String.t() => String.t()}) :: [
          {String.t(), String.t(), [String.t()]}
        ]
  def misplaced(%__MODULE__{} = layout, loaded_files) do
    for {file, ran_by} <- Enum.sort(loaded_files),
        owners = owners(layout, file),
        ran_by not in owners,
        do: {file, ran_by, owners}
  end

  @doc """
  The apps whose suites, as the probe saw them, used other test directories than
  `layout` gives them, in order, each as `{dir, layout_dirs, suite_dirs}`. `suites` maps
  each app directory the probe saw to the test directories Mix gave its suite;
  `suite_dirs` is `nil` for an app with test directories in `layout` that the probe never
  saw: Mix requires every helper of an app's suite, so none was one Mutare wrapped.
  Directories are compared as sets.
  """
  @spec unconfirmed_suites(t(), %{String.t() => [String.t()]}) :: [
          {String.t(), [String.t()], [String.t()] | nil}
        ]
  def unconfirmed_suites(%__MODULE__{paths: paths}, suites) do
    for {dir, test_dirs} <- Enum.sort(paths),
        not same_dirs?(test_dirs, Map.get(suites, dir)),
        do: {dir, test_dirs, Map.get(suites, dir)}
  end

  defp same_dirs?([], nil), do: true
  defp same_dirs?(_test_dirs, nil), do: false
  defp same_dirs?(test_dirs, suite_dirs), do: MapSet.new(test_dirs) == MapSet.new(suite_dirs)

  # The apps (by directory, sorted) whose test directories hold `file`.
  defp owners(%__MODULE__{paths: paths}, file) do
    if Path.type(file) == :relative do
      for {dir, test_dirs} <- Enum.sort(paths),
          Enum.any?(test_dirs, &Mutare.RelativePath.within?(file, &1)),
          do: dir
    else
      []
    end
  end
end
