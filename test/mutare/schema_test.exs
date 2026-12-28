defmodule Mutare.SchemaTest do
  use ExUnit.Case, async: true

  alias Mutare.{Options, Schema}
  alias Mutare.Run.Context

  defmodule ObservedMutator do
    @behaviour Mutare.Mutator

    @impl true
    def name, do: :observed

    @impl true
    def mutate({:+, meta, [left, right]}, %{opts: opts}) do
      send(Keyword.fetch!(opts, :observer), :offered)
      [{:-, meta, [left, right]}]
    end

    def mutate(_node, _context), do: :skip
  end

  defmodule DriftingMutator do
    @behaviour Mutare.Mutator

    @key {__MODULE__, :calls}

    @impl Mutare.Mutator
    def name, do: :drifting

    @impl Mutare.Mutator
    def mutate({:+, meta, [left, right]}) do
      calls = :persistent_term.get(@key, 0)
      :persistent_term.put(@key, calls + 1)

      case calls do
        0 -> [{:-, meta, [left, right]}]
        _ -> [{:-, meta, [left, right]}, {:*, meta, [left, right]}]
      end
    end

    def mutate(_node), do: :skip

    def reset, do: :persistent_term.put(@key, 0)
    def clear, do: :persistent_term.erase(@key)
  end

  # `DriftingMutator`'s attribution twin: it produces one mutation every pass, but names a
  # different report location each time — the carrier `+` node on the first call (the count pass),
  # the right operand's own line on later ones (the render pass). Mutant counts never disagree, so
  # `verify_count!/3` sees nothing; a `--line` run's emitted slice and reported slice come apart.
  # The call counter is keyed by the left operand's name, so concurrent tests each drift their own
  # source rather than sharing one global count.
  defmodule DriftingLineMutator do
    @behaviour Mutare.Mutator

    alias Mutare.Mutator.Mutation

    @impl Mutare.Mutator
    def name, do: :drifting_line

    @impl Mutare.Mutator
    def mutate({:+, meta, [{var, _, _} = left, right]}) do
      key = key(var)
      calls = :persistent_term.get(key, 0)
      :persistent_term.put(key, calls + 1)
      mutated = {:-, meta, [left, right]}

      case calls do
        0 -> [mutated]
        _ -> [Mutation.new(mutated, attribution: Mutation.at(right, left))]
      end
    end

    def mutate(_node), do: :skip

    def reset(var), do: :persistent_term.put(key(var), 0)
    def clear(var), do: :persistent_term.erase(key(var))

    defp key(var), do: {__MODULE__, var}
  end

  defmodule ExitingMutator do
    @behaviour Mutare.Mutator

    @impl Mutare.Mutator
    def name, do: :exiting

    @impl Mutare.Mutator
    def mutate({:+, _meta, [_left, _right]}), do: exit(:mutare_schema_test_exit)
    def mutate(_node), do: :skip
  end

  # A mutator with a bug of its own: it re-parses text that is not Elixir.
  defmodule ReparsingMutator do
    @behaviour Mutare.Mutator

    @impl Mutare.Mutator
    def name, do: :reparsing

    @impl Mutare.Mutator
    def mutate({:+, _meta, [_left, _right]}), do: Code.string_to_quoted!("x = %{a: }")
    def mutate(_node), do: :skip
  end

  defmodule SlowFirstMutator do
    @behaviour Mutare.Mutator

    @impl Mutare.Mutator
    def name, do: :slow_first

    @impl Mutare.Mutator
    def mutate({:+, meta, [left, 1]}) do
      Process.sleep(75)
      [{:-, meta, [left, 1]}]
    end

    def mutate({:+, meta, [left, right]}), do: [{:-, meta, [left, right]}]
    def mutate(_node), do: :skip
  end

  # Count-asserting tests pin the two operator-swap families so the higher-volume
  # default mutators (literals etc.) can't change the exact site totals; these
  # tests are about id threading / file scoping, not the default set.
  @probe [Mutare.Mutators.Arithmetic, Mutare.Mutators.Relational]

  setup do
    root = fresh_tmp("mutare_schema")
    File.mkdir_p!(Path.join(root, "lib/sub"))
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  # `unique_integer/1` is unique only inside one BEAM. Self-hosting runs this
  # module in several parallel `mix test` processes that share /tmp, so using it
  # alone lets one test process delete another's fixture during `on_exit`.
  defp fresh_tmp(prefix) do
    name = "#{prefix}_#{System.pid()}_#{System.unique_integer([:positive])}"
    path = Path.join(System.tmp_dir!(), name)

    if File.exists?(path) do
      raise "expected a fresh tmp path but #{path} already exists (stale leftover or pid reuse)"
    end

    path
  end

  defp write(root, rel, contents) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end

  test "threads globally-unique ids across files, sorted by path", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")

    schema = Schema.build(root, mutators: @probe)

    # a.ex sorts before sub/b.ex: + -> - (id 1), then >= -> {>, <=} (ids 2, 3)
    assert Schema.count(schema) == 3
    assert Enum.map(schema.sites, & &1.id) == [1, 2, 3]
    assert Enum.map(schema.sites, & &1.file) == ["lib/a.ex", "lib/sub/b.ex", "lib/sub/b.ex"]
  end

  test "bare options and context structs discover lib by default", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "other/b.ex", "defmodule B do\n  def f(x), do: x - 2\nend\n")

    for opts <- [%Options{}, %Context{}] do
      assert Schema.build(root, opts).files == ["lib/a.ex"]
      assert Schema.missing_paths(root, opts) == []
    end
  end

  test ":on_scan fires once per file with cumulative progress", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def g(a, b), do: a >= b\nend\n")
    write(root, "lib/empty.ex", "defmodule Empty do\n  def h, do: nil\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def f(x), do: x + 1\nend\n")

    test_pid = self()

    Schema.build(root, mutators: @probe, on_scan: &send(test_pid, {:scan, &1}))

    # One update per file, in path order, total fixed, `found` accumulating only
    # real sites (a.ex: 2 sites; empty.ex: 0; sub/b.ex: 1 more → 3).
    assert_received {:scan, %{done: 1, total: 3, found: 2}}
    assert_received {:scan, %{done: 2, total: 3, found: 2}}
    assert_received {:scan, %{done: 3, total: 3, found: 3}}
    refute_received {:scan, _}
  end

  test "scan preserves input order even when a later worker finishes first", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/b.ex", "defmodule B do\n  def f(x), do: x + 2\nend\n")

    schema = Schema.build(root, mutators: [SlowFirstMutator])

    assert Enum.map(schema.sites, & &1.file) == ["lib/a.ex", "lib/b.ex"]
    assert Enum.map(schema.sites, & &1.id) == [1, 2]
  end

  test "rebuild never fires a scan hook", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

    test_pid = self()
    schema = Schema.build(root, mutators: @probe)

    Schema.rebuild(
      schema,
      root,
      [mutators: @probe, on_scan: &send(test_pid, {:scan, &1})],
      MapSet.new()
    )

    refute_received {:scan, _}
  end

  test "recovery keeps captured sources, order and IDs across edits and deletions", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/b.ex", "defmodule B do\n  def f(x), do: x - 2\nend\n")
    write(root, "lib/empty.ex", "defmodule Empty do\n  def f, do: :ok\nend\n")
    files = Enum.map(["b", "empty", "a"], &Path.join(root, "lib/#{&1}.ex"))
    schema = Schema.from_files(files, root, mutators: @probe)
    [first, second] = schema.sites

    # A changed count in the first file would shift every following report ID.
    write(root, "lib/b.ex", "defmodule B do\n  def f(x), do: x * 2 + 3\nend\n")
    write(root, "lib/empty.ex", "defmodule Empty do\n  def f(x), do: x + 1\nend\n")
    File.rm!(Path.join(root, "lib/a.ex"))

    rebuilt = Schema.rebuild(schema, root, [mutators: @probe], MapSet.new([first.id]))
    assert rebuilt.files == schema.files
    assert rebuilt.sources == schema.sources
    assert rebuilt.start_ids == schema.start_ids
    assert rebuilt.dispatch_vars == schema.dispatch_vars
    assert rebuilt.sites == [%{first | poisoned: true}, second]
    assert rebuilt.metamutants[first.file] == schema.sources[first.file]
    assert rebuilt.metamutants[second.file] == schema.metamutants[second.file]

    # Subsequent recovery needs neither the checkout nor a second count pass.
    File.rm_rf!(root)
    emptied = Schema.rebuild(rebuilt, MapSet.new([first.id, second.id]))
    assert emptied.sources == schema.sources
    assert emptied.sites == Enum.map(schema.sites, &%{&1 | poisoned: true})

    assert Schema.materialized_sources(emptied)["lib/empty.ex"] ==
             "defmodule Empty do\n  def f, do: :ok\nend\n"
  end

  test "rebuild rejects changed transform or selection inputs", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    schema = Schema.build(root, mutators: @probe)

    for opts <- [[mutators: [:integer]], [mutators: @probe, max_mutants: 1]] do
      assert_raise ArgumentError, ~r/snapshot's transform and selection options/, fn ->
        Schema.rebuild(schema, root, opts, MapSet.new())
      end
    end
  end

  test "recovery reuses count facts and retains no progress hooks", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    observer = self()

    schema =
      Schema.build(root,
        mutators: [{ObservedMutator, observer: observer}],
        on_scan: &send(observer, {:scan, &1})
      )

    assert_received :offered
    assert_received :offered
    assert_received {:scan, _}
    refute_received :offered
    assert schema.snapshot.context.on_scan == nil

    [site] = schema.sites
    rebuilt = Schema.rebuild(schema, MapSet.new([site.id]))
    assert_received :offered
    refute_received :offered
    refute_received {:scan, _}
    assert hd(rebuilt.snapshot.files).report == hd(schema.snapshot.files).report
  end

  test ":max_mutants caps the schema to the first N sites (in source order)", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")

    # Without the cap there are 3 sites (see the id-threading test above).
    schema = Schema.build(root, mutators: @probe, max_mutants: 2)

    assert Schema.count(schema) == 2
    assert Enum.map(schema.sites, & &1.id) == [1, 2]
  end

  test ":max_mutants is a no-op when there are fewer mutants than the cap", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

    schema = Schema.build(root, mutators: @probe, max_mutants: 10)

    assert Schema.count(schema) == 1
  end

  test "focused emission reserves all ids but materializes only selected branches", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule FocusedA do
      def f(x), do: x + 2
      def g(x) when x >= 3, do: x * 4
      def g(_), do: 5
    end
    """)

    write(root, "lib/b.ex", """
    defmodule FocusedB do
      def f(x), do: x - 6
      def g(x), do: x + 7
    end
    """)

    files = Enum.map(["lib/a.ex", "lib/b.ex"], &Path.join(root, &1))
    full = Schema.from_files(files, root, mutators: @probe)
    lines = MapSet.new([{"lib/a.ex", 3}, {"lib/b.ex", 3}])
    opts = [mutators: @probe, within_lines: lines, max_mutants: 2]
    focused = Schema.from_files(files, root, opts)

    expected =
      full.sites |> Enum.filter(&MapSet.member?(lines, {&1.file, &1.line})) |> Enum.take(2)

    assert focused.sites == expected
    assert focused.start_ids == full.start_ids
    assert emitted_ids(focused) == Enum.map(expected, & &1.id)
    assert focused.metamutants["lib/b.ex"] == full.sources["lib/b.ex"]

    [poisoned | _] = expected
    rebuilt = Schema.rebuild(focused, root, opts, MapSet.new([poisoned.id]))
    assert Enum.map(rebuilt.sites, & &1.id) == Enum.map(expected, & &1.id)
    assert hd(rebuilt.sites).poisoned
    assert emitted_ids(rebuilt) == Enum.map(tl(expected), & &1.id)

    emptied = Schema.rebuild(focused, root, opts, MapSet.new(Enum.map(expected, & &1.id)))
    assert emptied.metamutants == full.sources
    assert Enum.all?(emptied.sites, & &1.poisoned)
  end

  test "a rebuild drops the named file's clean region and nothing else", %{root: root} do
    source = """
    defmodule Regions do
      def f(x), do: x + 2 - 3
      def g(x), do: x * 4 + 5
    end
    """

    write(root, "lib/a.ex", source)
    write(root, "lib/b.ex", source |> String.replace("Regions", "RegionsB"))
    files = Enum.map(["lib/a.ex", "lib/b.ex"], &Path.join(root, &1))
    opts = [mutators: [:arithmetic]]
    schema = Schema.from_files(files, root, opts)

    clean = fn schema, file ->
      schema.metamutants[file]
      |> Mutare.Manifest.from_source(Map.fetch!(schema.dispatch_vars, file))
      |> Map.fetch!(:clean)
      |> Enum.map(& &1.range)
    end

    # Both files are namespaced, so their regions carry the same file-local intervals: the
    # file is part of a region's identity.
    assert [first, second] = clean.(schema, "lib/a.ex")
    assert clean.(schema, "lib/b.ex") == [first, second]

    rebuilt = Schema.rebuild(schema, root, opts, MapSet.new(), MapSet.new([{"lib/a.ex", first}]))
    assert clean.(rebuilt, "lib/a.ex") == [second]
    assert clean.(rebuilt, "lib/b.ex") == [first, second]
    assert rebuilt.sites == schema.sites
    assert emitted_ids(rebuilt) == emitted_ids(schema)
  end

  test "an unfocused run whose every mutant is poisoned keeps the original source", %{root: root} do
    write(root, "lib/a.ex", "defmodule PoisonedWhole do\n  def f(x), do: x + 1\nend\n")

    files = [Path.join(root, "lib/a.ex")]
    full = Schema.from_files(files, root, mutators: @probe)
    all_ids = MapSet.new(full.sites, & &1.id)

    # No selection is in play (`emit_ids` is nil), so the shortcut has to notice that nothing
    # was *delivered* — otherwise the file round-trips through the renderer and comes back
    # reformatted, and every downstream byte comparison sees a change that isn't one.
    emptied = Schema.from_files(files, root, [mutators: @probe], all_ids)
    assert emptied.metamutants == full.sources
    assert Enum.all?(emptied.sites, & &1.poisoned)
  end

  test "a focused run compiles without poison on an unselected line", %{root: root} do
    module = Module.concat(__MODULE__, "FocusedPoison#{System.unique_integer([:positive])}")

    write(root, "lib/a.ex", """
    defmodule #{inspect(module)} do
      def unselected(x), do: x + 2
      def selected(x), do: x >= 3
    end
    """)

    schema =
      Schema.build(root,
        mutators: [Mutare.Test.PoisonMutator, Mutare.Mutators.Relational],
        lines: MapSet.new([{"lib/a.ex", 3}])
      )

    assert Enum.all?(schema.sites, &(&1.line == 3 and not &1.poisoned))
    refute schema.metamutants["lib/a.ex"] =~ "mutare_unbound_xyz"
    assert [{^module, _}] = Code.compile_string(schema.metamutants["lib/a.ex"])
    assert apply(module, :unselected, [2]) == 4
    assert apply(module, :selected, [4])
    :code.purge(module)
    :code.delete(module)
  end

  test "a restated return keeps the tail's selection position and ignore labels", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule ReturnLine do
      def f do
        &Enum.map(&1, fn x ->
          x + &2 # mutare:ignore[return_value:empty]
        end)
      end
    end
    """)

    schema = Schema.build(root, mutators: [:return_value], lines: [{"lib/a.ex", 4, 7}])

    assert [
             %{line: 4, column: 7, variant: ["empty"], ignored: true},
             %{line: 4, column: 7, variant: ["sentinel"], ignored: false}
           ] = schema.sites

    assert Enum.all?(schema.sites, &(&1.range.start[:line] == 3))
  end

  test "a line selection reaches a pipe stage's mutant that is reported over the whole pipe",
       %{root: root} do
    # The transposed stage patches lines 3–5 but is keyed at its own line, 5.
    write(root, "lib/a.ex", """
    defmodule StageLine do
      def f(xs, ys) do
        xs
        |> Enum.uniq()
        |> Kernel.--(ys)
      end
    end
    """)

    mutators = [Mutare.Mutators.OperandSwap, Mutare.Mutators.CallRemoval]
    select = fn line -> MapSet.new([{"lib/a.ex", line}]) end

    assert [%{mutator: :operand_swap, line: 5}] =
             Schema.build(root, mutators: mutators, lines: select.(5)).sites

    assert [%{mutator: :call_removal, line: 4}] =
             Schema.build(root, mutators: mutators, lines: select.(4)).sites

    assert Schema.build(root, mutators: mutators, lines: select.(3)).sites == []
  end

  test "a file:line:column entry keeps the mutants keyed at that position, and emits only them",
       %{root: root} do
    # Line 2: `x + 1` and the whole comparison both start at column 20; `y - 2` at 29.
    write(
      root,
      "lib/a.ex",
      "defmodule A do\n  def f(x, y), do: x + 1 >= y - 2\n  def g(a), do: a * 3\nend\n"
    )

    scoped = fn entries ->
      schema = Schema.build(root, mutators: @probe, lines: MapSet.new(entries))
      assert emitted_ids(schema) == Enum.map(schema.sites, & &1.id)
      Enum.map(schema.sites, &{&1.line, &1.column, &1.mutated_code})
    end

    assert scoped.([{"lib/a.ex", 2, 29}]) == [{2, 29, "y + 2"}]

    assert scoped.([{"lib/a.ex", 2, 20}]) == [
             {2, 20, "x - 1"},
             {2, 20, "x + 1 > y - 2"},
             {2, 20, "x + 1 <= y - 2"}
           ]

    # A whole line and a position combine as a union; a column nothing is keyed at selects nothing.
    assert scoped.([{"lib/a.ex", 2, 29}, {"lib/a.ex", 3}]) == [{2, 29, "y + 2"}, {3, 17, "a / 3"}]
    assert scoped.([{"lib/a.ex", 2, 21}]) == []
  end

  test "a file:line:column entry selects a whole-pipe mutant at its stage, not its patch start",
       %{root: root} do
    write(root, "lib/a.ex", """
    defmodule StageLine do
      def f(xs, ys) do
        xs
        |> Enum.uniq()
        |> Kernel.--(ys)
      end
    end
    """)

    mutators = [Mutare.Mutators.OperandSwap, Mutare.Mutators.CallRemoval]
    select = fn line, column -> MapSet.new([{"lib/a.ex", line, column}]) end

    at_stage = Schema.build(root, mutators: mutators, lines: select.(5, 8))

    assert [%{mutator: :operand_swap, range: %{start: [line: 3, column: 5]}}] = at_stage.sites
    assert emitted_ids(at_stage) == Enum.map(at_stage.sites, & &1.id)

    assert Schema.build(root, mutators: mutators, lines: select.(3, 5)).sites == []
  end

  test "withheld lifted functions collapse while selected siblings retain their selectors",
       %{root: root} do
    write(root, "lib/a.ex", """
    defmodule FocusedLift do
      def f(x) when x >= 2, do: x
      def f(_), do: 0
      def g(x), do: x + 3
    end
    """)

    schema = Schema.build(root, mutators: @probe, lines: MapSet.new([{"lib/a.ex", 4}]))
    refute schema.metamutants["lib/a.ex"] =~ "defp __mutare_f"
    assert emitted_ids(schema) == Enum.map(schema.sites, & &1.id)
  end

  defp emitted_ids(schema) do
    report_ids = Mutare.RuntimeId.file_index(schema.sites)

    schema.metamutants
    |> Enum.flat_map(fn {file, source} ->
      source
      |> Mutare.Manifest.from_source(Map.fetch!(schema.dispatch_vars, file))
      |> Map.fetch!(:regions)
      |> Enum.flat_map(& &1.ids)
      |> Enum.map(&Map.fetch!(report_ids, {file, &1}))
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  test "ignored sites still occupy a focused cap and unselected directives stay effective",
       %{root: root} do
    write(root, "lib/a.ex", """
    defmodule FocusedIgnored do
      def first(x), do: x + 2 # mutare:ignore[arithmetic] intentional
      def second(x), do: x - 3 # mutare:ignore[arithmetic] also intentional
      def third(x), do: x * 4
    end
    """)

    write(root, "lib/b.ex", "defmodule AfterIgnored do\n  def f(x), do: x + 1\nend\n")

    opts = [mutators: @probe, max_mutants: 1]
    full = Schema.build(root, mutators: @probe)
    focused = Schema.build(root, opts)
    assert Enum.map(full.sites, & &1.id) == [1, 2, 3, 4]
    assert emitted_ids(full) == [3, 4]
    assert focused.start_ids == full.start_ids
    assert focused.sites == Enum.take(full.sites, 1)
    assert [%{ignored: true, id: id}] = focused.sites
    assert focused.ineffective_ignores == []
    assert emitted_ids(focused) == []
    assert focused.metamutants == full.sources

    rebuilt = Schema.rebuild(focused, root, opts, MapSet.new([id]))
    assert [%{id: ^id, ignored: true, poisoned: true}] = rebuilt.sites
    assert rebuilt.metamutants == full.sources
    assert rebuilt.ineffective_ignores == []
  end

  test "line selection follows a custom mutation's attribution rather than its carrier node",
       %{root: root} do
    write(root, "lib/a.ex", """
    defmodule FocusedAttributed do
      import Mutare.Test.QueryDSL
      def run(y) do
        query(
          where: 1 == y,
          select: 2
        )
      end
    end
    """)

    mutators = [Mutare.Test.AttributedQueryMutator]
    full = Schema.build(root, mutators: mutators)

    focused =
      Schema.build(root, mutators: mutators, lines: MapSet.new([{"lib/a.ex", 6}]))

    assert [%{line: 6, operation: :delete, id: id}] = focused.sites
    assert focused.sites == Enum.filter(full.sites, &(&1.line == 6))
    assert emitted_ids(focused) == [id]
    refute focused.metamutants["lib/a.ex"] =~ "where: :mutated"
  end

  test "position selection follows a custom mutation's attribution rather than its carrier node",
       %{root: root} do
    write(root, "lib/a.ex", """
    defmodule FocusedAttributedPosition do
      import Mutare.Test.QueryDSL
      def run(y) do
        query(
          where: 1 == y,
          select: 2
        )
      end
    end
    """)

    mutators = [Mutare.Test.AttributedQueryMutator]
    full = Schema.build(root, mutators: mutators)

    focused = fn line, column ->
      schema =
        Schema.build(root,
          mutators: mutators,
          lines: MapSet.new([{"lib/a.ex", line, column}])
        )

      assert emitted_ids(schema) == Enum.map(schema.sites, & &1.id)
      schema.sites
    end

    # Each mutant is keyed at its attributed clause (`5:14`, `6:7`), not at the `query(` (`4:5`)
    # whose rewrite the metamutant splices.
    assert [%{line: 5, column: 14, operation: :replace}] = where = focused.(5, 14)
    assert [%{line: 6, column: 7, operation: :delete}] = select = focused.(6, 7)
    assert where ++ select == full.sites
    assert focused.(4, 5) == []
  end

  test "hosted fragments keep selected ids and an exact poison hole", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule FocusedHosted do
      import Mutare.Test.HostDSL
      def first(q, n), do: filter(q, n > 1)
      def second(q, n), do: filter(q, n > 2)
    end
    """)

    mutators = [Mutare.Test.HostMutator]
    opts = [mutators: mutators, lines: MapSet.new([{"lib/a.ex", 4}]), max_mutants: 2]
    full = Schema.build(root, mutators: mutators)
    focused = Schema.build(root, opts)
    assert focused.sites == Enum.filter(full.sites, &(&1.line == 4))
    assert [first, second] = focused.sites
    assert emitted_ids(focused) == [first.id, second.id]
    assert focused.metamutants["lib/a.ex"] =~ "filter(q, n > 1)"
    refute focused.metamutants["lib/a.ex"] =~ "n >= 1"
    refute focused.metamutants["lib/a.ex"] =~ "n < 1"

    rebuilt = Schema.rebuild(focused, root, opts, MapSet.new([first.id]))
    assert Enum.map(rebuilt.sites, & &1.id) == [first.id, second.id]
    assert emitted_ids(rebuilt) == [second.id]
    assert Enum.map(rebuilt.sites, & &1.poisoned) == [true, false]
  end

  test ":max_mutants survives a poison rebuild, keeping the cap and stable ids", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")

    schema = Schema.build(root, mutators: @probe, max_mutants: 2)

    # Poison recovery re-runs `from_files` (via `rebuild`); the cap must be
    # reapplied there, not silently lost, so the run stays bounded after recovery.
    rebuilt = Schema.rebuild(schema, root, [mutators: @probe, max_mutants: 2], MapSet.new())

    assert Schema.count(rebuilt) == 2
    assert Enum.map(rebuilt.sites, & &1.id) == [1, 2]
  end

  test "files with no sites are sources-only, not metamutants", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    # `do: nil` is genuinely site-less: a `nil` tail is skipped by return-value
    # (returning nil is equivalent), and no other family mutates it.
    write(root, "lib/empty.ex", "defmodule Empty do\n  def h, do: nil\nend\n")

    schema = Schema.build(root)

    assert Map.has_key?(schema.metamutants, "lib/a.ex")
    refute Map.has_key?(schema.metamutants, "lib/empty.ex")
    assert Map.has_key?(schema.sources, "lib/empty.ex")
  end

  test "no manifest is stored eagerly; Poison can still build one from the metamutant",
       %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    # `do: nil` is genuinely site-less: a `nil` tail is skipped by return-value
    # (returning nil is equivalent), and no other family mutates it.
    write(root, "lib/empty.ex", "defmodule Empty do\n  def h, do: nil\nend\n")

    schema = Schema.build(root)

    # Manifests are no longer precomputed by the scan — that re-parse is the
    # scan's dominant cost and is read only on a failed compile. The schema keeps
    # the metamutant source; Poison re-derives the manifest from it on demand.
    refute Map.has_key?(Map.from_struct(schema), :manifests)
    assert Map.has_key?(schema.metamutants, "lib/a.ex")

    # Built lazily from the stored metamutant, every site's id is still mappable
    # (the property Poison's compile-error → id mapping relies on).
    manifest =
      Mutare.Manifest.from_source(
        schema.metamutants["lib/a.ex"],
        schema.dispatch_vars["lib/a.ex"]
      )

    region_ids = manifest.regions |> Enum.flat_map(& &1.ids) |> MapSet.new()

    assert Enum.all?(schema.sites, &MapSet.member?(region_ids, &1.id))
  end

  test ":exclude drops matching files entirely", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/generated/g.ex", "defmodule G do\n  def f(x), do: x + 1\nend\n")

    schema = Schema.build(root, exclude: ["lib/generated/**"], mutators: @probe)

    assert Map.keys(schema.sources) == ["lib/a.ex"]
    assert Schema.count(schema) == 1
  end

  test ":exclude drops everything under a directory it names", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/legacy/b.ex", "defmodule B do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/legacy/old/c.ex", "defmodule C do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/legacy_too.ex", "defmodule D do\n  def f(x), do: x + 1\nend\n")

    schema = Schema.build(root, exclude: ["lib/legacy"], mutators: @probe)

    assert Map.keys(schema.sources) == ["lib/a.ex", "lib/legacy_too.ex"]
  end

  test "an exclude match on the root drops whole files and named lines", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "other/b.ex", "defmodule B do\n  def f(x), do: x - 2\nend\n")

    for target <- [root, "./" <> Path.relative_to_cwd(root, force: true)] do
      schema = Schema.build(target, paths: ["lib"], lines: [{"other/b.ex", 2}], exclude: [""])

      assert schema.files == []
    end
  end

  test "glob metacharacters in the root's own path are literal", %{root: root} do
    project = Path.join(root, "app[old]{x,y}*?\\b")
    write(project, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(project, "lib/.hidden/c.ex", "defmodule C do\n  def f(x), do: x * 3\nend\n")
    write(project, "other/b.ex", "defmodule B do\n  def f(x), do: x - 2\nend\n")

    assert Schema.build(project, mutators: @probe).files == ["lib/a.ex"]

    assert Schema.build(project, mutators: @probe, lines: [{"lib/a.ex", 2}], exclude: ["lib"]).files ==
             []

    excluded =
      Schema.build(project,
        mutators: @probe,
        paths: ["lib"],
        lines: [{"other/b.ex", 2}],
        exclude: ["other/b.ex"]
      )

    assert excluded.files == ["lib/a.ex"]
  end

  test ":start_ids records each sited file's id-range origin, prefix-summed in path order",
       %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/empty.ex", "defmodule Empty do\n  def h, do: nil\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")

    schema = Schema.build(root, mutators: @probe)

    # a.ex claims id 1; sub/b.ex starts where a.ex's range ends. A site-less file has no
    # range and no entry.
    assert schema.start_ids == %{"lib/a.ex" => 1, "lib/sub/b.ex" => 2}
  end

  test ":start_ids is the pre-filter origin, unchanged by :lines and :max_mutants",
       %{root: root} do
    write(
      root,
      "lib/a.ex",
      "defmodule A do\n  def f(x), do: x + 1\n  def g(a, b), do: a >= b\nend\n"
    )

    write(root, "lib/b.ex", "defmodule B do\n  def h(x), do: x - 2\nend\n")

    # `--line lib/a.ex:3` keeps only a.ex's `>=` sites (ids 2, 3) — the smallest *visible*
    # id is 2, but the file's range still starts at 1. A report-time re-render must start
    # there, or id 2 would be handed id 1's code.
    lined = Schema.build(root, mutators: @probe, lines: MapSet.new([{"lib/a.ex", 3}]))
    assert Enum.map(lined.sites, & &1.id) == [2, 3]
    assert lined.start_ids == %{"lib/a.ex" => 1}

    # `--max-mutants 1` drops b.ex from `:sites` entirely, but its range was still assigned.
    capped = Schema.build(root, mutators: @probe, max_mutants: 1)
    assert Enum.map(capped.sites, & &1.id) == [1]
    assert capped.start_ids == %{"lib/a.ex" => 1, "lib/b.ex" => 4}
  end

  test ":lines keeps only the sites on the named file:line(s) (--line)", %{root: root} do
    write(
      root,
      "lib/a.ex",
      "defmodule A do\n  def f(x), do: x + 1\n  def g(a, b), do: a >= b\nend\n"
    )

    # Without the filter: + on line 2 (1 site), >= on line 3 (2 sites) = 3 sites.
    schema = Schema.build(root, mutators: @probe, lines: MapSet.new([{"lib/a.ex", 3}]))

    assert Enum.all?(schema.sites, &(&1.line == 3))
    assert Enum.map(schema.sites, & &1.mutator) == [:relational, :relational]
  end

  test ":lines keeps the union of several file:line(s), across files, and nothing else",
       %{root: root} do
    write(
      root,
      "lib/a.ex",
      "defmodule A do\n  def f(x), do: x + 1\n  def g(a, b), do: a >= b\nend\n"
    )

    write(root, "lib/b.ex", "defmodule B do\n  def h(x), do: x - 2\n  def k(y), do: y * 3\nend\n")

    # Request three lines spanning both files (a.ex:2 `+`, a.ex:3 `>=`, b.ex:3 `*`),
    # deliberately leaving b.ex:2 (`-`) out — it must be dropped.
    only =
      MapSet.new([{"lib/a.ex", 2}, {"lib/a.ex", 3}, {"lib/b.ex", 3}])

    schema = Schema.build(root, mutators: @probe, lines: only)

    kept = schema.sites |> Enum.map(&{&1.file, &1.line}) |> Enum.uniq() |> Enum.sort()
    assert kept == [{"lib/a.ex", 2}, {"lib/a.ex", 3}, {"lib/b.ex", 3}]
    # b.ex:2 (`-`) was not requested, so none of its sites survive.
    refute Enum.any?(schema.sites, &(&1.file == "lib/b.ex" and &1.line == 2))
  end

  test ":lines narrows the scanned files to those named (a fast narrow run)", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")

    # Only b.ex:2 is requested, so a.ex never needs transforming — the metamutant
    # (and the one compile) stays small.
    schema = Schema.build(root, mutators: @probe, lines: MapSet.new([{"lib/b.ex", 2}]))

    assert Map.keys(schema.metamutants) == ["lib/b.ex"]
    assert Enum.all?(schema.sites, &(&1.file == "lib/b.ex" and &1.line == 2))
  end

  test ":lines yields no sites for a line with no mutants", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

    # Line 1 is `defmodule A do` — nothing to mutate there.
    schema = Schema.build(root, mutators: @probe, lines: MapSet.new([{"lib/a.ex", 1}]))

    assert Schema.count(schema) == 0
  end

  test ":lines survives a poison rebuild (the snapshot keeps the selection)", %{root: root} do
    write(
      root,
      "lib/a.ex",
      "defmodule A do\n  def f(x), do: x + 1\n  def g(a, b), do: a >= b\nend\n"
    )

    opts = [mutators: @probe, lines: MapSet.new([{"lib/a.ex", 3}])]
    schema = Schema.build(root, opts)

    rebuilt = Schema.rebuild(schema, root, opts, MapSet.new())

    assert Enum.map(rebuilt.sites, & &1.id) == Enum.map(schema.sites, & &1.id)
    assert Enum.all?(rebuilt.sites, &(&1.line == 3))
  end

  describe "selections add up; filters narrow them" do
    setup %{root: root} do
      write(
        root,
        "lib/a.ex",
        "defmodule A do\n  def f(x), do: x + 1\n  def g(y), do: y - 2\nend\n"
      )

      write(
        root,
        "lib/b.ex",
        "defmodule B do\n  def h(x), do: x * 3\n  def k(y), do: y + 4\nend\n"
      )

      write(
        root,
        "other/c.ex",
        "defmodule C do\n  def m(x), do: x - 5\n  def n(y), do: y * 6\nend\n"
      )

      :ok
    end

    defp selected(schema), do: schema.sites |> Enum.map(&{&1.file, &1.line}) |> Enum.uniq()

    test ":lines adds named lines to the files :paths selects whole", %{root: root} do
      lines = MapSet.new([{"lib/b.ex", 3}])
      schema = Schema.build(root, mutators: @probe, paths: ["lib/a.ex"], lines: lines)

      assert selected(schema) == [{"lib/a.ex", 2}, {"lib/a.ex", 3}, {"lib/b.ex", 3}]
    end

    test "a named line in a file :paths selects whole selects nothing more", %{root: root} do
      lines = MapSet.new([{"lib/a.ex", 3}])
      both = Schema.build(root, mutators: @probe, paths: ["lib/a.ex"], lines: lines)
      whole = Schema.build(root, mutators: @probe, paths: ["lib/a.ex"])

      assert both.sites == whole.sites
      assert both.metamutants == whole.metamutants
    end

    test ":lines selects in a file outside every :paths entry", %{root: root} do
      lines = MapSet.new([{"other/c.ex", 2}])
      schema = Schema.build(root, mutators: @probe, paths: ["lib"], lines: lines)

      assert {"other/c.ex", 2} in selected(schema)
      refute {"other/c.ex", 3} in selected(schema)
      assert {"lib/b.ex", 2} in selected(schema)
    end

    test ":within_lines filters what either selection selects", %{root: root} do
      lines = MapSet.new([{"lib/b.ex", 2}, {"lib/b.ex", 3}])
      within = MapSet.new([{"lib/a.ex", 3}, {"lib/b.ex", 3}])

      schema =
        Schema.build(root,
          mutators: @probe,
          paths: ["lib/a.ex"],
          lines: lines,
          within_lines: within
        )

      assert selected(schema) == [{"lib/a.ex", 3}, {"lib/b.ex", 3}]
    end

    test ":within_lines leaves a file with no such line unscanned", %{root: root} do
      within = MapSet.new([{"lib/b.ex", 2}])
      schema = Schema.build(root, mutators: @probe, within_lines: within)

      assert schema.files == ["lib/b.ex"]
      assert selected(schema) == [{"lib/b.ex", 2}]
    end

    test "a line-only file needs a selected changed line to be scanned", %{root: root} do
      schema =
        Schema.build(root,
          mutators: @probe,
          lines: [{"lib/a.ex", 2}, {"lib/b.ex", 3, 17}],
          within_lines: [{"lib/a.ex", 3}, {"lib/b.ex", 3}]
        )

      assert schema.files == ["lib/b.ex"]
      assert selected(schema) == [{"lib/b.ex", 3}]
    end

    test "a file filter drops a named line's file", %{root: root} do
      lines = MapSet.new([{"other/c.ex", 2}, {"lib/b.ex", 2}])

      excluded = Schema.build(root, mutators: @probe, lines: lines, exclude: ["other"])
      assert selected(excluded) == [{"lib/b.ex", 2}]
    end

    test "a named line outside every mutated umbrella app is not scanned", %{root: root} do
      write(root, "apps/core/lib/d.ex", "defmodule D do\n  def p(x), do: x + 7\nend\n")
      write(root, "apps/web/lib/e.ex", "defmodule E do\n  def q(x), do: x + 8\nend\n")

      project = %Mutare.Project{
        copy_root: root,
        umbrella?: true,
        mutate_scope: [%{app: :core, dir: "apps/core"}]
      }

      lines = MapSet.new([{"apps/core/lib/d.ex", 2}, {"apps/web/lib/e.ex", 2}])
      schema = Schema.build(root, project: project, mutators: @probe, lines: lines)

      assert selected(schema) == [{"apps/core/lib/d.ex", 2}]
    end

    test "a named line spelled with `.` segments or doubled slashes selects as the report's spelling does",
         %{root: root} do
      for file <- ["./other/c.ex", "other/./c.ex", "other//c.ex"] do
        schema = Schema.build(root, mutators: @probe, lines: [{file, 2}])

        assert {file, selected(schema)} == {file, [{"other/c.ex", 2}]}
      end
    end

    test "a named line through `..` or an absolute path is refused", %{root: root} do
      for file <- ["lib/../other/c.ex", "../c.ex", Path.join(root, "other/c.ex")] do
        assert_raise ArgumentError, ~r/:lines entries name a file relative to the project/, fn ->
          Schema.build(root, mutators: @probe, lines: [{file, 2}])
        end
      end
    end

    test "a named file the scan also reads under another spelling is refused", %{root: root} do
      # A hard link stands in for what a case-insensitive filesystem does with `LIB/a.ex`:
      # two spellings, one file. Scanned under both, one metamutant would overwrite the other.
      File.ln!(Path.join(root, "lib/a.ex"), Path.join(root, "other/alias.ex"))

      error =
        assert_raise Schema.AliasedPathError, fn ->
          Schema.build(root, mutators: @probe, paths: ["lib"], lines: [{"other/alias.ex", 2}])
        end

      assert error.files == ["lib/a.ex", "other/alias.ex"]
      assert Exception.message(error) =~ ~s("lib/a.ex" and "other/alias.ex" name the same file)

      assert_raise Schema.AliasedPathError, fn ->
        Schema.build(root, mutators: @probe, lines: [{"lib/a.ex", 2}, {"other/alias.ex", 3}])
      end
    end

    test "two discovered names for one file are left as they were", %{root: root} do
      File.ln!(Path.join(root, "lib/a.ex"), Path.join(root, "lib/a_link.ex"))

      schema = Schema.build(root, mutators: @probe, paths: ["lib"], lines: [{"other/c.ex", 2}])

      assert schema.files == ["lib/a.ex", "lib/a_link.ex", "lib/b.ex", "other/c.ex"]
    end

    test "a symlinked file is a file of its own", %{root: root} do
      # The sandbox writes a real file over a symlink at its own path, so the link's
      # metamutant never lands on its target's.
      File.ln_s!("../lib/a.ex", Path.join(root, "other/link.ex"))

      schema =
        Schema.build(root, mutators: @probe, paths: ["lib"], lines: [{"other/link.ex", 2}])

      assert {"other/link.ex", 2} in selected(schema)
    end

    test "a named line in other letter case is refused only where it opens a scanned file",
         %{root: root} do
      opts = [mutators: @probe, paths: ["lib"], lines: [{"LIB/a.ex", 2}]]

      if File.exists?(Path.join(root, "LIB/a.ex")) do
        assert_raise Schema.AliasedPathError, fn -> Schema.build(root, opts) end
      else
        # On a case-sensitive filesystem the other spelling names nothing.
        assert Schema.build(root, opts).files == ["lib/a.ex", "lib/b.ex"]
      end
    end

    test "a leading tilde names a literal directory under the project", %{root: root} do
      write(root, "~/a.ex", "defmodule Tilde do\n  def f(x), do: x + 1\nend\n")
      opts = %Options{mutators: @probe, lines: MapSet.new([{"~/a.ex", 2}])}

      schema = Schema.build(root, %Context{options: opts})

      assert schema.files == ["~/a.ex"]
      assert selected(schema) == [{"~/a.ex", 2}]
      assert Schema.missing_paths(root, opts) == []
    end

    test "a named line in a missing or non-.ex file selects nothing", %{root: root} do
      write(root, "lib/script.exs", "IO.puts(1 + 2)\n")
      lines = MapSet.new([{"lib/missing.ex", 2}, {"lib/script.exs", 1}, {"lib/b.ex", 2}])
      schema = Schema.build(root, mutators: @probe, lines: lines)

      assert schema.files == ["lib/b.ex"]
    end

    test "from_files/5 selects its files whole and refuses :lines", %{root: root} do
      files = [Path.join(root, "lib/a.ex")]

      assert_raise ArgumentError, ~r/from_files\/5 selects each given file whole/, fn ->
        Schema.from_files(files, root, mutators: @probe, lines: [{"lib/a.ex", 2}])
      end
    end
  end

  test ":paths may name a single .ex file, not just a directory", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")

    schema = Schema.build(root, paths: ["lib/sub/b.ex"], mutators: @probe)

    assert Map.keys(schema.sources) == ["lib/sub/b.ex"]
    assert Enum.all?(schema.sites, &(&1.file == "lib/sub/b.ex"))
  end

  test ":paths mixes file and directory entries (deduping overlap)", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")
    write(root, "other/c.ex", "defmodule C do\n  def h(x), do: x + 2\nend\n")

    # `lib` (directory, recursive) ∪ `other/c.ex` (file); `lib/a.ex` is already
    # under `lib`, so naming it too must not duplicate it.
    schema = Schema.build(root, paths: ["lib", "lib/a.ex", "other/c.ex"], mutators: @probe)

    assert Map.keys(schema.sources) |> Enum.sort() == ["lib/a.ex", "lib/sub/b.ex", "other/c.ex"]
  end

  test ":paths entry naming a missing file yields nothing (not fatal)", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

    schema = Schema.build(root, paths: ["lib/does_not_exist.ex"], mutators: @probe)

    assert schema.sources == %{}
    assert Schema.count(schema) == 0
  end

  describe "a scanned file that does not parse" do
    test "stops the build, and an :exclude entry leaves it out", %{root: root} do
      write(root, "lib/ok.ex", "defmodule Ok do\n  def f(x), do: x + 1\nend\n")
      write(root, "lib/bad.ex", "defmodule Bad do\n  def ( oops\nend\n")

      error =
        assert_raise Schema.UnparseableSourceError, fn ->
          Schema.build(root, mutators: @probe)
        end

      assert [{"lib/bad.ex", %MismatchedDelimiterError{}}] = error.files

      # The remedy the message names is one the build accepts.
      message = Exception.message(error)
      assert message =~ "lib/bad.ex does not parse as Elixir"
      assert message =~ ~s(add "lib/bad.ex" to `exclude:` in .mutare.exs)
      assert message =~ "(or pass --exclude='lib/bad.ex', which replaces that list for the run)"

      schema = Schema.build(root, mutators: @probe, exclude: ["lib/bad.ex"])
      assert schema.files == ["lib/ok.ex"]
      assert Schema.count(schema) == 1
    end

    test "is reported with every other one, in scan order, whatever the parser raised",
         %{root: root} do
      write(root, "lib/ok.ex", "defmodule Ok do\n  def f(x), do: x + 1\nend\n")
      # One file per exception Elixir's parser raises on a source it cannot read.
      write(root, "lib/e1_mismatch.ex", "defmodule M do\n  def ( oops\nend\n")
      write(root, "lib/e2_syntax.ex", "x = %{a: }\n")
      write(root, "lib/e3_token.ex", "[1, 2")
      write(root, "lib/e4_encoding.ex", <<"x = ", 0xFF, "\n">>)

      error =
        assert_raise Schema.UnparseableSourceError, fn ->
          Schema.build(root, mutators: @probe)
        end

      assert [
               {"lib/e1_mismatch.ex", %MismatchedDelimiterError{}},
               {"lib/e2_syntax.ex", %SyntaxError{}},
               {"lib/e3_token.ex", %TokenMissingError{}},
               {"lib/e4_encoding.ex", %UnicodeConversionError{}}
             ] = error.files

      # Each diagnostic names its file as the scan spells it, not the parser's `nofile`.
      message = Exception.message(error)
      assert message =~ "4 files do not parse as Elixir"
      assert message =~ "lib/e1_mismatch.ex:3:1"
      assert message =~ "lib/e2_syntax.ex:1:10"
      assert message =~ "lib/e3_token.ex:1:6"
      assert message =~ "lib/e4_encoding.ex: invalid encoding"
      refute message =~ "nofile"

      assert message =~
               ~s(add "lib/e1_mismatch.ex", "lib/e2_syntax.ex", "lib/e3_token.ex", ) <>
                 ~s("lib/e4_encoding.ex" to `exclude:` in .mutare.exs)

      assert message =~
               "--exclude='lib/e1_mismatch.ex' --exclude='lib/e2_syntax.ex' " <>
                 "--exclude='lib/e3_token.ex' --exclude='lib/e4_encoding.ex'"
    end

    test "is reported in from_files' input order", %{root: root} do
      write(root, "lib/b.ex", "defmodule B do\n  def f(x), do: x + 2\nend\n")
      write(root, "lib/a_bad.ex", "defmodule ABad do\n  def ( oops\nend\n")
      write(root, "lib/z_bad.ex", "defmodule ZBad do\n  def ( oops\nend\n")
      files = Enum.map(["b", "z_bad", "a_bad"], &Path.join(root, "lib/#{&1}.ex"))

      error =
        assert_raise Schema.UnparseableSourceError, fn ->
          Schema.from_files(files, root, mutators: @probe)
        end

      assert Enum.map(error.files, &elem(&1, 0)) == ["lib/z_bad.ex", "lib/a_bad.ex"]

      message = Exception.message(error)
      assert message =~ "remove them from the file list passed to `Schema.from_files/5`"
      refute message =~ "exclude"

      assert Schema.from_files([hd(files)], root, mutators: @probe).files == ["lib/b.ex"]
    end

    test "is not what a parser exception raised after the parse means", %{root: root} do
      # The source parses; the mutator then fails over text of its own. That is a bug in
      # the mutator, to surface as it was raised, not a file to exclude.
      write(root, "lib/ok.ex", "defmodule Ok do\n  def f(x), do: x + 1\nend\n")

      assert_raise SyntaxError, fn -> Schema.build(root, mutators: [ReparsingMutator]) end
    end
  end

  test "discover dedups overlapping paths and orders them (threading order, not map order)",
       %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/sub/b.ex", "defmodule B do\n  def g(a, b), do: a >= b\nend\n")
    write(root, "other/c.ex", "defmodule C do\n  def h(x), do: x + 2\nend\n")

    # Paths listed out of order and overlapping (`lib` recursively ⊇ `lib/a.ex`).
    schema = Schema.build(root, paths: ["other/c.ex", "lib", "lib/a.ex"], mutators: @probe)

    # `schema.files` is a *list* recording the discovery/threading order, so it exposes
    # both the sort and the dedup that `schema.sources` (a map) silently normalizes away.
    assert schema.files == ["lib/a.ex", "lib/sub/b.ex", "other/c.ex"]
    assert schema.files == Enum.uniq(schema.files)
  end

  test "a directive in a site-less file is detected (per-file site lookup defaults to [])",
       %{root: root} do
    # The file parses (so it's in `sources`) and contains `mutare:ignore`, but produces
    # zero sites — so it is not a key in the per-file site map. The lookup must default
    # to `[]`, not `nil` (an `Enum.map(nil, …)` would crash the ineffective scan).
    write(root, "lib/c.ex", """
    defmodule C do
      # mutare:ignore
      @moduledoc "x"
    end
    """)

    schema = Schema.build(root, mutators: @probe)

    assert Schema.count(schema) == 0
    assert [{"lib/c.ex", %{line: 3}, _hint}] = schema.ineffective_ignores
  end

  test "an unrecognized `mutare:` comment is recorded, even in a file with no `mutare:ignore`",
       %{root: root} do
    # The file contains no `mutare:ignore` substring at all — detection must prefilter
    # on the wider `mutare:`, or a typo'd verb in an otherwise directive-free file
    # would never be parsed for diagnostics.
    write(root, "lib/u.ex", """
    defmodule U do
      # mutare:ingore
      def f(a, b), do: a + b
    end
    """)

    schema = Schema.build(root, mutators: @probe)

    assert schema.unknown_directives == [{"lib/u.ex", 2, "mutare:ingore"}]
    # The typo'd comment is not an ignore directive, so it is not *ineffective* —
    # the unknown-verb entry is the only signal.
    assert schema.ineffective_ignores == []
  end

  test "unknown `mutare:` comments are sorted across files", %{root: root} do
    write(root, "lib/b.ex", "defmodule B do\n  def f(x), do: x + 1 # mutare:frobnicate\nend\n")
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1 # mutare: ignore\nend\n")

    schema = Schema.build(root, mutators: @probe)

    assert schema.unknown_directives == [
             {"lib/a.ex", 2, "mutare: ignore"},
             {"lib/b.ex", 2, "mutare:frobnicate"}
           ]
  end

  test "ineffective directives are ordered by line", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule A do
      def f(x), do: x   # mutare:ignore[bogus1]
      def g(x), do: x   # mutare:ignore[bogus2]
    end
    """)

    schema = Schema.build(root, mutators: @probe)

    # Both typo'd filters suppress nothing; the recorded list is line-ordered, not
    # reversed (the `for`-comprehension input order).
    assert Enum.map(schema.ineffective_ignores, fn {_f, d, _h} -> d.line end) == [2, 3]
  end

  test "a scoped directive rides the schema: sites in a region come back ignored, an empty ignore-file is warned",
       %{root: root} do
    write(root, "lib/a.ex", """
    defmodule A do
      def keep(x), do: x + 1
      # mutare:ignore-start spot-checked table
      def enc(x), do: x + 2
      # mutare:ignore-end
    end
    """)

    # No @probe site here at all, so the file-wide suppression is ineffective.
    write(root, "lib/b.ex", """
    # mutare:ignore-file generated
    defmodule B do
      def f(x), do: x
    end
    """)

    schema = Schema.build(root, mutators: @probe)

    by_line = Enum.group_by(schema.sites, & &1.line)
    refute Enum.any?(by_line[2], & &1.ignored)
    assert Enum.all?(by_line[4], & &1.ignored)
    assert Enum.all?(by_line[4], &(&1.ignore_reason == "spot-checked table"))

    assert [{"lib/b.ex", %{scope: :file}, nil}] = schema.ineffective_ignores
  end

  test "a broken region pairing aborts the scan with a located SpecError", %{root: root} do
    # Even in a zero-site file — the count path is the only transform that sees it.
    write(root, "lib/a.ex", """
    defmodule A do
      # mutare:ignore-start
      @moduledoc "x"
    end
    """)

    err =
      assert_raise(Mutare.Ignore.SpecError, fn -> Schema.build(root, mutators: @probe) end)

    assert err.reason == :unterminated_region
    assert err.message =~ "lib/a.ex:2"
  end

  test "ineffective directives are sorted across files (the `sources` map iterates unordered)",
       %{root: root} do
    # Past 32 keys a map is a hashmap that iterates in an *unordered* sequence, so the
    # final `Enum.sort_by/2` is what actually orders the cross-file result. Use enough
    # files (each with one ineffective directive) that the comprehension's input order is
    # neither sorted nor its reverse — so a dropped/constant/reversed sort all reorder.
    rels = for i <- 0..40, do: "lib/f#{String.pad_leading(to_string(i), 2, "0")}.ex"

    for rel <- rels do
      # `def f(x), do: x` has no @probe site, so `[bogus]` suppresses nothing → ineffective.
      write(
        root,
        rel,
        "defmodule #{Path.basename(rel, ".ex")} do\n  def f(x), do: x   # mutare:ignore[bogus]\nend\n"
      )
    end

    schema = Schema.build(root, mutators: @probe)

    got = Enum.map(schema.ineffective_ignores, fn {f, _d, _h} -> f end)
    assert got == Enum.sort(rels)
  end

  test "from_files dedups a file passed more than once (no overlapping ids)", %{root: root} do
    write(
      root,
      "lib/a.ex",
      "defmodule A do\n  def f(x), do: x + 1\n  def g(a, b), do: a >= b\nend\n"
    )

    path = Path.join(root, "lib/a.ex")
    opts = [mutators: @probe]

    once = Schema.from_files([path], root, opts, MapSet.new())
    twice = Schema.from_files([path, path], root, opts, MapSet.new())

    # Passing the same file twice must not double its mutants or collide ids: without
    # the dedup the second occurrence renders under a higher `:start_id` but clobbers the
    # first on its relative-path key, so both sites would carry the *last* render's ids
    # (e.g. [4, 5, 6, 4, 5, 6]) — duplicate ids, a broken schema.
    assert Enum.map(twice.sites, & &1.id) == Enum.map(once.sites, & &1.id)
    assert twice.files == ["lib/a.ex"]
    assert map_size(twice.metamutants) == 1
    assert twice.metamutants == once.metamutants
  end

  test "from_files default root records paths relative to the current directory", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

    cwd_rel = Path.relative_to(Path.join(root, "lib/a.ex"), File.cwd!())

    schema = Schema.from_files([cwd_rel])

    assert schema.files == [cwd_rel]
    assert Map.keys(schema.sources) == [cwd_rel]
  end

  test "from_files preserves explicit input order for sites", %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")
    write(root, "lib/b.ex", "defmodule B do\n  def f(x), do: x + 2\nend\n")

    schema =
      Schema.from_files(
        [Path.join(root, "lib/b.ex"), Path.join(root, "lib/a.ex")],
        root,
        mutators: @probe
      )

    assert schema.files == ["lib/b.ex", "lib/a.ex"]
    assert Enum.map(schema.sites, & &1.file) == ["lib/b.ex", "lib/a.ex"]
  end

  describe "missing_paths/2" do
    setup do
      root = Mutare.Test.Project.tmp_dir(:missing_paths)
      File.mkdir_p!(Path.join(root, "apps/core/lib"))
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root}
    end

    test "names the configured paths that exist under no scope", %{root: root} do
      assert Schema.missing_paths(root, paths: ["apps/core/lib", "lib"]) == ["lib"]
    end

    test "matches file and directory globs before filtering sources", %{root: root} do
      write(root, "apps/core/lib/a.ex", "")
      write(root, "apps/core/lib/.hidden.ex", "")
      File.mkdir_p!(Path.join(root, "apps/core/empty"))
      paths = ["apps/*/empty", "apps/*/lib/*.ex", "apps/*/lib/*hidden.ex", "apps/*/missing"]

      assert Schema.missing_paths(root, paths: paths, exclude: ["apps/core"]) ==
               ["apps/*/lib/*hidden.ex", "apps/*/missing"]
    end

    test "resolves each path under every mutated umbrella app", %{root: root} do
      project = %Mutare.Project{
        copy_root: root,
        umbrella?: true,
        mutate_scope: [%{app: :core, dir: "apps/core"}, %{app: :web, dir: "apps/web"}]
      }

      assert Schema.missing_paths(root, project: project, paths: ["lib", "priv"]) == ["priv"]
    end

    test "names the files :lines names that do not exist, read from the root", %{root: root} do
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/here.ex"), "")
      lines = [{"lib/here.ex", 1}, {"lib/gone.ex", 2}, {"lib/gone.ex", 3}]

      assert Schema.missing_paths(root, paths: ["lib", "priv"], lines: lines) ==
               ["priv", "lib/gone.ex"]
    end
  end

  describe "forwards options through to the transform" do
    test ":skip_ids reaches the transform (poison recovery renders the mutant raw)", %{root: root} do
      write(
        root,
        "lib/a.ex",
        "defmodule A do\n  def f(x), do: x + 1\n  def g(a, b), do: a >= b\nend\n"
      )

      files = [Path.join(root, "lib/a.ex")]
      opts = [mutators: @probe]

      full = Schema.from_files(files, root, opts, MapSet.new())
      skipped = Schema.from_files(files, root, opts, MapSet.new([1]))

      # The id counter advances even for skipped ids, so the site list is unchanged —
      # but mutant 1's selector is rendered raw, so the metamutant source must differ.
      assert Enum.map(full.sites, & &1.id) == Enum.map(skipped.sites, & &1.id)
      assert full.metamutants["lib/a.ex"] != skipped.metamutants["lib/a.ex"]
    end

    test ":expand_uses reaches the transform (a use-injected import is seen only when on)",
         %{root: root} do
      # `use Mutare.Test.ControllerUsing` injects `import Enum, only: [reject: 2]`, so the
      # bare `reject/2` is a mutable `Enum.reject` only once use-expansion runs.
      write(root, "lib/u.ex", """
      defmodule U do
        use Mutare.Test.ControllerUsing
        def f(xs), do: reject(xs, fn x -> x end)
      end
      """)

      coll = [Mutare.Mutators.Collection]
      on = Schema.build(root, paths: ["lib/u.ex"], mutators: coll, expand_uses: true)
      off = Schema.build(root, paths: ["lib/u.ex"], mutators: coll, expand_uses: false)

      assert Schema.count(on) > 0
      assert Schema.count(off) == 0
    end

    test ":call_routes reaches the transform (a :skip routing keeps core out of the DSL body)",
         %{root: root} do
      write(root, "lib/q.ex", """
      defmodule UsesQuery do
        import Mutare.Test.QueryDSL
        def run(y), do: query(where: 1 == y, select: 2)
      end
      """)

      build = fn macros ->
        Schema.build(root,
          paths: ["lib/q.ex"],
          mutators: [Mutare.Mutators.Relational, Mutare.Mutators.IntegerLiteral],
          call_routes: macros
        )
      end

      # Without the routing the DSL body's `1 == y` / literals mutate; with the `:skip`
      # routing forwarded, core leaves the opaque body untouched.
      assert Schema.count(build.([])) > 0
      assert Schema.count(build.([{Mutare.Test.QueryDSL, :query, 1, :raw}])) == 0
    end

    test ":defer_site_code controls diff rendering and :summarize_sites controls summaries",
         %{root: root} do
      write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

      eager = Schema.build(root, mutators: @probe)
      deferred = Schema.build(root, mutators: @probe, defer_site_code: true)

      summarized =
        Schema.build(root, mutators: @probe, defer_site_code: true, summarize_sites: true)

      assert [%{original_code: original, mutated_code: mutated, summary: nil}] = eager.sites
      assert is_binary(original)
      assert is_binary(mutated)

      assert [%{original_code: nil, mutated_code: nil, summary: nil}] = deferred.sites
      assert [%{original_code: nil, mutated_code: nil, summary: summary}] = summarized.sites
      assert summary == "arithmetic  x + 1 → x - 1"
    end
  end

  test "an internal error during transform crashes; it is not swallowed as a skip",
       %{root: root} do
    # Source parses fine, so the failure is in the transform itself — a tool bug,
    # not bad input. It must surface as it was raised.
    write(root, "lib/ok.ex", "defmodule Ok do\n  def f(x), do: x + 1\nend\n")

    assert_raise RuntimeError, "boom from mutator", fn ->
      Schema.build(root, mutators: [Mutare.Test.RaisingMutator])
    end
  end

  test "an exiting transform worker exits the caller with the original reason", %{root: root} do
    write(root, "lib/ok.ex", "defmodule Ok do\n  def f(x), do: x + 1\nend\n")

    test_pid = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Schema.build(root, mutators: [ExitingMutator])
        send(test_pid, :schema_build_returned)
      end)

    # Generous timeout: Schema.build spawns transform workers first, and on a
    # loaded CI machine the exit can take longer than the default 100ms.
    assert_receive {:DOWN, ^ref, :process, ^pid, :mutare_schema_test_exit}, 5_000
    refute_received :schema_build_returned
  end

  test "count/render mutant-count drift crashes before overlapping ids can be returned",
       %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

    DriftingMutator.reset()
    on_exit(&DriftingMutator.clear/0)

    assert_raise RuntimeError, ~r/mutant-count drift .* counted 1, rendered 2/, fn ->
      Schema.build(root, mutators: [DriftingMutator])
    end
  end

  test "verify_invariants reaches every render, and a violation keeps its type across workers",
       %{root: root} do
    write(root, "lib/a.ex", "defmodule A do\n  def f(x), do: x + 1\nend\n")

    assert %Schema{sites: [_]} = Schema.build(root, mutators: [Mutare.Test.StaleTokenMutator])

    error =
      assert_raise Mutare.InvariantError, fn ->
        Schema.build(root, mutators: [Mutare.Test.StaleTokenMutator], verify_invariants: true)
      end

    assert [{:unchanged_mutant, %Mutare.Site{file: "lib/a.ex"}}] = error.violations
  end

  describe "selection drift between the reported sites and the emitted mutants" do
    # Both sources put the `+` carrier node on line 3 and its right operand on line 4, so the pass
    # that attributes to one selects a different line from the pass that attributes to the other.
    # Distinct operand names keep the two concurrent tests' drift counters apart.
    setup %{root: root} do
      write(root, "lib/reported.ex", """
      defmodule DriftReported do
        def f(a, b) do
          a +
            b
        end
      end
      """)

      write(root, "lib/emitted.ex", """
      defmodule DriftEmitted do
        def g(c, d) do
          c +
            d
        end
      end
      """)

      DriftingLineMutator.reset(:a)
      DriftingLineMutator.reset(:c)
      on_exit(fn -> Enum.each([:a, :c], &DriftingLineMutator.clear/1) end)
      :ok
    end

    test "a reported site the run never emitted crashes instead of scoring a survivor",
         %{root: root} do
      # The count pass attributes to line 3 and so selects nothing; the render pass attributes to
      # line 4, which the filter keeps. The reported site's mutant is absent from the metamutant,
      # so running it would test the unmutated suite and score a survivor — the direction that
      # corrupts a score.
      assert_raise RuntimeError,
                   ~r|selection drift .* 1 reported site\(s\) have no emitted mutant \(1 at lib/reported\.ex:4\)|,
                   fn ->
                     Schema.build(root,
                       mutators: [DriftingLineMutator],
                       lines: MapSet.new([{"lib/reported.ex", 4}])
                     )
                   end
    end

    test "an emitted mutant no site reports crashes the same way", %{root: root} do
      # The mirror image: the count pass attributes to line 3 and selects the mutant, which the
      # metamutant then emits; the render pass attributes to line 4, so the filter drops its site
      # and nothing would ever run it.
      assert_raise RuntimeError,
                   ~r|selection drift .* 1 emitted id\(s\) reach no reported site \(1\)|,
                   fn ->
                     Schema.build(root,
                       mutators: [DriftingLineMutator],
                       lines: MapSet.new([{"lib/emitted.ex", 3}])
                     )
                   end
    end
  end

  test "records `# mutare:ignore` directives that suppressed no mutant", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule A do
      def f(x), do: x + 1   # mutare:ignore[bogus]
      def g(x), do: x + 1   # mutare:ignore[arithmetic]
    end
    """)

    # A file with no directive at all is never re-parsed and contributes nothing.
    write(root, "lib/b.ex", "defmodule B do\n  def h(x), do: x + 1\nend\n")

    schema = Schema.build(root, mutators: @probe)

    # The `[bogus]` typo (line 2) suppressed nothing; the `[arithmetic]` (line 3)
    # matched the real arithmetic mutant on its line, so it is not flagged.
    assert [{"lib/a.ex", %{line: 2, mutators: set}, _hint}] = schema.ineffective_ignores
    assert MapSet.member?(set, {"bogus", :any})
  end

  test "an ineffective directive on a pipe's first line carries a misplacement hint",
       %{root: root} do
    # The directive covers the pipe's first line (4), but the arithmetic mutant
    # lives two `|>` steps down (5) — the recorded hint names that line so the
    # warning can say where to move the directive.
    write(root, "lib/p.ex", """
    defmodule P do
      def run(list) do
        # mutare:ignore[arithmetic]
        list
        |> Enum.map(fn x -> x + 1 end)
        |> Enum.sum()
      end
    end
    """)

    schema = Schema.build(root, mutators: @probe)

    assert [{"lib/p.ex", %{line: 4, comment_line: 3}, 5}] = schema.ineffective_ignores
  end

  test "ineffective detection uses the full site set, before --max-mutants trims", %{root: root} do
    # The directive on line 3 matches a real mutant there. Capping the run to the
    # first mutant (line 2's) must not make line 3's directive look ineffective.
    write(root, "lib/a.ex", """
    defmodule A do
      def f(x), do: x + 1
      def g(x), do: x + 1   # mutare:ignore[arithmetic]
    end
    """)

    schema = Schema.build(root, mutators: @probe, max_mutants: 1)

    assert Schema.count(schema) == 1
    assert schema.ineffective_ignores == []
  end

  test "records :skip_lifting entries that matched no function", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule SchemaSkipLiftA do
      def f(x) when x > 0, do: x + 1
      def f(x), do: x - 1
    end
    """)

    ExUnit.CaptureLog.capture_log(fn ->
      schema =
        Schema.build(root,
          mutators: @probe,
          skip_lifting: [
            # Matches f/1 above — must NOT be recorded.
            {SchemaSkipLiftA, :f, 1},
            # Wrong arity (the *written* head arity is what matches) — recorded.
            {SchemaSkipLiftA, :f, 2},
            # No such module anywhere — recorded.
            {SchemaSkipLift.Missing, :g, 1}
          ]
        )

      assert schema.ineffective_skip_lifting == [
               {SchemaSkipLift.Missing, "g", 1},
               {SchemaSkipLiftA, "f", 2}
             ]
    end)
  end

  test "named lines do not narrow the scan that proves an entry ineffective", %{root: root} do
    write(root, "lib/a.ex", "defmodule SchemaSkipLiftC do\n  def f(x), do: x + 1\nend\n")
    write(root, "other/b.ex", "defmodule SchemaSkipLiftD do\n  def f(x), do: x - 1\nend\n")
    skip_lifting = [{SchemaSkipLift.Nowhere, :g, 1}]

    for lines <- [[{"lib/a.ex", 2}], [{"other/b.ex", 2}]] do
      schema =
        Schema.build(root,
          mutators: @probe,
          paths: ["lib"],
          lines: lines,
          skip_lifting: skip_lifting
        )

      assert schema.ineffective_skip_lifting == [{SchemaSkipLift.Nowhere, "g", 1}]
    end

    # Without `paths:`, the named lines are all the scan reads.
    schema =
      Schema.build(root, mutators: @probe, lines: [{"lib/a.ex", 2}], skip_lifting: skip_lifting)

    assert schema.ineffective_skip_lifting == []
  end

  test "a narrowed scan records no ineffective :skip_lifting entries", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule SchemaSkipLiftB do
      def f(x) when x > 0, do: x + 1
      def f(x), do: x - 1
    end
    """)

    # `--since` filters the file set and `--only`/`--line` replace the configured selection, so
    # an entry's absence there proves nothing — the diagnostic must stay silent rather than
    # false-positive.
    for narrowing <- [
          [selection_from_flags: true],
          [paths: ["lib/a.ex"], lines: [{"lib/b.ex", 2}], selection_from_flags: true],
          [within_lines: [{"lib/a.ex", 2}]]
        ] do
      schema =
        Schema.build(
          root,
          [mutators: @probe, skip_lifting: [{SchemaSkipLift.Elsewhere, :g, 1}]] ++ narrowing
        )

      assert schema.ineffective_skip_lifting == []
    end
  end

  test "records :call_routes entries that matched no call (wildcards count as their route)", %{
    root: root
  } do
    write(root, "lib/a.ex", """
    defmodule SchemaRoutesA do
      def f(u), do: Mixpanel.track(u, "e", %{})
      def g(x), do: Sentry.capture(x)
      def h(x), do: x + 1
      def i(x), do: Segment.page(x)
      def j(x), do: Amplitude.log(x)
    end
    """)

    schema =
      Schema.build(root,
        mutators: @probe,
        call_routes: [
          # Matches `Mixpanel.track/3` above — must NOT be recorded.
          {Mixpanel, :track, 3, :skip},
          # A whole-module wildcard reached through the lookup cascade — matched, not recorded.
          {Sentry, :*, :skip},
          # Wrong arity — recorded.
          {Mixpanel, :track, 2, :skip},
          # No such module anywhere — recorded.
          {Mixpanel.Missing, :track, :any, :raw},
          # A name list one of whose names matched (`Segment.page/1`) — one entry, matched.
          {Segment, [:page, :absent], 1, :raw},
          # A name list none of whose names matched — recorded whole.
          {Mixpanel, [:identify, :alias], :skip},
          # A module list one of whose modules matched (`Amplitude.log/1`) — matched.
          {[Absent, Amplitude], :log, 1, :raw},
          # A module list none of whose modules matched — recorded whole.
          {[Absent, AlsoAbsent], :log, :skip}
        ]
      )

    assert Enum.map(
             schema.ineffective_call_routes,
             &Enum.map(&1, fn spec -> Mutare.CallRouting.Spec.key(spec) end)
           ) == [
             [{[:Mixpanel], :track, 2}],
             [{[:Mixpanel, :Missing], :track, :any}],
             [{[:Mixpanel], :identify, :any}, {[:Mixpanel], :alias, :any}],
             [{[:Absent], :log, :any}, {[:AlsoAbsent], :log, :any}]
           ]
  end

  describe "a whole-module route over a module that can't be loaded" do
    @unreadable_source """
    defmodule SchemaUnreadable do
      import Routed.Not.Loadable

      def f(x), do: field(x, 1)
    end
    """

    test "is recorded with the files that import the module and hold a bare call it may own",
         %{root: root} do
      refute Code.ensure_loaded?(Routed.Not.Loadable)

      write(root, "lib/a.ex", @unreadable_source)
      write(root, "lib/b.ex", String.replace(@unreadable_source, "Unreadable", "UnreadableB"))

      # Qualified calls only: the route reaches them, and there is no import to read.
      write(root, "lib/c.ex", """
      defmodule SchemaUnreadableC do
        def f(x), do: Routed.Not.Loadable.field(x, 1)
      end
      """)

      # Imported, but every bare call is the module's own definition or `Kernel`'s.
      write(root, "lib/d.ex", """
      defmodule SchemaUnreadableD do
        import Routed.Not.Loadable

        def f(x), do: g(x) + 1
        defp g(x), do: x
      end
      """)

      schema =
        Schema.build(root, mutators: @probe, call_routes: [{Routed.Not.Loadable, :*, :raw}])

      assert schema.unreadable_route_imports ==
               [{[:Routed, :Not, :Loadable], ["lib/a.ex", "lib/b.ex"]}]

      # The route did reach `lib/c.ex`, so it is not ineffective.
      assert schema.ineffective_call_routes == []
    end

    test "is recorded on a narrowed scan too", %{root: root} do
      write(root, "lib/a.ex", @unreadable_source)

      schema =
        Schema.build(root,
          mutators: @probe,
          call_routes: [{Routed.Not.Loadable, :*, :raw}],
          selection_from_flags: true
        )

      assert [{[:Routed, :Not, :Loadable], ["lib/a.ex"]}] = schema.unreadable_route_imports
    end

    test "is recorded where a route naming the call claimed it, too", %{root: root} do
      # The whole-module route still reaches nothing here; the fact lets the CLI say nothing
      # about it to a user who has named the functions.
      write(root, "lib/a.ex", @unreadable_source)

      schema =
        Schema.build(root,
          mutators: @probe,
          call_routes: [{Routed.Not.Loadable, :*, :raw}, {Routed.Not.Loadable, :field, :raw}]
        )

      assert schema.unreadable_route_imports == [{[:Routed, :Not, :Loadable], ["lib/a.ex"]}]
    end

    test "nothing is recorded for a module that loads, or for one with no whole-module route",
         %{root: root} do
      write(root, "lib/a.ex", @unreadable_source)

      write(root, "lib/b.ex", """
      defmodule SchemaReadable do
        import Bitwise

        def f(x), do: other(x, 1)
      end
      """)

      schema =
        Schema.build(root,
          mutators: @probe,
          call_routes: [{Bitwise, :*, :raw}, {Routed.Not.Loadable, :field, 2, :raw}]
        )

      assert schema.unreadable_route_imports == []
    end
  end

  test "a :skip on a structural head counts as matched; a wildcard's positions cascading onto one do not",
       %{root: root} do
    write(root, "lib/a.ex", """
    defmodule SchemaRoutesStructural do
      def f(x), do: if(x, do: 1, else: 2)
      def g(a, b), do: a and b
    end
    """)

    schema =
      Schema.build(root,
        mutators: @probe,
        call_routes: [
          # `Kernel.if/2` is a resolved head like any other: the `:skip` matches — not recorded.
          {Kernel, :if, 2, :skip},
          # A name-only positional route reaches `Kernel.and/2` through the cascade, but a
          # structural head has no positions: the route is not applied there, so it matched
          # nothing — recorded.
          {:*, :and, 2, :raw}
        ]
      )

    assert Enum.map(
             schema.ineffective_call_routes,
             &Enum.map(&1, fn spec -> Mutare.CallRouting.Spec.key(spec) end)
           ) == [
             [{:*, :and, 2}]
           ]
  end

  test "records :argument_marks entries that matched no call (a piped receiver counts)", %{
    root: root
  } do
    write(root, "lib/a.ex", """
    defmodule SchemaMarksA do
      def f(c), do: MyApp.Cache.put(c, :k, 300)
      def g, do: 1000 |> MyApp.Clock.sleep()
      def h(x), do: x + 1
    end
    """)

    schema =
      Schema.build(root,
        mutators: @probe,
        argument_marks: [
          # Matches `MyApp.Cache.put/3` — must NOT be recorded.
          {MyApp.Cache, :put, 3, [2], :timeout},
          # Matches through the piped receiver (effective arg 0) — not recorded.
          {MyApp.Clock, :sleep, 1, [0], :timeout},
          # Wrong arity — recorded.
          {MyApp.Cache, :put, 2, [1], :timeout},
          # No such module anywhere — recorded.
          {MyApp.Missing, :put, 3, [2], :timeout}
        ]
      )

    assert schema.ineffective_argument_marks == [
             {MyApp.Cache, :put, 2, [1], :timeout},
             {MyApp.Missing, :put, 3, [2], :timeout}
           ]
  end

  test "a narrowed scan records no ineffective routes or marks", %{root: root} do
    write(root, "lib/a.ex", """
    defmodule SchemaRoutesB do
      def h(x), do: x + 1
    end
    """)

    schema =
      Schema.build(root,
        mutators: @probe,
        call_routes: [{Mixpanel, :track, 3, :skip}],
        argument_marks: [{MyApp.Cache, :put, 3, [2], :timeout}],
        selection_from_flags: true
      )

    assert schema.ineffective_call_routes == []
    assert schema.ineffective_argument_marks == []
  end
end
