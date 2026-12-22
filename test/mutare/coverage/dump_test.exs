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
    H.suites_table()
  ]

  @census H.runtime(:fixture).selected_table
  @this_file Path.relative_to_cwd(__ENV__.file)

  setup %{tmp_dir: dir} do
    # These fixture suites are unpartitioned even under `mix test --partitions`.
    if partition = System.get_env("MIX_TEST_PARTITION") do
      System.delete_env("MIX_TEST_PARTITION")
      on_exit(fn -> System.put_env("MIX_TEST_PARTITION", partition) end)
    end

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

  describe "as a formatter of the suite" do
    setup do
      :ets.new(H.times_table(), [:named_table, :public, :set])
      :ok
    end

    defp cast(event, state) do
      assert {:noreply, state} = H.handle_cast(event, state)
      state
    end

    test "the dump holds each test file's module times and the suite's run time", %{path: path} do
      assert {:ok, state} = H.init([])

      # A parameterized module runs once per parameter, possibly at once.
      state = cast({:module_started, %{name: __MODULE__}}, state)
      state = cast({:module_started, %{name: __MODULE__}}, state)
      Process.sleep(20)
      state = cast({:module_finished, %{name: __MODULE__}}, state)
      state = cast({:module_finished, %{name: __MODULE__}}, state)
      # One that never started, a module no file defines, and an event of no interest.
      state = cast({:module_finished, %{name: Unstarted}}, state)
      state = cast({:module_started, %{name: :no_such_module}}, state)
      state = cast({:module_finished, %{name: :no_such_module}}, state)
      state = cast({:test_started, %{}}, state)
      # An umbrella runs one suite per app.
      state = cast({:suite_finished, %{run: 30_000, async: nil, load: 5_000}}, state)
      _state = cast({:suite_finished, %{run: 12_999, async: 1, load: nil}}, state)

      assert :ok = H.dump(:ignored_suite_result)
      assert {:ok, %Coverage{times: times}} = Coverage.read_dump(path, %{})
      assert %{files: %{@this_file => ms}, run_ms: 42} = times
      assert map_size(times.files) == 1
      assert ms >= 40
    end

    test "a run whose formatters never included the helper is not timed", %{path: path} do
      assert :ok = H.dump(:ignored_suite_result)
      assert {:ok, %Coverage{times: nil}} = Coverage.read_dump(path, %{})
    end
  end

  test "without the times table, an event is dropped and the dump is untimed", %{path: path} do
    assert {:noreply, _} = H.handle_cast({:suite_finished, %{run: 1_000}}, %{})
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, %Coverage{times: nil}} = Coverage.read_dump(path, %{})
  end

  describe "with a census of the test files Mix loaded" do
    setup do
      # What the helper's tracer fills as Mix requires each test file.
      :ets.new(@census, [:named_table, :public, :set])
      :ok
    end

    test "the dump names each test file with the app whose suite loaded it", %{path: path} do
      :ets.insert(@census, {@this_file, "apps/web"})
      assert :ok = H.dump(:ignored_suite_result)
      assert {:ok, coverage} = Coverage.read_dump(path, %{})
      assert coverage.loaded_files == %{@this_file => "apps/web"}
    end

    test "the tracer notes a file Mix's worker starts, with the working directory" do
      mix = self()
      :persistent_term.put(H.runtime(:fixture).mix_pid_key, mix)
      on_exit(fn -> :persistent_term.erase(H.runtime(:fixture).mix_pid_key) end)
      file = Path.expand("some_test.exs", File.cwd!())

      # The parallel compiler's worker, as it notes itself before requiring its file.
      worker = fn given, started ->
        Task.await(
          Task.async(fn ->
            Process.put(:elixir_compiler_info, {mix, self()})
            Process.put(:elixir_compiler_file, given)
            H.trace(:start, %{file: started})
          end)
        )
      end

      # A script the worker's file loads starts under another name.
      assert :ok = worker.(file, Path.expand("loaded_by_it.exs", File.cwd!()))
      assert :ets.tab2list(@census) == []

      assert :ok = worker.(file, file)
      assert :ets.tab2list(@census) == [{"some_test.exs", "."}]
    end

    test "a hit from a suite that included :skip keeps its file whole", %{
      test: name,
      path: path
    } do
      # Names would replace the include of the suite that loaded the file. Another app's
      # include says nothing of this file's suite, unless no suite is known to have loaded it.
      suite = &%{dirs: [], inherited: [], only_ids?: false, reason: nil, include_skip?: &1}
      :ets.insert(H.attr_table(), {{__MODULE__, 7}})
      :ets.insert(H.test_table(), {{__MODULE__, name, 7}})

      for {loaded_by, web_skips?, other_skips?, whole?} <- [
            {"apps/web", false, false, false},
            {"apps/web", true, false, true},
            {"apps/web", false, true, false},
            {nil, false, false, false},
            {nil, false, true, true}
          ] do
        :ets.delete_all_objects(@census)
        if loaded_by, do: :ets.insert(@census, {@this_file, loaded_by})
        :ets.insert(H.suites_table(), {"apps/web", suite.(web_skips?)})
        :ets.insert(H.suites_table(), {"apps/other", suite.(other_skips?)})
        assert :ok = H.dump(:ignored_suite_result)
        assert {:ok, coverage} = Coverage.read_dump(path)

        assert {loaded_by, web_skips?, other_skips?, MapSet.member?(coverage.wholefile, 7)} ==
                 {loaded_by, web_skips?, other_skips?, whole?}
      end
    end
  end

  test "the dump records the test directories each suite used, as Mix computes them", %{
    path: path
  } do
    # Mutare's mix.exs sets no test_paths:, so Mix runs test/; the helper's own call notes an
    # app with no test file, whose suite never ends to note it.
    empty = %{
      dirs: ["apps/empty/test"],
      inherited: [],
      only_ids?: false,
      reason: :respelled,
      include_skip?: false
    }

    :ets.insert(H.suites_table(), {"apps/empty", empty})
    assert :ok = H.dump(:ignored_suite_result)
    assert {:ok, coverage} = Coverage.read_dump(path, %{})
    assert coverage.suites == %{"." => ["test"], "apps/empty" => ["apps/empty/test"]}
    assert coverage.unnarrowable == %{"apps/empty" => :respelled}
  end

  test "the helpers of one suite, and its end, note it alike" do
    assert :ok = H.note_suite()
    assert :ok = H.note_suite()
    assert [{".", %{dirs: ["test"], reason: nil}}] = :ets.lookup(H.suites_table(), ".")
  end

  test "a changed spelling matters where load filters are asked about it", %{tmp_dir: dir} do
    test_dir = Path.join(dir, "test")
    spec_dir = Path.join(dir, "spec")
    File.mkdir_p!(test_dir)
    app_dir = fixture_app(dir)
    load = [test_load_filters: [~r/_test\.exs$/]]
    ignore = [test_ignore_filters: [Path.join(test_dir, "resource.exs")]]

    cases = [
      {["test"], [], false},
      {["./test", "./spec"], [], false},
      {[test_dir, spec_dir], [], false},
      {[test_dir], load, true},
      {["./test"], load, true},
      {["test", "spec"], load, false},
      {["test", "./spec"], load, true},
      # Without load filters nothing that decides what loads reads the spelling.
      {["test", "./spec"], [], false},
      {["test", spec_dir], [], false},
      {["spec/../test"], [], false},
      {["spec/../test"], load, true},
      # An ignore filter decides only whether Mix warns.
      {[test_dir], ignore, false},
      {[test_dir], [elixirc_paths: [Path.join(test_dir, "support")]], false}
    ]

    for {{paths, filters, respelled?}, i} <- Enum.with_index(cases) do
      app = :"mutare_dump_respelled_#{i}"
      config = [app: app, version: "0.1.0", test_paths: paths] ++ filters

      File.write!(Path.join(dir, "mix.exs"), """
      defmodule Mutare.DumpTest.Respelled#{i} do
        use Mix.Project
        def project, do: #{inspect(config)}
      end
      """)

      Mix.Project.in_project(app, dir, fn _module -> assert :ok = H.note_suite() end)

      why = if respelled?, do: :respelled

      assert [{^app_dir, %{reason: ^why}}] = :ets.lookup(H.suites_table(), app_dir),
             inspect(config)
    end
  end

  # Mix hands a load filter each file as its test path spells it, a function included. A
  # narrowed run spells an app-relative path as the suite did, so the function answers
  # alike; any other spelling changes what it is asked. The helper never calls it.
  test "a function load filter costs the narrowing only where the spelling changes", %{
    tmp_dir: dir
  } do
    app_dir = fixture_app(dir)
    File.mkdir_p!(Path.join(dir, "spec"))

    for {path, why, i} <- [
          {~S|"spec"|, nil, 0},
          {~S|Path.expand("spec", __DIR__)|, :respelled, 1}
        ] do
      app = :"mutare_dump_function_filter_#{i}"

      File.write!(Path.join(dir, "mix.exs"), """
      defmodule Mutare.DumpTest.FunctionFilterProject#{i} do
        use Mix.Project

        def project do
          [
            app: #{inspect(app)},
            version: "0.1.0",
            test_paths: [#{path}],
            test_load_filters: [fn _file -> raise "the helper called a load filter" end]
          ]
        end
      end
      """)

      Mix.Project.in_project(app, dir, fn _ -> assert :ok = H.note_suite() end)
      assert [{^app_dir, %{reason: ^why}}] = :ets.lookup(H.suites_table(), app_dir)
    end
  end

  defp fixture_app(dir) do
    env = H.root_env()
    saved = System.get_env(env)
    System.put_env(env, Path.dirname(dir))
    on_exit(fn -> if saved, do: System.put_env(env, saved), else: System.delete_env(env) end)
    Path.basename(dir)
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

    assert [{".", %{dirs: ["test"], reason: nil}}] = :ets.lookup(H.suites_table(), ".")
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
    assert coverage.loaded_files == %{}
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
