defmodule Mutare.Project.TestAliasTest do
  use ExUnit.Case, async: true

  alias Mutare.Project.TestAlias

  describe "classify/1 — one project's alias, taken apart" do
    test "no alias" do
      assert TestAlias.classify(nil) == :none
    end

    test "the tasks before `test` are setup, and the `test` entry keeps its arguments" do
      assert TestAlias.classify(["ecto.create --quiet", "ecto.migrate --quiet", "test"]) ==
               {:steps, ["ecto.create --quiet", "ecto.migrate --quiet"], "test"}

      assert TestAlias.classify(["test --no-start"]) == {:steps, [], "test --no-start"}

      entry = ~s(test --exclude "slow tests" --include=db --seed 0 --trace)

      assert TestAlias.classify(["run priv/seeds.exs", entry]) ==
               {:steps, ["run priv/seeds.exs"], entry}
    end

    test "an entry that is not a string makes it opaque, as discovery reports it" do
      assert TestAlias.classify(:opaque) == {:opaque, :function}
    end

    test "an alias must run `test` once, last" do
      assert TestAlias.classify(["test.all"]) == {:opaque, :no_test}
      assert TestAlias.classify(["test", "cmd echo done"]) == {:opaque, :after_test}
      assert TestAlias.classify(["test test/unit", "test"]) == {:opaque, :several_tests}
      # A task that only begins with the name is another task.
      assert TestAlias.classify(["testing", "test"]) == {:steps, ["testing"], "test"}
    end

    test "an argument to `test` that can change what a selection runs makes it opaque" do
      for {entry, argument} <- [
            {"test --partitions 2", "--partitions"},
            {"test --only integration", "--only"},
            {"test --formatter ExUnit.CLIFormatter", "--formatter"},
            {"test --warnings-as-errors", "--warnings-as-errors"},
            {"test --exit-status 3", "--exit-status"},
            {"test --no-start test/unit", "test/unit"},
            {"test spec/calc_test.exs:3", "spec/calc_test.exs:3"},
            {"test --stale", "--stale"},
            # A valued option with nothing to take is not one Mutare can skip over.
            {"test --exclude", "--exclude"},
            {"test --exclude --trace", "--exclude"}
          ] do
        assert TestAlias.classify(["ecto.create", entry]) ==
                 {:opaque, {:test_argument, argument}}
      end
    end

    test "a setup entry is whatever the alias wrote: Mix runs it, not `mix do`" do
      for entry <- ["cmd echo a + b", "run -e IO.puts(1), 2", "do --app web compile"] do
        assert TestAlias.classify([entry, "test"]) == {:steps, [entry], "test"}
      end
    end
  end

  describe "from_project/2 — the aliases of a project's files" do
    test "a project with no alias has nothing to run or replace" do
      assert TestAlias.from_project(nil) == %TestAlias{projects: %{}}
      assert TestAlias.from_project(nil, [{"apps/a", nil}]) == %TestAlias{}
      refute TestAlias.setup?(%TestAlias{})
    end

    test "each project's alias is taken apart, and one with no setup is still replaced" do
      apps = [
        {"apps/a", ["ecto.create", "test"]},
        {"apps/b", ["test --no-start"]},
        {"apps/c", nil}
      ]

      read = TestAlias.from_project(["compile", "test"], apps)

      assert read == %TestAlias{
               projects: %{
                 "." => {["compile"], "test"},
                 "apps/a" => {["ecto.create"], "test"},
                 "apps/b" => {[], "test --no-start"}
               }
             }

      assert TestAlias.setup?(read)
    end

    test "an alias with no task before `test` has no setup to run" do
      refute TestAlias.setup?(TestAlias.from_project(["test --no-start"], [{"apps/a", ["test"]}]))
    end

    test "one opaque alias makes the project's opaque, and says whose" do
      assert TestAlias.from_project(:opaque) == {:opaque, {".", :function}}

      assert TestAlias.from_project(["ecto.create", "test"], [{"apps/a", ["test.all"]}]) ==
               {:opaque, {"apps/a", :no_test}}
    end
  end

  test "from_option/2 states one alias for every project file, its setup at the root" do
    assert TestAlias.from_option(["ecto.create --quiet", "test --no-start"], [".", "apps/a"]) ==
             %TestAlias{
               projects: %{
                 "." => {["ecto.create --quiet"], "test --no-start"},
                 "apps/a" => {[], "test"}
               }
             }

    assert TestAlias.from_option(["test"], ["."]) == %TestAlias{projects: %{"." => {[], "test"}}}
  end

  test "remedy/1 names the argument to take out, where one argument is the trouble" do
    assert TestAlias.remedy({".", {:test_argument, "--partitions"}}) =~
             "Take --partitions out of the alias"

    assert TestAlias.remedy({".", :function}) =~ "task strings ending in `test`"
  end

  test "describe/1 says why in words a message can end on" do
    assert TestAlias.describe({".", :function}) ==
             "the `test` alias of the project holds a function"

    assert TestAlias.describe({"apps/web", {:test_argument, "--partitions"}}) =~
             "the `test` alias of apps/web gives `test` the argument --partitions"

    assert TestAlias.describe(:unread) =~ "test_paths: in .mutare.exs"
    assert TestAlias.describe({:unwrapped, "mix.exs", "it does not parse"}) =~ "mix.exs"
  end
end
