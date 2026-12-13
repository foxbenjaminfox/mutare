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
    H.wholefile_table()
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
    refute MapSet.member?(coverage.test_files, Path.relative_to_cwd(__ENV__.file))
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
