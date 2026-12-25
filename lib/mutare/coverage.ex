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
      absent.
    * `:miscounted` — `%{test_file => {derived, counted}}`: the files of a suite where
      it did not add up, with the helper's count and ExUnit's (`nil` if it gave none).

  `Mutare.Runner.CoverageProbe` reconciles them all. A valid empty aggregate means
  no emitted mutant was covered. The helper writes an explicit error if any
  capture table is missing, so lost capture data cannot masquerade as zero hits,
  and it always writes every key named here — a dump missing one is malformed, not a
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

  @bad_shape {:error, :bad_shape}

  @enforce_keys [
    :aggregate,
    :by_file,
    :unlabeled,
    :by_test,
    :wholefile,
    :test_names,
    :loaded_files,
    :test_modules,
    :excluded,
    :suites,
    :times,
    :unnarrowable
  ]
  defstruct @enforce_keys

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
         {:ok, coverage} <- parse(decoded, lookup(report_ids)) do
      {:ok, coverage}
    else
      {:error, {:unrecorded_tests, files}} = error ->
        Logger.warning(
          "coverage probe ran #{Enum.join(files, ", ")} before any test helper Mutare " <>
            "wrapped, so their coverage went unrecorded; falling back to run-all"
        )

        error

      {:error, :bad_shape} = error ->
        Logger.warning("coverage dump has unexpected shape (#{path}), falling back to run-all")
        error

      {:error, reason} ->
        Logger.warning(
          "coverage dump unusable (#{path}), falling back to run-all: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # `:erlang.binary_to_term` raises on a truncated/garbage payload — turn that
  # into an `{:error, _}` like every other unusable-dump case.
  defp decode(binary) do
    {:ok, :erlang.binary_to_term(binary)}
  rescue
    error -> {:error, error}
  end

  # The identity translation: report ids through the index, or the runtime identities as
  # recorded when there is none. Returns `{:ok, id}` or `:error` for an identity the index lacks.
  defp lookup(nil), do: &{:ok, &1}
  defp lookup(report_ids), do: &Map.fetch(report_ids, &1)

  # The dump is parsed, not checked and then read: each parser below takes a term of the
  # payload and returns `{:ok, value}` — the value `t:t/0` holds, ids translated through
  # `lookup` — or the `{:error, reason}` that `read_dump/2` returns, and nothing reads the
  # payload but through one. So a field is built from exactly what was found well-formed,
  # by the one traversal that found it so; the first error stops the parse.
  #
  # The payload must be a map carrying every key (the helper always writes them all —
  # `Mutare.Coverage.HelperTemplate`); any other term, or a map missing a key, is
  # `:bad_shape` → the caller's run-all fallback, never a false `:no_coverage`. A parser
  # goes all the way *into* its collection, because the elements are what the rest of the
  # pipeline consumes: `MapSet.new/1` raises on a non-enumerable, and a non-binary file or
  # test name would reach `mix test` argv in `Mutare.Runner.CoverageProbe`. Either would
  # escape `read_dump/2` as an exception, contradicting its `{:error, _}` contract. The
  # traversal is O(dump) and runs once, right after a full instrumented suite.
  #
  # `unrecorded` is read first: a dump that names any file is incomplete whatever else it
  # holds. An identity the index lacks is uncertainty, never an absent hit: it is
  # `{:unknown_runtime_id, id}`, and the runner falls back to running every mutant.
  defp parse(
         %{
           aggregate: aggregate,
           by_file: by_file,
           unlabeled: unlabeled,
           by_test: by_test,
           wholefile: wholefile,
           test_names: test_names,
           loaded_files: loaded_files,
           test_modules: test_modules,
           excluded: excluded,
           miscounted: miscounted,
           unrecorded: unrecorded,
           suites: suites,
           times: times,
           unnarrowable: unnarrowable
         },
         lookup
       ) do
    with :ok <- recorded(unrecorded),
         {:ok, aggregate} <- id_set(aggregate, lookup),
         {:ok, unlabeled} <- id_set(unlabeled, lookup),
         {:ok, wholefile} <- id_set(wholefile, lookup),
         {:ok, test_modules} <-
           map_of(test_modules, &name/1, &name_set/1),
         {:ok, by_file} <- map_of(by_file, &placed(&1, test_modules), &id_set(&1, lookup)),
         {:ok, by_test} <- entries_by_id(by_test, &name/1, lookup),
         {:ok, test_names} <-
           map_of(test_names, &name/1, fn by_id -> entries_by_id(by_id, &test_id/1, lookup) end),
         {:ok, loaded_files} <- map_of(loaded_files, &name/1, &name/1),
         {:ok, known} <- map_of(excluded, &name/1, &name_set/1),
         {:ok, miscounted} <- map_of(miscounted, &name/1, &miscount/1),
         {:ok, suites} <- map_of(suites, &name/1, &names/1),
         {:ok, times} <- times(times),
         {:ok, unnarrowable} <- map_of(unnarrowable, &name/1, &unnarrowable/1) do
      {:ok,
       %__MODULE__{
         aggregate: aggregate,
         by_file: by_file,
         unlabeled: unlabeled,
         by_test: by_test,
         wholefile: wholefile,
         test_names: test_names,
         loaded_files: loaded_files,
         test_modules: test_modules,
         # A file of a suite that did not add up has no known exclusions, whatever else
         # names it.
         excluded: Map.merge(known, miscounted),
         suites: suites,
         times: times,
         unnarrowable: unnarrowable
       }}
    end
  end

  defp parse({:error, {:missing_coverage_table, _table} = reason}, _lookup), do: {:error, reason}
  defp parse(_other, _lookup), do: @bad_shape

  # The test files and helpers that ran before recording began must be none.
  defp recorded(unrecorded) do
    case names(unrecorded) do
      {:ok, []} -> :ok
      {:ok, files} -> {:error, {:unrecorded_tests, files}}
      error -> error
    end
  end

  # A file, module, directory or test name.
  defp name(name) when is_binary(name), do: {:ok, name}
  defp name(_other), do: @bad_shape

  defp names(list), do: list_of(list, &name/1)

  defp name_set(list), do: set_of(list, &name/1)

  # A covering file: one the dump names a test module of. A selection's files are
  # `by_file`'s, and a mutant's run of one is checked against its modules
  # (`Mutare.Sandbox.Command.ran_selection?/3`): a file with none would be checked against
  # nothing.
  defp placed(file, test_modules) do
    with {:ok, file} <- name(file) do
      if Enum.empty?(Map.get(test_modules, file, [])), do: @bad_shape, else: {:ok, file}
    end
  end

  defp test_id({module, name} = test) when is_binary(module) and is_binary(name), do: {:ok, test}
  defp test_id(_other), do: @bad_shape

  # A suite's two counts of its excluded tests, as `t:excluded/0` marks its files.
  defp miscount({derived, counted})
       when is_integer(derived) and derived >= 0 and
              (is_nil(counted) or (is_integer(counted) and counted >= 0)),
       do: {:ok, {:miscounted, derived, counted}}

  defp miscount(_other), do: @bad_shape

  defp unnarrowable(reason) when reason in @unnarrowable, do: {:ok, reason}
  defp unnarrowable(_other), do: @bad_shape

  # `t:times/0`, or `nil` for the `%{}` of a probe that timed no suite.
  defp times(%{files: files, run_ms: run_ms} = times) when map_size(times) == 2 do
    with {:ok, files} <- map_of(files, &name/1, &ms/1),
         {:ok, run_ms} <- ms(run_ms),
         do: {:ok, %{files: files, run_ms: run_ms}}
  end

  defp times(untimed) when untimed == %{}, do: {:ok, nil}
  defp times(_other), do: @bad_shape

  defp ms(ms) when is_integer(ms) and ms >= 0, do: {:ok, ms}
  defp ms(_other), do: @bad_shape

  # A namespace-grouped id collection, `%{namespace => [local id]}`, flattened to the
  # `MapSet` of its translated ids.
  defp id_set(grouped, lookup) do
    with {:ok, groups} <-
           groups(grouped, fn namespace, locals ->
             list_of(locals, &id(namespace, &1, lookup))
           end),
         do: {:ok, groups |> Enum.concat() |> MapSet.new()}
  end

  # A per-test attribution, `%{namespace => %{local id => [entry]}}`, flattened to
  # `%{id => MapSet(entries)}` with every id translated.
  defp entries_by_id(grouped, entry, lookup) do
    with {:ok, groups} <-
           groups(grouped, fn namespace, by_local ->
             pairs(by_local, &id(namespace, &1, lookup), &set_of(&1, entry))
           end),
         do: {:ok, groups |> Enum.concat() |> Map.new()}
  end

  # Ids arrive grouped under the file namespace a schema build recorded them with, or under
  # `nil` for a standalone transform's integers: each group as `members` parses it, given
  # its namespace.
  defp groups(grouped, members) when is_map(grouped) do
    list_of(Map.to_list(grouped), fn
      {namespace, group} when is_nil(namespace) or (is_binary(namespace) and namespace != "") ->
        members.(namespace, group)

      _unnamed ->
        @bad_shape
    end)
  end

  defp groups(_other, _members), do: @bad_shape

  # One recorded identity, translated. Baseline zero is never a recorded mutant.
  defp id(namespace, local, lookup) when is_integer(local) and local > 0 do
    runtime_id = if namespace, do: {namespace, local}, else: local

    case lookup.(runtime_id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, {:unknown_runtime_id, runtime_id}}
    end
  end

  defp id(_namespace, _other, _lookup), do: @bad_shape

  defp map_of(map, key, value) do
    with {:ok, pairs} <- pairs(map, key, value), do: {:ok, Map.new(pairs)}
  end

  # `Map.to_list/1` rather than enumerating `map` directly: a struct is a map, and enumerating one
  # that implements `Enumerable` (a `MapSet`, say) yields bare elements the `{k, v}` clause would
  # crash on. Expanding the struct to its fields instead lets it fail the key parser like any
  # other wrong shape.
  defp pairs(map, key, value) when is_map(map) do
    list_of(Map.to_list(map), fn {k, v} ->
      with {:ok, k} <- key.(k), {:ok, v} <- value.(v), do: {:ok, {k, v}}
    end)
  end

  defp pairs(_other, _key, _value), do: @bad_shape

  defp set_of(list, element) do
    with {:ok, elements} <- list_of(list, element), do: {:ok, MapSet.new(elements)}
  end

  # Every element parsed, in order, or the first error. Recursing on the cons cell rather
  # than through `Enum` makes an improper list — which `binary_to_term/1` can produce — a
  # wrong shape and not a raise.
  defp list_of(list, element, parsed \\ [])
  defp list_of([], _element, parsed), do: {:ok, Enum.reverse(parsed)}

  defp list_of([head | tail], element, parsed) do
    with {:ok, value} <- element.(head), do: list_of(tail, element, [value | parsed])
  end

  defp list_of(_other, _element, _parsed), do: @bad_shape
end
