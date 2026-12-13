defmodule Mutare.ProjectTest do
  use ExUnit.Case, async: true

  alias Mutare.Project
  alias Mutare.Project.TestLayout
  alias Mutare.Test.Umbrella

  defp demo_umbrella do
    Umbrella.build(:demo, %{
      core: %{files: %{"lib/core.ex" => "defmodule Core do\n  def add(a, b), do: a + b\nend\n"}},
      web: %{
        deps: [:core],
        files: %{
          "lib/web.ex" => "defmodule Web do\n  def total(a, b), do: Core.add(a, b) * 2\nend\n"
        }
      }
    })
  end

  defp app_names(entries), do: entries |> Enum.map(& &1.app) |> Enum.sort()

  describe "resolve/2 — single app" do
    test "a plain project is its own copy-root with a single `.` scope" do
      %{project: project} =
        Mutare.Test.Project.build(:solo, %{"lib/solo.ex" => "defmodule Solo do\nend\n"})

      resolved = Project.resolve(project)

      refute resolved.umbrella?
      assert resolved.copy_root == project
      assert resolved.mutate_scope == [%{app: nil, dir: "."}]
      assert resolved.apps == [%{app: nil, dir: "."}]
    end
  end

  describe "resolve/2 — umbrella root" do
    test "copies the umbrella and mutates every app by default" do
      %{umbrella: umbrella} = demo_umbrella()

      resolved = Project.resolve(umbrella)

      assert resolved.umbrella?
      assert resolved.copy_root == umbrella
      assert app_names(resolved.apps) == [:core, :web]
      assert app_names(resolved.mutate_scope) == [:core, :web]
      assert %{app: :core, dir: "apps/core"} in resolved.apps
    end

    test "--app narrows the mutate-scope but keeps every app in `apps`" do
      %{umbrella: umbrella} = demo_umbrella()

      resolved = Project.resolve(umbrella, apps: ["core"])

      assert app_names(resolved.mutate_scope) == [:core]
      assert app_names(resolved.apps) == [:core, :web]
    end

    test "--workspace mutates every app" do
      %{umbrella: umbrella} = demo_umbrella()

      resolved = Project.resolve(umbrella, workspace: true)
      assert app_names(resolved.mutate_scope) == [:core, :web]
    end

    test "a real app that merely starts like the generated support app is kept" do
      %{umbrella: umbrella} =
        Umbrella.build(:prefixed, %{
          core: %{files: %{"lib/core.ex" => "defmodule Core do\nend\n"}},
          mutare_support_api: %{
            files: %{"lib/api.ex" => "defmodule Api do\nend\n"}
          }
        })

      resolved = Project.resolve(umbrella)

      assert app_names(resolved.apps) == [:core, :mutare_support_api]
      assert app_names(resolved.mutate_scope) == [:core, :mutare_support_api]
    end

    test "a real app named exactly like the generated support app is kept too" do
      %{umbrella: umbrella} =
        Umbrella.build(:exact, %{
          core: %{files: %{"lib/core.ex" => "defmodule Core do\nend\n"}},
          mutare_support: %{files: %{"lib/support.ex" => "defmodule Support do\nend\n"}}
        })

      resolved = Project.resolve(umbrella)

      assert app_names(resolved.apps) == [:core, :mutare_support]
      assert app_names(resolved.mutate_scope) == [:core, :mutare_support]
    end

    test "an unknown --app raises" do
      %{umbrella: umbrella} = demo_umbrella()

      assert_raise ArgumentError, ~r/no umbrella apps match/, fn ->
        Project.resolve(umbrella, apps: ["nope"])
      end
    end

    test "a partially-valid --app raises rather than silently narrowing" do
      %{umbrella: umbrella} = demo_umbrella()

      assert_raise ArgumentError, ~r/no umbrella apps match \["nope"\]/, fn ->
        Project.resolve(umbrella, apps: ["core", "nope"])
      end
    end
  end

  describe "umbrella_root?/1 — static mix.exs detection" do
    defp root_with_mix_exs(mix_exs_source) do
      dir = Mutare.Test.Project.tmp_dir(:umbrella_root)
      ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
      File.mkdir_p!(Path.join(dir, "apps"))
      File.write!(Path.join(dir, "mix.exs"), mix_exs_source)
      dir
    end

    test "detects apps_path: in the project keyword list" do
      dir =
        root_with_mix_exs("""
        defmodule U.MixProject do
          use Mix.Project
          def project, do: [apps_path: "apps", version: "0.1.0"]
        end
        """)

      assert Project.umbrella_root?(dir)
    end

    test "ignores apps_path: mentioned only in comments or strings" do
      dir =
        root_with_mix_exs("""
        defmodule S.MixProject do
          use Mix.Project
          # not an umbrella; do not add apps_path: here
          @note "apps_path: is deliberately absent"
          def project, do: [app: :s, version: "0.1.0", note: @note]
        end
        """)

      refute Project.umbrella_root?(dir)
    end

    test "an unparsable or missing mix.exs is not an umbrella root" do
      refute Project.umbrella_root?(root_with_mix_exs("def project, do: ["))

      dir = Mutare.Test.Project.tmp_dir(:no_mix_exs)
      ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
      File.mkdir_p!(Path.join(dir, "apps"))
      refute Project.umbrella_root?(dir)
    end
  end

  describe "resolve/2 — the root's project file (MIX_EXS)" do
    test "defaults to mix.exs, and reads a relative MIX_EXS from the target" do
      %{project: project} = Mutare.Test.Project.build(:project_file, %{})

      assert Project.resolve(project).project_file == nil
      assert Project.resolve(project, project_file: "").project_file == nil
      assert Project.resolve(project, project_file: "mix.ci.exs").project_file == "mix.ci.exs"
      assert Project.resolve(project, project_file: "./ci/mix.exs").project_file == "ci/mix.exs"

      inside = Path.join(Path.expand(project), "mix.ci.exs")
      assert Project.resolve(project, project_file: inside).project_file == "mix.ci.exs"
    end

    test "absolute MIX_EXS and the target can use different names for a symlinked checkout" do
      %{base: base, project: project} =
        Mutare.Test.Project.build(:project_link, %{"ci/mix.ci.exs" => ""})

      link = Path.join(base, "checkout")
      File.ln_s!(project, link)

      for {target, checkout} <- [{project, link}, {link, project}] do
        file = Path.join(checkout, "ci/mix.ci.exs")
        assert Project.resolve(target, project_file: file).project_file == "ci/mix.ci.exs"
      end

      File.ln_s!(base, Path.join(project, "outside"))
      File.write!(Path.join(base, "mix.ci.exs"), "")

      assert_raise ArgumentError, ~r/is not inside the project/, fn ->
        Project.resolve(project, project_file: Path.join(link, "outside/mix.ci.exs"))
      end
    end

    test "a project file outside the target is refused" do
      %{project: project} = Mutare.Test.Project.build(:project_file_outside, %{})

      for file <- ["../mix.exs", "/elsewhere/mix.exs"] do
        assert_raise ArgumentError, ~r/is not inside the project/, fn ->
          Project.resolve(project, project_file: file)
        end
      end
    end

    test "an umbrella is detected through the project file MIX_EXS names" do
      %{umbrella: umbrella} = demo_umbrella()
      File.rename!(Path.join(umbrella, "mix.exs"), Path.join(umbrella, "mix.ci.exs"))

      refute Project.resolve(umbrella).umbrella?

      resolved = Project.resolve(umbrella, project_file: "mix.ci.exs")
      assert resolved.umbrella?
      assert resolved.project_file == "mix.ci.exs"
      assert Project.project_file(resolved, ".") == "mix.ci.exs"
      assert Project.project_file(resolved, "apps/core") == "apps/core/mix.exs"
    end

    test "an umbrella app target refuses another project file" do
      %{umbrella: umbrella} = demo_umbrella()

      assert_raise ArgumentError, ~r/an umbrella app/, fn ->
        Project.resolve(Path.join(umbrella, "apps/core"), project_file: "mix.ci.exs")
      end
    end
  end

  describe "resolve/2 — app target" do
    test "targeting apps/<app> copies the whole umbrella but scopes to that app" do
      %{umbrella: umbrella} = demo_umbrella()

      resolved = Project.resolve(Path.join(umbrella, "apps/core"))

      assert resolved.umbrella?
      assert resolved.copy_root == Path.expand(umbrella)
      assert app_names(resolved.mutate_scope) == [:core]
      assert app_names(resolved.apps) == [:core, :web]
    end
  end

  describe "app_test_scopes/5 — narrowing by the declared dependency graph" do
    # core <- web (web depends on core); solo is independent.
    @graph %{core: [], web: [:core], solo: []}

    defp scoped_sandbox(apps) do
      sandbox = Mutare.Test.Project.tmp_dir(:scopes)
      ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(sandbox) end)
      for app <- apps, do: File.mkdir_p!(Path.join([sandbox, "apps", to_string(app), "test"]))
      sandbox
    end

    @apps for a <- [:core, :web, :solo], do: %{app: a, dir: "apps/#{a}"}

    defp project(scope) do
      mutate = for a <- scope, do: %{app: a, dir: "apps/#{a}"}
      %Project{umbrella?: true, copy_root: "u", apps: @apps, mutate_scope: mutate}
    end

    # Each app's tests in its `test/`, but where `paths` says otherwise.
    defp layout(paths \\ %{}) do
      default = Map.new(@apps, &{&1.dir, [Path.join(&1.dir, "test")]})
      %TestLayout{test_alias: %Mutare.Project.TestAlias{}, paths: Map.merge(default, paths)}
    end

    test "scopes a mutant to its owning app plus its dependents" do
      sandbox = scoped_sandbox([:core, :web, :solo])

      scopes =
        Project.app_test_scopes(project([:core]), layout(), MapSet.new(), {:ok, @graph}, sandbox)

      # web depends on core, so it can kill a core mutant; solo cannot and is excluded.
      assert scopes == %{core: ["apps/core/test", "apps/web/test"]}
    end

    test "dependents are followed transitively" do
      sandbox = scoped_sandbox([:core, :web, :solo])
      # core <- web <- solo: solo reaches core's code through web.
      graph = %{core: [], web: [:core], solo: [:web]}

      assert Project.app_test_scopes(
               project([:core]),
               layout(),
               MapSet.new(),
               {:ok, graph},
               sandbox
             ) ==
               %{core: ["apps/core/test", "apps/solo/test", "apps/web/test"]}
    end

    test "an independent app scopes to itself only" do
      sandbox = scoped_sandbox([:core, :web, :solo])

      scopes =
        Project.app_test_scopes(project([:solo]), layout(), MapSet.new(), {:ok, @graph}, sandbox)

      assert scopes == %{solo: ["apps/solo/test"]}
    end

    test "nodes and edges outside the umbrella (Hex packages) are ignored" do
      sandbox = scoped_sandbox([:core, :web, :solo])
      graph = %{core: [:jason], web: [:core, :plug], solo: [], jason: [], mutare_support: []}

      assert Project.app_test_scopes(
               project([:core]),
               layout(),
               MapSet.new(),
               {:ok, graph},
               sandbox
             ) ==
               %{core: ["apps/core/test", "apps/web/test"]}
    end

    test "an app without a test dir contributes no path" do
      sandbox = scoped_sandbox([:core, :solo])

      assert Project.app_test_scopes(
               project([:core]),
               layout(),
               MapSet.new(),
               {:ok, @graph},
               sandbox
             ) ==
               %{core: ["apps/core/test"]}
    end

    test "follows each app's custom test paths within the app" do
      sandbox = scoped_sandbox([:core, :solo])
      File.mkdir_p!(Path.join(sandbox, "apps/web/spec:unit"))
      paths = %{"apps/web" => ["apps/web/spec:unit", "apps/web/absent"]}

      assert Project.app_test_scopes(
               project([:core]),
               layout(paths),
               MapSet.new(),
               {:ok, @graph},
               sandbox
             ) ==
               %{core: ["apps/core/test", "apps/web/spec:unit"]}
    end

    test "an unaddressable path disables narrowing for the umbrella" do
      sandbox = scoped_sandbox([:core, :web, :solo])

      for path <- [
            "apps/web",
            "integration/web",
            "apps/core/test",
            "apps/web/spec:42",
            "apps/web/apps/web/spec"
          ] do
        paths = %{"apps/web" => ["apps/web/test", path]}

        assert Project.app_test_scopes(
                 project([:core, :web, :solo]),
                 layout(paths),
                 MapSet.new(),
                 {:ok, @graph},
                 sandbox
               ) == %{}
      end
    end

    test "an app the probe saw unnarrowable stops the narrowing of each set it is in" do
      sandbox = scoped_sandbox([:core, :web, :solo])
      all = project([:core, :web, :solo])
      scopes = &Project.app_test_scopes(all, layout(), MapSet.new(&1), {:ok, @graph}, sandbox)

      # Mix runs nothing in an app it is handed no path of, so solo's suite never has to be
      # reproduced by a run narrowed to core or to web.
      assert scopes.(["apps/solo"]) == %{
               core: ["apps/core/test", "apps/web/test"],
               web: ["apps/web/test"]
             }

      # web is among core's dependents, so a run narrowed to core would hand web its directory.
      assert scopes.(["apps/web"]) == %{solo: ["apps/solo/test"]}
      assert scopes.(["apps/core"]) == %{web: ["apps/web/test"], solo: ["apps/solo/test"]}
      assert scopes.(["apps/core", "apps/web", "apps/solo"]) == %{}
    end

    test "degrades to no narrowing (%{}) when the graph lacks an umbrella app" do
      sandbox = scoped_sandbox([:core, :web, :solo])

      # web's node is missing: its dependents are unknown, so nothing may be narrowed.
      partial = {:ok, %{core: [], solo: []}}

      assert Project.app_test_scopes(project([:core]), layout(), MapSet.new(), partial, sandbox) ==
               %{}
    end

    test "degrades to no narrowing when Mix could not report the graph" do
      sandbox = scoped_sandbox([:core, :web, :solo])

      assert Project.app_test_scopes(project([:core]), layout(), MapSet.new(), :error, sandbox) ==
               %{}
    end

    test "a single (non-umbrella) project has no scopes" do
      single = %TestLayout{test_alias: %Mutare.Project.TestAlias{}, paths: %{"." => ["test"]}}

      assert Project.app_test_scopes(
               %Project{umbrella?: false},
               single,
               MapSet.new(),
               :error,
               "x"
             ) == %{}
    end
  end

  describe "test_file_routable?/3 — whether mix test at the root runs a file as the probe did" do
    @apps for a <- [:core, :web], do: %{app: a, dir: "apps/#{a}"}
    @umbrella %Project{umbrella?: true, copy_root: "u", apps: @apps, mutate_scope: @apps}

    # `ran_by`: the app directories whose suites the probe saw run each file.
    defp routable?(ran_by, file), do: Project.test_file_routable?(@umbrella, ran_by, file)

    test "a file under the one app that ran it is routed to that app" do
      assert routable?(
               %{"apps/core/test/core_test.exs" => ["apps/core"]},
               "apps/core/test/core_test.exs"
             )

      assert routable?(
               %{"apps/web/spec/unit/web_test.exs" => ["apps/web"]},
               "apps/web/spec/unit/web_test.exs"
             )

      # An app root that is its own test path: the file is under the app, unlike the directory.
      assert routable?(%{"apps/core/core_test.exs" => ["apps/core"]}, "apps/core/core_test.exs")
    end

    test "a file outside the app that ran it, or under another app's directory, is not" do
      refute routable?(
               %{"integration spec/core_test.exs" => ["apps/core"]},
               "integration spec/core_test.exs"
             )

      # web's test path inside core: Mix would hand it to core, which never ran it.
      refute routable?(
               %{"apps/core/web_spec/web_test.exs" => ["apps/web"]},
               "apps/core/web_spec/web_test.exs"
             )
    end

    test "a file two apps ran is not, since the probe may have seen it cover a mutant as the other" do
      refute routable?(
               %{"apps/web/spec/web_test.exs" => ["apps/core", "apps/web"]},
               "apps/web/spec/web_test.exs"
             )
    end

    test "a file the probe recorded no app running is not" do
      refute routable?(%{"apps/core/test/a_test.exs" => []}, "apps/core/test/a_test.exs")
      refute routable?(%{}, "apps/core/test/a_test.exs")
    end

    test "Mix must strip exactly one app prefix" do
      for {relative, expected} <- [
            {"apps/core/spec/c_test.exs", false},
            {"apps/core/apps/core/spec/c_test.exs", false},
            {"apps/core_extra/spec/c_test.exs", true},
            {"spec/apps/core/c_test.exs", true}
          ] do
        file = Path.join("apps/core", relative)
        assert routable?(%{file => ["apps/core"]}, file) == expected
      end
    end

    test "inherited filters keep a file from the app that ran it, and no other app's" do
      file = "apps/core/test/c_test.exs"
      ran_by = %{file => ["apps/core"]}

      refute Project.test_file_routable?(@umbrella, ran_by, file, %{
               "apps/core" => :inherited_filters
             })

      assert Project.test_file_routable?(@umbrella, ran_by, file, %{
               "apps/web" => :inherited_filters
             })

      assert Project.test_file_routable?(@umbrella, ran_by, file, %{"apps/core" => :respelled})
    end

    test "only a colon component Mix parses as a line filter makes a path unroutable" do
      single = %Project{umbrella?: false}

      for {path, literal?} <- [
            {"test/mail:delivery_test.exs", true},
            {"test/a:1_test.exs", true},
            {"spec:0:cases/a_test.exs", true},
            {"spec:2:cases/a_test.exs", false},
            {"test/a_test.exs:+2", false}
          ] do
        assert Project.test_file_routable?(single, %{}, path) == literal?
        file = Path.join("apps/core", path)
        assert routable?(%{file => ["apps/core"]}, file) == literal?
      end
    end

    test "any other file is routable in a single app" do
      single = %Project{umbrella?: false}
      assert Project.test_file_routable?(single, %{}, "spec/x_test.exs")
      assert Project.test_file_routable?(single, %{}, "/checkout/spec/x_test.exs")
    end
  end

  describe "discovery is scoped to the mutate-scope apps" do
    test "Schema.build finds sources under each app's lib/" do
      %{umbrella: umbrella} = demo_umbrella()

      schema =
        Mutare.Schema.build(umbrella,
          project: Project.resolve(umbrella),
          mutators: [Mutare.Mutators.Arithmetic]
        )

      files = Map.keys(schema.metamutants)
      assert "apps/core/lib/core.ex" in files
      assert "apps/web/lib/web.ex" in files
    end

    test "--app restricts discovery to the chosen app" do
      %{umbrella: umbrella} = demo_umbrella()

      schema =
        Mutare.Schema.build(umbrella,
          project: Project.resolve(umbrella, apps: ["core"]),
          mutators: [Mutare.Mutators.Arithmetic]
        )

      files = Map.keys(schema.metamutants)
      assert "apps/core/lib/core.ex" in files
      refute "apps/web/lib/web.ex" in files
    end
  end
end
