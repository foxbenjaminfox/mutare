defmodule Mutare.Project.MixEval do
  @moduledoc """
  Read what only Mix knows about the target: each app's test paths and `test` alias and,
  in an umbrella, the **declared** inter-app dependency graph.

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
  loads), then loads the root's project file (`Mutare.Project`'s `project_file`, which
  `MIX_EXS` may name) as Mix's CLI would for `mix test`, and each umbrella child's
  `mix.exs` with `Mix.Project.in_project/4`. Neither loads config, compiles, or checks deps.

  ## Target

  Mix's CLI lets the root's `def cli` choose a target per task (`:default_target`, or
  `:preferred_targets`; the deprecated `:preferred_cli_target` in `project/0` does the
  same), unless `MIX_TARGET` is set. It does so through a hook private to Mix, before it
  evaluates `project/0`. The snippet loads the project outside that CLI, so it reads the
  project under the target `MIX_TARGET` names, or the host's. When the project's own
  choice for `mix test` or `mix compile` is another one, the read raises
  `Mutare.Project.TestPathsError` and names the remedy: `MIX_TARGET=<target> mix mutare`.
  With the variable set, Mix gives that target to every task, so discovery, the one
  compile and each `mix test` agree. NOTES "A project that chooses its Mix target is
  asked to name it".

  An app's test paths are its `test_paths:`, or Mix's own default when it sets none
  (`["test"]` when that directory exists, otherwise none). Each is reported relative
  to the project root, folded lexically. Each project's `test` alias comes back beside
  them, as its task strings or as `:opaque` (`Mutare.Project.TestAlias`). A path whose `..` follows a symlink folds to a
  different directory from the one the OS reaches: Mix lists the test files in the one it
  reaches, then loads each, and the helper, from the folded spelling
  (`Code.require_file/1` expands it lexically). The coverage would then key tests to files
  that are not the ones Mix listed, so the eval raises for such a path instead.

  ## Dependency graph

  When an umbrella has broad mutant runs, `read_graph/3` evaluates its declared graph
  in the compiled sandbox. The eval starts in scratch with the same watchers and project
  loader as discovery, then loads the sandbox configuration and compiled code. It merges
  `Mix.Project.deps_tree/0` with the sibling applications each child's `application/0` names, so a
  `runtime: false` sibling and one named only through `:extra_applications` or explicit
  `:applications` all count as dependencies, while an `only:` that excludes the test env
  does not. Why the graph is read this way rather than off the build: NOTES "Umbrella
  narrowing must follow the declared graph". Both evals run under `MIX_ENV=test` and
  receive the fixed test partition when configured.

  ## Output contract

  Each eval prints one `mutare-mix-facts <base64>` line: the external term format of
  `{{:single, paths, alias}, targets}` or
  `{{:umbrella, alias, [{dir, paths, alias}]}, targets}` for test paths (`alias` is a
  project's `test` alias, `t:Mutare.Project.TestAlias.reported/0`; `targets` is `nil`, or `{test, compile}` naming the targets the project chooses for the
  two tasks when either differs from the one the eval ran under), or
  `{:ok, [{app, [dep]}]}` for the graph, with every app name and path a string.
  `binary_to_term/2` decodes it with `:safe`, and app names are matched as strings
  against the *known* app list (never `String.to_atom/1` on subprocess output).

  Test path discovery raises `Mutare.Project.TestPathsError` if Mix fails or omits
  the result. Failed or incomplete graph reads log a warning and return `:error`,
  so broad runs cover the whole umbrella.

  `read_alias/2` runs the discovery eval for the alias alone, for a project whose test
  paths `.mutare.exs` names: handed `alias` after the root, the snippet reads no test
  path, and a read that fails leaves the alias unread instead of raising.
  """

  alias Mutare.{Project, Selector}
  alias Mutare.Project.{TestAlias, TestLayout}
  alias Mutare.Sandbox.Command.{Exit, Invocation}

  require Logger

  @sentinel "mutare-mix-facts "

  @load_project """
  #{Macro.to_string(Invocation.owner_watch_ast())}
  #{Macro.to_string(Invocation.compile_watcher_ast())}
  [root | asked] = System.argv()
  project_file = System.get_env("MIX_EXS") || "mix.exs"
  System.argv(["test"])

  # The root is loaded as Mix's CLI loads the project it starts in, from the file `MIX_EXS`
  # names there: `Mix.Project.in_project/4` reads only `mix.exs`.
  File.cd!(root)

  if not File.regular?(project_file),
    do: Mix.raise("no " <> project_file <> " in " <> root)

  no_warn_undefined = Code.get_compiler_option(:no_warn_undefined)
  Code.put_compiler_option(:no_warn_undefined, :all)
  Code.compile_file(project_file)
  Code.put_compiler_option(:no_warn_undefined, no_warn_undefined)

  module = Mix.Project.get()

  if module == nil,
    do: Mix.raise("no Mix project in " <> Path.join(root, project_file))
  """

  @paths_snippet """
  #{@load_project}
  # The targets Mix's CLI would give `mix test` and `mix compile`, when `MIX_TARGET` does
  # not choose for every task and either is another target than this eval ran under.
  targets =
    unless System.get_env("MIX_TARGET") do
      cli? = function_exported?(module, :cli, 0)
      cli = if cli?, do: module.cli(), else: []

      preferred =
        cli[:preferred_targets] ||
          if(cli?, do: [], else: Mix.Project.config()[:preferred_cli_target] || [])

      default = cli[:default_target] || :host
      chosen = {preferred[:test] || default, preferred[:compile] || default}

      if chosen != {Mix.target(), Mix.target()} do
        {test, compile} = chosen
        {Atom.to_string(test), Atom.to_string(compile)}
      end
    end

  top = File.cwd!()

  # The directory the OS reaches at `path`, or nil where there is none.
  physical = fn path ->
    try do
      File.cd!(path, &File.cwd!/0)
    rescue
      File.Error -> nil
    end
  end

  # Asked for the alias alone (`read_alias/2`), the eval reads no test path: `.mutare.exs`
  # names them, and a path the project file gets wrong must not fail this read too.
  test_paths = fn ->
    paths =
      if asked == ["alias"],
        do: [],
        else:
          Mix.Project.config()[:test_paths] ||
            if(File.dir?("test"), do: ["test"], else: [])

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

  # The running project's `test` alias as data: its task strings, or `:opaque` where an
  # entry is anything else (a function).
  test_alias = fn ->
    case Mix.Project.config()[:aliases][:test] do
      nil ->
        nil

      entries ->
        entries = List.wrap(entries)
        if Enum.all?(entries, &is_binary/1), do: entries, else: :opaque
    end
  end

  facts =
    if Mix.Project.umbrella?() do
      apps =
        for {app, path} <- Mix.Project.apps_paths() do
          Mix.Project.in_project(app, path, fn _ ->
            dir = Path.relative_to(File.cwd!(), top)
            {dir, test_paths.(), test_alias.()}
          end)
        end

      {:umbrella, test_alias.(), apps}
    else
      {:single, test_paths.(), test_alias.()}
    end

  # On a line of its own, whatever the target's mix.exs left unterminated.
  IO.puts("\n#{@sentinel}" <> Base.encode64(:erlang.term_to_binary({facts, targets})))
  """

  @graph_snippet """
  #{@load_project}
  Mix.Task.run("loadconfig")
  Mix.Task.run("app.config", ~w(
    --no-app-loading --no-compile --no-deps-check --no-archives-check --no-elixir-version-check
  ))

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

  @doc """
  Read `project`'s test paths with one `mix eval` against `project.copy_root`.

  Raises `Mutare.Project.TestPathsError` when the eval fails or reports nothing, or when
  an app's test path leaves the project.
  """
  @spec read(Project.t(), Invocation.run_opts()) :: TestLayout.t()
  def read(%Project{copy_root: root, project_file: project_file} = project, opts \\ []) do
    root = Path.expand(root)

    {output, status} =
      eval(root, project_file, @paths_snippet, [], Keyword.put(opts, :project_root, root))

    if Exit.success?(status), do: decode(output, project), else: fail!(project, status, output)
  end

  @doc """
  Read `project`'s `test` alias alone, with the eval `read/2` runs, for a layout whose
  test paths `.mutare.exs` names (`Mutare.Project.TestLayout.settle_alias/4`).

  The override is also the way to run a project whose `mix.exs` Mutare cannot evaluate,
  so a read that fails is no error here: the alias is then `{:opaque, :unread}`, as it is
  when the project chooses a Mix target the eval did not run under, or when Mix and the
  files disagree on whether this is an umbrella.
  """
  @spec read_alias(Project.t(), Invocation.run_opts()) :: TestAlias.read()
  def read_alias(%Project{copy_root: root, project_file: project_file} = project, opts \\ []) do
    root = Path.expand(root)

    {output, status} =
      eval(root, project_file, @paths_snippet, ["alias"], Keyword.put(opts, :project_root, root))

    with true <- Exit.success?(status),
         {payload, nil} <- facts(output),
         {:ok, test_alias} <- test_alias(payload, project) do
      test_alias
    else
      _unread -> {:opaque, :unread}
    end
  end

  # `MIX_EXS` reaches the eval as it reaches every sandbox `mix`, so the target's `mix.exs`
  # reads it as `mix test` will show it. Mix's CLI reads it too, where the eval starts: the
  # project file is relative (`Mutare.Project`'s `project_file`) and the scratch directory
  # is empty, so the CLI finds no file there and loads no project.
  defp eval(root, project_file, snippet, asked, opts) do
    with_scratch_dir(root, fn scratch ->
      Invocation.mix(
        scratch,
        ["eval", "--no-mix-exs", snippet, root | asked],
        Selector.baseline(),
        Keyword.put(opts, :project_file, project_file)
      )
    end)
  end

  # Mix must start where it finds neither a `mix.exs` nor a `config/`, so the snippet's
  # load is the only project, and inside the project, so a version manager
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
  def read_graph(
        %Project{umbrella?: true, apps: apps, copy_root: root, project_file: project_file},
        sandbox,
        opts
      ) do
    {output, status} =
      eval(
        Path.expand(sandbox),
        project_file,
        @graph_snippet,
        [],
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
      {payload, nil} ->
        layout(payload, project)

      {_payload, {test, compile}} when is_binary(test) and is_binary(compile) ->
        chosen_target!(project.copy_root, test, compile)

      _missing ->
        fail!(project, 0, output)
    end
  end

  @spec chosen_target!(Path.t(), String.t(), String.t()) :: no_return()
  defp chosen_target!(root, test, compile) do
    chooses =
      if test == compile,
        do: "gives `mix test` and `mix compile` the Mix target #{test}",
        else: "gives `mix test` the Mix target #{test} and `mix compile` the target #{compile}"

    raise Mutare.Project.TestPathsError,
          "the project at #{inspect(root)} #{chooses} (`def cli`, or `preferred_cli_target:`). " <>
            "Mutare compiles once for every `mix test` and reads the project outside Mix's " <>
            "CLI, so it cannot follow a target chosen per task. Name the target for all of " <>
            "them: MIX_TARGET=#{test} mix mutare"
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
  defp layout(payload, %Project{umbrella?: umbrella?, copy_root: root} = project) do
    case {test_alias(payload, project), payload} do
      {{:ok, test_alias}, {:single, paths, _alias}} ->
        %TestLayout{paths: %{"." => in_project!(".", paths)}, test_alias: test_alias}

      {{:ok, test_alias}, {:umbrella, _alias, apps}} ->
        %TestLayout{
          paths: Map.new(apps, fn {dir, paths, _alias} -> {dir, in_project!(dir, paths)} end),
          test_alias: test_alias
        }

      {:error, _payload} ->
        raise Mutare.Project.TestPathsError,
              "Mix and the files disagree on whether #{inspect(root)} is an umbrella " <>
                "(the files say #{umbrella?})"
    end
  end

  # The project's `test` alias as the eval reported it, or `:error` where Mix reported
  # another kind of project than the files show.
  defp test_alias({:single, _paths, test_alias}, %Project{umbrella?: false}),
    do: {:ok, TestAlias.from_project(reported(test_alias))}

  defp test_alias({:umbrella, test_alias, apps}, %Project{umbrella?: true}) do
    {:ok,
     TestAlias.from_project(
       reported(test_alias),
       for({dir, _paths, test_alias} <- apps, do: {dir, reported(test_alias)})
     )}
  end

  defp test_alias(_payload, _project), do: :error

  # An alias as the eval reported it. The atom is spelled here so that it exists when the
  # line is decoded `:safe`.
  defp reported(:opaque), do: :opaque
  defp reported(nil), do: nil
  defp reported(entries) when is_list(entries), do: entries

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
            TestLayout.override_example(umbrella?) <>
            ". The `test` alias is read from mix.exs too, so state it beside them: " <>
            ~s|test_alias: ["test"] for a project with none, or its task strings.|
  end
end
