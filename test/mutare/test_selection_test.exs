defmodule Mutare.TestSelectionTest do
  use ExUnit.Case, async: true

  alias Mutare.TestSelection

  test "constructors require nonempty file, directory, and name selections" do
    # These deliberately violate the constructors' inferred nonempty-list types.
    for {constructor, args} <- [
          {:files, [[]]},
          {:tests, [[], ["test alpha"]]},
          {:tests, [["test/a_test.exs"], []]},
          {:app, [[]]}
        ] do
      assert_raise FunctionClauseError, fn -> apply(TestSelection, constructor, args) end
    end
  end

  test "shape reads the variant, regardless of strings resembling Mix flags" do
    assert TestSelection.shape(:suite) == :suite
    assert TestSelection.shape(TestSelection.files(["--only"])) == :files
    assert TestSelection.shape(TestSelection.tests(["test/a.exs"], ["test alpha"])) == :tests
    assert TestSelection.shape(TestSelection.app(["apps/core/test"])) == :app
    assert TestSelection.shape(:no_coverage) == :no_coverage
  end

  test "constructors sort selections deterministically" do
    assert TestSelection.files(["b", "a"]) == {:files, ["a", "b"]}

    assert TestSelection.tests(["b", "a"], ["beta", "alpha"]) ==
             {:tests, ["a", "b"], ["alpha", "beta"]}

    assert TestSelection.app(["apps/web/test", "apps/core/test"]) ==
             {:app, ["apps/core/test", "apps/web/test"]}
  end

  test "two covering modules that name a test alike share one Mix filter" do
    file = "test/shared_test.exs"
    tests = [{"A", "test works"}, {"B", "test works"}]
    selection = TestSelection.covering_tests([{file, tests}])

    assert selection == {:tests, [file], [{file, tests}]}
    assert TestSelection.names(selection) == ["test works"]
  end

  test "the same paths and name filter produce one invocation despite different coverage" do
    left = TestSelection.covering_tests([{"a", [{"A", "foo"}]}, {"b", [{"B", "bar"}]}])
    right = TestSelection.covering_tests([{"a", [{"A", "bar"}]}, {"b", [{"B", "foo"}]}])
    key = TestSelection.invocation_key(left)

    refute left == right
    assert key == TestSelection.invocation_key(right)
    assert key == TestSelection.invocation_key(TestSelection.tests(["b", "a"], ["foo", "bar"]))
    refute key == TestSelection.invocation_key(TestSelection.tests(["a"], ["foo", "bar"]))
    refute key == TestSelection.invocation_key(TestSelection.tests(["a", "b"], ["foo"]))
    refute key == TestSelection.invocation_key(TestSelection.files(["a", "b"]))
  end

  describe "narrow_to_app/3" do
    @scopes %{core: ["apps/core/test", "apps/web/test"], empty: []}

    test "a suite run selects the owning app and its dependents" do
      assert TestSelection.narrow_to_app(:suite, "apps/core/lib/core.ex", @scopes) ==
               {:app, ["apps/core/test", "apps/web/test"]}
    end

    test "a suite can narrow only if the scope retains every known covering file" do
      source = "apps/core/lib/core.ex"
      files = ["apps/core/test/a_test.exs", "apps/web/test/b_test.exs"]

      assert TestSelection.narrow_to_app({:suite, files}, source, @scopes) ==
               {:app, ["apps/core/test", "apps/web/test"]}

      for other <- ["apps/solo/test/a_test.exs", "apps/web/tests/b_test.exs"] do
        assert TestSelection.narrow_to_app({:suite, [other | files]}, source, @scopes) == :suite
      end
    end

    test "a staged run's broad stage narrows only if the scope retains its first stage's files" do
      source = "apps/core/lib/core.ex"
      inside = {:files, ["apps/core/test/a_test.exs"]}
      outside = {:files, ["apps/core/test/a_test.exs", "apps/solo/test/a_test.exs"]}

      assert TestSelection.narrow_to_app({:staged, inside, :suite}, source, @scopes) ==
               {:staged, inside, {:app, ["apps/core/test", "apps/web/test"]}}

      assert TestSelection.narrow_to_app({:staged, outside, :suite}, source, @scopes) ==
               {:staged, outside, :suite}
    end

    test "unknown owners and empty scopes retain the whole suite" do
      for file <- ["lib/core.ex", "apps/unknown/lib/core.ex", "apps/empty/lib/core.ex"] do
        assert TestSelection.narrow_to_app(:suite, file, @scopes) == :suite
      end

      assert TestSelection.narrow_to_app(:suite, "apps/core/lib/core.ex", %{}) == :suite
    end

    test "narrowing only affects suite runs, preserving coverage and no-coverage decisions" do
      for selection <- [
            TestSelection.files(["apps/web/test/web_test.exs"]),
            TestSelection.tests(["apps/web/test/web_test.exs"], ["test alpha"]),
            TestSelection.app(["apps/core/test"]),
            :no_coverage
          ] do
        assert TestSelection.narrow_to_app(selection, "apps/core/lib/core.ex", @scopes) ==
                 selection
      end
    end

    test "a staged run keeps the covering files and narrows its broad stage" do
      first = TestSelection.tests(["apps/web/test/web_test.exs"], ["test alpha"])

      assert TestSelection.narrow_to_app(
               TestSelection.staged(first),
               "apps/core/lib/core.ex",
               @scopes
             ) ==
               {:staged, {:files, ["apps/web/test/web_test.exs"]},
                {:app, ["apps/core/test", "apps/web/test"]}}
    end
  end

  describe "staged/1" do
    test "has its broad stage's shape, and names the stage a result's shape came from" do
      first = TestSelection.files(["test/a_test.exs"])
      staged = TestSelection.staged(first)

      assert TestSelection.shape(staged) == :suite
      assert TestSelection.decided_by(staged, :files) == first
      assert TestSelection.decided_by(staged, :suite) == :suite
      assert TestSelection.decided_by(first, :files) == first
    end

    test "takes only a narrow first stage" do
      # Through `apply/3`: the type checker rightly rejects these calls written out.
      for broad <- [:suite, {:app, ["apps/a/test"]}] do
        assert_raise FunctionClauseError, fn -> apply(TestSelection, :staged, [broad]) end
      end
    end
  end
end
