defmodule Mutare.Project.MixEvalTest do
  # `read/1`'s tests each boot a `mix eval`, so the module runs one at a time within a
  # subprocess group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_1

  alias Mutare.Project
  alias Mutare.Project.{MixEval, TestAlias, TestLayout, TestPathsError}

  @names [:core, :web, :solo]
  @umbrella %Project{
    umbrella?: true,
    copy_root: "u",
    apps: for(a <- @names, do: %{app: a, dir: "apps/#{a}"})
  }

  defp line(layout, targets \\ nil),
    do: "mutare-mix-facts " <> Base.encode64(:erlang.term_to_binary({layout, targets}))

  describe "decode/2 — the `mix eval` output contract" do
    test "a single app's test paths, keyed by its directory, beside what the target printed" do
      output = "warning: something the target printed\n" <> line({:single, ["spec", "test"], nil})

      assert MixEval.decode(output, %Project{copy_root: "x"}) ==
               %TestLayout{
                 test_alias: %Mutare.Project.TestAlias{},
                 paths: %{"." => ["spec", "test"]}
               }
    end

    test "an umbrella's test paths per app, including paths outside the app" do
      apps = [
        {"apps/core", ["apps/core/test"], nil},
        {"apps/web", ["apps/web/spec", "integration/web"], nil},
        {"apps/solo", [], nil}
      ]

      assert MixEval.decode(line({:umbrella, nil, apps}), @umbrella) == %TestLayout{
               test_alias: %Mutare.Project.TestAlias{},
               paths: %{
                 "apps/core" => ["apps/core/test"],
                 "apps/web" => ["apps/web/spec", "integration/web"],
                 "apps/solo" => []
               }
             }
    end

    test "each project's `test` alias, taken apart" do
      phoenix = ["ecto.create --quiet", "ecto.migrate --quiet", "test"]

      assert %TestLayout{test_alias: test_alias} =
               MixEval.decode(line({:single, ["test"], phoenix}), %Project{copy_root: "x"})

      assert test_alias == %TestAlias{
               projects: %{"." => {["ecto.create --quiet", "ecto.migrate --quiet"], "test"}}
             }

      apps = [
        {"apps/core", ["apps/core/test"], phoenix},
        {"apps/web", ["apps/web/test"], ["test --no-start"]},
        {"apps/solo", [], nil}
      ]

      assert %TestLayout{test_alias: test_alias} =
               MixEval.decode(line({:umbrella, ["deps.loadpaths", "test"], apps}), @umbrella)

      assert test_alias == %TestAlias{
               projects: %{
                 "." => {["deps.loadpaths"], "test"},
                 "apps/core" => {["ecto.create --quiet", "ecto.migrate --quiet"], "test"},
                 "apps/web" => {[], "test --no-start"}
               }
             }

      # One alias Mutare cannot take apart makes the project's opaque.
      apps = List.replace_at(apps, 1, {"apps/web", ["apps/web/test"], :opaque})

      assert %TestLayout{test_alias: {:opaque, {"apps/web", :function}}} =
               MixEval.decode(line({:umbrella, nil, apps}), @umbrella)
    end

    test "a project that chooses its own target is asked to name it" do
      error =
        assert_raise TestPathsError, fn ->
          MixEval.decode(line({:single, ["test"], nil}, {"board", "device"}), %Project{})
        end

      assert Exception.message(error) =~
               "gives `mix test` the Mix target board and `mix compile` the target device"

      assert Exception.message(error) =~ "MIX_TARGET=board mix mutare"

      assert_raise TestPathsError, ~r/`mix test` and `mix compile` the Mix target board/, fn ->
        MixEval.decode(line({:single, ["test"], nil}, {"board", "board"}), %Project{})
      end
    end

    test "a test path that leaves the project is refused" do
      for path <- ["../elsewhere/test", "/abs/test"] do
        assert_raise TestPathsError, ~r/leaves the project/, fn ->
          MixEval.decode(line({:single, [path], nil}), %Project{})
        end
      end
    end

    test "Mix disagreeing with the files on the project's shape raises" do
      assert_raise TestPathsError, ~r/disagree on whether "u" is an umbrella/, fn ->
        MixEval.decode(line({:single, ["test"], nil}), @umbrella)
      end

      assert_raise TestPathsError, ~r/disagree/, fn ->
        MixEval.decode(line({:umbrella, nil, []}), %Project{})
      end
    end

    test "output without the facts line raises, carrying the output" do
      error =
        assert_raise TestPathsError, fn ->
          MixEval.decode("** (CompileError) mix.exs", @umbrella)
        end

      assert Exception.message(error) =~ "(CompileError) mix.exs"
    end
  end

  describe "graph/2" do
    @tag capture_log: true
    test "is :error when an umbrella app is missing from the tree, or Mix could not build it" do
      assert MixEval.graph({:ok, [{"core", []}, {"web", ["core"]}]}, @names) == :error
      assert MixEval.graph(nil, @names) == :error
    end

    test "never mints atoms from subprocess output" do
      novel = "zz_#{System.unique_integer([:positive])}_dep"
      edges = [{"core", [novel]}, {"web", ["core", "plug"]}, {"solo", []}, {"jason", ["web"]}]

      assert MixEval.graph({:ok, edges}, @names) == {:ok, %{core: [], web: [:core], solo: []}}
      assert_raise ArgumentError, fn -> String.to_existing_atom(novel) end
    end
  end

  # Real `mix eval`s against generated, uncompiled projects.
  # A project whose test paths `.mutare.exs` names is asked for its `test` alias alone.
  describe "read_alias/2" do
    @describetag :runner
    @describetag timeout: 120_000

    defp aliased(name, project) do
      Mutare.Test.Project.build(name, %{
        "mix.exs" => """
        defmodule #{Macro.camelize(Atom.to_string(name))}.MixProject do
          use Mix.Project
          def project, do: [app: #{inspect(name)}, version: "0.1.0"] ++ #{project}
        end
        """
      }).project
    end

    test "a single app's alias, taken apart, or none" do
      phoenix = aliased(:alias_only, ~s|[aliases: [test: ["ecto.create --quiet", "test"]]]|)

      assert MixEval.read_alias(Project.resolve(phoenix)) ==
               %TestAlias{projects: %{"." => {["ecto.create --quiet"], "test"}}}

      assert MixEval.read_alias(Project.resolve(aliased(:alias_none, "[]"))) == %TestAlias{}

      function = aliased(:alias_function, "[aliases: [test: [fn _ -> :ok end]]]")
      assert MixEval.read_alias(Project.resolve(function)) == {:opaque, {".", :function}}
    end

    test "settle_alias/4 asks for it where the layout came without one" do
      project =
        Project.resolve(aliased(:alias_settled, ~s|[aliases: [test: ["test --no-start"]]]|))

      layout = TestLayout.read(project, ["spec"])
      assert layout.test_alias == {:opaque, :unread}

      assert TestLayout.settle_alias(layout, project, nil) == %TestLayout{
               paths: %{"." => ["spec"]},
               test_alias: %TestAlias{projects: %{"." => {[], "test --no-start"}}}
             }
    end

    # The paths are `.mutare.exs`'s to name, so one this read would refuse does not cost
    # the alias.
    test "reads no test path, so a path `read/2` refuses does not fail it" do
      outside =
        aliased(:alias_outside, ~s|[test_paths: ["../elsewhere"], aliases: [test: ["test"]]]|)

      assert_raise TestPathsError, ~r/leaves the project/, fn ->
        MixEval.read(Project.resolve(outside))
      end

      assert MixEval.read_alias(Project.resolve(outside)) ==
               %TestAlias{projects: %{"." => {[], "test"}}}
    end

    test "a read that fails leaves the alias unread, and raises nothing" do
      %{project: broken} =
        Mutare.Test.Project.build(:alias_broken, %{"mix.exs" => "raise \"no project here\"\n"})

      assert MixEval.read_alias(Project.resolve(broken)) == {:opaque, :unread}

      # A project that chooses its target was not read under the one `mix test` gets.
      chooses =
        Mutare.Test.Project.build(:alias_target, %{
          "mix.exs" => """
          defmodule AliasTarget.MixProject do
            use Mix.Project
            def cli, do: [default_target: :board]
            def project, do: [app: :alias_target, version: "0.1.0"]
          end
          """
        }).project

      assert MixEval.read_alias(Project.resolve(chooses)) == {:opaque, :unread}
    end
  end

  describe "read/1" do
    @describetag :runner
    @describetag timeout: 120_000

    test "a single app's test paths, written in its mix.exs or Mix's default" do
      %{project: custom} =
        Mutare.Test.Project.build(:mix_eval_single, %{
          "mix.exs" => """
          defmodule MixEvalSingle.MixProject do
            use Mix.Project

            def project,
              do: [
                app: :mix_eval_single,
                version: "0.1.0",
                test_paths: ["spec", Path.expand("integration/test", __DIR__)]
              ]
          end
          """
        })

      assert MixEval.read(Project.resolve(custom)) ==
               %TestLayout{
                 test_alias: %Mutare.Project.TestAlias{},
                 paths: %{"." => ["spec", "integration/test"]}
               }

      %{project: plain} = Mutare.Test.Project.build(:mix_eval_plain, %{})

      assert MixEval.read(Project.resolve(plain)) ==
               %TestLayout{test_alias: %Mutare.Project.TestAlias{}, paths: %{"." => ["test"]}}
    end

    test "an umbrella child named mutare_target loads even when scratch falls back to system temp" do
      over =
        Mutare.Test.Umbrella.build(:layout_umbrella, %{
          mutare_target: %{
            project: [test_paths: ["spec"]],
            files: %{}
          },
          solo: %{files: %{}}
        })

      File.rm_rf!(Path.join(over.umbrella, "apps/solo/test"))

      # Make scratch creation fail even when the test runs as root.
      build = Path.join(over.umbrella, "_build")
      File.write!(build, "blocked")

      assert MixEval.read(Project.resolve(over.umbrella)) == %TestLayout{
               test_alias: %Mutare.Project.TestAlias{},
               paths: %{
                 "apps/mutare_target" => ["apps/mutare_target/spec"],
                 "apps/solo" => []
               }
             }

      assert File.read!(build) == "blocked"
    end

    # The eval runs inside the project, where a version manager finds the project's pins,
    # but Mix must not load the project, nor its config: that would evaluate the config,
    # check the deps and compile.
    test "evaluates the mix.exs in the root and nothing else, writing nothing" do
      %{project: root} =
        Mutare.Test.Project.build(:mix_eval_root, %{
          "mix.exs" => """
          defmodule MixEvalRoot.MixProject do
            use Mix.Project

            def project,
              do: [app: :mix_eval_root, version: "0.1.0", deps: [{:jason, "~> 1.0"}]]
          end
          """,
          "config/config.exs" => "raise \"config evaluated\"\n",
          "lib/broken.ex" => "defmodule Broken do\n  def f(, do: 1\nend\n"
        })

      before = File.ls!(root) |> Enum.sort()

      assert MixEval.read(Project.resolve(root)) == %TestLayout{
               test_alias: %Mutare.Project.TestAlias{},
               paths: %{"." => ["test"]}
             }

      assert File.ls!(root) |> Enum.sort() == before
    end

    test "reads the root through the project file MIX_EXS names" do
      %{project: root} = Mutare.Test.Project.build(:mix_eval_project_file, %{})
      File.rename!(Path.join(root, "mix.exs"), Path.join(root, "mix.ci.exs"))

      assert MixEval.read(Project.resolve(root, project_file: "mix.ci.exs")) == %TestLayout{
               test_alias: %Mutare.Project.TestAlias{},
               paths: %{"." => ["test"]}
             }

      error = assert_raise TestPathsError, fn -> MixEval.read(Project.resolve(root)) end
      assert Exception.message(error) =~ "no mix.exs in"
    end

    # The sandbox hosts the compile cap's watcher in `config/config.exs`, which a project
    # with another `config_path` never loads. A plain project stands in for that sandbox
    # here: nothing in it hosts the watcher, so only the eval's own can end the read.
    test "the graph read arms the compile cap itself, whatever config the project loads" do
      %{umbrella: root} = Mutare.Test.Umbrella.build(:graph_timeout, %{core: %{files: %{}}})
      File.mkdir_p!(Path.join(root, "conf"))
      File.write!(Path.join(root, "conf/custom.exs"), "import Config\n")

      File.write!(Path.join(root, "mix.exs"), """
      defmodule GraphTimeout.MixProject do
        use Mix.Project
        def project, do: [apps_path: "apps", config_path: "conf/custom.exs"]
      end
      """)

      child = Path.join(root, "apps/core/mix.exs")

      File.write!(
        child,
        String.replace(
          File.read!(child),
          "def application, do: []",
          "def application do\n Process.sleep(5_000)\n []\n end"
        )
      )

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert :error = MixEval.read_graph(Project.resolve(root), root, compile_cap: 1_000)
             end) =~ "exited with status #{Mutare.Sandbox.Command.Exit.timeout()}"
    end

    # Mix's CLI has `def cli` (or the deprecated `preferred_cli_target:`) choose a target
    # per task through a hook private to Mix. Discovery loads the project outside that CLI,
    # so it refuses a project whose choice for `test` or `compile` it did not read under,
    # and names the variable that chooses for every task.
    test "a project whose test or compile target is not the one read is asked to name it" do
      for {cli, project, remedy} <- [
            {[default_target: :device, preferred_targets: [test: :board]], [], "board"},
            {[default_target: :board], [], "board"},
            {[preferred_targets: [compile: :device]], [], "host"},
            {nil, [preferred_cli_target: [test: :board]], "board"}
          ] do
        %{project: root} =
          Mutare.Test.Project.build(:mix_eval_chosen_target, %{
            "mix.exs" => """
            defmodule ChosenTarget.MixProject do
              use Mix.Project
              #{if cli, do: "def cli, do: #{inspect(cli)}"}
              def project,
                do: [app: :mix_eval_chosen_target, version: "0.1.0"] ++ #{inspect(project)}
            end
            """
          })

        error = assert_raise TestPathsError, fn -> MixEval.read(Project.resolve(root)) end
        assert Exception.message(error) =~ "MIX_TARGET=#{remedy} mix mutare"
      end
    end

    test "a def cli that leaves test and compile on the target read changes nothing" do
      for cli <- [[preferred_envs: [check: :test]], [preferred_targets: [firmware: :device]]] do
        %{project: root} =
          Mutare.Test.Project.build(:mix_eval_other_target, %{
            "mix.exs" => """
            defmodule OtherTarget.MixProject do
              use Mix.Project
              def cli, do: #{inspect(cli)}
              def project, do: [app: :mix_eval_other_target, version: "0.1.0"]
            end
            """
          })

        assert MixEval.read(Project.resolve(root)) == %TestLayout{
                 test_alias: %Mutare.Project.TestAlias{},
                 paths: %{"." => ["test"]}
               }
      end
    end

    test "a root with no mix.exs raises" do
      empty = Mutare.Test.Project.tmp_dir(:mix_eval_empty)
      File.mkdir_p!(empty)
      on_exit(fn -> File.rm_rf!(empty) end)

      error = assert_raise TestPathsError, fn -> MixEval.read(%Project{copy_root: empty}) end
      assert Exception.message(error) =~ "no mix.exs in"
    end

    test "a mix.exs Mix cannot evaluate raises, carrying Mix's output" do
      %{project: broken} =
        Mutare.Test.Project.build(:mix_eval_broken, %{"mix.exs" => "raise \"no project here\"\n"})

      error = assert_raise TestPathsError, fn -> MixEval.read(Project.resolve(broken)) end
      assert Exception.message(error) =~ "no project here"
      # The way to run without the read.
      assert Exception.message(error) =~ ~s|in .mutare.exs instead, and Mutare will not ask Mix|
      assert Exception.message(error) =~ ~s|test_paths: ["test"]|
    end

    # Mix lists hop/../spec's tests through the link (nested/spec) but loads each from the
    # folded spelling (spec/), so no coverage key would name the file that ran.
    test "a test path whose .. follows a symlink is refused" do
      %{project: root} =
        Mutare.Test.Project.build(:mix_eval_hop, %{
          "mix.exs" => """
          defmodule MixEvalHop.MixProject do
            use Mix.Project
            def project, do: [app: :mix_eval_hop, version: "0.1.0", test_paths: ["hop/../spec"]]
          end
          """,
          "nested/inner/.keep" => "",
          "nested/spec/test_helper.exs" => "ExUnit.start()\n",
          "spec/test_helper.exs" => "ExUnit.start()\n"
        })

      File.ln_s!("nested/inner", Path.join(root, "hop"))

      error = assert_raise TestPathsError, fn -> MixEval.read(Project.resolve(root)) end
      assert Exception.message(error) =~ ~s{the test path "hop/../spec" climbs out of a symlink}

      # A link with no `..` after it reaches what its spelling names, and is read as written.
      File.rm_rf!(Path.join(root, "spec"))
      File.ln_s!("nested/spec", Path.join(root, "spec"))

      File.write!(
        Path.join(root, "mix.exs"),
        String.replace(File.read!(Path.join(root, "mix.exs")), "hop/../spec", "spec")
      )

      assert MixEval.read(Project.resolve(root)) == %TestLayout{
               test_alias: %Mutare.Project.TestAlias{},
               paths: %{"." => ["spec"]}
             }
    end

    # Discovery evaluates the target's mix.exs files before the sandbox, whose compile
    # watcher lives in a config this eval never loads, so the snippet arms its own.
    test "a mix.exs that blocks is halted by the compile cap" do
      %{project: blocking} =
        Mutare.Test.Project.build(:mix_eval_blocking, %{
          "mix.exs" => """
          defmodule MixEvalBlocking.MixProject do
            use Mix.Project

            def project do
              Process.sleep(:infinity)
              [app: :mix_eval_blocking, version: "0.1.0"]
            end
          end
          """
        })

      error =
        assert_raise TestPathsError, fn ->
          MixEval.read(Project.resolve(blocking), compile_cap: 2_000)
        end

      assert Exception.message(error) =~ "overran the --compile-timeout cap"
    end
  end
end
