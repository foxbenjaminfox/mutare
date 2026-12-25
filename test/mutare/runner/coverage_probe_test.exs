defmodule Mutare.Runner.CoverageProbeTest do
  use ExUnit.Case, async: true

  alias Mutare.Runner.CoverageProbe
  alias Mutare.{Schema, Site}

  describe "cap/2" do
    test "allows for recording in a hot loop and floors the budget for small suites" do
      # Two million calls through 100 sites took 44 s to record. The old default
      # of 30× the 1.14 s idle baseline stopped the probe at 34.2 s.
      assert CoverageProbe.cap(1_140, nil) == 273_600
      assert CoverageProbe.cap(100, nil) == 100_000
    end

    test "only an explicit probe timeout caps a probe that runs first" do
      assert CoverageProbe.cap(nil, nil) == nil
      assert CoverageProbe.cap(nil, 500) == 500
      assert CoverageProbe.cap(1_140, 500) == 500
    end
  end

  # A coverage dump shaped exactly as `Mutare.Coverage.read_dump/1` returns (MapSets throughout).
  defp coverage(fields) do
    names =
      fields[:test_names] ||
        Map.new(fields[:by_file] || %{}, fn {file, ids} ->
          {file, Map.take(fields[:by_test] || %{}, ids)}
        end)

    # A file's tests are those of the one module named after it.
    test_names =
      Map.new(names, fn {file, by_id} ->
        {file, Map.new(by_id, fn {id, names} -> {id, MapSet.new(names, &{module(file), &1})} end)}
      end)

    # Each covering file's exclusions are known, and it has none, unless the test says.
    excluded =
      Map.new(
        fields[:excluded] || Map.new(fields[:by_file] || %{}, fn {file, _} -> {file, []} end),
        fn
          {file, names} when is_list(names) -> {file, MapSet.new(names)}
          {file, miscounted} -> {file, miscounted}
        end
      )

    %{
      aggregate: MapSet.new(fields[:aggregate] || []),
      by_file: Map.new(fields[:by_file] || %{}, fn {f, ids} -> {f, MapSet.new(ids)} end),
      unlabeled: MapSet.new(fields[:unlabeled] || []),
      by_test: Map.new(fields[:by_test] || %{}, fn {id, names} -> {id, MapSet.new(names)} end),
      test_names: test_names,
      wholefile: MapSet.new(fields[:wholefile] || []),
      excluded: excluded
    }
  end

  # `test/a_test.exs` holds `ATest`.
  defp module(file), do: "Elixir." <> Macro.camelize(Path.basename(file, ".exs"))

  defp schema(ids, file \\ "lib/a.ex"),
    do: %Schema{sites: Enum.map(ids, &%Site{id: &1, file: file})}

  defp loaded_files(n), do: Map.new(for i <- 1..n, do: {"test/t#{i}_test.exs", "."})

  describe "select/3 — :tests mode narrows to covering test cases" do
    test "a narrowable id selects covering files and test names" do
      cov =
        coverage(
          aggregate: [1],
          by_file: %{"test/a_test.exs" => [1]},
          by_test: %{1 => ["test alpha", "test beta"]}
        )

      assert {:selective,
              %{
                1 =>
                  {:tests, ["test/a_test.exs"],
                   [
                     {"test/a_test.exs",
                      [{"Elixir.ATest", "test alpha"}, {"Elixir.ATest", "test beta"}]}
                   ]}
              }} =
               CoverageProbe.select(:tests, schema([1]), cov)
    end

    test "narrowing unions files and names across the modules that covered a shared-lib id" do
      cov =
        coverage(
          aggregate: [7],
          by_file: %{"test/a_test.exs" => [7], "test/b_test.exs" => [7]},
          test_names: %{
            "test/a_test.exs" => %{7 => ["test shared"]},
            "test/b_test.exs" => %{7 => ["test in b", "test shared"]}
          }
        )

      assert {:selective,
              %{
                7 =>
                  {:tests, ["test/a_test.exs", "test/b_test.exs"],
                   [
                     {"test/a_test.exs", [{"Elixir.ATest", "test shared"}]},
                     {"test/b_test.exs",
                      [{"Elixir.BTest", "test in b"}, {"Elixir.BTest", "test shared"}]}
                   ]}
              }} =
               CoverageProbe.select(:tests, schema([7]), cov)
    end

    # A name is one filter over every file Mix is given, and it wins over an excluded tag: the
    # excluded test would run under the mutant, though no run with no mutant ever ran it.
    test "a name an excluded test shares, in any covering file, keeps the covering files whole" do
      fields = [
        aggregate: [7],
        by_file: %{"test/a_test.exs" => [7], "test/b_test.exs" => [7]},
        test_names: %{
          "test/a_test.exs" => %{7 => ["test shared"]},
          "test/b_test.exs" => %{7 => ["test in b"]}
        }
      ]

      whole = {:files, ["test/a_test.exs", "test/b_test.exs"]}
      select = &CoverageProbe.select(:tests, schema([7]), coverage(fields ++ [excluded: &1]))

      # In another file of the selection, or another module of the same file.
      for file <- ["test/a_test.exs", "test/b_test.exs"] do
        other = hd(["test/a_test.exs", "test/b_test.exs"] -- [file])
        excluded = %{file => ["test shared"], other => []}
        assert {:selective, %{7 => ^whole}} = select.(excluded)
      end

      # An excluded test no covering test shares a name with is left out either way.
      unrelated = %{"test/a_test.exs" => ["test other"], "test/b_test.exs" => []}
      assert {:selective, %{7 => {:tests, _files, _names}}} = select.(unrelated)
    end

    test "a covering file of a suite that did not add up keeps the covering files whole" do
      cov =
        coverage(
          aggregate: [1],
          by_file: %{"test/a_test.exs" => [1], "test/b_test.exs" => [1]},
          by_test: %{1 => ["test alpha"]},
          excluded: %{"test/a_test.exs" => [], "test/b_test.exs" => {:miscounted, 3, 2}}
        )

      assert {:selective, %{1 => {:files, ["test/a_test.exs", "test/b_test.exs"]}}} =
               CoverageProbe.select(:tests, schema([1]), cov)
    end

    test "unknown_exclusions/1 counts the test files not known, and names each miscount once" do
      coverage = fn excluded ->
        %Mutare.Coverage{
          aggregate: MapSet.new(),
          by_file: %{},
          unlabeled: MapSet.new(),
          by_test: %{},
          wholefile: MapSet.new(),
          test_names: %{},
          loaded_files: Map.new(for name <- ~w(a b c d), do: {"test/#{name}_test.exs", "."}),
          test_modules: %{},
          suites: %{},
          times: nil,
          unnarrowable: %{},
          excluded: excluded
        }
      end

      known = for name <- ~w(a b c d), into: %{}, do: {"test/#{name}_test.exs", MapSet.new()}
      assert CoverageProbe.unknown_exclusions(coverage.(known)) == %{test_files: 0, miscounts: []}
      assert CoverageProbe.unknown_exclusions(nil) == %{test_files: 0, miscounts: []}

      # `a` is known, `b` and `c` are of one suite that did not add up, `d` was not read.
      mixed = %{
        "test/a_test.exs" => MapSet.new(["test x"]),
        "test/b_test.exs" => {:miscounted, 3, 2},
        "test/c_test.exs" => {:miscounted, 3, 2}
      }

      assert CoverageProbe.unknown_exclusions(coverage.(mixed)) ==
               %{test_files: 3, miscounts: [{3, 2}]}
    end

    test "a covering file whose exclusions are not known keeps the covering files whole" do
      cov =
        coverage(
          aggregate: [1],
          by_file: %{"test/a_test.exs" => [1], "test/b_test.exs" => [1]},
          by_test: %{1 => ["test alpha"]},
          excluded: %{"test/a_test.exs" => []}
        )

      assert {:selective, %{1 => {:files, ["test/a_test.exs", "test/b_test.exs"]}}} =
               CoverageProbe.select(:tests, schema([1]), cov)
    end

    test "an id with a non-narrowable (setup_all/on_exit) attribution keeps its whole covering files" do
      cov =
        coverage(
          aggregate: [2],
          by_file: %{"test/a_test.exs" => [2]},
          by_test: %{2 => ["test alpha"]},
          wholefile: [2]
        )

      # Even though a per-test name exists, the whole-file attribution forbids narrowing.
      assert {:selective, %{2 => {:files, ["test/a_test.exs"]}}} =
               CoverageProbe.select(:tests, schema([2]), cov)
    end

    test "an unlabeled id runs its covering tests first, then the whole suite" do
      cov =
        coverage(
          aggregate: [3],
          by_file: %{"test/a_test.exs" => [3]},
          by_test: %{3 => ["test alpha"]},
          unlabeled: [3]
        )

      assert {:selective, %{3 => {:staged, {:files, ["test/a_test.exs"]}, :suite}}} =
               CoverageProbe.select(:tests, schema([3]), cov)
    end

    test "an unlabeled id runs the whole suite outright when its first stage would not be small" do
      cov =
        coverage(
          aggregate: [3],
          by_file: %{"test/a_test.exs" => [3], "test/b_test.exs" => [3]},
          by_test: %{3 => ["test alpha"]},
          unlabeled: [3]
        )

      selection = CoverageProbe.select(:tests, schema([3]), cov)

      # Two covering files of seven is more than a quarter; of eight, it is not. With no
      # test files known, nothing is staged.
      assert {:selective, %{3 => :suite}} =
               CoverageProbe.scoped(selection, schema([3]), %{}, loaded_files(7))

      assert {:selective, %{3 => {:staged, _, :suite}}} =
               CoverageProbe.scoped(selection, schema([3]), %{}, loaded_files(8))

      assert {:selective, %{3 => :suite}} =
               CoverageProbe.scoped(selection, schema([3]), %{}, MapSet.new())
    end

    test "an umbrella measures the first stage against the app its broad stage runs" do
      cov =
        coverage(
          aggregate: [3],
          by_file: %{"apps/core/test/a_test.exs" => [3]},
          by_test: %{3 => ["test alpha"]},
          unlabeled: [3]
        )

      schema = schema([3], "apps/core/lib/core.ex")
      selection = CoverageProbe.select(:tests, schema, cov)
      scopes = %{core: ["apps/core/test"]}

      core = for i <- 1..2, do: "apps/core/test/c#{i}_test.exs"
      admin = for i <- 1..20, do: "apps/admin/test/a#{i}_test.exs"

      census = fn core, admin ->
        Map.merge(Map.new(core, &{&1, "apps/core"}), Map.new(admin, &{&1, "apps/admin"}))
      end

      # One file of the app's two is half of what the broad stage runs, though not of the
      # umbrella's twenty-two: the app's run alone decides.
      assert {:selective, %{3 => {:app, ["apps/core/test"]}}} =
               CoverageProbe.scoped(selection, schema, scopes, census.(core, admin))

      core = for i <- 1..4, do: "apps/core/test/c#{i}_test.exs"

      assert {:selective, %{3 => {:staged, {:files, _}, {:app, ["apps/core/test"]}}}} =
               CoverageProbe.scoped(selection, schema, scopes, census.(core, admin))
    end

    test "both modes stage whole files for mixed setup, named and unlabeled hits" do
      cov =
        coverage(
          aggregate: [3],
          by_file: %{"test/a_test.exs" => [3]},
          by_test: %{3 => ["test alpha"]},
          wholefile: [3],
          unlabeled: [3]
        )

      staged = {:staged, {:files, ["test/a_test.exs"]}, :suite}
      assert {:selective, %{3 => ^staged}} = CoverageProbe.select(:tests, schema([3]), cov)

      assert {:selective, %{3 => ^staged}} =
               CoverageProbe.select(:coverage, schema([3]), cov)
    end

    test "an id covered only from an unlabeled process runs the whole suite" do
      cov = coverage(aggregate: [3], unlabeled: [3])

      assert {:selective, %{3 => :suite}} = CoverageProbe.select(:tests, schema([3]), cov)
      assert {:selective, %{3 => :suite}} = CoverageProbe.select(:coverage, schema([3]), cov)
    end

    test ":full keeps known covering files for app narrowing" do
      cov =
        coverage(
          aggregate: [3],
          by_file: %{"test/a_test.exs" => [3]},
          by_test: %{3 => ["test alpha"]},
          unlabeled: [3]
        )

      selection = CoverageProbe.select(:full, schema([3]), cov)
      assert {:selective, %{3 => {:suite, ["test/a_test.exs"]}}} = selection
      assert CoverageProbe.broad_runs?(selection)
      assert CoverageProbe.broad_ids(selection) == MapSet.new([3])
      assert CoverageProbe.summarize(selection).suite == 1
    end

    test "a covered id with no per-test names falls back to whole covering files" do
      cov = coverage(aggregate: [4], by_file: %{"test/a_test.exs" => [4]}, by_test: %{})

      assert {:selective, %{4 => {:files, ["test/a_test.exs"]}}} =
               CoverageProbe.select(:tests, schema([4]), cov)
    end

    test "an id that never ran is :no_coverage" do
      cov = coverage(aggregate: [1], by_file: %{"test/a_test.exs" => [1]})

      assert {:selective, %{9 => :no_coverage}} = CoverageProbe.select(:tests, schema([9]), cov)
    end

    test "an empty per-test name set retains whole covering files" do
      cov = coverage(aggregate: [1], by_file: %{"test/a_test.exs" => [1]}, by_test: %{1 => []})

      assert {:selective, %{1 => {:files, ["test/a_test.exs"]}}} =
               CoverageProbe.select(:tests, schema([1]), cov)
    end

    test "a covered id without file attribution explicitly selects the suite" do
      cov = coverage(aggregate: [1], by_test: %{1 => ["test alpha"]})

      for mode <- [:tests, :coverage, :full] do
        assert CoverageProbe.select(mode, schema([1]), cov) == {:selective, %{1 => :suite}}
      end
    end

    test "a valid empty aggregate skips every mutant in every selection mode" do
      for mode <- [:tests, :coverage, :full] do
        selection = CoverageProbe.select(mode, schema([1, 2]), coverage([]))
        assert selection == {:selective, %{1 => :no_coverage, 2 => :no_coverage}}

        assert CoverageProbe.summarize(selection) ==
                 %{
                   tests: 0,
                   files: 0,
                   suite: 0,
                   staged: 0,
                   no_coverage: 2,
                   run_all?: false,
                   degrade: nil
                 }

        refute CoverageProbe.broad_runs?(selection)
        assert CoverageProbe.broad_ids(selection) == MapSet.new()
      end
    end
  end

  describe "select/3 — :coverage and :full are unchanged by the per-test data" do
    test ":coverage stages an unlabeled id's covering files ahead of the whole suite" do
      cov =
        coverage(
          aggregate: [3],
          by_file: %{"test/a_test.exs" => [3]},
          by_test: %{3 => ["test alpha"]},
          unlabeled: [3]
        )

      assert {:selective, %{3 => {:staged, {:files, ["test/a_test.exs"]}, :suite}}} =
               CoverageProbe.select(:coverage, schema([3]), cov)

      # `:full` stages nothing, and keeps the covering files for app narrowing.
      assert {:selective, %{3 => {:suite, ["test/a_test.exs"]}}} =
               CoverageProbe.select(:full, schema([3]), cov)
    end

    test ":coverage runs whole covering files, ignoring by_test" do
      cov =
        coverage(
          aggregate: [1],
          by_file: %{"test/a_test.exs" => [1]},
          by_test: %{1 => ["test alpha"]}
        )

      assert {:selective, %{1 => {:files, ["test/a_test.exs"]}}} =
               CoverageProbe.select(:coverage, schema([1]), cov)
    end

    test ":full runs the whole suite for any covered id" do
      cov = coverage(aggregate: [1], by_test: %{1 => ["test alpha"]})

      assert {:selective, %{1 => :suite}} = CoverageProbe.select(:full, schema([1]), cov)
    end
  end

  describe "route/2" do
    test "widens to the whole suite each file-level outcome naming an unroutable file" do
      routable? = &String.starts_with?(&1, "apps/")

      selection =
        {:selective,
         %{
           1 => {:files, ["apps/core/test/a_test.exs"]},
           2 => {:files, ["apps/core/test/a_test.exs", "shared/b_test.exs"]},
           3 => {:tests, ["shared/b_test.exs"], ["test b"]},
           4 => {:tests, ["apps/core/test/a_test.exs"], ["test a"]},
           5 => :suite,
           6 => :no_coverage
         }}

      assert CoverageProbe.route(selection, routable?) ==
               {{:selective,
                 %{
                   1 => {:files, ["apps/core/test/a_test.exs"]},
                   2 => {:suite, ["apps/core/test/a_test.exs", "shared/b_test.exs"]},
                   3 => {:suite, ["shared/b_test.exs"]},
                   4 => {:tests, ["apps/core/test/a_test.exs"], ["test a"]},
                   5 => :suite,
                   6 => :no_coverage
                 }}, 2}
    end

    test "a staged run loses a first stage Mix cannot run by path, and widens nothing" do
      routable? = &String.starts_with?(&1, "apps/")
      routed = {:staged, {:files, ["apps/core/test/a_test.exs"]}, :suite}
      unrouted = {:staged, {:files, ["shared/b_test.exs"]}, :suite}

      # The files stay with the whole-suite run: an app's scope must still hold them.
      assert CoverageProbe.route({:selective, %{1 => routed, 2 => unrouted}}, routable?) ==
               {{:selective, %{1 => routed, 2 => {:suite, ["shared/b_test.exs"]}}}, 0}
    end

    test "run-all passes through" do
      run_all = {:run_all, %{cause: :probe_failed, exit_status: 2}}
      assert CoverageProbe.route(run_all, fn _ -> false end) == {run_all, 0}
    end
  end

  describe "summarize/1" do
    test "run-all carries no per-mutant counts, and the reason it degraded" do
      degrade = %{cause: :probe_failed, exit_status: 1}

      assert CoverageProbe.summarize({:run_all, degrade}) ==
               %{
                 tests: 0,
                 files: 0,
                 suite: 0,
                 staged: 0,
                 no_coverage: 0,
                 run_all?: true,
                 degrade: degrade
               }
    end

    test "a selective selection counts each run shape apart from no-coverage" do
      selection =
        {:selective,
         %{
           1 => :suite,
           2 => {:files, ["test/a_test.exs"]},
           3 => :no_coverage,
           4 => {:tests, ["test/b_test.exs"], ["test alpha"]},
           5 => :no_coverage,
           6 => {:staged, {:files, ["test/a_test.exs"]}, :suite}
         }}

      # A staged run is a whole-suite run, counted apart as well.
      assert CoverageProbe.summarize(selection) ==
               %{
                 tests: 1,
                 files: 1,
                 suite: 2,
                 staged: 1,
                 no_coverage: 2,
                 run_all?: false,
                 degrade: nil
               }
    end

    test "an all-covered selection reports zero no-coverage" do
      selection = {:selective, %{1 => :suite, 2 => :suite}}

      assert CoverageProbe.summarize(selection) ==
               %{
                 tests: 0,
                 files: 0,
                 suite: 2,
                 staged: 0,
                 no_coverage: 0,
                 run_all?: false,
                 degrade: nil
               }
    end
  end

  describe "broad_ids/1" do
    test "names the whole-suite mutants of a selective selection, or :all under run-all" do
      selection =
        {:selective,
         %{
           1 => :suite,
           2 => {:files, ["test/a_test.exs"]},
           3 => :no_coverage,
           4 => :suite,
           5 => {:staged, {:files, ["test/a_test.exs"]}, :suite},
           6 => {:app, ["apps/a/test"]}
         }}

      assert CoverageProbe.broad_ids(selection) == MapSet.new([1, 4, 5, 6])
      assert CoverageProbe.broad_runs?(selection)

      run_all = {:run_all, %{cause: :probe_timed_out, cap_ms: 1_000}}
      assert CoverageProbe.broad_ids(run_all) == :all
      assert CoverageProbe.broad_runs?(run_all)
    end
  end

  describe "scoped/4" do
    test "narrows each whole-suite run to its mutant's umbrella app" do
      schema = %Schema{
        sites: [%Site{id: 1, file: "apps/core/lib/core.ex"}, %Site{id: 2, file: "lib/root.ex"}]
      }

      selection = {:selective, %{1 => :suite, 2 => :suite}}
      scopes = %{core: ["apps/core/test"]}

      assert CoverageProbe.scoped(selection, schema, scopes, MapSet.new()) ==
               {:selective, %{1 => {:app, ["apps/core/test"]}, 2 => :suite}}

      run_all = {:run_all, %{cause: :probe_timed_out, cap_ms: 1_000}}
      assert CoverageProbe.scoped(run_all, schema, scopes, MapSet.new()) == run_all
    end
  end
end
