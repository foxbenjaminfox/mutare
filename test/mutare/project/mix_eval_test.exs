defmodule Mutare.Project.MixEvalTest do
  # `read/1`'s tests each boot a `mix eval`, so the module runs one at a time within a
  # subprocess group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_1

  alias Mutare.Project
  alias Mutare.Project.{MixEval, TestLayout, TestPathsError}

  @names [:core, :web, :solo]
  @umbrella %Project{
    umbrella?: true,
    copy_root: "u",
    apps: for(a <- @names, do: %{app: a, dir: "apps/#{a}"})
  }

  defp line(payload),
    do: "mutare-mix-facts " <> Base.encode64(:erlang.term_to_binary(payload))

  describe "decode/2 — the `mix eval` output contract" do
    test "a single app's test paths, keyed by its directory, beside what the target printed" do
      output = "warning: something the target printed\n" <> line({:single, ["spec", "test"]})

      assert MixEval.decode(output, %Project{copy_root: "x"}) ==
               %TestLayout{paths: %{"." => ["spec", "test"]}}
    end

    test "an umbrella's test paths per app, including paths outside the app" do
      apps = [
        {"apps/core", ["apps/core/test"]},
        {"apps/web", ["apps/web/spec", "integration/web"]},
        {"apps/solo", []}
      ]

      assert MixEval.decode(line({:umbrella, apps}), @umbrella) == %TestLayout{
               paths: %{
                 "apps/core" => ["apps/core/test"],
                 "apps/web" => ["apps/web/spec", "integration/web"],
                 "apps/solo" => []
               }
             }
    end

    test "a test path that leaves the project is refused" do
      for path <- ["../elsewhere/test", "/abs/test"] do
        assert_raise TestPathsError, ~r/leaves the project/, fn ->
          MixEval.decode(line({:single, [path]}), %Project{})
        end
      end
    end

    test "Mix disagreeing with the files on the project's shape raises" do
      assert_raise TestPathsError, ~r/disagree on whether "u" is an umbrella/, fn ->
        MixEval.decode(line({:single, ["test"]}), @umbrella)
      end

      assert_raise TestPathsError, ~r/disagree/, fn ->
        MixEval.decode(line({:umbrella, []}), %Project{})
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
               %TestLayout{paths: %{"." => ["spec", "integration/test"]}}

      %{project: plain} = Mutare.Test.Project.build(:mix_eval_plain, %{})

      assert MixEval.read(Project.resolve(plain)) ==
               %TestLayout{paths: %{"." => ["test"]}}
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
               paths: %{"." => ["test"]}
             }

      assert File.ls!(root) |> Enum.sort() == before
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
