# Case modules ExUnit does not run (`register: false`), for the helper to read.
defmodule Mutare.Coverage.ExcludedTestsTest.Filtered do
  use ExUnit.Case, register: false

  test "plain", do: :ok

  @tag :integration
  test "service", do: :ok

  @tag :skip
  test "skipped", do: :ok

  describe "group" do
    @describetag :integration
    test "member", do: :ok
  end
end

defmodule Mutare.Coverage.ExcludedTestsTest.Parameterized do
  use ExUnit.Case, register: false, async: true, parameterize: [%{n: 1}, %{n: 2}, %{n: 3}]

  @tag :integration
  test "service", do: :ok

  test "other", do: :ok
end

defmodule Mutare.Coverage.ExcludedTestsTest.NoCase do
  @moduledoc false
  def __ex_unit__, do: nil
end

defmodule Mutare.Coverage.ExcludedTestsTest do
  # What the coverage helper says a suite excluded (`HelperTemplate.excluded/2`, `note/4`),
  # given ExUnit's own filter decision as the probe's after-suite callback hands it over.
  use ExUnit.Case, async: true

  alias Mutare.Coverage.ExcludedTestsTest.{Filtered, NoCase, Parameterized}
  alias Mutare.Coverage.HelperTemplate, as: H

  defp decide(include \\ [], exclude) do
    {include, exclude} = ExUnit.Filters.normalize(include, exclude)
    &ExUnit.Filters.eval(include, exclude, &1, &2)
  end

  defp names({count, files}) do
    assert [{file, names}] = Map.to_list(files)
    assert Path.basename(file) == "excluded_tests_test.exs"
    {count, Enum.sort(names)}
  end

  describe "excluded/2" do
    test "names the tests a tag excludes, a describe's tag included, and not a skipped one" do
      assert names(H.excluded([Filtered], decide([:integration]))) ==
               {2, ["test group member", "test service"]}
    end

    test "lists a file that excludes nothing" do
      assert names(H.excluded([Filtered], decide([]))) == {0, []}
    end

    test "decides on the tags ExUnit adds: the test's name, its module, whether it is async" do
      assert names(H.excluded([Filtered], decide(test: "test plain"))) == {1, ["test plain"]}
      assert {4, _all} = names(H.excluded([Filtered], decide(module: inspect(Filtered))))
      assert {0, []} = names(H.excluded([Filtered], decide(async: true)))
      assert {6, _both_thrice} = names(H.excluded([Parameterized], decide(async: true)))
    end

    test "an included test is not excluded, as in the run" do
      assert names(H.excluded([Filtered], decide([test: "test service"], [:integration]))) ==
               {1, ["test group member"]}
    end

    test "counts a parameterized module's excluded test once per parameter map, as ExUnit does" do
      assert names(H.excluded([Parameterized], decide([:integration]))) == {3, ["test service"]}
    end

    test "leaves out the file of a module it cannot read as a case" do
      # `NoCase` is in this file too: the count is of what could be read, and the file,
      # one of whose modules could not be, has no known exclusions.
      assert H.excluded([Filtered, NoCase], decide([:integration])) == {2, %{}}
      assert H.excluded([NoCase, Filtered], decide([:integration])) == {2, %{}}
    end
  end

  describe "note/4" do
    @empty %{modules: [], files: %{}, miscounted: %{}}

    test "keeps a suite's files where the count is ExUnit's" do
      noted = H.note(@empty, [Filtered], %{excluded: 2, total: 4}, decide([:integration]))

      assert noted.modules == [Filtered]
      assert [{_file, names}] = Map.to_list(noted.files)
      assert Enum.sort(names) == ["test group member", "test service"]
    end

    test "where the count is not ExUnit's, leaves the suite's files out and notes both counts" do
      for {stats, counted} <- [{%{excluded: 3}, 3}, {%{excluded: 0}, 0}, {%{}, nil}] do
        noted = H.note(@empty, [Filtered], stats, decide([:integration]))

        assert noted.modules == [Filtered]
        assert noted.files == %{}
        assert [{file, {2, ^counted}}] = Map.to_list(noted.miscounted)
        assert Path.basename(file) == "excluded_tests_test.exs"
      end
    end

    test "a second call for one suite, with no module loaded since, changes nothing" do
      stats = %{excluded: 2}
      noted = H.note(@empty, [Filtered], stats, decide([:integration]))

      assert H.note(noted, [], stats, decide([:integration])) == noted
    end

    test "a later suite is decided under its own filters, and its count checked alone" do
      first = H.note(@empty, [Filtered], %{excluded: 2}, decide([:integration]))
      later = H.note(first, [Parameterized], %{excluded: 0}, decide([]))

      assert Enum.sort(later.modules) == [Filtered, Parameterized]
      assert later.miscounted == %{}
      assert [{_file, names}] = Map.to_list(later.files)
      assert Enum.sort(names) == ["test group member", "test service"]
    end
  end
end
