defmodule Mutare.Project.MixEval do
  @moduledoc """
  Read what only Mix knows about the target: each app's test paths and, in an umbrella,
  the **declared** inter-app dependency graph.

  ## Test path discovery

  `Mutare.Project.TestLayout.read/3` asks for the test paths before the sandbox exists,
  so the sandbox knows which `test_helper.exs` files to wrap. Mix starts in a fresh
  directory under the project's `_build` so directory-based version managers can find the
  project's Elixir pin. If that directory can't be created, it uses a system temp directory,
  where such version managers use the version selected there. The scratch directory is
  removed after the eval.

  The scratch directory has neither a `mix.exs` nor a `config/`. The snippet starts
  the owner-death watcher and the compile's wall-clock watcher (armed by the
  `:compile_cap` run option; the sandbox hosts both in its config, which this eval never
  loads), then enters the target with `Mix.Project.in_project/4`, which evaluates its
  `mix.exs` files without loading config, compiling, or checking deps.

  An app's test paths are its `test_paths:`, or Mix's own default when it sets none
  (`["test"]` when that directory exists, otherwise none). Each is reported relative
  to the project root, folded lexically. A path whose `..` follows a symlink folds to a
  different directory from the one the OS reaches: Mix lists the test files in the one it
  reaches, then loads each, and the helper, from the folded spelling
  (`Code.require_file/1` expands it lexically). The coverage would then key tests to files
  that are not the ones Mix listed, so the eval raises for such a path instead.

  ## Dependency graph

  When an umbrella has broad mutant runs, `read_graph/3` evaluates its declared graph
  in the compiled sandbox, where Mix loads the suite's configuration. It merges
  `Mix.Project.deps_tree/0` with the sibling applications each child's `application/0` names, so a
  `runtime: false` sibling and one named only through `:extra_applications` or explicit
  `:applications` all count as dependencies, while an `only:` that excludes the test env
  does not. Why the graph is read this way rather than off the build: NOTES "Umbrella
  narrowing must follow the declared graph". Both evals run under `MIX_ENV=test` and
  receive the fixed test partition when configured.

  ## Output contract

  Each eval prints one `mutare-mix-facts <base64>` line: the external term format of
  `{:single, paths}` or `{:umbrella, [{dir, paths}]}` for test paths, or
  `{:ok, [{app, [dep]}]}` for the graph, with every app name and path a string.
  `binary_to_term/2` decodes it with `:safe`, and app names are matched as strings
  against the *known* app list (never `String.to_atom/1` on subprocess output).

  Test path discovery raises `Mutare.Project.TestPathsError` if Mix fails or omits
  the result. Failed or incomplete graph reads log a warning and return `:error`,
  so broad runs cover the whole umbrella.
  """

  alias Mutare.{Project, Selector}
  alias Mutare.Project.TestLayout
  alias Mutare.Sandbox.Command.{Exit, Invocation}

  require Logger

  @sentinel "mutare-mix-facts "

  @paths_snippet """
  #{Macro.to_string(Invocation.owner_watch_ast())}
  #{Macro.to_string(Invocation.compile_watcher_ast())}
  [root] = System.argv()
  System.argv(["test"])

  # Mix maps child cache keys to filesystem paths, which cannot contain NUL.
  Mix.Project.in_project(:"mutare\\0root", root, fn module ->
    if module == nil, do: Mix.raise("no mix.exs in " <> root)
    top = File.cwd!()

    # The directory the OS reaches at `path`, or nil where there is none.
    physical = fn path ->
      try do
        File.cd!(path, &File.cwd!/0)
      rescue
        File.Error -> nil
      end
    end

    test_paths = fn ->
      paths =
        Mix.Project.config()[:test_paths] ||
          if File.dir?("test"), do: ["test"], else: []

      Enum.map(paths, fn path ->
        folded = Path.expand(path)
        reached = physical.(path)

        if reached != nil and reached != physical.(folded) do
          Mix.raise(
            "the test path " <> inspect(path) <> " climbs out of a symlink with `..`: " <>
              "Mix lists its tests in " <> reached <> " but loads them from " <> folded <>
              ", so Mutare cannot tell which tests ran. Spell the path without a `..` " <>
              "after a symlink."
          )
        end

        Path.relative_to(folded, top)
      end)
    end

    facts =
      if Mix.Project.umbrella?() do
        apps =
          for {app, path} <- Mix.Project.apps_paths() do
            Mix.Project.in_project(app, path, fn _ ->
              {Path.relative_to(File.cwd!(), top), test_paths.()}
            end)
          end

        {:umbrella, apps}
      else
        {:single, test_paths.()}
      end

    # On a line of its own, whatever the target's mix.exs left unterminated.
    IO.puts("\n#{@sentinel}" <> Base.encode64(:erlang.term_to_binary(facts)))
  end)
  """

  @graph_snippet """
  #{Macro.to_string(Invocation.owner_watch_ast())}
  paths = Mix.Project.apps_paths()

  name = fn
    {app, _} -> Atom.to_string(app)
    app -> Atom.to_string(app)
  end

  edges =
    for {app, deps} <- Mix.Project.deps_tree() do
      application_deps =
        case Map.fetch(paths, app) do
          {:ok, path} ->
            Mix.Project.in_project(app, path, fn project ->
              application =
                if function_exported?(project, :application, 0),
                  do: project.application(),
                  else: []

              Keyword.get(application, :applications, []) ++
                Keyword.get(application, :extra_applications, [])
            end)

          :error ->
            []
        end

      {Atom.to_string(app), Enum.uniq(Enum.map(deps ++ application_deps, name))}
    end

  IO.puts("\n#{@sentinel}" <> Base.encode64(:erlang.term_to_binary({:ok, edges})))
  """

  @graph_args [
    "eval",
    "--no-compile",
    "--no-deps-check",
    "--no-archives-check",
    "--no-elixir-version-check",
    @graph_snippet
  ]

  @doc """
  Read `project`'s test paths with one `mix eval` against `project.copy_root`.

  Raises `Mutare.Project.TestPathsError` when the eval fails or reports nothing, or when
  an app's test path leaves the project.
  """
  @spec read(Project.t(), Invocation.run_opts()) :: TestLayout.t()
  def read(%Project{copy_root: root} = project, opts \\ []) do
    root = Path.expand(root)

    with_scratch_dir(root, fn scratch ->
      {output, status} =
        Invocation.mix(
          scratch,
          ["eval", "--no-mix-exs", @paths_snippet, root],
          Selector.baseline(),
          Keyword.put(opts, :project_root, root)
        )

      if Exit.success?(status), do: decode(output, project), else: fail!(project, status, output)
    end)
  end

  # Mix must start where it finds neither a `mix.exs` nor a `config/`, so the snippet's
  # `in_project` is the only project loaded, and inside the project, so a version manager
  # picks the project's Elixir. A read-only checkout can still be evaluated from system temp.
  defp with_scratch_dir(root, fun) do
    build = Path.join(root, "_build")
    created_build? = File.mkdir(build) == :ok
    name = "mutare_mix_eval_#{System.pid()}_#{System.unique_integer([:positive])}"
    scratch = Path.join(build, name)

    try do
      case File.mkdir(scratch) do
        :ok ->
          in_scratch(scratch, fun)

        {:error, _} ->
          fallback = Path.join(System.tmp_dir!(), name)
          File.mkdir!(fallback)
          in_scratch(fallback, fun)
      end
    after
      if created_build?, do: File.rmdir(build)
    end
  end

  defp in_scratch(scratch, fun) do
    try do
      fun.(scratch)
    after
      File.rm_rf!(scratch)
    end
  end

  @doc """
  Read the declared sibling graph from a compiled umbrella sandbox, or return
  `:error` if Mix fails or omits an app.
  """
  @spec read_graph(Project.t(), Path.t(), Invocation.run_opts()) :: {:ok, forward()} | :error
  def read_graph(%Project{umbrella?: true, apps: apps, copy_root: root}, sandbox, opts) do
    {output, status} =
      Invocation.mix(
        sandbox,
        @graph_args,
        Selector.baseline(),
        Keyword.put(opts, :project_root, root)
      )

    if Exit.success?(status) do
      graph(facts(output), Enum.map(apps, & &1.app))
    else
      degrade("mix eval exited with status #{status}:\n" <> String.trim_trailing(output))
    end
  end

  @typedoc "The declared forward graph over umbrella apps: `%{app => [apps it depends on]}`."
  @type forward :: %{atom() => [atom()]}

  @doc """
  Decode the eval's `output` (see the module doc's output contract) into the layout of
  `project`'s apps.
  """
  @spec decode(String.t(), Project.t()) :: TestLayout.t()
  def decode(output, %Project{} = project) do
    case facts(output) do
      nil -> fail!(project, 0, output)
      payload -> layout(payload, project)
    end
  end

  defp facts(output) do
    output
    |> String.split(["\r\n", "\n"])
    |> Enum.find_value(fn line ->
      with @sentinel <> encoded <- line, {:ok, binary} <- Base.decode64(encoded) do
        :erlang.binary_to_term(binary, [:safe])
      else
        _ -> nil
      end
    end)
  end

  # `Mutare.Project` tells an umbrella from the files; Mix disagreeing means one of them
  # misread the project, and neither answer can be trusted.
  defp layout(payload, %Project{umbrella?: umbrella?, copy_root: root}) do
    case {payload, umbrella?} do
      {{:single, paths}, false} ->
        %TestLayout{paths: %{"." => in_project!(".", paths)}}

      {{:umbrella, apps}, true} ->
        %TestLayout{paths: Map.new(apps, fn {dir, paths} -> {dir, in_project!(dir, paths)} end)}

      _ ->
        raise Mutare.Project.TestPathsError,
              "Mix and the files disagree on whether #{inspect(root)} is an umbrella " <>
                "(the files say #{umbrella?})"
    end
  end

  # Each path as Mix reported it, relative to the project root: refused when it leaves the
  # project, so the sandbox never reads or writes a helper outside it.
  defp in_project!(dir, paths) do
    paths
    |> Enum.map(fn path ->
      Mutare.RelativePath.fold(path) ||
        raise Mutare.Project.TestPathsError,
              "the test path #{inspect(path)} that Mix reports for #{inspect(dir)} " <>
                "leaves the project"
    end)
    |> Enum.uniq()
  end

  @doc false
  # The forward graph over `names`, the known umbrella apps, from the eval's edges: deps that
  # aren't umbrella apps (Hex packages) are dropped, and an app missing from the edges makes
  # the whole graph `:error`.
  @spec graph({:ok, [{String.t(), [String.t()]}]} | nil, [atom()]) :: {:ok, forward()} | :error
  def graph({:ok, edges}, names) do
    by_name = Map.new(names, &{Atom.to_string(&1), &1})

    forward =
      for {app, deps} <- edges, {:ok, name} <- [Map.fetch(by_name, app)], into: %{} do
        {name, deps |> Enum.map(&Map.get(by_name, &1)) |> Enum.reject(&is_nil/1)}
      end

    if Enum.all?(names, &Map.has_key?(forward, &1)),
      do: {:ok, forward},
      else: degrade("an umbrella app is missing from the dependency tree")
  end

  def graph(nil, _names), do: degrade("missing dependency tree in the mix eval output")

  defp degrade(why) do
    Logger.warning(
      "Mutare: could not read the umbrella dependency graph (#{why}); " <>
        "broad mutant runs will run every app."
    )

    :error
  end

  # The eval evaluates each `mix.exs` outside `mix test`: no config is loaded, and no task
  # runs. A project file that only evaluates there cannot be read, so the message names
  # the way to run without the read.
  @spec fail!(Project.t(), non_neg_integer(), String.t()) :: no_return()
  defp fail!(%Project{copy_root: root, umbrella?: umbrella?}, status, output) do
    why =
      if Exit.timed_out?(status),
        do: "mix eval overran the --compile-timeout cap evaluating its mix.exs files",
        else: "mix eval exited with status #{status}"

    apps =
      if umbrella?,
        do: ", per app (named by its directory under apps/) and relative to that directory",
        else: ""

    raise Mutare.Project.TestPathsError,
          "could not read the test paths of #{inspect(root)} from Mix (#{why}):\n" <>
            String.trim_trailing(output) <>
            "\n\nMutare evaluates mix.exs on its own to read them, with no application " <>
            "config loaded. If a mix.exs here needs more than that, name the test " <>
            "directories in .mutare.exs instead#{apps}, and Mutare will not ask Mix: " <>
            TestLayout.override_example(umbrella?)
  end
end
