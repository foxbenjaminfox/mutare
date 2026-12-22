defmodule Mutare.Options.Registry do
  @moduledoc false
  # The single declarative source of truth for every *user-configurable* option.
  #
  # Each option is one `@specs` entry carrying everything the four call sites that used to each
  # know a fragment of the option now read from one place:
  #
  #   * `:default`  — its default value (drives `Mutare.Options`'s `defstruct`/`@keys`/`new/1`)
  #   * `:cli`      — the `OptionParser` switch shape for a **1:1 passthrough** flag, or `nil` when
  #                   the flag is exceptional/translated (handled in `Mutare.Config`) or has no flag.
  #                   Drives the Mix task's `@switches` and `Config`'s pass-through fold.
  #   * `:visible`  — whether it appears in `mix mutare --show-config`
  #   * `:show`     — a `value -> String.t()` formatter for that `--show-config` row; a 2-arity
  #                   `value, options -> String.t()` when the rendering depends on another option
  #   * `:validate` — a 1-arity validator returning the canonical value or raising `ArgumentError`
  #   * `:flag_only` — `nil`, or the flag that alone sets it (`"--since REF"`): `Mutare.Config`
  #                   refuses the key in `.mutare.exs`, where a fixed value has no meaning
  #
  # Adding a typical option is then a *single* entry here (plus its validator), instead of the old
  # four synchronized edits across `options.ex`, the Mix task, `config.ex`, and `cli/info.ex` — which
  # is exactly how `--show-config` came to silently omit `partition_env`/`seed_app_build`/`quiet`/
  # `only_files` and the line filter.
  #
  # Only *configuration* lives here. The runtime-wiring fields (`project` + the live-progress hooks)
  # are **not** options — they live on `Mutare.Run.Context`, validated there.
  #
  # The validators that resolve through other modules (`Mutare.Mutators`/`Mutare.CallRouting.Registry`/
  # `Mutare.UseExpansion`, `Invocation.reserved_env_names/0`, and the reporters' `Mutare.Options.formats/0`)
  # do so at *runtime*, inside the validator bodies — so there is no compile cycle with `Mutare.Options`
  # (which compile-depends on `defaults/0` here; this module never compile-depends on it).

  alias Mutare.Lifting
  alias Mutare.Sandbox.Command.Invocation

  # --- shared validator helpers --------------------------------------------

  # The scalar validators share one shape: return the value when a predicate holds, else raise an
  # `ArgumentError` naming the field. `validate!/3` is that shape; `validate_nullable!/3` additionally
  # lets `nil` through (an optional field). The `, got: <value>` suffix is appended here, so each
  # `msg` states only the requirement.
  defp validate!(value, pred, msg) do
    if pred.(value), do: value, else: raise(ArgumentError, "#{msg}, got: #{inspect(value)}")
  end

  defp validate_nullable!(nil, _pred, _msg), do: nil
  defp validate_nullable!(value, pred, msg), do: validate!(value, pred, msg)

  # Shared validation for the plain boolean fields: the `&is_boolean/1` predicate and the
  # "`:field` must be true or false" message live here once, so each boolean field's validator
  # is a one-line delegate carrying only its own option-semantics comment.
  defp validate_boolean!(field, value),
    do: validate!(value, &is_boolean/1, "#{inspect(field)} must be true or false")

  # --- per-field validators ------------------------------------------------

  # `:paths` selects whole files: each entry a directory (every `.ex` beneath it) or a `.ex` file.
  # `nil` is the unset value, which `Mutare.Options` resolves together with `:lines` — `["lib"]`
  # when neither selection is set, `[]` when only `:lines` is — so a run that names lines does not
  # also select the whole default tree. An empty list selects no whole file, which `Mutare.Options`
  # accepts only beside a `:lines` that names a line. An entry is read relative to the project
  # (or each mutated app), so an absolute one or one with a `..` segment is refused: it names
  # nothing in the project or, through `..`, files whose metamutants would be written outside
  # the sandbox.
  defp validate_paths!(nil), do: nil

  defp validate_paths!(paths) do
    validate!(
      paths,
      fn p -> is_list(p) and Enum.all?(p, &is_binary/1) end,
      ":paths must be a list of path strings"
    )

    case Enum.find(paths, &(Path.type(&1) != :relative or ".." in Path.split(&1))) do
      nil ->
        paths

      bad ->
        raise ArgumentError,
              ":paths entries are read relative to the project, so an absolute path or a " <>
                "`..` segment is refused, got: " <> inspect(bad)
    end
  end

  # `nil` (the default) reads every app's test paths from Mix
  # (`Mutare.Project.TestLayout.read/3`). A list, a single app's override, is parsed into
  # project-relative form (`./test/` → `test`, duplicates collapsed); an absolute entry, or
  # one whose `..` climbs above the project, is refused: the sandbox reads each entry's
  # helper from the project and writes it back into its own tree, so either would reach
  # outside both. The reading is lexical — symlinks are `Mutare.Sandbox`'s to resolve, since
  # only it has the root (`Path.safe_relative/1` would follow them from Mutare's cwd).
  #
  # A keyword list or map from app to such a list is an umbrella's override, the app named
  # by its directory under `apps/` (`Mutare.Project`'s name for it, and `--app`'s). Its
  # entries are relative to that directory, as in the app's `mix.exs`, so only
  # `TestLayout.read/3`, which knows the directory, can fold them and say whether one
  # leaves the project (`../shared` from an app need not). Here they are only checked to
  # be relative path strings.
  defp validate_test_paths!(nil), do: nil

  defp validate_test_paths!(per_app) when is_map(per_app) and not is_struct(per_app),
    do: validate_app_test_paths!(Map.to_list(per_app))

  defp validate_test_paths!([{_app, _paths} | _] = per_app),
    do: validate_app_test_paths!(per_app)

  defp validate_test_paths!(test_paths) do
    validate!(
      test_paths,
      fn p -> is_list(p) and p != [] and Enum.all?(p, &is_binary/1) end,
      ":test_paths must be nil, a non-empty list of path strings (a single app), or a " <>
        "keyword list from each app's directory name under apps/ to such a list (an umbrella)"
    )

    test_paths
    |> Enum.map(fn path ->
      Mutare.RelativePath.fold(path) ||
        raise ArgumentError,
              ":test_paths entries must be relative paths inside the project, got: " <>
                inspect(path)
    end)
    |> Enum.uniq()
  end

  # `nil` (the default) reads the project's `test` alias from Mix, with its test paths or,
  # where `:test_paths` names those, alone. A list states it instead, for the whole
  # project, in the alias's own grammar: task strings, the last of them `test`. It has to
  # be one Mutare can take apart, which is the point of stating it
  # (`Mutare.Project.TestAlias`). `:keep` leaves the project's alias whole in the sandbox,
  # for a suite that needs the alias's setup to run in the VM of its tests; the run then
  # has no test selection.
  defp validate_test_alias!(nil), do: nil
  defp validate_test_alias!(:keep), do: :keep

  defp validate_test_alias!(entries) do
    validate!(
      entries,
      fn e -> is_list(e) and e != [] and Enum.all?(e, &is_binary/1) end,
      ":test_alias must be nil, :keep, or a non-empty list of Mix task strings ending in " <>
        "\"test\", as in " <> Mutare.Project.TestAlias.override_example()
    )

    case Mutare.Project.TestAlias.classify(entries) do
      {:steps, _setup, _test} ->
        entries

      {:opaque, why} ->
        raise ArgumentError,
              ":test_alias must be one Mutare can take apart, but " <>
                Mutare.Project.TestAlias.describe({".", why}) <> ", got: " <> inspect(entries)
    end
  end

  defp validate_app_test_paths!(per_app) do
    validate!(
      per_app,
      fn entries ->
        entries != [] and
          Enum.all?(entries, fn
            {app, paths} when is_atom(app) and is_list(paths) ->
              Enum.all?(paths, &(is_binary(&1) and &1 != "" and Path.type(&1) == :relative))

            _ ->
              false
          end)
      end,
      ":test_paths for an umbrella must map each app, named by its directory under " <>
        "apps/ (an atom), to a list of path strings relative to that directory"
    )

    names = Keyword.keys(per_app)

    validate!(
      names,
      &(&1 == Enum.uniq(&1)),
      ":test_paths names an app more than once"
    )

    Map.new(per_app)
  end

  defp validate_exclude!(value),
    do:
      validate!(
        value,
        fn v -> is_list(v) and Enum.all?(v, &is_binary/1) end,
        ":exclude must be a list of strings"
      )

  # A `:mutators` list is resolved through the one `Mutare.Mutators` catalog into
  # `Mutare.Mutator.Spec`s, so the direct API (`Mutare.run/2`, `Options.new/1`)
  # resolves family atoms, accepts `{module, opts}` configured entries, and rejects
  # non-mutator modules exactly as the CLI/`.mutare.exs` path does. An already
  # resolved list passes through unchanged (resolution is idempotent).
  # `nil` is the internal "key omitted; let `Mutare.Transform` pick its default set"
  # sentinel. Since this validator can't tell an omitted key from an explicit `mutators: nil`,
  # `Options.new/1` rejects the explicit `nil` before calling it.
  # `resolve/1` raises a descriptive "unknown mutator" error on a bad entry; the
  # fallback keeps a clear accepted-shapes message for an outright wrong value.
  defp validate_mutators!(nil), do: nil

  defp validate_mutators!(mutators) when is_list(mutators),
    do: Mutare.Mutators.resolve(mutators)

  defp validate_mutators!(other) do
    raise ArgumentError,
          ":mutators must be omitted or set to a list of mutators, got: #{inspect(other)}"
  end

  # Resolve and validate `:call_routes` through `Mutare.CallRouting.Registry`: one group of
  # `Mutare.CallRouting.Spec`s per entry (a name list resolves to several), kept grouped so the
  # ineffective-route diagnostic can speak of the entry as written; a group already resolved
  # passes through, so an `Options` struct validates as itself. The resolution is purely
  # syntactic (no reflection), so an entry naming a module that is not a dependency of the Mutare
  # process (e.g. `Ecto.Query`) is accepted. `nil`/absent means none; the built-in routes
  # (`Mutare.CallRouting.Registry`'s: `Kernel.match?`/`destructure`, the logging skips) and
  # mutator-provided ones are merged later, in `Mutare.Transform`.
  # `Mutare.CallRouting.Registry.resolve_entries/1` raises a descriptive error on a bad entry.
  defp validate_call_routes!(nil), do: []

  defp validate_call_routes!(macros) when is_list(macros),
    do: Mutare.CallRouting.Registry.resolve_entries(macros)

  defp validate_call_routes!(other) do
    raise ArgumentError, ":call_routes must be a list of route entries, got: #{inspect(other)}"
  end

  defp validate_skip_lifting!(entries), do: Lifting.validate_skip_lifting!(entries)

  # `:argument_marks` (default `[]`): user-declared position marks, in the exact shape
  # `c:Mutare.Mutator.argument_marks/1` returns — `{module, function, arity, positions, label}`.
  # Shape-validated here (`Mutare.Mutator.validate_argument_marks!/1`); the label's *meaning* check —
  # that some enabled mutator declares positions under it — needs the resolved mutator set, so
  # `Mutare.Options.new/1` runs it after every field is built. `nil` means none.
  defp validate_argument_marks!(nil), do: []
  defp validate_argument_marks!(entries), do: Mutare.Mutator.validate_argument_marks!(entries)

  # `:extensions` (default `[]`) lists non-mutating modules implementing `Mutare.CallRouting`,
  # `Mutare.UseExpansion`, `Mutare.CoverageAttribution`, or several, e.g. a Gettext integration.
  # Each entry is a bare module or a `{module, opts}` pair (opts delivered to `expand_use/3`'s
  # context and to `attach_attribution/1`), resolved to a
  # `Mutare.Extension.Spec`; the module must be a loaded extension. Resolution is by reflection (a
  # module *is* on the Mutare process path, unlike a `:call_routes` module which is only
  # named). `Mutare.Extension.validate!/1` is the single home for the check — shared with
  # `Mutare.Transform`, so a non-extension fails loudly on either entry path. Extensions are not
  # mutators — they make the built-in mutators' work land, or the coverage probe's attribution,
  # never produce mutations themselves.
  # An explicit `nil` (like `:call_routes`) means "none", coerced to `[]` rather than raising.
  defp validate_extensions!(nil), do: []
  defp validate_extensions!(extensions), do: Mutare.Extension.validate!(extensions)

  # `:expand_uses` (default `true`) toggles the `use`-expansion pre-pass
  # (`Mutare.Transform.Uses`) that surfaces `import`/`alias` hidden behind `use`. `false`
  # freezes the pre-expansion behaviour (e.g. to debug or pin mutant counts).
  defp validate_expand_uses!(value), do: validate_boolean!(:expand_uses, value)

  # `:lines` (`--line`) selects the mutants on specific `file:line` or `file:line:column`
  # locations — a narrow rerun, e.g. to recheck the survivors the report named — in addition to
  # the whole files `:paths` selects. A `MapSet`/list of `{file, line}` and `{file, line, column}`
  # entries (`Mutare.LineScope`), normalised to a `MapSet`; `nil` selects no line. An empty set
  # names no line either, so it is normalised to `nil`: `lines: []` left behind once every
  # survivor is rechecked must not turn the default `paths:` off (`Mutare.Options` defaults
  # `:paths` only while `:lines` is `nil`).
  # The `file` is a root-relative path (as shown in the report) and `line`/`column` positive
  # integers, validated per entry so a bad one fails at the edge rather than silently
  # matching nothing deep in `Mutare.Schema`, which compares the file to a site's as a string.
  # So the file is parsed into the report's spelling here: `.` segments and doubled slashes are
  # dropped, which never changes the file named, and an absolute path or a `..` segment is
  # refused, since only the filesystem could say which project file it names (NOTES
  # "Selections add up; filters narrow", its "One spelling per file").
  defp validate_lines!(nil), do: nil
  defp validate_lines!(%MapSet{} = set), do: validate_line_entries!(set)
  defp validate_lines!(list) when is_list(list), do: validate_line_entries!(MapSet.new(list))

  defp validate_lines!(other) do
    raise ArgumentError,
          ":lines must be a MapSet, a list of {file, line} or {file, line, column} " <>
            "tuples, or nil, got: #{inspect(other)}"
  end

  # `:within_lines` (`--since`) is a filter, not a selection: of the mutants `:paths` and `:lines`
  # select, it keeps those on one of these `{file, line}` pairs. `nil` keeps them all.
  defp validate_within_lines!(nil), do: nil

  defp validate_within_lines!(lines) when is_list(lines) or is_struct(lines, MapSet) do
    Enum.each(lines, fn
      {file, line} when is_binary(file) and file != "" and is_integer(line) and line > 0 ->
        :ok

      bad ->
        raise ArgumentError,
              ":within_lines entries must be {file, line} with a non-empty path string and " <>
                "a positive integer line, got: " <> inspect(bad)
    end)

    MapSet.new(lines)
  end

  defp validate_within_lines!(other) do
    raise ArgumentError,
          ":within_lines must be a MapSet or a list of {file, line} tuples, or nil, got: " <>
            inspect(other)
  end

  # `:selection_from_flags` records that `--only`/`--line` replaced the configured selection
  # (`Mutare.Config`), so the scan may cover only part of what `.mutare.exs` configures and
  # `Mutare.Schema` does not call a configured entry ineffective for matching nothing in it.
  defp validate_selection_from_flags!(value), do: validate_boolean!(:selection_from_flags, value)

  defp validate_line_entries!(set) do
    set =
      MapSet.new(set, fn
        {file, line} = entry
        when is_binary(file) and file != "" and is_integer(line) and line > 0 ->
          put_elem(entry, 0, report_spelling!(file))

        {file, line, column} = entry
        when is_binary(file) and file != "" and is_integer(line) and line > 0 and
               is_integer(column) and column > 0 ->
          put_elem(entry, 0, report_spelling!(file))

        bad ->
          raise ArgumentError,
                ":lines entries must be {file, line} or {file, line, column} with a " <>
                  "non-empty path string and a positive integer line and column, got: " <>
                  inspect(bad)
      end)

    if MapSet.size(set) == 0, do: nil, else: set
  end

  defp report_spelling!(file) do
    parts = file |> Path.split() |> Enum.reject(&(&1 == "."))

    if Path.type(file) != :relative or ".." in parts or parts == [] do
      raise ArgumentError,
            ":lines entries name a file relative to the project root, as the report prints " <>
              "it (lib/my_app/a.ex), so an absolute path or a `..` segment is refused, got: " <>
              inspect(file)
    end

    Path.join(parts)
  end

  defp validate_test_selection!(mode),
    do:
      validate!(
        mode,
        &(&1 in [:tests, :coverage, :full]),
        ":test_selection must be :tests, :coverage, or :full"
      )

  # `:workers` and `:schedulers` both default to `nil` ("not given"). They divide one budget, so
  # neither validator can default its own: `Mutare.Options` resolves the pair through
  # `Mutare.Options.Parallelism.resolve/3` after both are validated, and the struct always
  # carries concrete values. Here each is only checked for shape.
  defp validate_workers!(workers),
    do:
      validate_nullable!(
        workers,
        &(is_integer(&1) and &1 > 0),
        ":workers must be a positive integer"
      )

  # The scheduler threads each worker BEAM runs with (`+S`, see
  # `Mutare.Sandbox.Command.Invocation.emulator_flags_env/1`). `:all` passes no `+S`: every
  # worker keeps every scheduler, the behaviour before this option existed.
  defp validate_schedulers!(schedulers),
    do:
      validate_nullable!(
        schedulers,
        &(&1 == :all or (is_integer(&1) and &1 > 0)),
        ":schedulers must be a positive integer or :all"
      )

  # `:default_parallelism` records that neither `:workers` nor `:schedulers` was given, so the
  # division is Mutare's to choose: `Mutare.Options` sets it when it resolves the pair, and the
  # runner may widen such a division once the suite is timed. `nil` until then.
  defp validate_default_parallelism!(value),
    do:
      validate_nullable!(
        value,
        &is_boolean/1,
        ":default_parallelism must be a boolean"
      )

  # `:partition_env` (default `nil` = off) names an env var each concurrent worker
  # is given a distinct partition id under (e.g. `MIX_TEST_PARTITION`), so a
  # stateful suite can pick a per-worker database. A non-empty string enables it;
  # `nil` disables. Two further constraints, both checked here so a bad name fails
  # at config time rather than mid-run:
  #
  #   * It must be a syntactically valid env var name. The name is handed to
  #     `System.cmd(env: ...)`, which *raises* on a `=` or a NUL byte in a key — a
  #     crash deep inside the first sandbox `mix` (`Invocation.mix/4`), long after
  #     the option was accepted. The portable-POSIX shape below is stricter than
  #     that minimum on purpose: a name with a space or a leading digit survives
  #     `System.cmd` but no shell or `config/test.exs` can read it back, so it is a
  #     mistake either way.
  #   * It must not collide with a name Mutare itself sets on the sandbox `mix`
  #     (the partition entry is *appended* to that env, so a duplicate key would
  #     silently clobber e.g. `MIX_ENV`).
  #
  # See `Mutare.Runner.Partitions`.
  defp validate_partition_env!(value) do
    name =
      validate_nullable!(
        value,
        &(is_binary(&1) and &1 != ""),
        ":partition_env must be a non-empty string (an env var name) or nil"
      )

    name =
      validate_nullable!(
        name,
        &Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, &1),
        ":partition_env must be a valid environment variable name " <>
          "(a letter or underscore, then letters, digits or underscores)"
      )

    validate_nullable!(
      name,
      &(&1 not in Invocation.reserved_env_names()),
      ":partition_env must not name a variable Mutare reserves " <>
        "(#{Enum.join(Invocation.reserved_env_names(), ", ")})"
    )
  end

  defp validate_timeout!(ms),
    do:
      validate_nullable!(
        ms,
        &(is_integer(&1) and &1 > 0),
        ":timeout must be a positive integer (milliseconds) or nil"
      )

  # Generous by default (30 min): the cap exists to bound a *pathological* compile
  # (observed: orphaned metamutant compiles at multi-day ages, and a type-checker
  # cliff past 80 minutes — see NOTES), not to police a legitimately slow one. A
  # cold compile of a big target with unseeded deps is the slowest honest case and
  # stays far under it. `nil` disables the cap.
  defp validate_compile_timeout!(ms),
    do:
      validate_nullable!(
        ms,
        &(is_integer(&1) and &1 > 0),
        ":compile_timeout must be a positive integer (milliseconds) or nil"
      )

  # `nil` (the default) derives the cap from the per-mutant cap (×10 — see
  # `Mutare.Runner`); an explicit value overrides it, mirroring how `:timeout`
  # overrides the baseline derivation. There is no "uncapped" setting on purpose:
  # the cap exists so a pathological coverage capture degrades to run-all
  # selection instead of hanging the run at the probe stage (see
  # `Mutare.Runner.CoverageProbe`); a legitimately slow instrumented suite wants
  # a bigger number, not no bound.
  defp validate_probe_timeout!(ms),
    do:
      validate_nullable!(
        ms,
        &(is_integer(&1) and &1 > 0),
        ":probe_timeout must be a positive integer (milliseconds) or nil"
      )

  # The floor under a derived per-mutant cap (`Mutare.Runner`): a tiny suite's baseline
  # would otherwise give a cap that ordinary scheduling noise overruns. An explicit
  # `:timeout` is not floored — it is already the user's own number.
  defp validate_min_timeout!(ms),
    do:
      validate!(
        ms,
        &(is_integer(&1) and &1 > 0),
        ":min_timeout must be a positive integer (milliseconds)"
      )

  defp validate_multiplier!(multiplier),
    do:
      validate!(
        multiplier,
        &(is_number(&1) and &1 > 0),
        ":timeout_multiplier must be a positive number"
      )

  # `nil` (the default) sets no memory cap — the historical behavior. An integer
  # caps every BEAM process's heap in the sandbox's *runtime* runs (baseline,
  # coverage probe, per-mutant `mix test`; never the one metamutant compile) at
  # that many megabytes, so a mutation that allocates without bound dies as an
  # ordinary test failure instead of racing the kernel's OOM killer for the host.
  # See `Mutare.Sandbox.Command.Invocation.emulator_flags_env/1` for the mechanism and
  # sizing guidance (the baseline validates the cap fits the suite).
  defp validate_max_heap!(mb),
    do:
      validate_nullable!(
        mb,
        &(is_integer(&1) and &1 > 0),
        ":max_heap_mb must be a positive integer (megabytes) or nil"
      )

  # At least one run — you always need a green check; N>1 re-runs the baseline to
  # catch a test that disagrees with itself (`Mutare.Runner.Baseline`).
  defp validate_baseline_runs!(n),
    do:
      validate!(
        n,
        &(is_integer(&1) and &1 >= 1),
        ":baseline_runs must be a positive integer (>= 1)"
      )

  # Retry an all-red baseline attempt before aborting. This is deliberately
  # separate from `:baseline_runs`: runs detect pass/fail disagreement, retries
  # survive a consistently-red attempt that may go green on the next try.
  defp validate_baseline_retries!(n),
    do:
      validate!(
        n,
        &(is_integer(&1) and &1 >= 0),
        ":baseline_retries must be a non-negative integer"
      )

  defp validate_kill_runs!(n),
    do:
      validate!(
        n,
        &(is_integer(&1) and &1 >= 1),
        ":kill_runs must be a positive integer (>= 1)"
      )

  # On by default: the per-mutant cap is scaled from an *uncontended* baseline, but
  # mutants run under parallel-worker contention, so a slow-but-finite run can
  # overrun the cap and record a false `:timeout` kill — hiding a true survivor.
  # Confirming each timeout with one sequential (uncontended) re-run keeps the
  # verdict honest; only genuinely hanging mutants pay the second cap
  # (`--no-confirm-timeouts` opts out). See `Mutare.Runner`.
  defp validate_confirm_timeouts!(value), do: validate_boolean!(:confirm_timeouts, value)

  defp validate_harness_retries!(n),
    do:
      validate!(
        n,
        &(is_integer(&1) and &1 >= 0),
        ":harness_retries must be a non-negative integer"
      )

  # nil disables the abort guard; otherwise a fraction (0.0..1.0) of the mutants
  # that *ran* — above it, the run aborts rather than report a hollowed-out score.
  defp validate_harness_error_rate!(rate),
    do:
      validate_nullable!(
        rate,
        &(is_number(&1) and &1 >= 0 and &1 <= 1),
        ":max_harness_error_rate must be a number between 0.0 and 1.0, or nil"
      )

  defp validate_sandbox!(path),
    do:
      validate_nullable!(
        path,
        &(is_binary(&1) and &1 != ""),
        ":sandbox must be a non-empty path string or nil"
      )

  defp validate_keep_sandbox!(value), do: validate_boolean!(:keep_sandbox, value)

  # When true (the default; `--no-seed-app-build` turns it off), a narrowed run seeds the
  # mutated app's own compiled `_build` so the one `mix compile` recompiles just the
  # metamutant file(s) — see `Mutare.Sandbox.Seed.app_build/6`. The escape hatch exists to
  # rule the optimisation out when diagnosing a surprising score, or to force a cold compile.
  defp validate_seed_app_build!(value), do: validate_boolean!(:seed_app_build, value)

  # When true (`--strict-ignores`), a `# mutare:ignore` directive that suppresses
  # no mutant fails the run instead of only warning (see
  # `Mutare.Ignore.ineffective/2`). Default `false` (warn only).
  defp validate_strict_ignores!(value), do: validate_boolean!(:strict_ignores, value)

  # When true (`--verify-invariants`), every rendered file is checked before the run trusts it
  # (`Mutare.Transform.Invariants`): the metamutant is read back and its source emitted a second
  # time. A violation — a recorded mutant with no reachable branch or coverage record, a mutant
  # that renders unchanged, a nondeterministic emission — aborts the scan with
  # `Mutare.InvariantError`.
  # For developing custom mutators, hosts, and extensions; it costs a parse, a second emission, and
  # every mutant's diff text per file. Default `false`.
  defp validate_verify_invariants!(value), do: validate_boolean!(:verify_invariants, value)

  # When true (`--quiet`), the Mix task does not attach the live progress reporter
  # (`Mutare.Report.Live`), so nothing is written to stderr as the run proceeds —
  # for CI, or any time the live block is unwanted. The final report and any
  # machine outputs are unaffected. Default `false`. Inert in the direct API
  # (`Mutare.run/2` never starts `Live`); it only gates the Mix task's wiring.
  defp validate_quiet!(value), do: validate_boolean!(:quiet, value)

  # When true (`--verbose`), the Mix task starts the live reporter in verbose mode:
  # a permanent scrollback line for every mutant (with its duration) and a `✓` detail
  # note after each phase (compile time, baseline timing, coverage breakdown + cap,
  # worker count). The inverse UI knob to `:quiet`; `--quiet` wins when both are set
  # (a quiet run starts no reporter at all). Default `false`. Inert in the direct API
  # (`Mutare.run/2` never starts `Live`).
  defp validate_verbose!(value), do: validate_boolean!(:verbose, value)

  # nil means no cap (run every mutant); otherwise an upper bound on the number of
  # mutants tested. `Mutare.Schema` reserves every candidate's ID but emits only
  # the selected slice, then caps the reported site list after directive checks.
  defp validate_max_mutants!(n),
    do:
      validate_nullable!(
        n,
        &(is_integer(&1) and &1 > 0),
        ":max_mutants must be a positive integer or nil"
      )

  # nil means no cap (run every mutant); otherwise stop the per-mutant run once
  # this many *survivors* (`:survived` results) have been found. Unlike
  # `:max_mutants` (a schema cap on candidate *sites*), this is enforced in the
  # runner's per-mutant loop — every mutant is still compiled in, the run just
  # halts early once enough survivors surface. See `Mutare.Runner`.
  defp validate_max_survivors!(n),
    do:
      validate_nullable!(
        n,
        &(is_integer(&1) and &1 > 0),
        ":max_survivors must be a positive integer or nil"
      )

  # nil (the default) sets no wall-clock budget. Otherwise a duration *string* —
  # "10m", "90s", "1h30m" (units h/m/s; see `Mutare.Duration`). It is stored as the
  # string (validated well-formed here) and parsed to milliseconds by `Mutare.Runner`,
  # which stops launching new mutants once the budget elapses and drains the in-flight
  # ones — the same drain-don't-kill early stop as `:max_survivors`. A bare number is
  # rejected on purpose: `600` gives no unit, so we won't guess seconds vs milliseconds.
  defp validate_time_budget!(nil), do: nil

  defp validate_time_budget!(budget) when is_binary(budget) do
    case Mutare.Duration.parse(budget) do
      {:ok, _ms} -> budget
      {:error, reason} -> raise ArgumentError, ":time_budget #{reason}, got: #{inspect(budget)}"
    end
  end

  defp validate_time_budget!(other) do
    raise ArgumentError,
          ~s(:time_budget must be a duration string like "10m" or nil, got: #{inspect(other)})
  end

  defp validate_min_score!(score),
    do:
      validate_nullable!(
        score,
        &(is_number(&1) and &1 >= 0 and &1 <= 100),
        ":min_score must be a number between 0 and 100, or nil"
      )

  # nil disables the coverage-gap gate; otherwise this is an absolute count of
  # :no_coverage mutants allowed in a complete run. 0 means fail CI on any
  # uncovered mutant while preserving the score denominator.
  defp validate_max_no_coverage!(n),
    do:
      validate_nullable!(
        n,
        &(is_integer(&1) and &1 >= 0),
        ":max_no_coverage must be a non-negative integer or nil"
      )

  # Post-run CI gates for statuses deliberately kept out of the score. These do
  # not change the score semantics; they make “Mutare could not test this
  # meaningfully” actionable when a CI policy wants that to be fatal.
  defp validate_fail_on_poisoned!(value), do: validate_boolean!(:fail_on_poisoned, value)

  defp validate_fail_on_harness_error!(value),
    do: validate_boolean!(:fail_on_harness_error, value)

  # `:reporters` is the list of *output formats* (the single source of truth for
  # format validation). Distinct from `:reporter` (a `Mutare.Run.Context` hook). Input
  # accepts a bare format atom (stdout) or `{format, path | nil}`; the canonical struct
  # always stores the tuple form. The valid format set is `Mutare.Options.formats/0`
  # (read at runtime, so the formats can stay homed in `Mutare.Options`).
  defp validate_reporters!(reporters) when is_list(reporters) do
    reporters
    |> Enum.map(&validate_reporter_entry!/1)
    |> validate_distinct_destinations!()
  end

  defp validate_reporters!(other) do
    raise ArgumentError,
          ":reporters must be a list of format atoms or {format, path | nil} tuples, " <>
            "got: #{inspect(other)}"
  end

  defp validate_reporter_entry!(entry) do
    formats = Mutare.Options.formats()

    case entry do
      format when is_atom(format) ->
        if format in formats, do: {format, nil}, else: bad_reporter_entry!(entry, formats)

      {format, path} ->
        if format in formats and (is_nil(path) or (is_binary(path) and path != "")),
          do: {format, path},
          else: bad_reporter_entry!(entry, formats)

      _ ->
        bad_reporter_entry!(entry, formats)
    end
  end

  # Every reporter renders a *whole document*, so two of them sharing a destination is
  # never what was meant: two stdout reports concatenate into a stream that is neither
  # format (`--report json --report sarif` is a JSON document glued to a SARIF one), and
  # two reports on one path silently leave only whichever `Mutare.CLI.Outcome` wrote last.
  # Both are rejected here rather than in `Mutare.Config` so the `.mutare.exs` `reporters:`
  # list and the CLI flag get the same check; the remediation names `--report FORMAT:PATH`
  # because giving the extra formats a file is the fix on either side.
  defp validate_distinct_destinations!(reporters) do
    destinations = Enum.map(reporters, &normalized_destination/1)

    Enum.each(Enum.uniq(destinations), fn destination ->
      case Enum.filter(reporters, &(normalized_destination(&1) == destination)) do
        [_only_one] -> :ok
        [{_format, path} | _] = clashing -> colliding_reporters!(clashing, path)
      end
    end)

    reporters
  end

  # Two spellings of one file (`"r.json"` and `"./r.json"`) are one destination, so the
  # comparison is on the expanded path rather than the string as written — comparing those
  # raw would let the pair through to `Mutare.CLI.Outcome`, which is exactly where the
  # silent overwrite this guard exists to prevent happens. Only the key is normalized: the
  # error still quotes the path as the user wrote it. `nil` is stdout, not a path.
  defp normalized_destination({_format, nil}), do: nil
  defp normalized_destination({_format, path}), do: Path.expand(path)

  @spec colliding_reporters!([{atom(), String.t() | nil}], String.t() | nil) :: no_return()
  defp colliding_reporters!(clashing, destination) do
    formats = Enum.map_join(clashing, " and ", fn {format, _path} -> to_string(format) end)

    raise ArgumentError,
          ":reporters may name each destination only once, but " <>
            "#{describe_destination(destination)} is claimed by #{formats} — " <>
            "#{collision_consequence(destination)}. Give all but one an output path " <>
            "(e.g. `--report json:mutare.json`), got: #{inspect(clashing)}"
  end

  defp describe_destination(nil), do: "stdout"
  defp describe_destination(path), do: inspect(path)

  defp collision_consequence(nil), do: "the concatenated output is valid in none of them"
  defp collision_consequence(_path), do: "only the last one written would survive"

  @spec bad_reporter_entry!(term(), [atom()]) :: no_return()
  defp bad_reporter_entry!(entry, formats) do
    raise ArgumentError,
          ":reporters entries must be a format atom or {format, path | nil} with format in " <>
            "#{inspect(formats)}, got: #{inspect(entry)}"
  end

  # `:events` names the file `mix mutare` appends its JSON-lines event stream to
  # (`Mutare.CLI.EventLog`). A file only: stdout carries the final report, and `-` reads as a
  # request for it. That no report shares the path is checked in `Mutare.Options`, across fields.
  defp validate_events!("-") do
    raise ArgumentError,
          ":events must name a file; stdout carries the report, so it cannot carry the events " <>
            "too, got: \"-\""
  end

  defp validate_events!(path),
    do:
      validate_nullable!(
        path,
        &(is_binary(&1) and &1 != ""),
        ":events must be a non-empty path string or nil"
      )

  # --- `--show-config` value formatters ------------------------------------

  # The generic formatter: a list inspects, a string is itself, anything else (atoms, numbers,
  # booleans) renders via interpolation. Specs override it only where today's output differs.
  defp show_value(nil), do: "nil"
  defp show_value(v) when is_list(v), do: inspect(v)
  defp show_value(v) when is_binary(v), do: v
  defp show_value(v), do: to_string(v)

  defp show_row(show, value, _options) when is_function(show, 1), do: show.(value)
  defp show_row(show, value, options) when is_function(show, 2), do: show.(value, options)

  defp show_mutators(nil), do: "(all built-ins — see --list-mutators)"

  # `validate_mutators!/1` has already resolved this to `[Mutare.Mutator.Spec{}]`, so we
  # just read the names — no re-resolution, and no `rescue` masking a real bug.
  defp show_mutators(mutators), do: Enum.map_join(mutators, ", ", &to_string(&1.name))

  defp show_extensions([]), do: "(none)"

  defp show_extensions(extensions) do
    Enum.map_join(extensions, ", ", fn
      %Mutare.Extension.Spec{module: module, opts: []} -> inspect(module)
      %Mutare.Extension.Spec{module: module, opts: opts} -> "#{inspect(module)} #{inspect(opts)}"
    end)
  end

  defp show_reporters(reporters) do
    Enum.map_join(reporters, ", ", fn
      {format, nil} -> "#{format} (stdout)"
      {format, path} -> "#{format} (#{path})"
    end)
  end

  defp show_events(nil), do: "(none)"
  defp show_events(path), do: path

  defp show_timeout(nil), do: "derived from baseline run"
  defp show_timeout(ms), do: to_string(ms)

  defp show_compile_timeout(nil), do: "uncapped"
  defp show_compile_timeout(ms), do: to_string(ms)

  defp show_probe_timeout(nil), do: "10× the per-mutant cap, after a baseline"
  defp show_probe_timeout(ms), do: to_string(ms)

  defp show_schedulers(:all), do: "all (workers are not trimmed)"
  defp show_schedulers(count), do: "#{count} per worker"

  defp show_cap(nil), do: "(no cap)"
  defp show_cap(n), do: to_string(n)

  defp show_time_budget(nil), do: "(no budget)"
  defp show_time_budget(budget), do: budget

  defp show_gate(nil), do: "(no gate)"
  defp show_gate(n), do: to_string(n)

  defp show_sandbox(nil, %{keep_sandbox: true}), do: "(per-project temp dir, kept between runs)"
  defp show_sandbox(nil, _options), do: "(throwaway temp dir)"
  defp show_sandbox(path, _options), do: path

  defp show_test_paths(nil), do: "read from Mix"
  defp show_test_paths(paths) when is_list(paths), do: Enum.join(paths, ", ")

  defp show_test_paths(per_app) when is_map(per_app) do
    per_app
    |> Enum.sort()
    |> Enum.map_join("; ", fn {app, paths} -> "#{app}: #{Enum.join(paths, ", ")}" end)
  end

  defp show_test_alias(nil), do: "read from Mix"
  defp show_test_alias(:keep), do: "kept as the project wrote it"
  defp show_test_alias(entries), do: Enum.join(entries, " → ")

  defp show_partition_env(nil), do: "(off)"
  defp show_partition_env(name), do: name

  defp show_lines(nil), do: "(none)"
  defp show_lines(set), do: inspect(set)

  defp show_within_lines(nil), do: "(all lines)"
  defp show_within_lines(set), do: inspect(set)

  defp show_skip_lifting(set) do
    if MapSet.size(set) == 0, do: "(none)", else: Lifting.format(set)
  end

  defp show_argument_marks([]), do: "(none)"

  defp show_argument_marks(entries) do
    Enum.map_join(entries, ", ", fn {module, fun, arity, positions, label} ->
      "#{inspect(module)}.#{fun}/#{arity} #{inspect(positions)} -> #{inspect(label)}"
    end)
  end

  # --- the registry --------------------------------------------------------

  @doc """
  Every option spec, in registry order.

  Ordered to reproduce the `--show-config` row order (visible entries), with the hidden scope /
  tuning fields slotted next to their relatives. The struct field order `Mutare.Options` derives
  follows this; it is cosmetic (structs are maps — nothing reads a field positionally).

  This is a function rather than a module attribute because the `:validate`/`:show` values are
  captures of this module's *private* functions, which a module attribute cannot hold (only a
  function body can capture a local). It is rebuilt per call — cheap map construction plus named-fun captures,
  and only called a handful of times per run (each `Options.new/1`, the CLI switch composition, a
  `--show-config`).

  Each entry is built by `spec/1` from a keyword list: `:key`, `:default`, and `:validate` are
  required; `:cli` defaults to `nil` (not a 1:1 passthrough flag — the exceptional ones live in
  `Mutare.Config`), `:visible` to `true` (every option currently shows in `--show-config`; the field
  is the declarative knob to hide one), `:show` to the generic `show_value/1` formatter, and
  `:flag_only` to `nil` (settable in `.mutare.exs`).
  """
  def specs do
    [
      spec(key: :paths, default: nil, validate: &validate_paths!/1),
      spec(key: :exclude, default: [], validate: &validate_exclude!/1),
      spec(key: :mutators, default: nil, show: &show_mutators/1, validate: &validate_mutators!/1),
      spec(key: :call_routes, default: [], validate: &validate_call_routes!/1),
      spec(
        key: :argument_marks,
        default: [],
        show: &show_argument_marks/1,
        validate: &validate_argument_marks!/1
      ),
      spec(
        key: :skip_lifting,
        default: MapSet.new(),
        show: &show_skip_lifting/1,
        validate: &validate_skip_lifting!/1
      ),
      spec(
        key: :extensions,
        default: [],
        show: &show_extensions/1,
        validate: &validate_extensions!/1
      ),
      spec(key: :expand_uses, default: true, cli: :boolean, validate: &validate_expand_uses!/1),
      spec(
        key: :lines,
        default: nil,
        show: &show_lines/1,
        validate: &validate_lines!/1
      ),
      spec(
        key: :within_lines,
        default: nil,
        flag_only: "--since REF",
        show: &show_within_lines/1,
        validate: &validate_within_lines!/1
      ),
      spec(
        key: :selection_from_flags,
        default: false,
        flag_only: "--only PATH or --line FILE:LINE",
        visible: false,
        validate: &validate_selection_from_flags!/1
      ),
      spec(key: :test_selection, default: :tests, validate: &validate_test_selection!/1),
      spec(
        key: :test_paths,
        default: nil,
        show: &show_test_paths/1,
        validate: &validate_test_paths!/1
      ),
      spec(
        key: :test_alias,
        default: nil,
        show: &show_test_alias/1,
        validate: &validate_test_alias!/1
      ),
      spec(key: :workers, default: nil, cli: :integer, validate: &validate_workers!/1),
      spec(
        key: :schedulers,
        default: nil,
        show: &show_schedulers/1,
        validate: &validate_schedulers!/1
      ),
      spec(
        key: :default_parallelism,
        default: nil,
        visible: false,
        validate: &validate_default_parallelism!/1
      ),
      spec(
        key: :partition_env,
        default: nil,
        show: &show_partition_env/1,
        validate: &validate_partition_env!/1
      ),
      spec(
        key: :timeout,
        default: nil,
        cli: :integer,
        show: &show_timeout/1,
        validate: &validate_timeout!/1
      ),
      spec(
        key: :timeout_multiplier,
        default: 3.0,
        cli: :float,
        validate: &validate_multiplier!/1
      ),
      spec(
        key: :min_timeout,
        default: 10_000,
        cli: :integer,
        validate: &validate_min_timeout!/1
      ),
      spec(
        key: :compile_timeout,
        default: 1_800_000,
        cli: :integer,
        show: &show_compile_timeout/1,
        validate: &validate_compile_timeout!/1
      ),
      spec(
        key: :probe_timeout,
        default: nil,
        cli: :integer,
        show: &show_probe_timeout/1,
        validate: &validate_probe_timeout!/1
      ),
      spec(
        key: :max_heap_mb,
        default: nil,
        cli: :integer,
        show: &show_cap/1,
        validate: &validate_max_heap!/1
      ),
      spec(key: :baseline_runs, default: 1, cli: :integer, validate: &validate_baseline_runs!/1),
      spec(
        key: :baseline_retries,
        default: 0,
        cli: :integer,
        validate: &validate_baseline_retries!/1
      ),
      spec(key: :kill_runs, default: 1, cli: :integer, validate: &validate_kill_runs!/1),
      spec(
        key: :confirm_timeouts,
        default: true,
        cli: :boolean,
        validate: &validate_confirm_timeouts!/1
      ),
      spec(
        key: :harness_retries,
        default: 2,
        cli: :integer,
        validate: &validate_harness_retries!/1
      ),
      spec(
        key: :max_harness_error_rate,
        default: 0.5,
        cli: :float,
        validate: &validate_harness_error_rate!/1
      ),
      spec(
        key: :max_mutants,
        default: nil,
        cli: :integer,
        show: &show_cap/1,
        validate: &validate_max_mutants!/1
      ),
      spec(
        key: :max_survivors,
        default: nil,
        cli: :integer,
        show: &show_cap/1,
        validate: &validate_max_survivors!/1
      ),
      spec(
        key: :time_budget,
        default: nil,
        cli: :string,
        show: &show_time_budget/1,
        validate: &validate_time_budget!/1
      ),
      spec(
        key: :min_score,
        default: nil,
        cli: :float,
        show: &show_gate/1,
        validate: &validate_min_score!/1
      ),
      spec(
        key: :max_no_coverage,
        default: nil,
        cli: :integer,
        show: &show_gate/1,
        validate: &validate_max_no_coverage!/1
      ),
      spec(
        key: :fail_on_poisoned,
        default: false,
        cli: :boolean,
        validate: &validate_fail_on_poisoned!/1
      ),
      spec(
        key: :fail_on_harness_error,
        default: false,
        cli: :boolean,
        validate: &validate_fail_on_harness_error!/1
      ),
      spec(
        key: :strict_ignores,
        default: false,
        cli: :boolean,
        validate: &validate_strict_ignores!/1
      ),
      spec(
        key: :verify_invariants,
        default: false,
        cli: :boolean,
        validate: &validate_verify_invariants!/1
      ),
      spec(
        key: :sandbox,
        default: nil,
        cli: :string,
        show: &show_sandbox/2,
        validate: &validate_sandbox!/1
      ),
      spec(
        key: :keep_sandbox,
        default: true,
        cli: :boolean,
        validate: &validate_keep_sandbox!/1
      ),
      spec(
        key: :seed_app_build,
        default: true,
        cli: :boolean,
        validate: &validate_seed_app_build!/1
      ),
      spec(key: :quiet, default: false, cli: :boolean, validate: &validate_quiet!/1),
      spec(key: :verbose, default: false, cli: :boolean, validate: &validate_verbose!/1),
      spec(
        key: :reporters,
        default: [{:human, nil}],
        show: &show_reporters/1,
        validate: &validate_reporters!/1
      ),
      spec(
        key: :events,
        default: nil,
        cli: :string,
        show: &show_events/1,
        validate: &validate_events!/1
      )
    ]
  end

  # Build one spec, defaulting the optional facets so the common entry stays a single readable line.
  defp spec(fields) do
    %{
      key: Keyword.fetch!(fields, :key),
      default: Keyword.fetch!(fields, :default),
      validate: Keyword.fetch!(fields, :validate),
      cli: Keyword.get(fields, :cli, nil),
      visible: Keyword.get(fields, :visible, true),
      show: Keyword.get(fields, :show, &show_value/1),
      flag_only: Keyword.get(fields, :flag_only, nil)
    }
  end

  # --- accessors -----------------------------------------------------------

  @doc """
  The `key -> default` keyword list, in registry order — the single source `Mutare.Options` derives
  its `defstruct`, `@keys`, and `new/1` per-field defaults from.
  """
  def defaults, do: for(spec <- specs(), do: {spec.key, spec.default})

  @doc """
  The 1:1 passthrough CLI switches as an `OptionParser` keyword list — the options whose flag is a
  plain `--key`/`--no-key` rename. Composed into the Mix task's `@switches` alongside `Config`'s
  exceptional flags and the task's own project/inspect flags.
  """
  def cli_switches, do: for(%{key: k, cli: cli} <- specs(), cli != nil, do: {k, cli})

  @doc """
  The options only a flag sets, as `key -> flag`: `.mutare.exs` may not set them, because each
  holds what its flag computes per run (`--since REF`'s changed lines).
  """
  def flag_only,
    do: for(%{key: k, flag_only: flag} <- specs(), flag != nil, into: %{}, do: {k, flag})

  @doc """
  The keys of the 1:1 passthrough flags — what `Mutare.Config` folds straight from parsed flags
  into the options keyword list (no translation).
  """
  def passthrough_keys, do: for(%{key: k, cli: cli} <- specs(), cli != nil, do: k)

  @doc """
  The `{label, value_string}` rows for `mix mutare --show-config`, in registry order — every visible
  option formatted by its `:show`. The caller (`Mutare.CLI.Info`) prepends the `target` row.

  Takes the `Mutare.Options` as a plain map (no `%Mutare.Options{}` pattern) on purpose: this module
  is `Mutare.Options`'s compile-time dependency (it derives its `defstruct` from `defaults/0`), so a
  struct pattern here would close a compile cycle.
  """
  def display_rows(options) when is_map(options) do
    for %{key: key, visible: true, show: show} <- specs() do
      {to_string(key), show_row(show, Map.fetch!(options, key), options)}
    end
  end
end
