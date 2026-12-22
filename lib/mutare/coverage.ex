defmodule Mutare.Coverage do
  @moduledoc """
  Read back the coverage the metamutant recorded during the probe run.

  The metamutant self-records coverage **synchronously, in the test process**, as
  the suite runs (`Mutare.Coverage.Recorder` generates the recording code); at suite end
  an `ExUnit.after_suite/1` hook dumps it to a file. Umbrella suites in one VM
  share tables, and each dump contains all earlier hits.

  The dump is three things, all keyed by **mutant id** (no metamutant↔original line
  mapping — the original line is only for the report):

    * `:aggregate` — the set of mutant ids whose selector ran *at all*, in any
      process (test body, `setup`, `setup_all`, a spawned task). This is the
      **no-coverage** signal: an id not in it can never be killed, so skip it and
      keep it out of the score's denominator.
    * `:by_file` — `%{test_file => MapSet(mutant ids)}`: which mutant ids each test
      *file* covered. A line running in the test process is labeled directly; one
      running in a `Task` it spawned is attributed via the caller chain; one running
      in a module's `setup_all` is attributed via the `__ex_unit__/2` stacktrace
      frame (module-granular, the file selection needs). This drives per-file **test
      selection**.
    * `:unlabeled` — the set of mutant ids with a hit the probe could not place in a test
      file: its test's module has neither a compile source nor an ExUnit case file, or,
      far more often, the selector ran in a process with no
      recoverable test label *at all* — a bare spawn, a `setup`-registered `on_exit`
      closure, or the rare `setup_all` whose work happened off-stack in a `Task` it
      spawned (an `on_exit` registered in a test body *is* recovered, via its
      closure frame in ExUnit's per-test runner process, and a process that declared
      its owner with `Mutare.CoverageAttribution.attribute_to/1` is attributed to that
      owner's test). An id here
      was covered, but cannot be attributed to a specific test, so the caller runs the
      **whole suite** for it — even if `:by_file` *also* attributes it to some file,
      since that partial attribution would otherwise mask the unlabeled coverage and
      manufacture a false survivor.

  Two more keys carry the finer **test-case** granularity `:tests` selection uses
  (both keyed by mutant id), and a third says where those tests live:

    * `:by_test` — `%{mutant id => MapSet(runnable test names)}`: the individual
      ExUnit tests (`test `/`doctest `/`property ` names) that covered each id, so a
      mutant can run those tests of a file by name instead of the whole file.
    * `:wholefile` — the set of ids whose covering files must keep their original
      filters. A `setup_all` or `on_exit` can cover an id outside a single runnable
      test. Selecting by name can also drop a skipped test that the helper explicitly
      included.
    * `:test_names` — `%{test_file => %{mutant id => MapSet({module, name})}}`:
      `:by_test` kept apart by the file each test is in, each test with its module. A name
      two modules share is listed under each, against the ids its own test of that name
      covered.

  The dump also describes test discovery:

    * `:loaded_files` — `%{test_file => app directory}`: every test file the run loaded,
      root-relative (absolute for one outside the root), with the root-relative directory
      of the app whose suite loaded it (`"."` for a single app). A test file is the source
      of an ExUnit case module in a script `mix test` itself selected and required,
      whether or not its tests covered anything. A case script loaded any other way — by
      a test helper, or from inside a test file — is not one.
    * `:test_modules` — `%{test_file => [module]}`: the test modules of each file that
      the run saw cover something, which any run of that file starts. Every file of
      `:by_file` has at least one: a hit is placed in a file through its test module. A
      dump in which one has none is unusable.
    * `:times` — `%{files: %{test_file => ms}, run_ms: ms}`: how long each file's test
      modules took, and how long ExUnit ran tests in all; `%{}` where no suite of the run
      kept the helper among its formatters, and a file is absent where its suite did not.
    * `:excluded` — `%{test_file => [test names]}`: the tests each suite's filters
      excluded, for every file of a suite where the helper's reading of those filters
      adds up to ExUnit's own count of excluded tests. A file of any other suite is
      absent, as is every file in an older dump.
    * `:miscounted` — `%{test_file => {derived, counted}}`: the files of a suite where
      it did not add up, with the helper's count and ExUnit's (`nil` if it gave none).

  `Mutare.Runner.CoverageProbe` reconciles them all. A valid empty aggregate means
  no emitted mutant was covered. The helper writes an explicit error if any
  capture table is missing, so lost capture data cannot masquerade as zero hits,
  and it always writes all eleven required keys — a dump missing one is malformed, not a
  partial capture, and is rejected like any other wrong shape.

  Three more keys name files and directories rather than ids. `:unrecorded` lists the test
  files and helpers that ran before recording began
  (`Mutare.Coverage.Recorder.tables_ast/1` explains when). It never reaches a `t:t/0`: a
  dump that names any is incomplete, so `read_dump/2` returns
  `{:error, {:unrecorded_tests, files}}` instead, and the probe degrades to run-all.
  `:suites` maps the directory of each app whose helper Mutare wrapped, or whose suite ran
  after one, to the test directories Mix gave that suite. `:unnarrowable` maps each suite
  a narrowed run could fail to reproduce to the reason (`t:unnarrowable/0`). The runner
  routes each selected file to the app `:loaded_files` says loaded it, and narrows
  whole-suite runs only when every such file loaded where its test directories say and
  every app's suite used the directories Mutare read. An unnarrowable app then keeps the
  whole suite for itself and for each app it depends on
  (`Mutare.Project.app_test_scopes/5`).

  What these keys can take for granted is that the suite ran as the `test` task runs it
  and no other way: a sandbox `mix test` runs no alias the project wrote
  (`Mutare.Project.TestAlias`), and a project whose alias Mutare cannot replace gets no
  probe.

  Schema dumps record `{file_namespace, local_id}` identities; standalone
  transforms record integers. On disk, each id collection groups local ids under
  their namespace (`nil` for integers), so a file path appears once per group, not
  once per id. `read_dump/2` flattens the groups and accepts
  `Mutare.RuntimeId.index(schema.sites)` to translate every collection to report
  ids before the runner consumes it. An unknown identity invalidates the dump and
  triggers run-all, never false no-coverage. `read_dump/1` exposes the runtime
  identities as recorded.

  Why not `:cover`: its counters live in a single global table keyed
  `{module, line}` with no per-process partition, so attributing coverage to a
  test in one run needs a per-test snapshot, and the only global per-test signal
  ExUnit emits is an async cast to formatters that races test execution (fast
  `async: false` modules' coverage is lost). Self-recording in the metamutant
  sidesteps that entirely — and is process-agnostic for the aggregate, so it is a
  *better* no-coverage detector than `:cover` ever was.
  """

  require Logger

  @typedoc """
  The decoded dump. Keyed by mutant id throughout, but for `loaded_files`, `suites` and
  `unnarrowable`:

    * `aggregate` — the process-agnostic hit set (no-coverage detection).
    * `by_file` — per-test-*file* attribution (`:coverage` selection, and the
      `:tests` fallback).
    * `unlabeled` — the whole-suite hit set.
    * `by_test` — per-test-*case* attribution: `id => runnable test names` that
      covered it (`:tests` narrowing).
    * `wholefile` — ids `:tests` must keep at file granularity due to a
      `setup_all`/`on_exit`, or a suite that included `:skip`.
    * `test_names` — per test file, the covering tests in `by_test`, each by module and name.
    * `loaded_files` — each test file the run loaded → the directory of the app whose
      suite loaded it.
    * `test_modules` — per test file, its test modules that covered something: at least
      one for every file of `by_file`, and so for every file a selection names.
    * `excluded` — per test file the run loaded, the names of the tests its configuration
      excluded (none, for most files). A file absent from it is one whose exclusions are
      not known, and so is one marked `{:miscounted, derived, counted}`: there the probe's
      reading of the suite's filters gave `derived` excluded tests and ExUnit counted
      `counted`. `:tests` selection reads it, since naming a test re-includes every
      excluded test of that name in the files it runs.
    * `suites` — each app directory the probe saw → the test directories its suite used.
    * `times` — how long each test file's modules took in the probe, and how long ExUnit ran
      tests in all (`t:times/0`); `nil` where the probe timed no suite. A file it lacks
      was not timed. `Mutare.Runner.Caps` scales a mutant's cap from it.
    * `unnarrowable` — the app directories among `suites` whose suite a narrowed run could
      not reproduce, each with why (`t:unnarrowable/0`).
  """
  @type t :: %__MODULE__{
          aggregate: MapSet.t(Mutare.RuntimeId.t()),
          by_file: %{String.t() => MapSet.t(Mutare.RuntimeId.t())},
          unlabeled: MapSet.t(Mutare.RuntimeId.t()),
          by_test: %{Mutare.RuntimeId.t() => MapSet.t(String.t())},
          wholefile: MapSet.t(Mutare.RuntimeId.t()),
          test_names: %{
            String.t() => %{Mutare.RuntimeId.t() => MapSet.t(Mutare.TestSelection.test_id())}
          },
          loaded_files: %{String.t() => String.t()},
          test_modules: %{String.t() => MapSet.t(String.t())},
          excluded: %{String.t() => excluded()},
          suites: %{String.t() => [String.t()]},
          times: times() | nil,
          unnarrowable: %{String.t() => unnarrowable()}
        }

  @typedoc "What is known of the tests one test file's suite excluded (`t:t/0`'s `excluded`)."
  @type excluded ::
          MapSet.t(String.t()) | {:miscounted, non_neg_integer(), non_neg_integer() | nil}

  @typedoc """
  The probe's times, in ms: `files`, each test file → the time its test modules took, from
  each module's start to its finish, summed; `run_ms`, the time ExUnit ran tests in, over
  every suite of the run.
  """
  @type times :: %{files: %{String.t() => non_neg_integer()}, run_ms: non_neg_integer()}

  @typedoc """
  Why a narrowed umbrella run could not reproduce the suite the probe saw.

    * `:inherited_filters` — the app ran under an `include:` or `exclude:` list (or
      `only_test_ids`) that an earlier umbrella app's suite left and that neither the
      command line nor a helper of the app's own assigned. A narrowed run may skip the
      helper that set or cleared it. This prevents file selection too.
    * `:respelled` — the app sets `test_load_filters:` and spells a test path otherwise
      than relative to the app, so the narrowed spelling could change what Mix loads
      (the filters are asked about paths as spelled).
  """
  @type unnarrowable :: :inherited_filters | :respelled

  @unnarrowable [:inherited_filters, :respelled]

  @enforce_keys [
    :aggregate,
    :by_file,
    :unlabeled,
    :by_test,
    :wholefile,
    :test_names,
    :loaded_files,
    :test_modules,
    :suites,
    :unnarrowable
  ]
  defstruct @enforce_keys ++ [excluded: %{}, times: nil]

  @doc """
  Read and decode the probe's coverage dump at `path`.

  An optional runtime-to-report index translates every recorded identity. Omitting
  it returns raw runtime identities, useful for inspecting a standalone dump.

  Returns `{:error, _}` on anything unusable (missing file, truncated/garbled
  payload, a capture error from the helper, unexpected shape — including a
  well-formed outer map whose *nested* keys, ids or collections are the wrong type —
  or `{:unrecorded_tests, files}` for tests that ran before recording began)
  — the caller degrades such uncertainty to running the whole suite, never to a
  false `:no_coverage`. It raises for no input.
  """
  @spec read_dump(Path.t(), map() | nil) :: {:ok, t()} | {:error, term()}
  def read_dump(path, report_ids \\ nil) do
    with {:ok, binary} <- File.read(path),
         {:ok, decoded} <- decode(binary),
         :ok <- valid_shape(decoded),
         :ok <- recorded(decoded.unrecorded),
         {:ok, coverage} <- translate(decoded, report_ids) do
      {:ok, coverage}
    else
      {:error, {:unrecorded_tests, files}} = error ->
        Logger.warning(
          "coverage probe ran #{Enum.join(files, ", ")} before any test helper Mutare " <>
            "wrapped, so their coverage went unrecorded; falling back to run-all"
        )

        error

      {:error, reason} ->
        Logger.warning(
          "coverage dump unusable (#{path}), falling back to run-all: #{inspect(reason)}"
        )

        {:error, reason}

      :bad_shape ->
        Logger.warning("coverage dump has unexpected shape (#{path}), falling back to run-all")
        {:error, :bad_shape}
    end
  end

  defp recorded([]), do: :ok
  defp recorded([_ | _] = files), do: {:error, {:unrecorded_tests, files}}

  # Flatten each namespace group back to runtime identities and, given an index, convert those to
  # report ids — every id-bearing field together, into the `MapSet`s the runner consumes. A
  # missing identity is uncertainty, never an absent hit: the first one stops the translation
  # with `{:error, {:unknown_runtime_id, id}}`, and the runner falls back to running every
  # mutant.
  defp translate(decoded, report_ids) do
    lookup = lookup(report_ids)

    with {:ok, aggregate} <- id_set(decoded.aggregate, lookup),
         {:ok, unlabeled} <- id_set(decoded.unlabeled, lookup),
         {:ok, wholefile} <- id_set(decoded.wholefile, lookup),
         {:ok, by_file} <- map_values(decoded.by_file, &id_set(&1, lookup)),
         {:ok, by_test} <- names_by_id(decoded.by_test, lookup),
         {:ok, test_names} <- map_values(decoded.test_names, &names_by_id(&1, lookup)) do
      {:ok,
       %__MODULE__{
         aggregate: aggregate,
         by_file: by_file,
         unlabeled: unlabeled,
         by_test: by_test,
         wholefile: wholefile,
         test_names: test_names,
         loaded_files: decoded.loaded_files,
         test_modules:
           Map.new(decoded.test_modules, fn {file, modules} -> {file, MapSet.new(modules)} end),
         excluded: excluded(decoded),
         suites: decoded.suites,
         times: times(decoded),
         unnarrowable: decoded.unnarrowable
       }}
    end
  end

  defp times(decoded) do
    case Map.get(decoded, :times, %{}) do
      %{files: _, run_ms: _} = times -> times
      _untimed -> nil
    end
  end

  # A file of a suite that did not add up has no known exclusions, whatever else names it.
  defp excluded(decoded) do
    known =
      Map.new(Map.get(decoded, :excluded, %{}), fn {file, names} -> {file, MapSet.new(names)} end)

    miscounted =
      Map.new(Map.get(decoded, :miscounted, %{}), fn {file, {derived, counted}} ->
        {file, {:miscounted, derived, counted}}
      end)

    Map.merge(known, miscounted)
  end

  # The identity translation: report ids through the index, or the runtime identities as
  # recorded when there is none. Returns `{:ok, id}` or `:error` for an identity the index lacks.
  defp lookup(nil), do: &{:ok, &1}
  defp lookup(report_ids), do: &Map.fetch(report_ids, &1)

  # A namespace-grouped id collection → `{:ok, MapSet}` of translated ids.
  defp id_set(grouped, lookup) do
    grouped
    |> Enum.flat_map(fn {namespace, locals} -> Enum.map(locals, &runtime_id(namespace, &1)) end)
    |> translate_all(lookup)
    |> case do
      {:ok, ids} -> {:ok, MapSet.new(ids)}
      error -> error
    end
  end

  # The per-test attribution — `%{namespace => %{local => names}}` — flattened to
  # `%{id => MapSet(names)}` with every id translated.
  defp names_by_id(by_test, lookup) do
    entries =
      for {namespace, names_by_local} <- by_test,
          {local, names} <- names_by_local,
          do: {runtime_id(namespace, local), MapSet.new(names)}

    with {:ok, ids} <- translate_all(Enum.map(entries, &elem(&1, 0)), lookup) do
      {:ok, ids |> Enum.zip(Enum.map(entries, &elem(&1, 1))) |> Map.new()}
    end
  end

  # Translate every identity (order preserved), or stop at the first the index lacks.
  defp translate_all(runtime_ids, lookup) do
    Enum.reduce_while(runtime_ids, {:ok, []}, fn runtime_id, {:ok, acc} ->
      case lookup.(runtime_id) do
        {:ok, id} -> {:cont, {:ok, [id | acc]}}
        :error -> {:halt, {:error, {:unknown_runtime_id, runtime_id}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  # Apply `fun` (returning `{:ok, value} | {:error, _}`) to each value of `map`, stopping at the
  # first error.
  defp map_values(map, fun) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case fun.(value) do
        {:ok, translated} -> {:cont, {:ok, Map.put(acc, key, translated)}}
        error -> {:halt, error}
      end
    end)
  end

  defp runtime_id(nil, id), do: id
  defp runtime_id(namespace, id), do: {namespace, id}

  # The decoded payload must be a map carrying all required keys with the field types the rest
  # of the module assumes (the helper always writes them all — `Mutare.Coverage.HelperTemplate`). A
  # valid-but-wrong-shaped term (e.g. an atom, or a map missing a key) routes to `:bad_shape` →
  # the caller's run-all fallback, never a false `:no_coverage` and never an unhandled
  # `{:ok, term}` crashing the `with`.
  #
  # The check goes all the way *into* the collections, not just their outer type, because the
  # elements are what the rest of the pipeline consumes: `MapSet.new/1` raises
  # `Protocol.UndefinedError` on a non-enumerable `by_file` value, and a non-binary `by_file` key or
  # `by_test` name reaches `mix test` argv in `Mutare.Runner.CoverageProbe` (`"test:" <> name`
  # raises on a non-binary). Either would escape `read_dump/1` as an exception, contradicting the
  # documented `{:error, _}` contract. The traversal is O(dump) and runs once, right after a full
  # instrumented suite — free next to what it guards.
  defp valid_shape(
         %{
           aggregate: aggregate,
           by_file: by_file,
           unlabeled: unlabeled,
           by_test: by_test,
           wholefile: wholefile,
           test_names: test_names,
           loaded_files: loaded_files,
           test_modules: test_modules,
           unrecorded: unrecorded,
           suites: suites,
           unnarrowable: unnarrowable
         } = dump
       ) do
    if grouped_ids?(aggregate) and
         map_of?(Map.get(dump, :excluded, %{}), &is_binary/1, &names?/1) and
         map_of?(Map.get(dump, :miscounted, %{}), &is_binary/1, &counts?/1) and
         times?(Map.get(dump, :times, %{})) and
         map_of?(test_names, &is_binary/1, &grouped?(&1, fn tests -> test_ids?(tests) end)) and
         map_of?(loaded_files, &is_binary/1, &is_binary/1) and
         map_of?(test_modules, &is_binary/1, &names?/1) and
         grouped_ids?(unlabeled) and
         grouped_ids?(wholefile) and
         map_of?(by_file, &is_binary/1, &grouped_ids?/1) and
         placed?(by_file, test_modules) and
         grouped?(by_test, &names?/1) and
         names?(unrecorded) and
         map_of?(suites, &is_binary/1, &names?/1) and
         map_of?(unnarrowable, &is_binary/1, &(&1 in @unnarrowable)),
       do: :ok,
       else: :bad_shape
  end

  defp valid_shape({:error, {:missing_coverage_table, _table} = reason}), do: {:error, reason}
  defp valid_shape(_other), do: :bad_shape

  # Ids arrive grouped under the file namespace a schema build recorded them with, or under `nil` for
  # a standalone transform's integers. Baseline zero is never a recorded mutant.
  defp grouped_ids?(grouped), do: map_of?(grouped, &namespace?/1, &ids?/1)

  defp namespace?(namespace), do: is_nil(namespace) or (is_binary(namespace) and namespace != "")

  defp id?(id), do: is_integer(id) and id > 0

  # Every file that covered something did so through a test module the dump names. A
  # selection's files are `by_file`'s, and a mutant's run of one is checked against its
  # modules (`Mutare.Sandbox.Command.ran_selection?/3`): a file with none would be checked
  # against nothing.
  defp placed?(by_file, test_modules),
    do: Enum.all?(Map.keys(by_file), &match?([_ | _], Map.get(test_modules, &1)))

  defp ids?(list), do: is_list(list) and Enum.all?(list, &id?/1)

  defp names?(list), do: list_of?(list, &is_binary/1)

  defp test_ids?(list),
    do: list_of?(list, &match?({mod, name} when is_binary(mod) and is_binary(name), &1))

  defp list_of?(list, element?), do: is_list(list) and Enum.all?(list, element?)

  defp times?(%{files: files, run_ms: run_ms} = times) when map_size(times) == 2,
    do: ms?(run_ms) and map_of?(files, &is_binary/1, &ms?/1)

  defp times?(times), do: times == %{}

  defp ms?(ms), do: is_integer(ms) and ms >= 0

  defp counts?({derived, counted}),
    do:
      is_integer(derived) and derived >= 0 and
        (is_nil(counted) or (is_integer(counted) and counted >= 0))

  defp counts?(_other), do: false

  # `%{namespace => %{local id => entries}}`, as the per-test attributions are grouped.
  defp grouped?(map, entries?),
    do: map_of?(map, &namespace?/1, fn by_id -> map_of?(by_id, &id?/1, entries?) end)

  # `Map.to_list/1` rather than enumerating `map` directly: a struct is a map, and enumerating one
  # that implements `Enumerable` (a `MapSet`, say) yields bare elements the `{k, v}` clause would
  # crash on. Expanding the struct to its fields instead lets it fail the key check like any other
  # wrong shape.
  defp map_of?(map, key?, value?) do
    is_map(map) and Enum.all?(Map.to_list(map), fn {k, v} -> key?.(k) and value?.(v) end)
  end

  # `:erlang.binary_to_term` raises on a truncated/garbage payload — turn that
  # into an `{:error, _}` like every other unusable-dump case.
  defp decode(binary) do
    {:ok, :erlang.binary_to_term(binary)}
  rescue
    error -> {:error, error}
  end
end
