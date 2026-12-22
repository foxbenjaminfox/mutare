defmodule Mutare.Runner.CapsTest do
  use ExUnit.Case, async: true

  alias Mutare.Runner.Caps
  alias Mutare.TestSelection

  @times %{files: %{"test/a_test.exs" => 200, "test/b_test.exs" => 1_000}, run_ms: 20_000}
  # A probe of 22 s that ran tests for 20: a run that runs no test takes 2 s.
  @estimate Caps.estimate(22_000, @times, 3.0, 5_000)

  @a TestSelection.files(["test/a_test.exs"])
  @both TestSelection.files(["test/a_test.exs", "test/b_test.exs"])

  setup do
    caps = Caps.new(66_000, @estimate)
    %{caps: caps}
  end

  describe "selection_cap/2" do
    test "scales what a run runs beside its tests, and its files' times" do
      assert Caps.selection_cap(@estimate, @a) == 6_600
      assert Caps.selection_cap(@estimate, @both) == 9_600
    end

    test "a named selection is estimated as its files run whole" do
      tests =
        TestSelection.covering_tests([{"test/b_test.exs", [{"Elixir.BTest", "test one"}]}])

      assert Caps.selection_cap(@estimate, tests) == 9_000
    end

    test "is never below the floor" do
      estimate =
        Caps.estimate(1_000, %{files: %{"test/a_test.exs" => 10}, run_ms: 900}, 3.0, 5_000)

      assert Caps.selection_cap(estimate, @a) == 5_000
    end

    test "a probe that ran tests for longer than it took leaves no negative time" do
      estimate = Caps.estimate(500, %{files: %{"test/a_test.exs" => 2_000}, run_ms: 900}, 3.0, 1)
      assert Caps.selection_cap(estimate, @a) == 6_000
    end

    test "there is none for a file the probe did not time, or a selection that names none" do
      assert Caps.selection_cap(@estimate, TestSelection.files(["test/c_test.exs"])) == nil

      assert Caps.selection_cap(
               @estimate,
               TestSelection.files(["test/a_test.exs", "test/c_test.exs"])
             ) == nil

      assert Caps.selection_cap(@estimate, :suite) == nil
      assert Caps.selection_cap(@estimate, TestSelection.app(["apps/web/test"])) == nil
      assert Caps.selection_cap(nil, @a) == nil
    end
  end

  test "a probe that timed nothing gives no estimate" do
    assert Caps.estimate(22_000, nil, 3.0, 5_000) == nil
  end

  describe "cap/2" do
    test "is the selection's own, where it has one", %{caps: caps} do
      assert Caps.cap(caps, @a) == 6_600
      assert Caps.cap(caps, :suite) == 66_000
      assert Caps.cap(caps, TestSelection.files(["test/c_test.exs"])) == 66_000
    end

    test "is never above the run's" do
      caps = Caps.new(7_000, @estimate)
      assert Caps.cap(caps, @a) == 6_600
      assert Caps.cap(caps, @both) == 7_000
    end

    test "is the run's with no estimate" do
      assert Caps.cap(Caps.new(66_000), @a) == 66_000
    end
  end

  describe "possible/2" do
    test "is the selection's own cap and the run's, whether or not it fits", %{caps: caps} do
      assert Caps.possible(caps, @a) == [6_600, 66_000]
      Caps.loosen(caps, @a)
      assert Caps.possible(caps, @a) == [6_600, 66_000]
    end

    test "is the run's alone where the selection has no cap below it", %{caps: caps} do
      assert Caps.possible(caps, :suite) == [66_000]
      assert Caps.possible(Caps.new(7_000, @estimate), @both) == [7_000]
      assert Caps.possible(Caps.new(66_000), @a) == [66_000]
    end
  end

  describe "fits?/3" do
    test "a selection is asked about once, and one that fits keeps its cap", %{caps: caps} do
      assert Caps.fits?(caps, @a, fn -> true end)
      assert Caps.fits?(caps, @a, fn -> flunk("asked twice") end)
      assert Caps.cap(caps, @a) == 6_600
    end

    test "a selection that does not fit runs under the run's cap from then on", %{caps: caps} do
      refute Caps.fits?(caps, @a, fn -> false end)
      refute Caps.fits?(caps, @a, fn -> flunk("asked twice") end)
      assert Caps.cap(caps, @a) == 66_000
      assert Caps.cap(caps, @both) == 9_600
    end

    test "the answer is the invocation's: the names a selection runs are part of it", %{
      caps: caps
    } do
      one = TestSelection.covering_tests([{"test/a_test.exs", [{"Elixir.ATest", "test one"}]}])
      two = TestSelection.covering_tests([{"test/a_test.exs", [{"Elixir.ATest", "test two"}]}])

      refute Caps.fits?(caps, one, fn -> false end)
      assert Caps.cap(caps, one) == 66_000
      assert Caps.cap(caps, two) == 6_600
      assert Caps.cap(caps, @a) == 6_600
    end

    test "loosen/2 records the answer of a run that was itself the check", %{caps: caps} do
      assert Caps.loosen(caps, @a) == :ok
      refute Caps.fits?(caps, @a, fn -> flunk("asked after loosening") end)
      assert Caps.cap(caps, @a) == 66_000
    end

    test "where two checks disagree, the selection is loose", %{caps: caps} do
      parent = self()

      checking =
        Task.async(fn ->
          Caps.fits?(caps, @a, fn ->
            send(parent, :checking)

            receive do
              :fit -> true
            end
          end)
        end)

      assert_receive :checking, 2_000
      refute Caps.fits?(caps, @a, fn -> false end)
      send(checking.pid, :fit)
      refute Task.await(checking)
      assert Caps.cap(caps, @a) == 66_000
    end
  end
end
