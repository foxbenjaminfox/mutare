defmodule Mutare.Coverage.DumpTest do
  use ExUnit.Case, async: false

  # These tests own fixture tables, separate from the outer dogfood probe.
  @moduletag :tmp_dir

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Mutare.Coverage
  alias Mutare.Coverage.HelperTemplate, as: H

  @tables [
    H.agg_table(),
    H.attr_table(),
    H.unlabeled_table(),
    H.test_table(),
    H.wholefile_table(),
    H.runs_table(),
    H.suites_table()
  ]

  setup %{tmp_dir: dir} do
    for table <- @tables do
      :ets.new(table, [:named_table, :public, :set])
    end

    path = Path.join(dir, "dump.terms")
    saved = System.get_env(H.dump_path_env())
    System.put_env(H.dump_path_env(), path)

    on_exit(fn ->
      if saved,
        do: System.put_env(H.dump_path_env(), saved),
        else: System.delete_env(H.dump_path_env())
    end)

    %{path: path}
  end

  test "initialized tables with no hits produce valid empty coverage", %{path: path} do
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, coverage} = Coverage.read_dump(path, %{})
    assert coverage.aggregate == MapSet.new()
    assert coverage.by_file == %{}
    assert coverage.unlabeled == MapSet.new()
    assert coverage.by_test == %{}
    assert coverage.wholefile == MapSet.new()
    assert coverage.test_names == %{}
  end

  test "the dump names every test file the suite ran, with the app whose suite loaded it", %{
    path: path
  } do
    # The suite ending is the one running from the root, so its app directory is ".".
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, coverage} = Coverage.read_dump(path, %{})
    assert coverage.test_files[Path.relative_to_cwd(__ENV__.file)] == ["."]
  end

  test "a test module stays with the first suite to end after it loaded", %{path: path} do
    # An umbrella's earlier app claimed it; Mix requires a file once per VM, so no later
    # suite ran it, though its module is still loaded when that suite ends.
    :ets.insert(H.runs_table(), {__MODULE__, "apps/web"})
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, coverage} = Coverage.read_dump(path, %{})
    assert coverage.test_files[Path.relative_to_cwd(__ENV__.file)] == ["apps/web"]
  end

  test "the dump records the test directories each suite used, as Mix computes them", %{
    path: path
  } do
    # Mutare's mix.exs sets no test_paths:, so Mix runs test/; the helper's own call notes an
    # app with no test file, whose suite never ends to note it.
    :ets.insert(H.suites_table(), {"apps/empty", ["apps/empty/test"], :partial})
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, coverage} = Coverage.read_dump(path, %{})
    assert coverage.suites == %{"." => ["test"], "apps/empty" => ["apps/empty/test"]}
    assert coverage.unnarrowable == %{"apps/empty" => :partial}
  end

  # A narrowed umbrella run hands each test directory relative to the app. Mix matches load
  # filters against a file's spelling and deals `--partitions` out in sorted order.
  test "a suite is respelled where its spelling could change what a narrowed run loads or deals",
       %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "test"))
    abs = &inspect(Path.join(dir, &1))

    app_dir = fixture_app(dir)

    cases = [
      {~s{["test"]}, nil, false},
      {~s{["./test", "./spec"]}, nil, false},
      {"[#{abs.("test")}, #{abs.("spec")}]", nil, false},
      {"[#{abs.("test")}]", "[~r/_test\\.exs$/]", true},
      {~s{["./test"]}, "[~r/_test\\.exs$/]", true},
      {~s{["test", "spec"]}, "[~r/_test\\.exs$/]", false},
      {~s{["test", "./spec"]}, nil, true},
      {"[\"test\", #{abs.("spec")}]", nil, true},
      {~s{["spec/../test"]}, nil, false},
      {~s{["spec/../test"]}, "[~r/_test\\.exs$/]", true}
    ]

    for {{paths, filters, respelled?}, i} <- Enum.with_index(cases) do
      app = :"mutare_dump_respelled_#{i}"

      File.write!(Path.join(dir, "mix.exs"), """
      defmodule Mutare.DumpTest.Respelled#{i} do
        use Mix.Project

        def project,
          do: [app: #{inspect(app)}, version: "0.1.0", test_paths: #{paths}] ++
                if(#{inspect(filters != nil)}, do: [test_load_filters: #{filters || "nil"}], else: [])
      end
      """)

      Mix.Project.in_project(app, dir, fn _module -> assert :ok = H.note_suite() end)

      why = if respelled?, do: :respelled

      assert [{^app_dir, _dirs, ^why}] = :ets.lookup(H.suites_table(), app_dir),
             "test_paths: #{paths}, test_load_filters: #{inspect(filters)}"
    end
  end

  # A test alias may hand `mix test` a narrower path than the app's test paths. A narrowed
  # umbrella run hands the whole directory, so it would load what the suite left out.
  test "a suite is unnarrowable while it has left out a file its test paths hold, as Mix " <>
         "would load them",
       %{tmp_dir: dir} do
    write = fn rel ->
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, ":ok\n")
      path
    end

    unit = write.("spec/unit/a_test.exs")
    other = write.("spec/other/b_test.exs")
    # Neither is a file Mix loads: a helper, and a name the default load filter rejects.
    write.("spec/test_helper.exs")
    write.("spec/support/case.exs")

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Mutare.DumpTest.PartialProject do
      use Mix.Project
      def project, do: [app: :mutare_dump_partial, version: "0.1.0", test_paths: ["spec"]]
    end
    """)

    app_dir = fixture_app(dir)

    noted = fn ->
      Mix.Project.in_project(:mutare_dump_partial, dir, fn _module -> H.note_suite() end)
      [{^app_dir, _, why}] = :ets.lookup(H.suites_table(), app_dir)
      why
    end

    on_exit(fn -> Code.unrequire_files([unit, other]) end)

    assert noted.() == :partial
    Code.require_file(unit)
    assert noted.() == :partial
    Code.require_file(other)
    assert noted.() == nil
  end

  # Mix calls a function load filter once per file, in its task process. A second call from
  # the helper need not answer alike, so the helper calls none, and says that is why it
  # cannot tell which files a narrowed run would load.
  describe "a suite with a function load filter" do
    @describetag skip: not Version.match?(System.version(), ">= 1.19.0-0")

    test "is unnarrowable for that reason, whatever it loaded, and the function is not called",
         %{tmp_dir: dir} do
      files =
        for rel <- ~w(spec/a_test.exs spec/support/case.ex) do
          path = Path.join(dir, rel)
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, ":ok\n")
          path
        end

      app_dir = fixture_app(dir)
      on_exit(fn -> Code.unrequire_files(files) end)
      Enum.each(files, &Code.require_file/1)

      # Mix caches a project by its app, so each `mix.exs` names another. A regex beside the
      # function changes nothing: the function still decides for the files the regex refuses.
      for {filters, i} <- Enum.with_index(["", "~r/_test\\.exs$/, "]) do
        app = :"mutare_dump_function_filter_#{i}"

        File.write!(Path.join(dir, "mix.exs"), """
        defmodule Mutare.DumpTest.FunctionFilterProject#{i} do
          use Mix.Project

          def project do
            [
              app: #{inspect(app)},
              version: "0.1.0",
              test_paths: ["spec"],
              test_load_filters: [#{filters}fn _file -> raise "the helper called a load filter" end]
            ]
          end
        end
        """)

        Mix.Project.in_project(app, dir, fn _ -> assert :ok = H.note_suite() end)

        assert [{^app_dir, [_spec], :function_load_filter}] =
                 :ets.lookup(H.suites_table(), app_dir)
      end
    end
  end

  defp fixture_app(dir) do
    env = H.root_env()
    saved = System.get_env(env)
    System.put_env(env, Path.dirname(dir))
    on_exit(fn -> if saved, do: System.put_env(env, saved), else: System.delete_env(env) end)
    Path.basename(dir)
  end

  # Elixir 1.19 gave Mix `test_load_filters:` and a wider default `test_pattern`. An earlier Mix
  # loads every pattern match, so the filter default must not be applied on its behalf.
  test "the files a suite would load are chosen as the running Mix chooses them", %{tmp_dir: dir} do
    for rel <- ~w(spec/a_test.exs spec/b_spec.exs spec/support/case.ex spec/test_helper.exs) do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, ":ok\n")
    end

    files = fn config, load_filters? ->
      File.cd!(dir, fn -> config |> H.suite_files(["spec"], load_filters?) |> Enum.sort() end)
    end

    # The defaults agree across versions.
    assert files.([], true) == ["spec/a_test.exs"]
    assert files.([], false) == ["spec/a_test.exs"]

    # A custom pattern alone: 1.19 still filters by `_test.exs`, an earlier Mix loads each match.
    spec = [test_pattern: "*_spec.exs"]
    assert files.(spec, true) == []
    assert files.(spec, false) == ["spec/b_spec.exs"]

    # Load filters are read only by a Mix that has them.
    filtered = [test_load_filters: [~r/_spec\.exs$/, "spec/a_test.exs"]]
    assert files.(filtered, true) == ["spec/a_test.exs", "spec/b_spec.exs"]
    assert files.(filtered, false) == ["spec/a_test.exs"]
  end

  test "noting a suite whose table is gone records nothing and does not raise" do
    :ets.delete(H.suites_table())
    assert :ok = H.note_suite()
  end

  test "a false test_paths: is noted as Mix's default, as Mix reads it", %{tmp_dir: dir} do
    # `condition && ["spec"]` with the condition false: Mix's `||` falls back to `test/`.
    File.mkdir_p!(Path.join(dir, "test"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Mutare.DumpTest.FalseTestPathsProject do
      use Mix.Project
      def project, do: [app: :mutare_dump_false_test_paths, version: "0.1.0", test_paths: false]
    end
    """)

    Mix.Project.in_project(:mutare_dump_false_test_paths, dir, fn _module ->
      assert :ok = H.note_suite()
    end)

    assert :ets.lookup(H.suites_table(), ".") == [{".", ["test"], nil}]
  end

  test "the dump names the files of test modules loaded before recording began", %{path: path} do
    # The harness bootstrap notes them as it creates the tables; nothing they ran was recorded.
    :persistent_term.put(H.unrecorded_key(), {[__MODULE__], []})
    on_exit(fn -> :persistent_term.erase(H.unrecorded_key()) end)

    assert :ok = H.dump(:ignored_suite_result)
    file = Path.relative_to_cwd(__ENV__.file)
    assert (path |> File.read!() |> :erlang.binary_to_term()).unrecorded == [file]

    assert capture_log(fn ->
             assert {:error, {:unrecorded_tests, [^file]}} = Coverage.read_dump(path, %{})
           end) =~ "before any test helper Mutare wrapped"
  end

  test "the dump names the test helpers Mix required before recording began", %{path: path} do
    # A suite whose scripts define no test module still requires its helper first. Other
    # required files (one a mix.exs requires, say) are no sign of a suite.
    required = [Path.expand("apps/alpha/spec/test_helper.exs"), Path.expand("version.exs")]
    :persistent_term.put(H.unrecorded_key(), {[], required})
    on_exit(fn -> :persistent_term.erase(H.unrecorded_key()) end)

    assert :ok = H.dump(:ignored_suite_result)

    assert (path |> File.read!() |> :erlang.binary_to_term()).unrecorded ==
             ["apps/alpha/spec/test_helper.exs"]
  end

  test "namespaced ids are grouped by file in the dump and read back as runtime identities", %{
    path: path,
    test: test
  } do
    # Local id 1 in two files is two hits, even from one process.
    H.hit("lib/a.ex", [1, 2])
    H.hit("lib/b.ex", [1])
    assert :ok = H.dump(:ignored_suite_result)

    payload = path |> File.read!() |> :erlang.binary_to_term()

    assert Map.new(payload.aggregate, fn {namespace, ids} -> {namespace, Enum.sort(ids)} end) ==
             %{"lib/a.ex" => [1, 2], "lib/b.ex" => [1]}

    ids = [{"lib/a.ex", 1}, {"lib/a.ex", 2}, {"lib/b.ex", 1}]
    assert {:ok, coverage} = Coverage.read_dump(path)
    assert coverage.aggregate == MapSet.new(ids)
    assert coverage.by_file == %{Path.relative_to_cwd(__ENV__.file) => MapSet.new(ids)}
    assert coverage.by_test == Map.new(ids, &{&1, MapSet.new([Atom.to_string(test)])})

    # Each covering test with its module, under its file; and the file's test modules.
    this = {Atom.to_string(__MODULE__), Atom.to_string(test)}

    assert coverage.test_names == %{
             Path.relative_to_cwd(__ENV__.file) => Map.new(ids, &{&1, MapSet.new([this])})
           }

    assert Atom.to_string(__MODULE__) in coverage.test_modules[Path.relative_to_cwd(__ENV__.file)]
  end

  test "a case script without a Mix worker witness stays out of the census", %{path: path} do
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, coverage} = Coverage.read_dump(path)
    refute MapSet.member?(coverage.loaded_files, Path.relative_to_cwd(__ENV__.file))
  end

  test "recreated tables invalidate cached groups before the next dump", %{path: path} do
    hit = fn -> H.hit("lib/recreated.ex", [1, 2, 3]) end
    assert hit.()
    assert hit.()

    for table <- @tables do
      :ets.delete(table)
      :ets.new(table, [:named_table, :public, :set])
    end

    assert hit.()
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, coverage} = Coverage.read_dump(path)
    assert coverage.aggregate == MapSet.new(for id <- 1..3, do: {"lib/recreated.ex", id})
    assert map_size(coverage.by_test) == 3
  end

  for table <- @tables do
    @tag missing_table: table
    test "missing #{table} invalidates coverage and replaces any earlier dump", %{
      path: path,
      missing_table: table
    } do
      H.hit([1])
      assert :ok = H.dump(:ignored_suite_result)
      assert {:ok, coverage} = Coverage.read_dump(path)
      assert MapSet.member?(coverage.aggregate, 1)

      :ets.delete(table)
      assert :ok = H.dump(:ignored_suite_result)

      assert capture_log(fn ->
               assert {:error, {:missing_coverage_table, ^table}} = Coverage.read_dump(path)
             end) =~ "falling back to run-all"
    end
  end
end
