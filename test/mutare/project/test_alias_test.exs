defmodule Mutare.Project.TestAliasTest do
  use ExUnit.Case, async: true
  use PropCheck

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

    test "arguments a sandbox run is better off without are left out of the entry" do
      assert TestAlias.classify(["ecto.create", "test --warnings-as-errors"]) ==
               {:steps, ["ecto.create"], "test"}

      # What stays is spelled so that Mix splits it into the same arguments.
      entry = ~s(test --color --exclude "slow 'db' tests" --warnings-as-errors --trace)

      assert {:steps, [], kept} = TestAlias.classify([entry])

      assert OptionParser.split(kept) ==
               ["test", "--exclude", "slow 'db' tests", "--trace"]

      # An empty argument is one the reader counts only where a space follows its quotes.
      for entry <- [
            ~s(test --include "" --warnings-as-errors),
            ~s(test --color --include '' --trace)
          ] do
        assert {:steps, [], kept} = TestAlias.classify([entry])
        assert ["test", "--include", "" | _] = OptionParser.split(kept)
      end

      # Only as a flag of its own: here it is the value `--include` lacks.
      assert TestAlias.classify(["test --include --color"]) ==
               {:opaque, {:test_argument, "--include"}}

      # An entry with nothing to leave out stays as the project wrote it.
      entry = ~s(test   --exclude "slow tests")
      assert TestAlias.classify([entry]) == {:steps, [], entry}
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

  property "spell/1 writes any of a task string's arguments back as Mix would split them" do
    # Every way a task string can quote and escape: the characters `OptionParser.split/1`
    # treats specially, beside two it does not. Which arguments are kept follows a seed.
    # A list, not a tuple: PropCheck takes a failing pair for a parallel state-machine
    # counterexample and crashes reporting it.
    forall [chars, seed] <- [list(oneof([?a, ?-, ?\s, ?', ?", ?\\])), list(boolean())] do
      case split(List.to_string(chars)) do
        {:ok, argv} ->
          keep = Stream.cycle(seed ++ [true])
          kept = for {argument, true} <- Enum.zip(argv, keep), do: argument
          OptionParser.split(TestAlias.spell(kept)) == kept

        :error ->
          true
      end
    end
  end

  # A string with an unclosed quote is no task string: Mix raises on it too.
  defp split(string) do
    {:ok, OptionParser.split(string)}
  rescue
    RuntimeError -> :error
  end

  test "describe/1 says why in words a message can end on" do
    assert TestAlias.describe({".", :function}) ==
             "the `test` alias of the project holds a function"

    assert TestAlias.describe({"apps/web", {:test_argument, "--partitions"}}) =~
             "the `test` alias of apps/web gives `test` the argument --partitions"

    assert TestAlias.describe(:unread) =~ "could not evaluate mix.exs to read the `test` alias"
    assert TestAlias.describe(:kept) =~ "test_alias: :keep"
    assert TestAlias.describe({:unwrapped, "mix.exs", "it does not parse"}) =~ "mix.exs"
  end

  describe "red_baseline_note/1" do
    test "names the setup tasks that ran apart from the tests, and the way to keep the alias" do
      test_alias = %TestAlias{
        projects: %{
          "." => {["ecto.create --quiet"], "test"},
          "apps/web" => {["ecto.create --quiet", "web.prep"], "test --no-start"},
          "apps/core" => {[], "test"}
        }
      }

      note = TestAlias.red_baseline_note(test_alias)
      assert note =~ ~s|("ecto.create --quiet", "web.prep") once, in a `mix` of their own|
      assert note =~ "test_alias: :keep"
    end

    test "an alias with no setup moved nothing, so there is nothing to say" do
      assert TestAlias.red_baseline_note(%TestAlias{}) == nil
      assert TestAlias.red_baseline_note(%TestAlias{projects: %{"." => {[], "test"}}}) == nil
    end
  end
end
