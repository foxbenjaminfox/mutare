defmodule Mutare.Project do
  @moduledoc """
  Resolve the *shape* of the target into a copy-root and a mutate-scope.

  Mutare copies one tree into the sandbox and mutates a set of source files in it.
  For a plain Mix project those are the same directory. For an **umbrella** they
  differ: the whole umbrella is copied (so `in_umbrella` sibling deps and the
  shared `deps/`/`config/` keep resolving), while only a chosen subset of `apps/*`
  gets metamutants.

  `resolve/2` turns the user-supplied target path plus the `--app`/`--workspace`
  flags into:

    * `copy_root` — the directory materialised into the sandbox (the umbrella
      root, or the project root for a single app). This is the `root` the rest of
      the pipeline (`Mutare.Schema`, `Mutare.Sandbox`, `Mutare.Runner`) treats as
      authoritative for every path operation; the struct duplicates it only so it is
      available to the entry points.
    * `mutate_scope` — the apps whose sources are mutated, as `%{app, dir}` entries
      with `dir` relative to `copy_root` (`"apps/foo"`, or `"."` for a single app).
    * `apps` — every app whose suite runs (all umbrella apps), which the per-app
      bootstrap injection and the dependency-graph scoping need.
    * `project_file` — the root's Mix project file, relative to `copy_root`:
      `nil` when Mix should use its default `mix.exs`. Mix reads `MIX_EXS` for the project
      it starts in and nowhere else, so umbrella children are always `mix.exs`.

  Detection is **static** — Mutare runs outside the target's Mix, so the layout is
  read from the filesystem (an `apps/` dir plus an `apps_path:` in the root's
  project file) rather than from `Mix.Project`. Mix later supplies the test paths
  (`Mutare.Project.TestLayout`) and the declared dependency graph used for umbrella narrowing.
  """

  alias Mutare.Project.TestLayout
  alias Mutare.Sandbox.Paths

  @type app :: %{app: atom() | nil, dir: String.t()}
  @type t :: %__MODULE__{
          copy_root: Path.t(),
          umbrella?: boolean(),
          mutate_scope: [app()],
          apps: [app()],
          project_file: String.t() | nil
        }

  defstruct copy_root: ".", umbrella?: false, mutate_scope: [], apps: [], project_file: nil

  @doc """
  Resolve `target` (+ scope flags) into a `t:t/0`.

  `opts`:
    * `:apps` — app-name strings to mutate (from `--app`); `nil`/`[]` means "all".
    * `:workspace` — `true` mutates every app (from `--workspace`).
    * `:project_file` — the `MIX_EXS` the sandbox's `mix` runs should read; `nil` or
      `""` means `mix.exs`. Left out, it is read from this VM's `MIX_EXS`, as Mix reads
      it, so `mix mutare` and a programmatic `Mutare.run/2` resolve the same file. A
      relative path is read from the target, where every sandbox `mix` starts; an
      absolute one must lie inside it. Every sandbox `mix` is then given it explicitly
      (`Mutare.Sandbox.Command.Invocation`), so the run never depends on what it
      inherits.

  A single (non-umbrella) project resolves to `copy_root: target` with a lone
  `%{app: nil, dir: "."}` scope, so the existing single-app pipeline is unchanged.

  Raises `ArgumentError` for a project file outside the target, or one named for an
  umbrella child, which its umbrella's Mix always reads as `mix.exs`.
  """
  @spec resolve(Path.t(), keyword()) :: t()
  def resolve(target, opts \\ []) do
    expanded = Path.expand(target)

    file =
      opts
      |> Keyword.get_lazy(:project_file, fn -> System.get_env("MIX_EXS") end)
      |> root_project_file(expanded)

    filename = file || "mix.exs"

    project =
      cond do
        umbrella_root?(expanded, filename) -> from_umbrella_root(target, expanded, opts)
        umbrella_app?(expanded) -> from_app(expanded, filename)
        true -> single_app(target)
      end

    %{project | project_file: file}
  end

  defp root_project_file(file, _root) when file in [nil, ""], do: nil

  # `Path.relative_to/2` leaves a path outside `root` as it was, and `fold/1` refuses an
  # absolute path as it refuses a `../`.
  defp root_project_file(file, root) do
    Mutare.RelativePath.fold(Path.relative_to(file, root)) ||
      physical_project_file(file, root) ||
      raise ArgumentError,
            "MIX_EXS names #{inspect(file)}, which is not inside the project at " <>
              "#{inspect(root)}; the sandbox copies only the project"
  end

  # The shell's $PWD may name a symlink where the VM sees the physical cwd.
  # Resolve both directories, keeping the name of the file the sandbox copies.
  defp physical_project_file(file, root) do
    if Path.type(file) == :absolute do
      file
      |> Path.dirname()
      |> Paths.resolve()
      |> Path.join(Path.basename(file))
      |> Path.relative_to(Paths.resolve(root))
      |> Mutare.RelativePath.fold()
    end
  end

  @doc """
  Is `dir` (an absolute path) the root of an umbrella project, whose Mix project file is
  `project_file` (relative to `dir`)?
  """
  @spec umbrella_root?(Path.t(), String.t()) :: boolean()
  def umbrella_root?(dir, project_file \\ "mix.exs") do
    File.dir?(Path.join(dir, "apps")) and declares_apps_path?(Path.join(dir, project_file))
  end

  @doc """
  Per mutate-scope app, the root-relative test dirs (`layout`'s paths) a broad (whole-suite) run
  may be narrowed to: the app itself plus every app that (transitively) depends on
  it. This assumes siblings declare the dependencies they use. Mix also puts
  undeclared siblings on the code path, so `Mutare.TestSelection.narrow_to_app/3`
  rejects a scope that would omit a file known to cover the mutant.

  The graph is the **declared** inter-app graph, `%{app => [apps it depends on]}`,
  as `Mutare.Project.MixEval` reads it from Mix (nodes and deps outside the
  umbrella are ignored). Declared, not runtime: a `runtime: false` sibling dep is
  absent from the compiled `.app`'s `applications` yet fully callable from the
  dependent's tests. Only dirs that actually exist under `sandbox` are returned.
  Returns `%{}` for a single app, an unavailable or incomplete graph, or an umbrella
  with a test path that cannot be passed to Mix as an argument for the app that owns
  it. In each case broad runs cover the whole suite.

  An app whose set holds one in `unnarrowable` gets no entry, so its broad runs cover the
  whole suite too. Those are the app directories whose suites, as the probe saw them, a
  narrowed run, handing each directory relative to its app, could not reproduce
  (`t:Mutare.Coverage.unnarrowable/0` lists why). Such an app
  costs only the sets it is in: from the root, Mix runs nothing in an app it is handed no
  path of, so a set without the app never asks it to reproduce its suite.
  """
  @spec app_test_scopes(
          t(),
          TestLayout.t(),
          MapSet.t(String.t()),
          {:ok, Mutare.Project.MixEval.forward()} | :error,
          Path.t()
        ) ::
          %{atom() => [String.t()]}
  def app_test_scopes(project, layout, unnarrowable, graph, sandbox)

  def app_test_scopes(
        %__MODULE__{umbrella?: true, apps: apps, mutate_scope: scope},
        %TestLayout{paths: test_paths},
        unnarrowable,
        {:ok, forward},
        sandbox
      ) do
    names = MapSet.new(apps, & &1.app)
    dir_of = Map.new(apps, fn %{app: app, dir: dir} -> {app, dir} end)

    if Enum.all?(names, &Map.has_key?(forward, &1)) and
         Enum.all?(apps, &addressable_test_paths?(&1.dir, test_paths)) do
      reverse = invert(forward, names)

      for %{app: app} <- scope,
          app_dirs = Enum.map(closure(reverse, app), &dir_of[&1]),
          MapSet.disjoint?(MapSet.new(app_dirs), unnarrowable),
          paths = Enum.flat_map(app_dirs, &Map.fetch!(test_paths, &1)),
          dirs = Enum.filter(paths, &File.dir?(Path.join(sandbox, &1))),
          dirs != [],
          into: %{} do
        {app, dirs |> Enum.uniq() |> Enum.sort()}
      end
    else
      %{}
    end
  end

  def app_test_scopes(_project, _layout, _unnarrowable, _graph, _sandbox), do: %{}

  @doc """
  Whether `mix test <file>` at the root runs `file`, a root-relative test file, as the
  probe ran it. `loaded_files` maps each test file the probe saw Mix load to the directory
  of the app whose suite loaded it (`t:Mutare.Runner.CoverageProbe.tests_ran/0`).

  Mix reads a positive line number after a `:` as a filter, even after `--`, so a path
  it would read that way is unroutable (`spec:2:cases/a_test.exs` runs `spec`, line 2).
  An umbrella app can run under ExUnit filters left by a helper that Mix would skip, which
  the probe flags in `unnarrowable`.

  In an umbrella, Mix hands a file under `apps/<app>/` to that app alone, and every other
  argument to each app verbatim, read from the app's own directory, where a root-relative
  path names nothing. An app that finds nothing it was given prints a note and passes, so
  a selection naming such a file would run no test and report a survivor. The probe must
  also have seen that app's suite load the file, which is the app Mix requires it under.
  The probe's record decides rather than the test layout, which reads an app's
  `test_paths:` without the config Mix gives it. A covering file the record lacks is a
  case script Mix did not select itself — one a test helper or another test file loaded —
  and naming it need not run it. `Mutare.Runner` widens the selections naming an
  unroutable file to the whole suite (`Mutare.Runner.CoverageProbe.route/2`).
  """
  @spec test_file_routable?(t(), %{Path.t() => Path.t()}, Path.t(), %{
          Path.t() => Mutare.Coverage.unnarrowable()
        }) :: boolean()
  def test_file_routable?(project, loaded_files, file, unnarrowable \\ %{})

  def test_file_routable?(%__MODULE__{umbrella?: false}, _loaded_files, file, _unnarrowable),
    do: literal_test_path?(file)

  def test_file_routable?(%__MODULE__{umbrella?: true}, loaded_files, file, unnarrowable) do
    case loaded_files do
      %{^file => dir} -> unnarrowable[dir] != :inherited_filters and routed_to?(file, dir)
      _unseen -> false
    end
  end

  # Mix routes `apps/<app>/...` to a child and strips the prefix (`Mix.Tasks.Test.run/1`).
  # Its String.trim_leading/2 strips *every* leading copy, so a path starting
  # apps/core/apps/core/ would run a different file or directory.
  defp addressable_test_paths?(dir, test_paths) do
    case Map.fetch(test_paths, dir) do
      {:ok, paths} -> Enum.all?(paths, &routed_to?(&1, dir))
      :error -> false
    end
  end

  defp routed_to?(path, dir) do
    prefix = dir <> "/"

    String.starts_with?(path, prefix) and
      String.trim_leading(path, prefix) == Path.relative_to(path, dir) and
      literal_test_path?(path)
  end

  # ExUnit.Filters.parse_paths/1 starts filtering at the first colon component
  # that parses as a positive integer. Calling it on the rejected paths would
  # also print warnings about any non-numeric components after that number.
  defp literal_test_path?(path) do
    [_filename | parts] = String.split(path, ":")
    not Enum.any?(parts, &match?({n, ""} when n > 0, Integer.parse(&1)))
  end

  # --- internals -----------------------------------------------------------

  defp single_app(target) do
    only = [%{app: nil, dir: "."}]
    %__MODULE__{copy_root: target, umbrella?: false, mutate_scope: only, apps: only}
  end

  defp from_umbrella_root(target, expanded, opts) do
    all = discover_apps(expanded)

    %__MODULE__{
      copy_root: target,
      umbrella?: true,
      mutate_scope: select_scope(all, opts),
      apps: all
    }
  end

  # The target is an app inside an umbrella: copy the *umbrella* root, mutate only
  # this app. The umbrella root is two levels up (`<umbrella>/apps/<app>`); use its
  # absolute path as copy-root so the pipeline resolves siblings regardless of cwd.
  defp from_app(expanded, "mix.exs") do
    umbrella_root = expanded |> Path.dirname() |> Path.dirname()
    all = discover_apps(umbrella_root)
    name = Path.basename(expanded)
    this = Enum.find(all, &(app_name(&1) == name)) || app_entry(name)

    %__MODULE__{
      copy_root: umbrella_root,
      umbrella?: true,
      mutate_scope: [this],
      apps: all
    }
  end

  defp from_app(expanded, file) do
    raise ArgumentError,
          "MIX_EXS names #{inspect(file)} for #{inspect(expanded)}, an umbrella app; " <>
            "Mutare runs it from its umbrella root, whose Mix reads every app's mix.exs"
  end

  # Every `apps/*` carrying a `mix.exs` is an app — deliberately including one that
  # shares the name `Mutare.Sandbox` generates for its coverage-support app. This reads
  # the *target* root, where that generated app never exists (it lives only in the
  # sandbox copy), and `Sandbox` steps its name aside from whatever is here; a real
  # `apps/mutare_support` is simply a real app, mutated and bootstrapped like the rest.
  defp discover_apps(umbrella_root) do
    apps_dir = Path.join(umbrella_root, "apps")

    case File.ls(apps_dir) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.filter(&app_dir?(Path.join(apps_dir, &1)))
        |> Enum.map(&app_entry/1)

      _ ->
        []
    end
  end

  defp select_scope(all, opts) do
    cond do
      opts[:workspace] ->
        all

      opts[:apps] in [nil, []] ->
        all

      true ->
        names = MapSet.new(all, &app_name/1)

        # Every requested app must exist: a partially-valid scope would silently
        # mutate a subset, so a CI typo would report an incomplete run as a clean one.
        case Enum.reject(opts[:apps], &MapSet.member?(names, to_string(&1))) do
          [] ->
            wanted = MapSet.new(opts[:apps], &to_string/1)
            Enum.filter(all, &MapSet.member?(wanted, app_name(&1)))

          unknown ->
            raise ArgumentError,
                  "no umbrella apps match #{inspect(unknown)}; available: " <>
                    inspect(Enum.map(all, &app_name/1))
        end
    end
  end

  @doc """
  Root-relative directories that hold a Mix project file Mutare may rewrite in the sandbox.

  The root, plus each umbrella child. `Mutare.Sandbox` *attempts* to wrap exactly these
  `mix.exs` files to force `infer_signatures: false`. Wrapping is not possible for an unreadable
  file, source that Sourceror cannot faithfully round-trip, or a `mix.exs` defining no module
  of its own. `Mutare.Sandbox.Seed` therefore realigns manifests
  against the successfully applied wrappers — reported back by
  `CompilerOptions.project_source/1` — not against this list. Realigning an app that
  compiles with inference on invents a cache-key mismatch and cold-compiles it for nothing.
  """
  @spec project_dirs(t() | nil) :: [String.t()]
  def project_dirs(%__MODULE__{umbrella?: true, apps: apps}), do: ["." | Enum.map(apps, & &1.dir)]
  def project_dirs(_project), do: ["."]

  @doc """
  The root-relative Mix project file for a `project_dirs/1` entry of `project`: its
  `project_file` for the root, `mix.exs` in an umbrella child. No project, as for
  `project_dirs/1`, is a single app's `mix.exs`.

  The one derivation both halves of the inference override share: `Mutare.Sandbox` builds the
  files it wraps from it, and `Mutare.Sandbox.Seed` rebuilds the same key to check whether a
  given app's wrapper was applied. Two spellings of this join would silently stop matching.
  """
  @spec project_file(t() | nil, String.t()) :: String.t()
  def project_file(%__MODULE__{project_file: file}, "."), do: file || "mix.exs"
  def project_file(nil, "."), do: "mix.exs"
  def project_file(_project, dir), do: Path.join(dir, "mix.exs")

  defp app_entry(name), do: %{app: String.to_atom(name), dir: Path.join("apps", name)}
  defp app_name(%{app: app}), do: to_string(app)
  defp app_dir?(path), do: File.regular?(Path.join(path, "mix.exs"))

  # Reverse the declared graph: `%{app => [apps that directly depend on it]}`, over
  # umbrella apps only (`forward` may carry nodes and edges outside `names`).
  defp invert(forward, names) do
    base = Map.new(names, &{&1, []})

    for {app, deps} <- forward,
        MapSet.member?(names, app),
        dep <- deps,
        MapSet.member?(names, dep),
        reduce: base do
      acc -> Map.update(acc, dep, [app], &[app | &1])
    end
  end

  # `app` plus every app transitively reachable through `reverse` (its dependents).
  defp closure(reverse, app) do
    grow(reverse, [app], MapSet.new())
  end

  defp grow(_reverse, [], seen), do: MapSet.to_list(seen)

  defp grow(reverse, [app | rest], seen) do
    if MapSet.member?(seen, app) do
      grow(reverse, rest, seen)
    else
      grow(reverse, Map.get(reverse, app, []) ++ rest, MapSet.put(seen, app))
    end
  end

  defp umbrella_app?(dir) do
    parent = Path.dirname(dir)

    Path.basename(parent) == "apps" and app_dir?(dir) and
      umbrella_root?(Path.dirname(parent))
  end

  # An umbrella's root `mix.exs` sets `apps_path:`. We *parse* the source and look
  # for the keyword key rather than evaluate it — Mutare runs outside the target's
  # Mix and must not execute target build code to classify a directory (and Mix has
  # no API that reads a project file without evaluating it). Parsing keeps the check
  # static while ignoring `apps_path:` in comments, strings, or docs.
  defp declares_apps_path?(mix_exs) do
    with {:ok, source} <- File.read(mix_exs),
         {:ok, ast} <- Code.string_to_quoted(source) do
      {_ast, found} =
        Macro.prewalk(ast, false, fn
          {:apps_path, _value} = node, _found -> {node, true}
          node, found -> {node, found}
        end)

      found
    else
      _ -> false
    end
  end
end

defmodule Mutare.Project.TestPathsError do
  @moduledoc """
  Raised when a project's test paths cannot be read or used
  (`Mutare.Project.TestLayout`): the `mix eval` that reads them (`Mutare.Project.MixEval`)
  failed or reported nothing, a path leaves the project, an umbrella was given a
  `:test_paths` list, or the sandbox cannot place a helper in one (`Mutare.Sandbox`).
  Without them no test helper can be wrapped, so the run stops. A failed eval's message
  carries Mix's output.
  """
  defexception [:message]
end
