defmodule Mutare.Config do
  @moduledoc """
  Translate Mutare options from an optional `.mutare.exs` file and CLI flags.

  CLI flags win over file config. The result is a raw keyword list that
  `Mutare.Options.new/1` normalizes and validates into the `Mutare.Options`
  struct threaded through the rest of the pipeline. This module handles CLI syntax
  and precedence only; it does not resolve runtime option values.

  The **1:1 passthrough** flags (whose CLI name is a plain rename of an option
  key) are derived from `Mutare.Options.Registry`, so this module only spells out
  the *exceptional* flags it actually translates (see `cli_switches/0` and the
  translations in `merge/2`).
  """

  alias Mutare.{Changes, Lifting}
  alias Mutare.Options.Registry

  @doc "Load `.mutare.exs` from `root`, or `[]` when it is absent."
  @spec load(Path.t()) :: keyword()
  def load(root) do
    path = Path.join(root, ".mutare.exs")

    if File.exists?(path) do
      {config, _binding} = Code.eval_file(path)
      config
    else
      []
    end
  end

  @doc """
  Merge `file_config` with parsed CLI `flags` into an options keyword list for
  `Mutare.Options.new/1`. CLI flags win over file config: each set
  flag is translated to its option key and put over the file value; an unset flag
  leaves the file's value (or the option default) in place. For translated boolean
  flags, the negative form is a real override too: e.g. `--no-full` restores
  coverage-guided selection and `--no-partition-db` disables partitioning even when
  `.mutare.exs` enabled it. `root` is the target project the flags resolve against;
  only `--since` reads it (it runs `git diff` there).

  The recognised flags and what they mean are documented for users in the
  `Mix.Tasks.Mutare` moduledoc — this is the translation layer, so it records only the
  mappings that aren't a 1:1 rename: a repeatable `--only` accumulates into `:paths`
  (each a directory or single `.ex` file, in order) and a repeatable
  `--line FILE:LINE[:COLUMN]` into `:lines` — the two selections, so either flag replaces
  the file's `paths:` and `lines:` together, and the two flags add up —
  `--since REF` sets `:within_lines`, the lines changed versus that git ref, which filters
  whatever is selected,
  `--skip-lifting Module.fun/arity` into `:skip_lifting`, `--skip-call
  Module.fun/arity` (or `Module.fun` for any arity, `Module.*` for a whole module) *appends* a
  `{Module, :fun, arity, :skip}` route to `:call_routes` (the one flag that extends the file value
  rather than replacing it, so a run can skip one more call without restating the file's routes),
  `--full`/`--no-full` and `--per-file`/`--no-per-file` resolve to
  `:test_selection`, and
  `--partition-db`/`--no-partition-db`/`--partition-env` resolve to
  `:partition_env`, and `--schedulers N|all` to `:schedulers` (an integer, or `:all`).
  A `:mutators`
  CLI value is translated from CSV into a list of names; `Mutare.Options` resolves
  those names, including the `:builtins` group token, through the mutator catalog.

      iex> opts = Mutare.Config.merge([paths: ["lib"], min_score: 70], only: "lib/billing", full: true)
      iex> {opts[:paths], opts[:min_score], opts[:test_selection]}
      {["lib/billing"], 70, :full}

      iex> opts = Mutare.Config.merge([paths: ["lib"]], line: "lib/a.ex:3")
      iex> {opts[:paths], opts[:lines]}
      {nil, [{"lib/a.ex", 3}]}

      iex> Mutare.Config.merge([], report: "json:mutare.json")[:reporters]
      [{:human, nil}, {:json, "mutare.json"}]
  """
  @spec merge(keyword(), keyword(), Path.t()) :: keyword()
  def merge(file_config, flags, root \\ ".") do
    reject_flag_only!(file_config)

    # Only the flags that need *translating* are spelled out here; the 1:1 pass-throughs are
    # folded in by `put_passthrough_flags/2` (the order is immaterial — each step writes its own
    # keys). Keeping them apart makes the translations the only thing to read.
    file_config
    |> put_selection(flags)
    |> put_unless_nil(:exclude, exclude_globs(flags))
    |> scope_to_changes(flags, root)
    |> put_unless_nil(:skip_lifting, parse_skip_lifting(flags))
    |> append_skip_calls(flags)
    |> put_translation(:test_selection, test_selection(flags))
    |> put_translation(:partition_env, partition_env(flags))
    |> put_unless_nil(:schedulers, flags[:schedulers] && parse_schedulers(flags[:schedulers]))
    |> put_unless_nil(:mutators, flags[:mutators] && parse_families(flags[:mutators]))
    |> put_passthrough_flags(flags)
    |> resolve_reporters(flags)
  end

  @doc """
  The CLI switches translated by this module: the **exceptional**/translated flags whose mapping is *not* a
  1:1 passthrough (a repeatable accumulator, a renamed/derived key, or a `--no-` toggle handled in
  `merge/2`). The Mix task composes these with `Mutare.Options.Registry.cli_switches/0` (the
  passthrough options) and its own project/inspect flags into `OptionParser`'s strict switch list,
  so a flag's parse shape lives next to its translation.
  """
  @cli_switches [
    only: [:string, :keep],
    line: [:string, :keep],
    since: :string,
    skip_lifting: [:string, :keep],
    skip_call: [:string, :keep],
    exclude: [:string, :keep],
    mutators: :string,
    full: :boolean,
    per_file: :boolean,
    partition_db: :boolean,
    partition_env: :string,
    schedulers: :string,
    report: [:string, :keep]
  ]
  @spec cli_switches() :: keyword()
  def cli_switches, do: @cli_switches

  # Flags forwarded straight through: same config key, value taken verbatim from `flags`
  # (and dropped when absent). The set is `Mutare.Options.Registry.passthrough_keys/0` — the
  # options whose CLI flag is a plain `--key`/`--no-key` rename — so a new passthrough option is a
  # single registry entry, with nothing to add here.
  defp put_passthrough_flags(config, flags) do
    Enum.reduce(Registry.passthrough_keys(), config, fn key, config ->
      put_unless_nil(config, key, flags[key])
    end)
  end

  # Resolve output reporters. `--report FORMAT[:PATH]` (CLI) wins over a
  # `.mutare.exs` `reporters:` list. The flag is repeatable (`:keep`); an entry
  # without a `:PATH` writes to stdout. With only file outputs, the human report still
  # prints to the console; if any machine format takes stdout the human report is
  # dropped (they would collide). Every *check* is left to `Mutare.Options` — the
  # valid-format one, so a typo'd `--report jsoon:out.json` gets the descriptive error
  # there, and the one-report-per-destination one, so `--report json --report sarif`
  # (two documents concatenated on one stream) is rejected by the same validator that
  # guards a `.mutare.exs` `reporters:` list.
  defp resolve_reporters(config, flags) do
    case Keyword.get_values(flags, :report) do
      [] ->
        config

      reports ->
        Keyword.put(config, :reporters, cli_reporters(reports))
    end
  end

  # Map a CLI report-format string to its atom *without* `String.to_atom/1` — which
  # would intern an arbitrary user string into the (never-collected) atom table. A
  # known format resolves to its atom; an unknown one is left as the raw string, so
  # `Mutare.Options` rejects it with the descriptive "format in [...]" error rather
  # than a bare lookup failure. `Mutare.Options.formats/0` is the single source.
  defp to_format(format) do
    Enum.find(Mutare.Options.formats(), format, &(Atom.to_string(&1) == format))
  end

  # Parse `FORMAT[:PATH]`, splitting only on the first colon. An absent path means
  # stdout (`nil`); an explicit empty path (`json:`) is preserved as `""` so
  # `Mutare.Options` rejects it with the existing reporter-entry validation.
  # Prepend the human console report unless some machine format already owns stdout
  # (a `nil` path), which it would collide with.
  defp cli_reporters(reports) do
    reporters = Enum.map(reports, &parse_report/1)

    if Enum.any?(reporters, fn {_format, path} -> is_nil(path) end) do
      reporters
    else
      [{:human, nil} | reporters]
    end
  end

  defp parse_report(report) do
    case String.split(report, ":", parts: 2) do
      [format] -> {to_format(format), nil}
      [format, path] -> {to_format(format), path}
    end
  end

  # --- internals -----------------------------------------------------------

  defp parse_families(csv) do
    csv
    |> String.split(",", trim: true)
    |> Enum.map(&parse_mutator(String.trim(&1)))
  end

  # A single `--mutators` entry, resolved *without* `String.to_atom/1` — which both
  # interns arbitrary user input into the never-collected atom table *and*, for a
  # module, yields the wrong atom: `String.to_atom("MyApp.M")` is `:"MyApp.M"`, not the
  # module `MyApp.M` (≡ `:"Elixir.MyApp.M"`), so the documented `--mutators MyApp.M`
  # custom-mutator example never resolved. Three cases, in order:
  #
  #   * a built-in **family** name or the `:builtins` group token resolves to
  #     its *existing* atom by string lookup (no interning);
  #   * a **module**-shaped name (`MyApp.MyMutator`) is built with `Module.concat/1`,
  #     producing the real module atom (and, helpfully, folding a leading `Elixir.`);
  #   * anything else passes through verbatim as a string, so the `Mutare.Mutators`
  #     resolver reports it with the descriptive "unknown mutator" message (its
  #     `Mutare.Mutator.Dispatch.implemented_by?/1` check is total over strings) — a
  #     typo'd family still reaches that explanation, and still without interning.
  defp parse_mutator(name) do
    cond do
      existing = known_mutator_name(name) -> existing
      # `Mutare.Lifting.module_alias?/1` is the one definition of "module-shaped CLI
      # string" (gating `Module.concat/1` so only module-shaped input is interned, not
      # arbitrary garbage) — shared with `--skip-lifting`, so the two flags accept the
      # same module syntax.
      Lifting.module_alias?(name) -> Module.concat(String.split(name, "."))
      true -> name
    end
  end

  # The existing atom matching a built-in family name or the group token, or `nil`.
  # String-compared against the live name set, so nothing is interned.
  defp known_mutator_name(name) do
    Enum.find([:builtins | Mutare.Mutators.families()], &(Atom.to_string(&1) == name))
  end

  # An option only a flag sets (`Registry.flag_only/0`) holds what that flag computes per run, so
  # a value written into `.mutare.exs` would be stale on the next commit; refuse it rather than
  # let the flag overwrite it on some runs and not others.
  defp reject_flag_only!(file_config) do
    flag_only = Registry.flag_only()

    case for {key, _} <- file_config, Map.has_key?(flag_only, key), uniq: true, do: key do
      [] ->
        :ok

      keys ->
        detail = Enum.map_join(keys, "; ", &"`#{&1}:` is set by `#{flag_only[&1]}`")

        raise ArgumentError,
              ".mutare.exs may not set #{inspect(keys)}: #{detail}, on the command line"
    end
  end

  # `--only` and `--line` are the CLI counterparts of the two selections, `paths:` and `lines:`
  # (`Mutare.Selection`). The selections add up, so the command line replaces them together: a
  # run that names any path or line tests what it names, never that plus the file's selection.
  # The key a flag leaves unset stays unset, so `Mutare.Options` resolves `:paths` against the
  # `:lines` given — a `--line` run selects no whole file. With neither flag the file's
  # selection (or the default `lib`) stands. `:selection_from_flags` records the replacement, so
  # the scan's ineffective-configuration warnings (`Mutare.Schema`) hold back on a run that may
  # cover only part of the file's selection.
  defp put_selection(config, flags) do
    case {only_paths(flags), parse_lines(flags)} do
      {nil, nil} ->
        config

      {paths, lines} ->
        config
        |> Keyword.drop([:paths, :lines])
        |> put_unless_nil(:paths, paths)
        |> put_unless_nil(:lines, lines)
        |> Keyword.put(:selection_from_flags, true)
    end
  end

  # `--line FILE:LINE[:COLUMN]` selects the mutants on specific `file:line` or
  # `file:line:column` locations — a narrow rerun (e.g. to recheck one survivor, whose
  # location the report prints verbatim). It is a **repeatable** flag (parsed `:keep`): each
  # `--line` contributes one `{file, line}` or `{file, line, column}` entry, accumulated into
  # `:lines`. Absent is `nil`. `Mutare.Options` then validates the entries; `Mutare.Schema`
  # applies them.
  defp parse_lines(flags) do
    case Keyword.get_values(flags, :line) do
      [] -> nil
      specs -> Enum.map(specs, &parse_line_spec/1)
    end
  end

  # `"lib/foo.ex:42"` → `{"lib/foo.ex", 42}`, the whole line; `"lib/foo.ex:42:7"` →
  # `{"lib/foo.ex", 42, 7}`, the mutants keyed at that position — the report prints a mutant's
  # location as `file:line:column`, so that location pasted back selects it. A path may itself
  # contain a colon, so the number segments are read off the end — one is the line; two are
  # line and column, since no source path ends in a bare integer. Anything else is a usage
  # error, raised as an `ArgumentError` the Mix task surfaces as a clean failure (it rescues
  # `Config.merge/2`).
  defp parse_line_spec(spec) do
    segments = String.split(spec, ":")

    with {file_parts, position} <- split_position(segments),
         file when file != "" <- Enum.join(file_parts, ":") do
      case position do
        {line, column} -> {file, line, column}
        line -> {file, line}
      end
    else
      _ ->
        raise ArgumentError,
              "--line expects FILE:LINE or FILE:LINE:COLUMN (e.g. lib/foo.ex:42), " <>
                "got: #{inspect(spec)}"
    end
  end

  # The line number a `--line` spec ends in — or its `{line, column}`, when it ends in both —
  # with the path segments before it; `:error` when it ends in none. A digit-only segment
  # before the last one is the line, and the last the column — no source path ends in such a
  # segment — otherwise the last is the line.
  defp split_position(segments) do
    {file_parts, numbers} =
      case Enum.split(segments, -2) do
        {[_ | _] = file_parts, [line, column]} ->
          if line =~ ~r/\A\d+\z/,
            do: {file_parts, [line, column]},
            else: {file_parts ++ [line], [column]}

        _ ->
          Enum.split(segments, -1)
      end

    case Enum.map(numbers, &positive/1) do
      [{:ok, line}] -> {file_parts, line}
      [{:ok, line}, {:ok, column}] -> {file_parts, {line, column}}
      _ -> :error
    end
  end

  defp positive(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  # `--since <ref>` restricts mutation to the lines changed versus that git ref, so a one-line
  # edit to a large module mutates only that line, not the whole file. It is a filter, not a
  # selection: `:within_lines` narrows what `--only`/`--line` or the file's `paths:`/`lines:`
  # select to the changed lines, a `file:line:column` entry included when its line changed. A
  # ref git can't resolve is a usage error, raised as an `ArgumentError` like the other flag
  # mistakes.
  defp scope_to_changes(config, flags, root) do
    case flags[:since] do
      nil ->
        config

      ref ->
        case Changes.since(root, ref) do
          {:ok, changed} -> Keyword.put(config, :within_lines, changed)
          {:error, detail} -> raise ArgumentError, "`--since #{ref}` failed:\n#{detail}"
        end
    end
  end

  # `--skip-call Module.function/arity` skips a call outright — the CLI spelling of a
  # `{Module, :function, arity, :skip}` `call_routes:` entry (see `Mutare.CallRouting`). It is
  # repeatable, and it **merges into** the file's `call_routes:` rather than replacing them: a
  # one-off "and also leave this call alone" run shouldn't have to restate every configured route.
  # Merging is by normalized route key (`{module, name, arity}`, however either side spelt it): a
  # file entry for the same call is replaced — the flag wins for that call, and the registry's
  # one-override-per-key rule is never tripped — unrelated entries stay, and a skip repeated on the
  # command line is stated once. A file entry's module or name list loses only the pairs a flag
  # took over. `Module.function` (no arity) skips every arity; `Module.*` skips the whole module.
  defp append_skip_calls(config, flags) do
    case Keyword.get_values(flags, :skip_call) do
      [] ->
        config

      specs ->
        skips =
          specs |> Enum.map(&parse_skip_call_spec!/1) |> Enum.uniq_by(&(route_key(&1) || &1))

        keys = skips |> Enum.map(&route_key/1) |> Enum.reject(&is_nil/1) |> MapSet.new()

        Keyword.update(config, :call_routes, skips, fn existing ->
          Enum.flat_map(List.wrap(existing), &without_keys(&1, keys)) ++ skips
        end)
    end
  end

  # A list in the module or name slot stands for every module × name pair it crosses. The pairs
  # a flag took over leave; the rest are written back with the modules that kept the same names
  # sharing one entry, so `{[A, B], [:x, :y], …}` minus `A.x` is `{[A], [:y], …}` and
  # `{[B], [:x, :y], …}`. An empty list is left for `Mutare.Options.new/1` to report.
  defp without_keys(entry, keys) when tuple_size(entry) in [3, 4] do
    {module_slot, name_slot} = {elem(entry, 0), elem(entry, 1)}
    names = List.wrap(name_slot)

    kept =
      for module <- List.wrap(module_slot) do
        {module, Enum.reject(names, &MapSet.member?(keys, pair_key(entry, module, &1)))}
      end

    cond do
      module_slot == [] or name_slot == [] -> [entry]
      Enum.all?(kept, fn {_module, kept_names} -> kept_names == names end) -> [entry]
      true -> kept |> regroup() |> Enum.map(&rewrite(entry, &1))
    end
  end

  defp without_keys(entry, _keys), do: [entry]

  defp pair_key(entry, module, name),
    do: entry |> put_elem(0, module) |> put_elem(1, name) |> route_key()

  # `[{module, names}]` → `[{modules, names}]`, one per distinct non-empty `names`, in first-seen order.
  defp regroup(kept) do
    Enum.reduce(kept, [], fn
      {_module, []}, groups ->
        groups

      {module, names}, groups ->
        case List.keyfind(groups, names, 1) do
          {modules, ^names} -> List.keyreplace(groups, names, 1, {modules ++ [module], names})
          nil -> groups ++ [{[module], names}]
        end
    end)
  end

  # A slot keeps the spelling it was written in: a bare atom stays bare (it held one value).
  defp rewrite(entry, {modules, names}) do
    entry
    |> put_elem(0, respell(elem(entry, 0), modules))
    |> put_elem(1, respell(elem(entry, 1), names))
  end

  defp respell(slot, values) when is_list(slot), do: values
  defp respell(_slot, [value]), do: value

  # The normalized key of a single-name `call_routes:` entry (`{module_key, name, arity}`), or
  # `nil` for one the registry would reject — left in place here so `Mutare.Options.new/1` reports it properly.
  defp route_key(entry) do
    [spec] = Mutare.CallRouting.Registry.resolve([entry])
    Mutare.CallRouting.Spec.key(spec)
  rescue
    ArgumentError -> nil
  end

  @doc false
  @spec parse_skip_call_spec!(String.t()) :: Mutare.CallRouting.route()
  def parse_skip_call_spec!(spec) when is_binary(spec) do
    with {left, arity} <- split_arity(spec),
         {module_text, function} <- split_module_function(left),
         true <- Lifting.module_alias?(module_text),
         true <- function == "*" or Lifting.function_name?(function) do
      {Module.concat(String.split(module_text, ".")), String.to_atom(function), arity, :skip}
    else
      _ ->
        raise ArgumentError,
              "--skip-call expects Module.function/arity, Module.function (any arity), or " <>
                "Module.* (a whole module) — e.g. Mixpanel.track/3 — got: #{inspect(spec)}"
    end
  end

  defp split_arity(spec) do
    case String.split(spec, "/", parts: 2) do
      [left] ->
        {left, :any}

      [left, arity_text] ->
        case Integer.parse(arity_text) do
          {arity, ""} when arity >= 0 -> {left, arity}
          _ -> :error
        end
    end
  end

  defp split_module_function(text) do
    case text |> String.split(".") |> Enum.split(-1) do
      {[_ | _] = module_parts, [function]} -> {Enum.join(module_parts, "."), function}
      _ -> :error
    end
  end

  # `--skip-lifting Module.function/arity` keeps that function's clauses in place.
  # It is repeatable and translated into the same normalized entries the
  # `.mutare.exs` `skip_lifting:` option accepts.
  defp parse_skip_lifting(flags) do
    case Keyword.get_values(flags, :skip_lifting) do
      [] -> nil
      specs -> Enum.map(specs, &Lifting.parse_cli_spec!/1)
    end
  end

  # `--exclude` is the CLI counterpart of a `.mutare.exs` `exclude:` list. It is a
  # **repeatable** flag (parsed `:keep`), so each `--exclude <glob>` contributes one
  # path glob, accumulated in source order; absent (`[]`) leaves the key unset so the
  # file config / default stands.
  defp exclude_globs(flags) do
    case Keyword.get_values(flags, :exclude) do
      [] -> nil
      globs -> globs
    end
  end

  # `--only` is the CLI counterpart of a `.mutare.exs` `paths:` list (which is
  # inherently multi-valued). It is a **repeatable** flag (parsed `:keep`): each
  # `--only <path>` contributes one directory or single `.ex` file, accumulated in
  # source order into `:paths`. Absent is `nil` (`put_selection/2`).
  defp only_paths(flags) do
    case Keyword.get_values(flags, :only) do
      [] -> nil
      paths -> paths
    end
  end

  # `:test_selection` is a three-level granularity ladder (`:full` ⊃ `:coverage` ⊃ `:tests`,
  # default `:tests`); two boolean flags reach the non-default rungs, with `--full` (safest) taking
  # precedence over `--per-file` when both are given:
  #
  #   * `--full` → `:full` (whole suite per covered mutant);
  #   * `--per-file` → `:coverage` (whole covering *files*, no per-test narrowing — the opt-out for
  #     stateful `async: false` suites where narrowing to individual tests could hide a kill);
  #   * `--no-full` / `--no-per-file` → the `:tests` default, each a real override of a
  #     `.mutare.exs` `test_selection:` other than `:tests`.
  #
  # An absent flag leaves the file config / default in place.
  defp test_selection(flags) do
    cond do
      flags[:full] == true -> {:set, :full}
      flags[:per_file] == true -> {:set, :coverage}
      Keyword.fetch(flags, :full) == {:ok, false} -> {:set, :tests}
      Keyword.fetch(flags, :per_file) == {:ok, false} -> {:set, :tests}
      true -> :unset
    end
  end

  # Per-worker partition env var. `--partition-env NAME` sets a custom name and
  # wins; the boolean convenience `--partition-db` enables it under the
  # `mix test --partitions` default `MIX_TEST_PARTITION`; `--no-partition-db`
  # disables partitioning and must override a `.mutare.exs` `partition_env: ...`.
  # Absent leaves the key unset so the file config / default (off) stands. See
  # `Mutare.Runner.Partitions`.
  defp partition_env(flags) do
    cond do
      is_binary(flags[:partition_env]) -> {:set, flags[:partition_env]}
      flags[:partition_db] == true -> {:set, "MIX_TEST_PARTITION"}
      Keyword.fetch(flags, :partition_db) == {:ok, false} -> {:set, nil}
      true -> :unset
    end
  end

  # `--schedulers N` trims each worker BEAM to N scheduler threads; `--schedulers all` is the
  # `:all` of `.mutare.exs` (no trimming). A string flag because of that one word, so it is
  # parsed here rather than passed through. `Mutare.Options` checks the integer's range.
  defp parse_schedulers("all"), do: :all

  defp parse_schedulers(text) do
    case Integer.parse(text) do
      {count, ""} ->
        count

      _ ->
        raise ArgumentError,
              "--schedulers expects a positive integer or `all`, got: #{inspect(text)}"
    end
  end

  defp put_translation(config, _key, :unset), do: config
  defp put_translation(config, key, {:set, value}), do: Keyword.put(config, key, value)

  defp put_unless_nil(config, _key, nil), do: config
  defp put_unless_nil(config, key, value), do: Keyword.put(config, key, value)
end
