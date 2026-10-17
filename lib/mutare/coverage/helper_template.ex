defmodule Mutare.Coverage.HelperTemplate do
  @moduledoc false
  # The **source template** for the dependency-free coverage helper `Mutare.Sandbox` writes into
  # each sandbox as `:mutare_cov` (compiled once, with the app). It lives as a real, compiled
  # module — rather than a `quote |> Macro.to_string` string inside `Mutare.Coverage.Recorder` —
  # so a typo or broken reference in `hit/1`/`dump/1` is caught at *Mutare's* compile time instead
  # of only when a sandbox compiles. `Recorder.helper_source/0` reads this file's source (via
  # `@external_resource`) and rewrites the `defmodule` *line* to `:mutare_cov` at write time
  # (anchored on that line, so the name is free to appear in comments/docs/strings here);
  # `Recorder` also sources the contract constants below from here, so they have a single home.
  #
  # **This module must stay DEPENDENCY-FREE** — its source is copied verbatim into the *target*
  # project's `lib/`, which has no Mutare modules on its path. Reference only stdlib/OTP
  # (`:ets`, `:proc_lib`, `Process`, `File`, `Code`, `System`, `Enum`, `Map`, `Keyword`, `Path`),
  # never a `Mutare.*` module.
  #
  # `hit/2` records into the shared ETS tables (`hit/1` is its form for a standalone transform's
  # un-namespaced ids); `dump/1` (run by `after_suite`, through `suite_finished/1`, which first
  # notes the tests the suite excluded) serialises them to the dump file, mapping
  # each test module to its source file. The label read is OTP-version tolerant:
  # `:proc_lib.get_label/1` on OTP 27+, the `:"$process_label"` process-dictionary key on OTP 26 and
  # earlier. Both `hit` forms return `true`; the spliced record discards the value, so this is a
  # convention the helper's tests pin, not something the record requires.
  #
  # Attribution is recorded at TWO granularities from the one `{module, name}` label. The module
  # half always maps to a test *file* (`@attr_table`) — the granularity file-level selection
  # (`:coverage`) needs. The name half is *also* kept (`@test_table`) whenever it is a **runnable
  # ExUnit test name** (`filterable_name?/1`: a `test `/`doctest `/`property ` prefix), so
  # per-test-case selection (`:tests`) can run a file's covering tests alone, by name (the
  # `{:test, name}` filter `mix test --only test:<name>` sets). A labeled hit
  # whose name is NOT a runnable test — `setup_all` (`:setup_all`), an `on_exit` closure
  # (`-test …`) — is recorded to `@wholefile_table` instead: it covers the id but pins to no single
  # test, so `:tests` must run its whole file (never narrowing away the covering context).

  # All process-global capture state has one descriptor. The written helper has
  # the fixed module name :mutare_cov; this compiled template (and test copies)
  # use fixture state even inside a metamutant of Mutare itself. Resolve at compile
  # time: hit/2 still reads literal table/cache names on its hot path.
  @harness_module :mutare_cov
  @harness_runtime %{
    mode_key: :mutare_probe,
    track_key: :mutare_track,
    env_var: "MUTARE_COVERAGE",
    agg_table: :mutare_cov_agg,
    attr_table: :mutare_cov_attr,
    unlabeled_table: :mutare_cov_unlabeled,
    test_table: :mutare_cov_test,
    wholefile_table: :mutare_cov_wholefile,
    runs_table: :mutare_cov_runs,
    suites_table: :mutare_cov_suites,
    seen_key: :mutare_cov_seen,
    label_key: :mutare_cov_label,
    anchor_key: :mutare_cov_anchor,
    helper_start_key: :mutare_cov_helper_start,
    helper_files_key: :mutare_cov_helper_files,
    selected_table: :mutare_cov_selected,
    mix_pid_key: :mutare_cov_mix_pid,
    excluded_key: :mutare_cov_excluded,
    decide_key: :mutare_cov_decide,
    unrecorded_key: :mutare_cov_unrecorded,
    dump_path_env: "MUTARE_COV_DUMP",
    root_env: "MUTARE_COV_ROOT",
    dump_file: "mutare_cov.terms"
  }
  @fixture_runtime Map.new(@harness_runtime, fn
                     {:dump_file, path} ->
                       {:dump_file, Path.rootname(path) <> ".fixture" <> Path.extname(path)}

                     {key, value} when is_atom(value) ->
                       {key, :"#{value}__fixture"}

                     {key, value} ->
                       {key, value <> "_FIXTURE"}
                   end)
  @runtime if(__MODULE__ == @harness_module, do: @harness_runtime, else: @fixture_runtime)
  @agg_table @runtime.agg_table
  @attr_table @runtime.attr_table
  @unlabeled_table @runtime.unlabeled_table
  @test_table @runtime.test_table
  @wholefile_table @runtime.wholefile_table
  @runs_table @runtime.runs_table
  @suites_table @runtime.suites_table
  @seen_key @runtime.seen_key
  @label_key @runtime.label_key
  @anchor_key @runtime.anchor_key
  @helper_start_key @runtime.helper_start_key
  @helper_files_key @runtime.helper_files_key
  @selected_table @runtime.selected_table
  @mix_pid_key @runtime.mix_pid_key
  @excluded_key @runtime.excluded_key
  @decide_key @runtime.decide_key
  # What `@excluded_key` holds before any suite has finished (`note/4`).
  @none_excluded %{modules: [], files: %{}, miscounted: %{}}
  @unrecorded_key @runtime.unrecorded_key
  @dump_path_env @runtime.dump_path_env
  @root_env @runtime.root_env
  @dump_file @runtime.dump_file

  # Recorder sources bootstrap constants here. The copied helper remains entirely
  # dependency-free, and its runtime never consults Mutare's fixture override env.
  def harness_module, do: @harness_module
  def runtime(:harness), do: @harness_runtime
  def runtime(:fixture), do: @fixture_runtime
  def agg_table, do: @agg_table
  def attr_table, do: @attr_table
  def unlabeled_table, do: @unlabeled_table
  def test_table, do: @test_table
  def wholefile_table, do: @wholefile_table
  def runs_table, do: @runs_table
  def suites_table, do: @suites_table
  def unrecorded_key, do: @unrecorded_key
  def dump_file, do: @dump_file
  def dump_path_env, do: @dump_path_env
  def root_env, do: @root_env

  # Schema-built metamutants call `hit/2` with their file's namespace; a standalone transform calls
  # `hit/1`, whose integer ids are already the runtime identity (namespace `nil`).
  def hit(ids), do: hit(nil, ids)

  def hit(namespace, ids) do
    # Readiness is dynamic. Direct helper calls before table setup, or after a
    # fixture owner exits, must remain inert. The metamutant gate additionally
    # keeps early project code from calling a helper that is not loadable yet.
    case :ets.whereis(@agg_table) do
      :undefined ->
        true

      tid ->
        label = label()

        case unrecorded_ids(tid, namespace, ids, label) do
          :none -> true
          {unrecorded, key} -> record(unrecorded, key)
        end
    end
  end

  # Coverage is set-like per attribution state, not just per id. A long-lived Task keeps its
  # `$callers` chain after the spawning test exits: while the caller is alive the hit is attributed
  # to that test file, but after the caller dies the same process must record the id as unlabeled so
  # selection runs the whole suite. The process-local cache therefore suppresses only repeats under
  # the same attribution key (or anything after an unlabeled hit, which already dominates).
  #
  # The ETS table id is part of each cache entry so tests (and self-hosting edge cases) that
  # delete/recreate the named tables get a fresh seen set instead of silently suppressing new-table
  # writes.
  #
  # The cache is consulted on every instrumented execution, and in a hot loop nearly every call finds
  # all its ids cached — so that path must stay cheap. Each namespace has its own process-dictionary
  # entry, `{@seen_key, namespace} => {tid, seen}`, which costs one hashed lookup
  # per call however many files the process has run and whatever their paths' lengths. (One map
  # keyed by namespace stays flat up to 32 keys, and a flat map compares its binary keys one at a
  # time — NOTES "Stable per-file runtime identities".) An id is stored as `id => %{key => true}`
  # and qualified as `{namespace, id}` — the identity ETS and the dump
  # carry, which keeps local id 1 in two files as two hits even within one process — only once it
  # is to be recorded.
  #
  # Each group also caches its exact co-recording list under `-first`; emitted ids are positive,
  # so negative keys cannot collide with per-id entries and need no tuple allocation per hit.
  # A repeated group can skip the per-id map walk. The head only indexes the cache: the complete
  # list and last raw attribution label must match, so overlapping groups with the same head cannot
  # hide a new id and cache hits need not classify the label again. Equality of a
  # generated literal with the same literal is cheap; separately allocated equal lists may still
  # need a linear comparison. The per-id cache remains the cold path for overlapping groups and
  # changed labels; each group retains only its last label, not every application label it sees.
  defp unrecorded_ids(tid, namespace, ids, label) do
    cache_key = {@seen_key, namespace}

    file_seen =
      case Process.get(cache_key) do
        {^tid, file_seen} when is_map(file_seen) -> file_seen
        _ -> %{}
      end

    if cached_group?(ids, file_seen, label) do
      :none
    else
      # The label is classified once per newly reached group: the same key dedups the
      # process-local cache and tells `record/2` which tables the ids belong in.
      key = attribution_key(label)

      case uncached(ids, file_seen, key) do
        [] ->
          updated = cache_group(file_seen, ids, label)
          if updated != file_seen, do: Process.put(cache_key, {tid, updated})
          :none

        new ->
          updated =
            Enum.reduce(new, file_seen, fn id, file_seen ->
              Map.update(file_seen, id, %{key => true}, &Map.put(&1, key, true))
            end)
            |> cache_group(ids, label)

          Process.put(cache_key, {tid, updated})
          {Enum.map(new, &qualify(namespace, &1)), key}
      end
    end
  end

  defp cached_group?([first | _] = ids, file_seen, label) do
    group_key = -first

    case file_seen do
      %{^group_key => {^ids, nil}} -> true
      %{^group_key => {^ids, ^label}} -> true
      _ -> false
    end
  end

  defp cached_group?(_ids, _file_seen, _label), do: false

  defp cache_group(file_seen, [first | _] = ids, label) do
    Map.put(file_seen, -first, {ids, label})
  end

  defp cache_group(file_seen, _ids, _label), do: file_seen

  # The ids not yet recorded under `key`; an unlabeled record dominates every key. Matching the map
  # in place, rather than folding an accumulator, allocates nothing when every id is cached.
  defp uncached([], _file_seen, _key), do: []

  defp uncached([id | ids], file_seen, key) do
    case file_seen do
      %{^id => %{unlabeled: _}} -> uncached(ids, file_seen, key)
      %{^id => %{^key => _}} -> uncached(ids, file_seen, key)
      _ -> [id | uncached(ids, file_seen, key)]
    end
  end

  defp qualify(nil, id), do: id
  defp qualify(namespace, id), do: {namespace, id}

  # A concrete (runnable-test) label dedups per `{mod, name}`, so one id recorded under test A does
  # not suppress the same id under sibling test B in the same module — both names must reach
  # `@test_table` for `:tests` to narrow to either. A non-narrowable labeled hit (`setup_all`/
  # `on_exit`) dedups per module (`{:labeled, mod}`) — its name is not a key `:tests` uses.
  defp attribution_key({mod, name}) when is_atom(mod) do
    if filterable_name?(name), do: {:test, mod, name}, else: {:labeled, mod}
  end

  defp attribution_key(_label), do: :unlabeled

  # `key` is the classification `unrecorded_ids/4` already made (`attribution_key/1`), so a
  # label is read as a runnable test name once per newly reached group, not once per id.
  # Inserts stay one object at a time: most groups hold one to three ids, where building a
  # list per table costs more than the calls it saves (NOTES "Coverage first hits").
  defp record(ids, key) do
    Enum.each(ids, fn id ->
      :ets.insert(@agg_table, {id})
      attribute(key, id)
    end)

    true
  end

  # A runnable ExUnit test name: module → file is the granularity `:coverage` (and the
  # `:tests` fallback) needs, and the name is the finer key `:tests` narrows with (the
  # `{:test, name}` filter, `Mutare.Sandbox.Command.TestNames`).
  defp attribute({:test, mod, name}, id) do
    :ets.insert(@attr_table, {{mod, id}})
    :ets.insert(@test_table, {{mod, name, id}})
  end

  # Labeled, but NOT a single runnable test: `setup_all` (`:setup_all`) or an `on_exit`
  # closure (`-test …`). It covers the id through a module-scoped context, so `:tests` must
  # run the whole file — narrowing to named tests would drop the covering context and
  # manufacture a false survivor.
  defp attribute({:labeled, mod}, id) do
    :ets.insert(@attr_table, {{mod, id}})
    :ets.insert(@wholefile_table, {id})
  end

  # No recoverable test label — the line ran in a bare spawn, a `setup`-registered `on_exit`
  # closure, or a `setup_all` whose work ran off-stack in a `Task` (an ordinary `setup_all`,
  # and an `on_exit` registered in a test body, are recovered by tier 3, `stacktrace_label/1`,
  # and take a labeled clause above). Record it so the caller runs the whole suite for this id
  # rather than trusting partial per-file attribution (a test that also touches the line
  # directly would otherwise mask this run and manufacture a false survivor).
  defp attribute(:unlabeled, id), do: :ets.insert(@unlabeled_table, {id})

  # Is `name` a **runnable** ExUnit test name — one `mix test --only test:<name>` can select? The
  # three ExUnit generators name their bodies `:"test …"`, `:"doctest …"`, `:"property …"` (the
  # embedded space cannot occur in an ordinary identifier, so it never collides with a target's own
  # function). This is the exact rule `test_label/2`/`closure_test_label/2` key on — so a
  # `setup_all` (`:setup_all`, no space) and an `on_exit` closure (`-test …`, leading `-`) both
  # fail it and stay whole-file. Anything unexpected also fails → whole-file, the conservative side.
  defp filterable_name?(name) when is_atom(name) do
    case Atom.to_string(name) do
      "test " <> _ -> true
      "doctest " <> _ -> true
      "property " <> _ -> true
      _ -> false
    end
  end

  defp filterable_name?(_), do: false

  @doc false
  # The after-suite callback as ExUnit holds it (`Mutare.Coverage.Recorder.after_suite_ast/0`):
  # a remote capture, which a later helper can find among ExUnit's callbacks, as it could
  # not find a closure, and so registers once. The filter decision comes from the function
  # the registering helper left (`decide_with/1`), asked as each suite ends: an umbrella
  # runs one suite per app, each under its own filters.
  def suite_finished(stats),
    do: suite_finished(stats, :persistent_term.get(@decide_key).())

  @doc false
  # Keeps `decide_now`, which answers ExUnit's filter decision under the filters in force
  # when it is called, for `suite_finished/1`.
  def decide_with(decide_now) when is_function(decide_now, 0),
    do: :persistent_term.put(@decide_key, decide_now)

  @doc false
  # Note the tests the suite that just finished excluded, then write the dump. `stats` is
  # what ExUnit hands the callback; `decide` is ExUnit's own filter decision under that
  # suite's filters (`ExUnit.Filters.eval/4`, closed over them), handed in so that this
  # module calls nothing of ExUnit's by name.
  def suite_finished(stats, decide) do
    note_excluded(stats, decide)
    dump(stats)
  end

  # Which tests the suite's configuration excluded, by test file: what `:tests` selection
  # must know, since naming a test re-includes every excluded test of that name. No event
  # says so to an after-suite callback, and a formatter, which is told, can be displaced
  # (`mix test --formatter`). So the decision is asked again of ExUnit's own function, over
  # the tests of every case module loaded since the last suite finished (an umbrella runs
  # one suite per app in one VM, each under its own filters, and the one callback runs as
  # each ends; a second call for the same suite would find no such module).
  defp note_excluded(stats, decide) do
    noted = :persistent_term.get(@excluded_key, @none_excluded)
    seen = MapSet.new(noted.modules)
    fresh = case_modules(&(not MapSet.member?(seen, &1)))
    :persistent_term.put(@excluded_key, note(noted, fresh, stats, decide))
  end

  @doc false
  # `noted` with the suite of the `fresh` case modules. The tags each test is decided on are
  # prepared here as `ExUnit.Runner` prepares them, and that step is ExUnit's to change. So
  # the suite's files are kept only where the answer adds up to ExUnit's own count of the
  # tests it excluded (`stats`). Where it does not, their exclusions are unknown, and each
  # is noted as `miscounted` with the two counts, for the run to say so.
  def note(%{modules: modules, files: files, miscounted: miscounted}, fresh, stats, decide) do
    {derived, suite} = excluded(fresh, decide)

    counted =
      case stats do
        %{excluded: count} when is_integer(count) -> count
        _ -> nil
      end

    noted = %{modules: fresh ++ modules, files: files, miscounted: miscounted}

    if derived == counted do
      merged = Map.merge(files, suite, fn _file, names, more -> Enum.uniq(names ++ more) end)
      %{noted | files: merged}
    else
      suite =
        for mod <- fresh, file = source_file(mod), file != nil, do: {file, {derived, counted}}

      %{noted | miscounted: Map.merge(miscounted, Map.new(suite))}
    end
  end

  @doc false
  # `{count, %{file => names}}`: how many tests of the case `modules` `decide` excludes, as
  # ExUnit counts them (a parameterized module runs, and counts, once per parameter map),
  # and their names by source file. A file with a module that does not describe itself as
  # an ExUnit case of the expected shape is left out: its exclusions are unknown.
  def excluded(modules, decide) do
    {count, files} =
      Enum.reduce(modules, {0, %{}}, fn mod, {count, files} ->
        {counted, names} =
          case excluded_tests(mod, decide) do
            {runs, names} -> {runs * length(names), names}
            :unknown -> {0, :unknown}
          end

        case source_file(mod) do
          nil -> {count + counted, files}
          file -> {count + counted, Map.update(files, file, names, &join(&1, names))}
        end
      end)

    {count, for({file, names} when is_list(names) <- files, into: %{}, do: {file, names})}
  end

  defp join(names, more) when is_list(names) and is_list(more), do: Enum.uniq(names ++ more)
  defp join(_names, _more), do: :unknown

  # The tags `ExUnit.Runner` adds to a test's own before it decides. From 1.19 it adds the
  # group the module is scheduled in, which for a synchronous module is none, whatever the
  # module declares. 1.18 adds no group tag, and adding one here, even `nil`, would let a
  # `test_group` filter decide a test ExUnit decided without it.
  if Version.match?(System.version(), ">= 1.19.0-dev") do
    defp filter_context(mod, async?, group),
      do: %{module: mod, async: async?, test_group: if(async?, do: group)}
  else
    defp filter_context(mod, async?, _group), do: %{module: mod, async: async?}
  end

  defp excluded_tests(mod, decide) do
    with %{tests: tests} when is_list(tests) <- mod.__ex_unit__(),
         true <- function_exported?(mod, :__ex_unit__, 1),
         %{async?: async?, group: group, parameterize: parameterize} <- mod.__ex_unit__(:config),
         true <- is_nil(parameterize) or is_list(parameterize),
         true <- Enum.all?(tests, &match?(%{name: name, tags: %{}} when is_atom(name), &1)) do
      context = filter_context(mod, async?, group)

      names =
        for test <- tests,
            tags = test.tags |> Map.merge(context) |> Map.put(:test, test.name),
            match?({:excluded, _why}, decide.(tags, tests)),
            do: Atom.to_string(test.name)

      {if(parameterize, do: length(parameterize), else: 1), names}
    else
      _ -> :unknown
    end
  end

  def dump(_suite_result) do
    # Every umbrella app's `after_suite` calls this; the ETS tables are shared and accumulate-only,
    # so each write is the full union and the last app to finish wins. The path is absolute (set by
    # the probe) so a per-app cwd doesn't scatter N partial dumps. An error must overwrite any
    # earlier dump too: leaving that file in place would let the reader trust stale coverage.
    note_suite()
    attribute_test_modules()
    dump_path = System.get_env(@dump_path_env) || @dump_file
    File.write!(dump_path, :erlang.term_to_binary(dump_payload()))
  end

  defp dump_payload do
    # Serialise plain data (lists, not `MapSet`s) so the reader makes no assumption about a
    # struct's wire representation. A missing table means capture failed, whereas existing
    # empty tables mean no emitted mutant ran. Read all six successfully before producing a
    # coverage map; otherwise write an explicit error without crashing the after-suite hook.
    with {:ok, aggregate} <- table_entries(@agg_table),
         {:ok, unlabeled} <- table_entries(@unlabeled_table),
         {:ok, wholefile} <- table_entries(@wholefile_table),
         {:ok, attributed} <- table_entries(@attr_table),
         {:ok, tests} <- table_entries(@test_table),
         {:ok, runs} <- table_entries(@runs_table),
         {:ok, suites} <- table_entries(@suites_table) do
      aggregate = group(for {id} <- aggregate, do: id)
      unlabeled = for {id} <- unlabeled, do: id
      wholefile = group(for {id} <- wholefile, do: id)

      # Every hit of a test also enters the module table, so these are all the modules the
      # dump places in a file: each is asked for its source once.
      sources =
        Map.new(for({{mod, _id}} <- attributed, uniq: true, do: mod), &{&1, source_file(&1)})

      # A module with no file to run makes each id it covered as uncertain as an unlabeled
      # hit: left out, the other files that cover the id would decide it alone.
      {unplaced, by_file} =
        attributed
        |> Enum.group_by(fn {{mod, _id}} -> sources[mod] end, fn {{_mod, id}} -> id end)
        |> Map.pop(nil, [])

      # Per-test-case attribution: namespace → local id → the runnable test names that covered it.
      # Names are strings (the `{:test, name}` filter's value); `:tests` unions them with the
      # covering files from `by_file`. An id in a shared lib carries every covering test name.
      by_test = grouped_names(tests, fn _mod, name -> name end)

      # Mix filters by name, and the witness's census is asked for the very test that
      # covered the id: its module beside its name, since two modules may name a test alike.
      test_names =
        tests
        |> Enum.group_by(fn {{mod, _name, _id}} -> sources[mod] end)
        |> Map.delete(nil)
        |> Map.new(fn {file, entries} ->
          {file, grouped_names(entries, fn mod, name -> {Atom.to_string(mod), name} end)}
        end)

      # The test files whose modules were loaded and the test helpers Mix had
      # required, when recording began (`Mutare.Coverage.Recorder.tables_ast/1` takes the
      # snapshot). Each could have run code unrecorded, so the reader refuses the coverage when
      # any is named.
      {modules, required} = :persistent_term.get(@unrecorded_key, {[], []})
      unrecorded = Enum.uniq(test_files(modules) ++ test_helpers(required)) |> Enum.sort()

      # Every test file the suite has run so far, each with the directory of the app whose
      # suite loaded it, as `attribute_test_modules/0` claimed it. The runner checks these
      # against the test directories it routes and narrows by.
      test_files = test_files(Enum.filter(:erlang.loaded(), &test_module?/1), runs)

      %{
        aggregate: aggregate,
        by_file: Map.new(by_file, fn {file, ids} -> {file, group(ids)} end),
        unlabeled: group(unplaced ++ unlabeled),
        by_test: by_test,
        wholefile: wholefile,
        test_names: test_names,
        loaded_files: loaded_files(),
        test_modules: test_modules(sources),
        excluded: :persistent_term.get(@excluded_key, @none_excluded).files,
        miscounted: :persistent_term.get(@excluded_key, @none_excluded).miscounted,
        unrecorded: unrecorded,
        test_files: test_files,
        suites: Map.new(suites, fn {dir, dirs, _unnarrowable} -> {dir, dirs} end),
        unnarrowable: for({dir, _dirs, why} <- suites, why != nil, into: %{}, do: {dir, why})
      }
    end
  end

  defp grouped_names(tests, entry) do
    Enum.reduce(tests, %{}, fn {{mod, name, id}}, acc ->
      {namespace, local} = unqualify(id)
      name = entry.(mod, to_string(name))

      Map.update(acc, namespace, %{local => [name]}, fn locals ->
        Map.update(locals, local, [name], &[name | &1])
      end)
    end)
  end

  # The test files the run loaded: the source of every ExUnit case module in a script that
  # `mix test` itself selected and required (`trace/2`), after the test helpers. A case module
  # compiled with the app (one in a support `.ex`, say) has a `.beam` on its code path and is
  # not a test file `mix test` runs. Whether or not anything it covered was instrumented, so
  # a file whose tests reached no mutant is listed too. Not a case script loaded any other
  # way — required or evaluated from inside a test file, say: Mix did not select it, and its
  # edits can change what the file that loads it covers. With no tracer installed (no helper
  # ended), nothing is known to be one.
  defp loaded_files do
    case :ets.whereis(@selected_table) do
      :undefined ->
        []

      table ->
        for file <- scripts() -- :persistent_term.get(@helper_files_key, []),
            :ets.member(table, file),
            do: file
    end
  end

  # The test modules of each file that this run saw cover something: each ran a test here,
  # so a run that loads its file starts it. A mutant's run of a file is checked against them
  # (`Mutare.Sandbox.Command.ran_selection?/3`). Not every case module a file defines: one
  # compiled with `register: false`, or defined inside a test body, is run by no suite.
  defp test_modules(sources) do
    for {mod, file} when file != nil <- sources, reduce: %{} do
      modules -> Map.update(modules, file, [Atom.to_string(mod)], &[Atom.to_string(mod) | &1])
    end
  end

  @doc false
  # A compiler tracer, installed where the test helpers end (`Mutare.Coverage.Recorder.after_suite_ast/0`),
  # so it sees Mix require the test files. Mix hands each to a worker of the parallel compiler,
  # which notes in the worker's process dictionary the file it was given and, with its own
  # pid, its parent's: the process that called the compiler, which is the one that ran the
  # helpers (`helpers_loaded/0`). A file whose compilation starts in such a worker, under
  # that very name, is one Mix selected. A script the file loads compiles in the same
  # worker under another name, a worker of a compiler some test file started has another
  # parent, and a script evaluated rather than required may start no compilation at all:
  # none of them is noted, which is the point of asking for the positive. The two keys are
  # the compiler's own; were they to move, nothing would be noted (NOTES "The probe's
  # census of test files").
  def trace(:start, %{file: file}) do
    pid = self()
    mix = :persistent_term.get(@mix_pid_key, nil)

    if Process.get(:elixir_compiler_info) == {mix, pid} and
         Process.get(:elixir_compiler_file) == file do
      :ets.insert(@selected_table, {relative(file)})
    end

    :ok
  end

  def trace(_event, _env), do: :ok

  @doc false
  # Run where each test helper ends (`Mutare.Coverage.Recorder.after_suite_ast/0`). A case
  # module's script loaded since the helper began (`Recorder.tables_ast/1` notes the modules
  # loaded then) — the helper itself, or a support script it required — is no test file Mix
  # selected, and it may configure the tests that are: its edits must not count as one file's.
  # Only those: an umbrella's apps run one after another in one VM, so an earlier app's test
  # files are loaded by the time a later app's helper ends.
  def helpers_loaded do
    # What `trace/2` needs: somewhere the compiler's workers can note a file, and the
    # process that will call the compiler for the test files, which is this one.
    if :ets.whereis(@selected_table) == :undefined do
      :ets.new(@selected_table, [:named_table, :public, :set])
    end

    :persistent_term.put(@mix_pid_key, self())
    before = MapSet.new(:persistent_term.get(@helper_start_key, []))
    loaded = :persistent_term.get(@helper_files_key, [])
    fresh = scripts(&(not MapSet.member?(before, &1)))
    :persistent_term.put(@helper_files_key, Enum.uniq(loaded ++ fresh))
  end

  defp scripts(include? \\ fn _mod -> true end) do
    for mod <- case_modules(include?),
        file = source_file(mod),
        file != nil,
        uniq: true,
        do: file
  end

  # The ExUnit case modules compiled in this VM: the ones a suite here can have run. One
  # compiled with the app has a `.beam`, and registered with no suite.
  defp case_modules(include?) do
    for {mod, _loaded} <- :code.all_loaded(),
        include?.(mod),
        function_exported?(mod, :__ex_unit__, 0),
        script_module?(mod),
        do: mod
  end

  defp script_module?(mod) do
    case :code.which(mod) do
      [] -> true
      path when is_list(path) -> Path.extname(List.to_string(path)) != ".beam"
      _other -> false
    end
  end

  # Root-relative, or absolute when a test file lies outside the root.
  defp test_files(modules) do
    modules |> Enum.flat_map(&List.wrap(source_file(&1))) |> Enum.uniq() |> Enum.sort()
  end

  # Root-relative, as `test_files/1`'s are.
  defp test_helpers(required) do
    root = root()

    for file <- required, Path.basename(file) == "test_helper.exs" do
      Path.relative_to(file, root)
    end
  end

  # `%{file => app dirs}`: each loaded test module's file, with the root-relative directory
  # (`"."` for the root) of the suite that loaded it.
  defp test_files(modules, runs) do
    ran_in = Map.new(runs)

    Enum.reduce(modules, %{}, fn module, acc ->
      case source_file(module) do
        nil ->
          acc

        file ->
          dirs = ran_in |> Map.get(module) |> List.wrap()
          Map.update(acc, file, dirs, &(&1 ++ dirs))
      end
    end)
    |> Map.new(fn {file, dirs} -> {file, dirs |> Enum.uniq() |> Enum.sort()} end)
  end

  defp test_module?(module), do: function_exported?(module, :__ex_unit__, 0)

  defp table_entries(table) do
    {:ok, :ets.tab2list(table)}
  rescue
    ArgumentError -> {:error, {:missing_coverage_table, table}}
  end

  # Every id collection in the dump groups local ids under the namespace they were recorded with
  # (`nil` for `hit/1`'s integers). The external term format shares nothing, so a flat list of
  # `{namespace, id}` would spell the file path out in full once per recorded id.
  defp group(ids) do
    Enum.reduce(ids, %{}, fn id, acc ->
      {namespace, local} = unqualify(id)
      Map.update(acc, namespace, [local], &[local | &1])
    end)
  end

  defp unqualify({_namespace, _id} = qualified), do: qualified
  defp unqualify(id), do: {nil, id}

  # The owning test's `{module, name}` label, used to attribute coverage to a test *file*. Resolved
  # for the process that ran the line (`self()`), and — failing that — for the processes it acts
  # for (`recovered_label/2`), by `label_of/1`. Two signals back it:
  #
  #   1. a `$process_label` (`proc_label/1`) naming an ExUnit case (`exunit_label/1`) — ExUnit's
  #      runner labels the test process directly on **Elixir 1.19+**, and a `Task` records its
  #      `$callers` chain, so a task started from a test belongs to that test;
  #   2. an ExUnit test / `setup_all` frame on the process's current stack (`stacktrace_label/1`) —
  #      the only signal on **Elixir 1.18**, whose runner does *not* label the test process
  #      (`Process.set_label` was added to it in 1.19): a direct test then has no label and no
  #      caller chain, but its own `:"test …"` function is on the stack; a `setup_all` carries the
  #      `{module, __ex_unit__, 2}` frame on every version; and a `Task`'s awaiting caller still has
  #      its test frame (read cross-process).
  #
  # An `on_exit` callback registered in a test body is recovered too (`on_exit_frame/1`): its
  # closure frame names the owning test module, and ExUnit's per-test runner-loop frame scopes the
  # match. A bare spawn / a `setup`-registered `on_exit` closure matches nothing (no label, no live
  # caller chain, no recognisable frame) → `nil`, and the caller routes that id to the unlabeled
  # bucket (whole suite). Only the module is needed for file-granular selection; the name half is
  # incidental.
  #
  # Cost discipline — this runs on EVERY hit, inside the target's hottest loops, so each tier pays
  # only what its freshness contract needs:
  #
  #   * The process's **own** label is re-read every hit, but straight from the process dictionary
  #     (`Process.get/1`, ~free) — `Process.set_label/1` stores the label under `:"$process_label"`
  #     on every Elixir/OTP combination we support, so no `Process.info(self(), :dictionary)`
  #     full-copy is needed. A reusable process that relabels itself between tests/requests is
  #     always seen (stale attribution is worse than the read cost). Checking that it names an
  #     ExUnit case is one export-table lookup.
  #   * The **recovery** tiers (own-stack ExUnit frames; the anchor, `$callers` and `$ancestors`
  #     walk) do stacktrace builds and cross-process `Process.info` reads — a signal round-trip per
  #     pid. Paying that per hit livelocked real probes: a LiveView suite's render/diff loops run in
  #     unlabeled channel processes, and per-hit ancestor walks turned a ~2-minute suite into an
  #     unbounded crawl (the probe looked hung). So the recovery *result* is memoized in the
  #     process dictionary and revalidated per hit with cheap local reads only; it is recomputed
  #     when the `$callers` chain or the anchor changes (a reused worker serving a new caller, a
  #     keep-alive connection re-anchored by its next request) or when the witness pid that
  #     produced the label dies — a long-lived Task outliving its spawning test must degrade to
  #     unlabeled (whole suite) so selection stays conservative.
  defp label do
    case exunit_label(Process.get(:"$process_label")) do
      nil -> recovery_label()
      label -> label
    end
  end

  # A `$process_label` names a test only when its module is an ExUnit case: every `use ExUnit.Case`
  # module exports `__ex_unit__/0` (on every supported Elixir), and ExUnit labels a test process
  # `{case, name}`. Anything else may label a process with a two-tuple too — ecto_sql's
  # `start_owner!/2` labels its owner `{:sql_sandbox_owner, %{started_by: pid}}` — and such a
  # label maps to no test file, so taking it would drop the hit at dump time (`source_file/1`)
  # instead of leaving it to the tiers below, and ultimately to the unlabeled bucket. A mutant also
  # attributed to a real test would then run only that test: a false survivor. A test module is
  # loaded while its tests run, so `function_exported?/3` (which never loads) sees it.
  defp exunit_label({mod, _name} = label) when is_atom(mod) do
    if function_exported?(mod, :__ex_unit__, 0), do: label
  end

  defp exunit_label(_label), do: nil

  # The memoized recovery: `{callers, anchor, witness, label}` under `@label_key`, where `witness`
  # is the pid whose label/stack produced `label` (`self()` for an own-stack recovery). Valid while
  # the `$callers` chain and the anchor are unchanged and the witness is alive; `{callers, anchor,
  # nil, nil}` memoizes "no attribution" (the unlabeled bucket) under the same guard — a later hit
  # with a new caller or anchor re-resolves, and the per-hit own-label read above already catches a
  # self relabel.
  defp recovery_label do
    callers = Process.get(:"$callers")
    anchor = Process.get(@anchor_key)

    case Process.get(@label_key) do
      {^callers, ^anchor, nil, nil} ->
        nil

      {^callers, ^anchor, witness, label} when is_pid(witness) ->
        validate(witness, label, callers, anchor)

      _ ->
        recover(callers, anchor)
    end
  end

  defp validate(witness, label, callers, anchor) do
    if Process.alive?(witness), do: label, else: recover(callers, anchor)
  end

  defp recover(callers, anchor) do
    {witness, label} =
      case stacktrace_label(self()) do
        {mod, _name} = label when is_atom(mod) -> {self(), label}
        _ -> recovered_label(callers, anchor)
      end

    Process.put(@label_key, {callers, anchor, witness, label})
    label
  end

  # `pid`'s owning `{module, name}`: its `$process_label`, else an ExUnit frame on its current stack
  # (so attribution works on Elixir 1.18, which leaves test processes unlabeled — see `label/0`).
  defp label_of(pid) do
    case exunit_label(proc_label(pid)) do
      {mod, _name} = labeled when is_atom(mod) -> labeled
      _ -> stacktrace_label(pid)
    end
  end

  # The processes this one acts for, walked to the first we can attribute a `{module, name}` to,
  # which is returned with the pid that witnessed it (for the memo's liveness check):
  #
  #   * the **anchor** first — a pid some code declared this process to be working for
  #     (`Mutare.CoverageAttribution.attribute_to/1`, under `@anchor_key`): a link no
  #     process-lineage key records, such as a web request's to the test driving the browser
  #     that sent it;
  #   * then `$callers` (set by `Task`) and `$ancestors`. The test pid sits at the tail of the
  #     chain even for nested tasks, so a labeled (or stack-recoverable) owner is found if one
  #     exists.
  #
  # An anchor stands for the process that declared it, so it is resolved as that process would
  # resolve itself: its own label or stack, then *its* anchor, `$callers` and `$ancestors`. That is
  # how an anchor on a sandbox owner reaches the test — ecto_sql's `start_owner!/2` owner is an
  # `Agent` whose `$ancestors` begins with the test. Of a lineage pid's links only its anchor is
  # followed: a `Task` spawned by an anchored request process reaches the test through the
  # request's anchor. Where `Task` and proc_lib set the lineage keys, a lineage pid's `$callers`
  # and `$ancestors` are already in ours; a hand-set `$callers` entry's are not (a Phoenix
  # channel's names its transport alone), and are not walked either — NOTES "A process no
  # lineage links to a test can declare its owner" says why that loses nothing known. Each pid is
  # visited once, so anchors that name each other end the walk.
  #
  # Local pids only: `Process.info/2` (and the memo's `Process.alive?/1`) raise on a remote pid,
  # and a cross-node caller can't map to a local test file anyway.
  defp recovered_label(callers, anchor) do
    links =
      anchor_links(anchor) ++ List.wrap(callers) ++ Process.get(:"$ancestors", [])

    case walk(links, %{self() => true}) do
      {{_witness, _label} = found, _visited} -> found
      {nil, _visited} -> {nil, nil}
    end
  end

  defp walk([pid | rest], visited) when is_pid(pid) and node(pid) == node() do
    case visited do
      %{^pid => true} ->
        walk(rest, visited)

      _ ->
        visited = Map.put(visited, pid, true)

        case label_of(pid) do
          {mod, _name} = label when is_atom(mod) ->
            {{pid, label}, visited}

          _ ->
            case walk(anchor_links(dictionary_value(pid, @anchor_key)), visited) do
              {nil, visited} -> walk(rest, visited)
              found -> found
            end
        end
    end
  end

  defp walk([_not_local_pid | rest], visited), do: walk(rest, visited)
  defp walk([], visited), do: {nil, visited}

  # An anchor and the links it is resolved through, or none for an absent (or remote) anchor.
  defp anchor_links(anchor) when is_pid(anchor) and node(anchor) == node() do
    [anchor | List.wrap(dictionary_value(anchor, :"$callers"))] ++
      List.wrap(dictionary_value(anchor, :"$ancestors"))
  end

  defp anchor_links(_anchor), do: []

  # One key of a local `pid`'s process dictionary, or `nil` (absent, or the process is dead). OTP
  # 26.2 added the keyed `{:dictionary, key}` item; before it, the whole dictionary is copied. The
  # compiling VM is the one that runs this, so the probe below settles which form it supports.
  @keyed_dictionary_info (try do
                            _ = :erlang.process_info(self(), {:dictionary, :"$ancestors"})
                            true
                          rescue
                            ArgumentError -> false
                          end)

  if @keyed_dictionary_info do
    defp dictionary_value(pid, key) do
      case Process.info(pid, {:dictionary, key}) do
        {{:dictionary, ^key}, :undefined} -> nil
        {{:dictionary, ^key}, value} -> value
        nil -> nil
      end
    end
  else
    defp dictionary_value(pid, key) do
      case Process.info(pid, :dictionary) do
        {:dictionary, dict} ->
          case List.keyfind(dict, key, 0) do
            {^key, value} -> value
            nil -> nil
          end

        nil ->
          nil
      end
    end
  end

  # The `$process_label` of `pid` (an ancestor's — `label/0` reads our own straight from the
  # process dictionary), OTP-tolerant and the single home for the version check. On OTP 27+
  # `:proc_lib.get_label/1` reads it directly (cross-process too); on OTP 26 and earlier the label
  # lives in the process dictionary, which `dictionary_value/2` reads cross-process
  # (`Process.get/1` would only read our own). `apply/3`, not a direct call, so a static reference
  # to the OTP 27-only function doesn't warn "undefined" on OTP 26 and earlier. Best-effort — a
  # dead pid yields `nil`, never a crash.
  defp proc_label(pid) do
    if function_exported?(:proc_lib, :get_label, 1) do
      try do
        apply(:proc_lib, :get_label, [pid])
      catch
        _, _ -> nil
      end
    else
      dictionary_value(pid, :"$process_label")
    end
  end

  # An ExUnit frame on `pid`'s current stack, naming the owning module — the recovery `label_of/1`
  # uses when no `$process_label` is set (every line on **Elixir 1.18**; a `setup_all` and an
  # `on_exit` callback on every version, which run unlabeled). From Elixir 1.19 the runner labels
  # every test process — `test`, `doctest`, and `property` alike — so `proc_label/1` (tier 1)
  # resolves them and, of the frame shapes below, only the `setup_all` and `on_exit` ones still run.
  #
  # A test **body** is recognised two ways, the second a naming-agnostic backstop for the first:
  #
  #   * by its function name (`test_label/2`) — ExUnit names test bodies `:"test …"`, `:"doctest …"`,
  #     `:"property …"`; the embedded space can't occur in an ordinary identifier;
  #   * else by position (`dispatched_test_frame/1`) — the frame directly above ExUnit's per-test
  #     dispatcher `ExUnit.Runner.exec_test/2` *is* the test body, whatever generator named it, so a
  #     test kind the name list doesn't know still attributes to the right module.
  #
  # An `on_exit` callback registered in a test body is recognised by `on_exit_frame/1` (its own
  # comment has the soundness argument): the closure frame names the module, and ExUnit's per-test
  # runner-loop frame scopes the match to real `on_exit` runs.
  #
  # A `setup_all` (or `setup`) is recognised by its `{module, :__ex_unit__, 2, _}` dispatch frame:
  # it runs synchronously inside the test module's generated `__ex_unit__/2`, so that frame is on
  # the stack and names the module (the `:setup_all` name half is ignored — only the module maps to
  # a file). A `setup` inside a `describe` runs in the describe's `__ex_unit_describe_<n>/1`,
  # which `__ex_unit__/2` tail-calls, so only that frame is left (`describe_label/2`). A `setup` runs in the test process, which 1.19+ labels (tier 1) — until
  # code it runs relabels the process: Oban's executor labels the process that performs a job
  # with the worker module, and `perform_job/2` and inline testing perform it in the test's.
  # Every later hit of that test then reaches this recovery; on 1.18 every `setup` hit does.
  #
  # `Process.info/2` reads the stack cross-process too, so an awaiting `Task` caller is recovered
  # the same way. Absent — a bare spawn, or a `Task` whose caller has already exited (a dead pid
  # yields `nil`) — the id falls to the unlabeled bucket (whole suite).
  #
  # Soundness note: this attributes a `setup_all`-covered id to its *own* module's file. That
  # captures every test that can observe the mutation through the `setup_all` *context*
  # (module-scoped — the common case). It does NOT capture a test in *another* module that fails
  # only because the `setup_all` had a cross-module global side effect (a seeded DB, a
  # `:persistent_term`); such an id, run only against its own file, could survive. This is the same
  # cross-file-dependency limitation `:coverage` mode already has for ordinary per-file attribution
  # (`:full` is the escape hatch) — the only change is that `setup_all` no longer gets the extra
  # whole-suite conservatism the unlabeled bucket used to give it.
  #
  # `current_stacktrace` holds only the VM's `backtrace_depth` innermost frames (20 under ExUnit),
  # and a `setup_all` that runs deep code — a recursive walker, a layered fixture builder — can
  # bury its dispatch frame below them. So when the frames read find nothing and there are as
  # many as the cap allows, the outer frames may be missing: they are read from the process's
  # unabridged `:backtrace` instead (`backtrace_frames/1`). That dump is costly, which is why it
  # is read only then, and why the recovery result is memoized (`recovery_label/0`) — NOTES "A
  # deep `setup_all` hid its frame below the reported stack".
  defp stacktrace_label(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        frame_label(stack) ||
          if stack_cut?(length(stack)), do: pid |> backtrace_frames() |> frame_label()

      _ ->
        nil
    end
  end

  defp frame_label(stack),
    do: named_frame(stack) || dispatched_test_frame(stack) || on_exit_frame(stack)

  # Whether a `current_stacktrace` of `length` frames may have lost its outer frames, i.e. whether
  # `length` is the cap. OTP reads `backtrace_depth` only by setting it (for every process), so
  # measure it instead: grow our own stack a frame at a time until its reported length passes
  # `length` (the cap is higher, so nothing was cut) or stops growing (the cap, which `length`
  # cannot exceed).
  defp stack_cut?(length), do: stack_cap(length, -1, :a) <= length

  # The VM reports a run of frames with one return address once, so a recursion through a single
  # call site would never grow the reported stack; the recursion alternates between two.
  defp stack_cap(length, previous, site) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
    own = length(stack)

    cond do
      own == previous -> own
      own > length -> own
      site == :a -> max(stack_cap(length, own, :b), own)
      true -> max(stack_cap(length, own, :a), own)
    end
  end

  # `pid`'s whole stack, as `{module, function, arity, []}` frames innermost first, read from its
  # `:backtrace` dump: the `Program counter:` line and each `Return addr` line end in
  # `(Module:function/arity + offset)`, with atoms in Erlang syntax, which `:erl_scan` reads
  # exactly (quoting and escapes included). A line it cannot read is skipped: a frame lost here
  # can only leave an id unlabeled (whole suite), never misattribute it.
  defp backtrace_frames(pid) do
    case Process.info(pid, :backtrace) do
      {:backtrace, dump} ->
        ~r/(?:Program counter:|Return addr) 0x[[:xdigit:]]+ \((.+) \+ \d+\)$/m
        |> Regex.scan(dump, capture: :all_but_first)
        |> Enum.flat_map(fn [mfa] -> backtrace_frame(mfa) end)

      _ ->
        []
    end
  end

  defp backtrace_frame(mfa) do
    with chars when is_list(chars) <- :unicode.characters_to_list(mfa),
         {:ok, [{:atom, _, mod}, {:":", _}, {:atom, _, fun}, {:/, _}, {:integer, _, arity}], _} <-
           :erl_scan.string(chars) do
      [{mod, fun, arity, []}]
    else
      _ -> []
    end
  end

  # A `setup_all`/`setup` dispatch, or a named ExUnit test body, taken from the first matching frame.
  defp named_frame(stack) do
    Enum.find_value(stack, fn
      {mod, :__ex_unit__, 2, _} -> {mod, :setup_all}
      {mod, fun, _arity, _} when is_atom(mod) and is_atom(fun) -> frame_owner(mod, fun)
      _ -> nil
    end)
  end

  defp frame_owner(mod, fun), do: test_label(mod, fun) || describe_label(mod, fun)

  # A `setup` inside a `describe` runs in the describe's generated `__ex_unit_describe_<n>/1`,
  # which ExUnit's `__ex_unit__(:setup, context)` reaches by a tail call: the `__ex_unit__/2`
  # frame is gone by the time the setup runs. It covers its line for the tests of one module, as
  # a module-level setup does, so it takes the same module-level label. The name is generated, and the module must be a test case, so a target's
  # own function by that name is not mistaken for one.
  defp describe_label(mod, fun) do
    with "__ex_unit_describe_" <> _ <- Atom.to_string(fun),
         true <- function_exported?(mod, :__ex_unit__, 0) do
      {mod, :setup_all}
    else
      _ -> nil
    end
  end

  # `{mod, fun}` when `fun` is an ExUnit-generated test name, else `nil`. ExUnit's three test
  # generators name their bodies `:"test <name>"`, `:"doctest <module> (<n>)"`, and
  # `:"property <name>"` — the embedded space can't appear in an ordinary identifier, so the prefix
  # never collides with a target's own function on the stack. Need only track 1.18's generators
  # (1.19+ labels the process); `dispatched_test_frame/1` is the backstop for any this list misses.
  defp test_label(mod, fun) do
    case Atom.to_string(fun) do
      "test " <> _ -> {mod, fun}
      "doctest " <> _ -> {mod, fun}
      "property " <> _ -> {mod, fun}
      _ -> nil
    end
  end

  # An `on_exit` callback, attributed to the test that registered it. ExUnit runs each test's
  # `on_exit` callbacks in a dedicated per-test runner process whose stack bottoms out in
  # `ExUnit.OnExitHandler.on_exit_runner_loop/0`, and a callback registered *in a test body* is a
  # closure whose frame is named `:"-test …/N-fun-M-"` — the embedded space, exactly as in
  # `test_label/2`, cannot occur for a target's own function (a target function literally named
  # `test` yields `-test/1-fun-0-`, no space). Requiring BOTH signals scopes the recovery to real
  # `on_exit` callbacks, which is what keeps it sound: an `on_exit` failure fails the *owning*
  # test, so that test's own file kills the mutant. A detached `spawn` from a test body carries
  # the same closure frame but no runner-loop frame — its effects may be observable only by
  # another file's tests, so it must stay in the unlabeled bucket (whole suite). A callback
  # registered from a `setup`/`setup_all` block (closure named `-__ex_unit_setup…`, possibly
  # defined in an `ExUnit.CaseTemplate` whose source is not a runnable test file) is deliberately
  # not recognised either — unlabeled, conservative. If ExUnit ever renames the runner loop, the
  # match just stops firing and `on_exit` ids fall back to the unlabeled bucket — degraded, never
  # wrong. Both ExUnit references are bare atom matches (no call, no module load), keeping this
  # dependency-free.
  defp on_exit_frame(stack) do
    on_exit_runner? =
      Enum.any?(stack, fn
        {ExUnit.OnExitHandler, :on_exit_runner_loop, _arity, _} -> true
        _ -> false
      end)

    if on_exit_runner? do
      Enum.find_value(stack, fn
        {mod, fun, _arity, _} when is_atom(mod) and is_atom(fun) -> closure_test_label(mod, fun)
        _ -> nil
      end)
    end
  end

  # `{mod, fun}` when `fun` is a closure defined inside an ExUnit-generated test body —
  # `test_label/2`'s naming rule applied to anonymous-fun frames (`-<enclosing name>/<arity>-fun-N-`,
  # nesting only appends further `-fun-M-` suffixes, so the prefix survives).
  defp closure_test_label(mod, fun) do
    case Atom.to_string(fun) do
      "-test " <> _ -> {mod, fun}
      "-doctest " <> _ -> {mod, fun}
      "-property " <> _ -> {mod, fun}
      _ -> nil
    end
  end

  # The frame directly above ExUnit's per-test dispatcher (`ExUnit.Runner.exec_test/2`) — the test
  # body, whatever named it — recovering its module name-agnostically. The dispatcher reference is
  # a bare atom match (no call, no module load), so this stays dependency-free; absent it (a stack
  # without that frame), `nil` falls through to the unlabeled bucket.
  defp dispatched_test_frame(stack) do
    stack
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn
      [{mod, fun, _arity, _}, {ExUnit.Runner, :exec_test, 2, _}]
      when is_atom(mod) and is_atom(fun) ->
        {mod, fun}

      _ ->
        nil
    end)
  end

  # `mod` is always an ExUnit test module — `Code.require_file`d from the tree this run is
  # executing in, so its recorded source is under the root unless Mix loaded it from elsewhere (a
  # fixed absolute test path naming the original checkout), which stays absolute. A *lib*
  # module's need not be: an app-build seed (`Mutare.Sandbox.Seed`) transplants beams compiled in
  # the original checkout, and those record *its* absolute path, which `Path.relative_to/2` cannot
  # shorten (NOTES "Self-hosting: a seeded beam records the original checkout's path"). Hence no
  # fallback to another module's source here — nothing but a label reaches this.
  #
  # A module compiled `:deterministic` (`@compile`, or `ERL_COMPILER_OPTIONS` for a whole
  # build) records no source. An ExUnit case still knows the file it was defined in.
  defp source_file(mod) do
    with {:module, _} <- Code.ensure_loaded(mod),
         info when is_list(info) <- mod.module_info(:compile),
         source when not is_nil(source) <- Keyword.get(info, :source) || case_file(mod) do
      # Normalise against the absolute root (the umbrella/sandbox root the probe set), so an
      # umbrella app's cwd doesn't strip the `apps/<app>/` prefix. Unset (single app) ⇒ cwd, i.e.
      # the old `relative_to_cwd`.
      relative(source)
    else
      _ -> nil
    end
  end

  defp case_file(mod) do
    with true <- function_exported?(mod, :__ex_unit__, 0),
         %{file: file} when is_binary(file) <- mod.__ex_unit__() do
      file
    else
      _ -> nil
    end
  end

  defp relative(source), do: source |> to_string() |> Path.relative_to(root())

  # The probe sets the root physical, as Mix's cwd and the compiler's sources are.
  defp root, do: System.get_env(@root_env) || File.cwd!()

  # ---- Which app's suite ran each test module, and with which test paths ----------------------
  #
  # An umbrella runs each app's suite in one VM, from the app's directory, and Mix's project stack
  # holds the app's config while it does. Which app ran a test module is recorded nowhere else: a
  # `test_paths:` read without the config Mix gives an umbrella child can name the wrong app, and
  # Mix requires a file once per VM, so a file two apps' `test_paths:` share runs under the first of
  # them only.
  #
  # `dump/1` runs as each suite ends (ExUnit keeps the first wrapped helper's `after_suite`
  # callback across an umbrella's apps), so the test modules loaded by then that
  # no earlier call claimed are the ones this suite loaded, and the working directory names its
  # app. An ExUnit formatter would see the same thing as each module starts, but `mix test`
  # reconfigures ExUnit after the helper, and a `--formatter` on its command line (a test alias's)
  # replaces every formatter the helper added.

  @doc false
  # Records the test directories the running suite uses, as Mix computes them (`Mix.Tasks.Test`:
  # a truthy `test_paths:`, or `test` when that directory exists), keyed by the suite's app
  # directory, and why a narrowed run could not reproduce the suite, if it could not
  # (`unnarrowable/2`).
  # Called by every helper Mutare wrapped, as it is evaluated, and by `dump/1` as each suite ends:
  # an app with no test file runs no suite but still requires its helpers. Never raises, for the
  # same reason as `attribute_test_modules/0`; a missing table leaves the app unrecorded, which
  # the runner reads as unconfirmed.
  def note_suite do
    # A module held in a variable: the target's app does not depend on `:mix`, which a literal
    # remote call would warn about.
    project = Mix.Project

    if Code.ensure_loaded?(project) and function_exported?(project, :config, 0) do
      config = project.config()
      dirs = config[:test_paths] || if File.dir?("test"), do: ["test"], else: []
      root = root()
      relative = &(&1 |> Path.expand() |> Path.relative_to(root))

      app = relative.(File.cwd!())
      # Only an umbrella's runs are narrowed to an app, so a single app's suite (at the
      # root) is not checked.
      why = if app != ".", do: unnarrowable(config, dirs)
      :ets.insert(@suites_table, {app, Enum.map(dirs, relative), why})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Why a run handed each of `dirs` relative to the app, as a narrowed umbrella run hands them,
  # could not reproduce the running suite, or `nil` when it could. The reasons are
  # `Mutare.Coverage`'s `t:Mutare.Coverage.unnarrowable/0`, and the runner tells the user
  # each one's remedy.
  #
  # A function in `test_load_filters:` comes first, since neither later check can be made
  # with one: Mix called it once per file in its task process, and a second call from here
  # need not answer alike, or return at all. So which files a narrowed run would load from
  # such an app is not known, and the app is not narrowed.
  defp unnarrowable(config, dirs) do
    cond do
      function_load_filter?(config) -> :function_load_filter
      respelled?(config, dirs) -> :respelled
      partial?(config, dirs) -> :partial
      true -> nil
    end
  end

  defp function_load_filter?(config),
    do: load_filters?() and Enum.any?(config[:test_load_filters] || [], &is_function/1)

  # Whether a run handed each of `dirs` relative to the app, as a narrowed umbrella run hands
  # them, could load or partition other files than the suite's own run, which spells each file
  # from its test path as written. Mix matches `test_load_filters:` against that spelling, so with
  # filters only the app-relative spelling itself is safe. `--partitions` deals files out in
  # sorted order, which a prefix every path shares cannot change but differing ones can.
  defp respelled?(config, dirs) do
    cwd = File.cwd!()

    prefixes =
      Enum.map(dirs, fn dir ->
        relative = dir |> Path.expand() |> Path.relative_to(cwd)

        if String.ends_with?(dir, relative),
          do: binary_part(dir, 0, byte_size(dir) - byte_size(relative))
      end)

    case Enum.uniq(prefixes) do
      [] -> false
      [""] -> false
      [prefix] when is_binary(prefix) -> !!config[:test_load_filters]
      _differing_or_unshared -> true
    end
  end

  # Whether the suite left out a file its test paths hold, as a `mix test` given no path loads
  # them (`suite_files/3`), and Mix requires each into `Code.required_files/0`. A test alias
  # that hands `mix test` a narrower path leaves some out, and a narrowed run, handing the
  # whole directory, would run them. The helper's own call comes before the suite has loaded
  # anything, so an app is partial until its suite ends, and stays so if it never does.
  defp partial?(config, dirs) do
    required = MapSet.new(Code.required_files())

    config
    |> suite_files(dirs, load_filters?())
    |> Enum.any?(&(not MapSet.member?(required, Path.expand(&1))))
  end

  @doc false
  # The files a `mix test` given no path loads from the test paths `dirs`, each spelled as its
  # path spells it (`Mix.Tasks.Test`). `load_filters?` says which Mix is choosing. From 1.19,
  # Mix takes each `test_pattern` match under a directory (any `.ex` or `.exs` by default), or
  # the path itself when it is a file, and loads those `test_load_filters:` accepts
  # (`_test.exs` files by default). Before 1.19 it knows no load filters and loads every
  # `test_pattern` match, `*_test.exs` by default: filtering those by a default it never
  # applies would leave a `test_pattern: "*_spec.exs"` suite with no file to have left out.
  #
  # The filters hold no function: `unnarrowable/2` answers for a suite with one before it
  # asks this.
  def suite_files(config, dirs, load_filters?) do
    pattern = config[:test_pattern] || if(load_filters?, do: "*.{ex,exs}", else: "*_test.exs")
    files = Enum.flat_map(dirs, &test_path_files(&1, pattern))

    if load_filters? do
      filters = config[:test_load_filters] || [~r/_test\.exs\z/]
      Enum.filter(files, fn file -> Enum.any?(filters, &matches?(&1, file)) end)
    else
      files
    end
  end

  # Whether the running Mix reads `test_load_filters:`, which 1.19 introduced with the wider
  # default `test_pattern`. Mix is versioned with Elixir, and a 1.19 prerelease has them.
  defp load_filters?, do: Version.match?(System.version(), ">= 1.19.0-0")

  defp test_path_files(path, pattern) do
    cond do
      File.dir?(path) -> Path.wildcard("#{path}/**/#{pattern}")
      File.regular?(path) -> [path]
      true -> []
    end
  end

  defp matches?(%Regex{} = regex, file), do: Regex.match?(regex, file)
  defp matches?(binary, file) when is_binary(binary), do: file == binary

  # Claims every loaded test module no earlier call claimed for the running suite's app
  # directory. Never raises: `dump/1` must still write, and a missing table is reported there.
  defp attribute_test_modules do
    dir = Path.relative_to(File.cwd!(), root())

    for module <- :erlang.loaded(), test_module?(module) do
      :ets.insert_new(@runs_table, {module, dir})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end
end
