defmodule Mutare.Project.TestLayoutTest do
  use ExUnit.Case, async: true

  alias Mutare.Project
  alias Mutare.Project.TestLayout

  # A list is read without Mix; reading from Mix is `Mutare.Project.MixEvalTest`'s.
  describe "read/2 without asking Mix" do
    test "a single app's tests are where the option's list says" do
      assert TestLayout.read(Project.resolve("some/app"), ["spec", "it"]) ==
               %TestLayout{test_alias: {:opaque, :unread}, paths: %{"." => ["spec", "it"]}}
    end

    test "an umbrella refuses a list, and says how to name the paths per app" do
      umbrella = %Project{umbrella?: true, copy_root: "/nonexistent"}

      error =
        assert_raise Mutare.Project.TestPathsError, fn -> TestLayout.read(umbrella, ["spec"]) end

      assert Exception.message(error) =~ "this project is an umbrella"
      assert Exception.message(error) =~ ~s|test_paths: [my_app: ["test"]]|
    end

    test "a single app refuses a per-app map" do
      assert_raise Mutare.Project.TestPathsError, ~r/this project is a single app/, fn ->
        TestLayout.read(Project.resolve("some/app"), %{web: ["spec"]})
      end
    end

    @tag :tmp_dir
    test "an umbrella's map gives each named app its paths, relative to the app, and " <>
           "every other app Mix's default",
         %{tmp_dir: root} do
      # core has a test/, solo has none: what Mix would default each to.
      File.mkdir_p!(Path.join(root, "apps/core/test"))
      File.mkdir_p!(Path.join(root, "apps/solo/lib"))

      umbrella = %Project{
        umbrella?: true,
        copy_root: root,
        apps: for(app <- [:core, :web, :solo], do: %{app: app, dir: "apps/#{app}"})
      }

      assert TestLayout.read(umbrella, %{web: ["./spec", "spec", "../../integration"]}) ==
               %TestLayout{
                 test_alias: {:opaque, :unread},
                 paths: %{
                   "apps/core" => ["apps/core/test"],
                   "apps/web" => ["apps/web/spec", "integration"],
                   "apps/solo" => []
                 }
               }

      assert_raise Mutare.Project.TestPathsError, ~r/gives :web leaves the project/, fn ->
        TestLayout.read(umbrella, %{web: ["../../../elsewhere"]})
      end

      error =
        assert_raise Mutare.Project.TestPathsError, fn ->
          TestLayout.read(umbrella, %{wbe: ["spec"]})
        end

      assert Exception.message(error) =~ "names [:wbe], which this umbrella does not hold"
      assert Exception.message(error) =~ "[:core, :solo, :web]"
    end
  end

  describe "read/2 names an umbrella app as Mutare.Project does" do
    @tag :tmp_dir
    test "by its directory under apps/, not the app: its mix.exs sets", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "apps/web_ui"))

      File.write!(Path.join(root, "mix.exs"), """
      defmodule Named.MixProject do
        use Mix.Project
        def project, do: [apps_path: "apps", version: "0.1.0"]
      end
      """)

      File.write!(Path.join(root, "apps/web_ui/mix.exs"), """
      defmodule Web.MixProject do
        use Mix.Project
        def project, do: [app: :web, version: "0.1.0"]
      end
      """)

      umbrella = Project.resolve(root)

      assert TestLayout.read(umbrella, %{web_ui: ["spec"]}) ==
               %TestLayout{
                 test_alias: {:opaque, :unread},
                 paths: %{"apps/web_ui" => ["apps/web_ui/spec"]}
               }

      error =
        assert_raise Mutare.Project.TestPathsError, fn ->
          TestLayout.read(umbrella, %{web: ["spec"]})
        end

      assert Exception.message(error) =~
               "An app is named by its directory under apps/, and these are [:web_ui]"
    end
  end

  test "state_alias/3 puts the alias .mutare.exs states in place of what was read" do
    umbrella = %Project{
      umbrella?: true,
      copy_root: "u",
      apps: for(app <- [:core, :web], do: %{app: app, dir: "apps/#{app}"})
    }

    read = %TestLayout{paths: %{}, test_alias: {:opaque, :unread}}
    assert TestLayout.state_alias(read, umbrella, nil) == read

    assert TestLayout.state_alias(read, umbrella, ["ecto.create", "test --no-start"]).test_alias ==
             %Mutare.Project.TestAlias{
               projects: %{
                 "." => {["ecto.create"], "test --no-start"},
                 "apps/core" => {[], "test"},
                 "apps/web" => {[], "test"}
               }
             }
  end

  test "dirs/1 lists every app's test directories once, in app order" do
    layout = %TestLayout{
      test_alias: %Mutare.Project.TestAlias{},
      paths: %{
        "apps/web" => ["apps/web/test", "integration"],
        "apps/core" => ["apps/core/spec", "integration"],
        "apps/solo" => []
      }
    }

    assert TestLayout.dirs(layout) == ["apps/core/spec", "integration", "apps/web/test"]
  end

  describe "misplaced/2 — files the probe ran somewhere other than the layout places them" do
    test "a file outside every test directory" do
      layout = %TestLayout{
        test_alias: %Mutare.Project.TestAlias{},
        paths: %{"apps/core" => ["apps/core/spec"], "apps/web" => ["."]}
      }

      # "." holds every relative file, but no absolute one: a file Mix loaded from outside
      # the root (a fixed absolute test path) is outside any layout.
      ran_by = %{
        "apps/core/spec/a_test.exs" => ["apps/core", "apps/web"],
        "/checkout/spec/a.exs" => ["apps/core"]
      }

      assert TestLayout.misplaced(layout, ran_by) == [{"/checkout/spec/a.exs", ["apps/core"], []}]

      narrow = %TestLayout{test_alias: %Mutare.Project.TestAlias{}, paths: %{"." => ["spec"]}}

      assert TestLayout.misplaced(narrow, %{
               "spec/a_test.exs" => ["."],
               "test/b_test.exs" => ["."]
             }) ==
               [{"test/b_test.exs", ["."], []}]
    end

    test "a file in one app's directory that another app's suite ran, alone or as well" do
      # beta's test_paths, read without its config, missed the ../alpha/spec Mix gave it.
      layout = %TestLayout{
        test_alias: %Mutare.Project.TestAlias{},
        paths: %{"apps/alpha" => ["apps/alpha/spec"], "apps/beta" => ["apps/beta/test"]}
      }

      file = "apps/alpha/spec/a_test.exs"

      assert TestLayout.misplaced(layout, %{file => ["apps/alpha"]}) == []

      assert TestLayout.misplaced(layout, %{file => ["apps/alpha", "apps/beta"]}) ==
               [{file, ["apps/alpha", "apps/beta"], ["apps/alpha"]}]

      assert TestLayout.misplaced(layout, %{file => ["apps/beta"]}) ==
               [{file, ["apps/beta"], ["apps/alpha"]}]
    end

    test "a file no recorded suite ran, even inside the layout" do
      layout = %TestLayout{test_alias: %Mutare.Project.TestAlias{}, paths: %{"." => ["test"]}}

      assert TestLayout.misplaced(layout, %{"test/a_test.exs" => []}) == [
               {"test/a_test.exs", [], ["."]}
             ]
    end

    test "a file two apps' directories hold is where the layout says, run by either" do
      # Mix requires a file once per VM: the first app to reach it runs it.
      layout = %TestLayout{
        test_alias: %Mutare.Project.TestAlias{},
        paths: %{"apps/a" => ["shared"], "apps/b" => ["shared"]}
      }

      for ran_by <- [["apps/a"], ["apps/b"], ["apps/a", "apps/b"]],
          do: assert(TestLayout.misplaced(layout, %{"shared/x_test.exs" => ran_by}) == [])
    end
  end

  describe "unconfirmed_suites/2 — apps whose suites used other directories than the layout" do
    @layout %TestLayout{
      test_alias: %Mutare.Project.TestAlias{},
      paths: %{
        "apps/a" => ["apps/a/test", "apps/a/spec"],
        "apps/b" => ["apps/b/test"],
        "apps/c" => []
      }
    }

    test "suites that used the layout's directories, in any order, confirm it" do
      suites = %{"apps/a" => ["apps/a/spec", "apps/a/test"], "apps/b" => ["apps/b/test"]}
      assert TestLayout.unconfirmed_suites(@layout, suites) == []
    end

    test "an app whose suite used fewer or other directories is named with both lists" do
      suites = %{"apps/a" => ["apps/a/test"], "apps/b" => ["apps/b/test"], "apps/c" => ["x"]}

      assert TestLayout.unconfirmed_suites(@layout, suites) == [
               {"apps/a", ["apps/a/test", "apps/a/spec"], ["apps/a/test"]},
               {"apps/c", [], ["x"]}
             ]
    end

    test "an app with directories the probe never saw is unconfirmed; one with none is not" do
      # Mix requires every helper of an app's suite, so none of apps/b's was one Mutare
      # wrapped. apps/c has no test directory, so nothing could have been seen.
      suites = %{"apps/a" => ["apps/a/test", "apps/a/spec"]}
      assert TestLayout.unconfirmed_suites(@layout, suites) == [{"apps/b", ["apps/b/test"], nil}]
    end
  end
end
