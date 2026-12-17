defmodule Mutare.Coverage.InheritedFiltersTest do
  # Which umbrella apps the probe's helper says inherit ExUnit filters
  # (`Mutare.Coverage.HelperTemplate`, "Which filters an app inherits"). Each test plays an
  # umbrella's `mix test` through the helper's three calls, as Mix makes them for each app:
  # the command line's filters assigned, each helper evaluated between `note_suite/0` and
  # `helper_ended/0`, the command line's filters applied again, and the suite's end.
  #
  # Synchronous: the helper reads and writes ExUnit's own configuration, which is this
  # VM's. The running suite read its filters before any test began.
  use ExUnit.Case, async: false
  use PropCheck

  @moduletag :tmp_dir

  alias Mutare.Coverage.HelperTemplate, as: H

  @tables [
    H.agg_table(),
    H.attr_table(),
    H.unlabeled_table(),
    H.test_table(),
    H.wholefile_table(),
    H.suites_table()
  ]

  @keys [:include, :exclude]
  @names ~w(a b c d e)a

  setup %{tmp_dir: dir} do
    for table <- @tables, do: :ets.new(table, [:named_table, :public, :set])

    restore_env(H.root_env(), dir)
    restore_env(H.dump_path_env(), Path.join(dir, "dump.terms"))

    saved = for key <- [:only_test_ids | @keys], do: {key, Application.fetch_env(:ex_unit, key)}

    on_exit(fn ->
      :persistent_term.erase(H.filters_key())

      for {key, was} <- saved do
        case was do
          {:ok, value} -> Application.put_env(:ex_unit, key, value)
          :error -> Application.delete_env(:ex_unit, key)
        end
      end
    end)

    # One Mix project per app, loaded once: `in_project/3` finds it again by name.
    unique = System.unique_integer([:positive])

    apps =
      Map.new(@names, fn name ->
        app_dir = Path.join([dir, "apps", Atom.to_string(name)])
        File.mkdir_p!(app_dir)

        File.write!(Path.join(app_dir, "mix.exs"), """
        defmodule Mutare.InheritedFiltersTest.P#{unique}.#{name |> Atom.to_string() |> String.upcase()} do
          use Mix.Project
          def project, do: [app: :mutare_filters_#{unique}_#{name}, version: "0.1.0"]
        end
        """)

        {name, {:"mutare_filters_#{unique}_#{name}", app_dir}}
      end)

    %{apps: apps}
  end

  defp restore_env(name, value) do
    saved = System.get_env(name)
    System.put_env(name, value)
    on_exit(fn -> if saved, do: System.put_env(name, saved), else: System.delete_env(name) end)
  end

  # ---- An umbrella, as data ---------------------------------------------------------------
  #
  # An app is `%{cli: filters, helpers: [helper], suite?: boolean}`. `cli` gives the lists
  # the command line names for the app (an alias's `--exclude`), a helper says what it does
  # to each list (`:keep`, `{:assign, list}`, `{:extend, list}`: the list put before what
  # was there), and `suite?` is whether the app has a test file to run.

  defp app(helpers, opts \\ []) do
    %{
      cli: Map.new(Keyword.get(opts, :cli, [])),
      # One helper's changes, or each helper's.
      helpers: Enum.map(if(Keyword.keyword?(helpers), do: [helpers], else: helpers), &Map.new/1),
      suite?: Keyword.get(opts, :suite?, true)
    }
  end

  # What `Mix.Tasks.Test` does to the configuration around an app's helpers, over `get`
  # and `put`: the real configuration with the helper's calls in it, or a map.
  defp run_app(app, get, put, hooks) do
    for {key, list} <- app.cli, do: put.(key, list)

    for helper <- app.helpers do
      hooks.begin.()

      for {key, change} <- helper do
        case change do
          :keep -> :ok
          {:assign, list} -> put.(key, list)
          {:extend, list} -> put.(key, list ++ get.(key))
        end
      end

      hooks.finish.()
    end

    # `merge_helper_opts/1`: the excludes add up, an include the command line names wins.
    put.(:exclude, Enum.uniq(Map.get(app.cli, :exclude, []) ++ get.(:exclude)))
    for {:include, list} <- app.cli, do: put.(:include, list)

    ran = Map.new(@keys, &{&1, get.(&1)})
    if app.suite?, do: hooks.suite.()
    ran
  end

  # The umbrella through the helper: each app's filters as its suite would run under
  # them, and whether the helper says the app inherits.
  defp probe(umbrella, initial, apps) do
    :ets.delete_all_objects(H.suites_table())
    :persistent_term.erase(H.filters_key())
    for key <- @keys, do: Application.put_env(:ex_unit, key, Map.get(initial, key, []))

    hooks = %{
      begin: fn -> :ok = H.note_suite() end,
      finish: fn -> :ok = H.helper_ended() end,
      suite: fn -> :ok = H.dump(:ignored) end
    }

    for {name, app} <- umbrella do
      {mix_app, dir} = Map.fetch!(apps, name)

      ran =
        Mix.Project.in_project(mix_app, dir, fn _module ->
          run_app(
            app,
            &Application.get_env(:ex_unit, &1),
            &Application.put_env(:ex_unit, &1, &2),
            hooks
          )
        end)

      [{_dir, suite}] = :ets.lookup(H.suites_table(), Path.join("apps", Atom.to_string(name)))
      {name, ran, suite.reason == :inherited_filters}
    end
  end

  # The same apps with no helper of Mutare's: the filters each suite runs under.
  defp model(umbrella, initial) do
    start = Map.new(@keys, &{&1, Map.get(initial, &1, [])})
    Process.put(:filters, start)
    hooks = %{begin: fn -> :ok end, finish: fn -> :ok end, suite: fn -> :ok end}
    get = &Map.fetch!(Process.get(:filters), &1)
    put = &Process.put(:filters, Map.put(Process.get(:filters), &1, &2))
    for {name, app} <- umbrella, do: {name, run_app(app, get, put, hooks)}
  end

  defp inherited(umbrella, apps, initial \\ %{}) do
    for {name, _ran, true} <- probe(umbrella, initial, apps), do: name
  end

  # ---- The cases ----------------------------------------------------------------------------

  test "apps that each assign their own filters inherit none", %{apps: apps} do
    own = app(exclude: {:assign, [:integration]})
    assert inherited([a: own, b: own, c: own], apps) == []
  end

  test "an app that assigns none inherits what an earlier helper left", %{apps: apps} do
    umbrella = [a: app(exclude: {:assign, [:wip]}), b: app([]), c: app(exclude: {:assign, []})]
    assert inherited(umbrella, apps) == [:b]
  end

  test "an emptied list is inherited too: another choice of apps would not empty it", %{
    apps: apps
  } do
    umbrella = [
      a: app(exclude: {:assign, [:wip]}),
      b: app(exclude: {:assign, []}),
      c: app([])
    ]

    assert inherited(umbrella, apps) == [:c]
  end

  test "no app inherits a list that every earlier suite left empty", %{apps: apps} do
    assert inherited([a: app([]), b: app([]), c: app(exclude: {:assign, []})], apps) == []
  end

  test "a list the command line assigns is not inherited", %{apps: apps} do
    aliased = app([], cli: [exclude: [:wip]])
    assert inherited([a: aliased, b: aliased, c: app([])], apps) == [:c]
  end

  test "a helper that extends what it finds still depends on it", %{apps: apps} do
    umbrella = [a: app(exclude: {:assign, [:wip]}), b: app(exclude: {:extend, [:slow]})]
    assert inherited(umbrella, apps) == [:b]
  end

  test "each list is followed on its own", %{apps: apps} do
    umbrella = [
      a: app(include: {:assign, [:slow]}, exclude: {:assign, [:wip]}),
      b: app(exclude: {:assign, [:wip]}),
      c: app(include: {:assign, []}, exclude: {:assign, []})
    ]

    assert inherited(umbrella, apps) == [:b]
  end

  test "any helper of an app may assign", %{apps: apps} do
    umbrella = [
      a: app(exclude: {:assign, [:wip]}),
      b: app([[], [exclude: {:assign, [:wip]}]]),
      c: app([[exclude: {:assign, [:wip]}], []])
    ]

    assert inherited(umbrella, apps) == []
  end

  test "after an app that ran no suite, a list counts as inherited", %{apps: apps} do
    # No suite ended to mark the lists, so nothing shows that the command line assigned c's.
    umbrella = [
      a: app(exclude: {:assign, [:wip]}),
      b: app([exclude: {:assign, [:wip]}], suite?: false),
      c: app([], cli: [exclude: [:wip]]),
      d: app([], cli: [exclude: [:wip]])
    ]

    assert inherited(umbrella, apps) == [:c]
  end

  test "what the project's config set before the first suite counts as left", %{apps: apps} do
    umbrella = [a: app(exclude: {:assign, []}), b: app([])]
    assert inherited(umbrella, apps, %{exclude: [:wip]}) == [:b]
  end

  test "only_test_ids, found set, is inherited from there on", %{apps: apps} do
    Application.put_env(:ex_unit, :only_test_ids, MapSet.new([{SomeTest, :"test it"}]))
    own = app(exclude: {:assign, []}, include: {:assign, []})
    assert inherited([a: own, b: own, c: own], apps) == [:b, :c]
  end

  test "no suite runs with the marker, which stands in both lists between suites", %{
    apps: apps
  } do
    umbrella = [a: app(exclude: {:assign, [:wip]}), b: app([]), c: app(exclude: {:assign, []})]

    for {_name, ran, _inherits?} <- probe(umbrella, %{}, apps), key <- @keys do
      refute H.inherited_marker() in ran[key]
    end

    for key <- @keys, do: assert(H.inherited_marker() in Application.get_env(:ex_unit, key))
  end

  test "a single app's lists are never marked" do
    restore_env(H.root_env(), File.cwd!())
    for key <- @keys, do: Application.put_env(:ex_unit, key, [:wip])

    assert :ok = H.note_suite()
    assert :ok = H.helper_ended()
    assert :ok = H.dump(:ignored)

    assert [{".", %{reason: nil}}] = :ets.lookup(H.suites_table(), ".")
    for key <- @keys, do: assert(Application.get_env(:ex_unit, key) == [:wip])
  end

  # ---- The property -------------------------------------------------------------------------

  defp filters, do: oneof([[], [:x], [:y], [:x, :y]])

  defp change,
    do: frequency([{3, :keep}, {2, {:assign, filters()}}, {1, {:extend, filters()}}])

  defp helper, do: let([i <- change(), e <- change()], do: %{include: i, exclude: e})

  defp cli do
    let [i <- oneof([nil, [:x], [:y]]), e <- oneof([nil, nil, [:x], [:y]])] do
      Map.new(for {key, list} <- [include: i, exclude: e], list != nil, do: {key, list})
    end
  end

  defp umbrella do
    let specs <-
          vector(
            length(@names),
            let([c <- cli(), hs <- oneof([[helper()], [helper(), helper()]]), s <- boolean()],
              do: %{cli: c, helpers: hs, suite?: s}
            )
          ) do
      Enum.zip(@names, specs)
    end
  end

  defp sublists([]), do: [[]]

  defp sublists([head | tail]) do
    rest = sublists(tail)
    Enum.map(rest, &[head | &1]) ++ rest
  end

  defp as_sets(ran), do: Map.new(ran, fn {key, list} -> {key, MapSet.new(list)} end)

  property "an app not said to inherit runs under the same filters after any choice of " <>
             "earlier apps, and the helper changes no suite's filters",
           [numtests: 300],
           %{apps: apps} do
    forall [umbrella, initial] <- [
             umbrella(),
             let([i <- filters(), e <- filters()], do: %{include: i, exclude: e})
           ] do
      probed = probe(umbrella, initial, apps)
      whole = model(umbrella, initial)

      transparent? =
        for({name, ran, _} <- probed, do: {name, ran}) == whole

      sound? =
        umbrella
        |> Enum.with_index()
        |> Enum.all?(fn {{name, _app} = entry, index} ->
          {^name, _ran, inherits?} = Enum.at(probed, index)
          {^name, ran} = Enum.at(whole, index)

          inherits? or
            Enum.all?(sublists(Enum.take(umbrella, index)), fn earlier ->
              {^name, alone} = List.last(model(earlier ++ [entry], initial))
              as_sets(alone) == as_sets(ran)
            end)
        end)

      (transparent? and sound?)
      |> when_fail(IO.puts("as probed: " <> inspect(probed, pretty: true)))
    end
  end
end
