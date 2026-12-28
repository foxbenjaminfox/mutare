defmodule Mutare.Schema do
  @moduledoc """
  The mutant schema for a whole project: every in-scope source transformed into
  its metamutant, with globally-unique report ids and stable per-file runtime ids.

  This is what the runner compiles once and the report reads from.
  Files that have no mutation sites are left out of `:metamutants` (their
  originals are used as-is). A scanned file that does not parse as Elixir stops
  the build with `Mutare.Schema.UnparseableSourceError`, which names every such
  file. A failure *after* a clean parse (transform or render) is a bug in this
  tool, not bad input, and is left to crash: see `render_one/3`.

  ## Source snapshot

  The initial count workers capture each file's bytes and count facts in an ordered
  per-file record. Rendering adds its ID origin, metamutant and dispatch variable to
  that same record. The snapshot also retains the original build configuration and
  rendering choices, without progress hooks or ASTs. `rebuild/3` reuses it: recovery
  neither reads the checkout nor repeats the count pass. Edits and deletions of
  files during a run therefore cannot change what an existing ID names.

  Hydration and poison attribution read these records directly. The public `files`,
  `sources`, `metamutants`, `start_ids`, and `dispatch_vars` fields remain compatibility
  views derived together at assembly.
  This captures scanned source files, not the entire project's tests, configuration
  or dependencies; those are copied when the sandbox is prepared.

  ## Two-phase build (`from_files/4`)

  Report ids reserve contiguous ranges in file order — file *i*'s `:start_id`
  is file *i-1*'s `next_id`. Emitted selectors instead use local integers under
  the root-relative file namespace (`Mutare.RuntimeId`). An unrelated file's
  candidate-count change therefore leaves this file's metamutant byte-identical,
  provided its source, transform inputs, and effective emission selection stay
  the same. A global cap can change that selection even with unchanged options.

  The build determines report ranges and global selection before rendering in two
  passes, both run in **throwaway worker processes** so each file's heavy,
  short-lived ASTs (the emitted tree, Sourceror's render buffers) die with their
  worker instead of accumulating in the scan's long-lived heap, where they made
  every GC scan the growing live set and inflated a big file's transform
  several-fold (see NOTES "Scan is transform-bound"):

    1. **Count** (`count_files/5`) — `Mutare.Transform.count_report/2` per file,
       in parallel. It runs the same analyze → plan → emit pipeline but skips the
       dominant final render, returning each file's mutant count and, for a line
       selection or `--rerun`, the matching local ids (without rendering site diffs) — plus the
       *facts* the end-of-build diagnostics read (matched configuration entries, the
       comment-directive container, degraded `use`s), collected here because this
       is the pass that parses every file, including those with no sites. Later
       diagnostics read these facts without reparsing. The count
       is drift-proof: it comes from the *same* id-claiming path emission uses, so
       it equals the matching render's `next_id - start_id` by construction.
    2. **Render** (`render_files/4`) — prefix-sum the counts so each sited file
       is given its globally-unique `:start_id` up front, then
       `Mutare.Transform.transform_string/2` each file (with that `:start_id` and
       the file's `:runtime_namespace`, and the run's report-space `:skip_ids`, its
       `:skip_regions`, and statically selected `:emit_ids`) in parallel. Every
       candidate reserves its id and records its diagnostic site, but only selected
       candidates emit branches. `render_one/3` re-checks the count
       against the rendered `next_id` and fails loudly on any drift, since id
       stability across files depends on the two passes agreeing.

  The two passes agree only because the pipeline they share — parse, `use`-expansion,
  resolution, and every mutator — is a *deterministic* function of the source and opts;
  it runs once per pass, so a nondeterministic custom mutator or extension `expand_use/3`
  surfaces as that `render_one/3` drift crash rather than a silent id overlap.
  `from_files/4` also dedups its input by relative path, so a file passed twice is
  rendered once, under one id range — never two overlapping ones.

  The *slice* is checked the same way. A `--line` / `--max-mutants` run narrows twice —
  emission in `render_jobs/2`, the reported sites at the end of `from_files/4` — so
  `from_files/4` compares the finished site ids against the ids it selected for emission
  and raises on any difference: a reported site whose mutant never reached the metamutant
  would run the suite unmutated and be scored a survivor.

  Both passes preserve exact `:start_id` threading (the prefix sum reproduces the
  old sequential thread) and the *let-it-crash* contract: a worker reports a source
  that does not parse, and the parent raises once for all of them; any other
  exception is re-raised in the parent with its original type and stacktrace — so a
  tool bug still surfaces faithfully across the process hop, not as an opaque `Task`
  exit.

  Each sited file's `:start_id` is recorded with its rendered output (and exposed
  under `:start_ids`) — the origin of the
  file's id range *before* the selection or `:max_mutants` narrows `:sites`. A
  report-time re-render (`render_opts/3`) reads it from that record, never from the
  visible sites: under `--line` the smallest surviving id is not the file's first
  mutant, and a re-render started from it would hand every id another site's code.

  We store each file's rendered metamutant source (under `:metamutants`) and the
  dispatch variable its generated code reads (under `:dispatch_vars`, beside
  `:start_ids`; `Mutare.Transform.Result.dispatch_var`) but not a precomputed
  `Mutare.Manifest`: the manifest (generated line ranges, for
  mapping a compile error back to a mutant) is read *only* on a failed compile,
  so `Mutare.Poison` builds it lazily from the metamutant for the offending
  file(s). Building it eagerly here was the scan's dominant cost — a full
  `Sourceror.parse_string!` of a ~40k-line metamutant takes *minutes* — and was
  thrown away on every healthy run.
  """

  alias Mutare.{Ignore, Lifting, LineScope, Options, Selection, Site}
  alias Mutare.Schema.{AliasedPathError, UnparseableSourceError}
  alias Mutare.Ignore.Directive
  alias Mutare.Run.Context
  alias Mutare.Transform.{ConfigMatches, CountReport}

  alias Mutare.Schema.{Snapshot, Source}
  alias Mutare.Schema.Source.Rendered

  # One phase-2 render job (`render_jobs/2`): a sited file with its globally-unique `start_id`
  # and reserved `count`, plus the report ids it may emit selectors for — `nil` for the whole
  # range, or the `--line`/`--max-mutants` selection.
  defmodule Job do
    @moduledoc false
    @type t :: %__MODULE__{
            rel: String.t(),
            source: String.t(),
            start_id: pos_integer(),
            count: pos_integer(),
            emit_ids: MapSet.t(pos_integer()) | nil
          }
    @enforce_keys [:rel, :source, :start_id, :count, :emit_ids]
    defstruct [:rel, :source, :start_id, :count, :emit_ids]
  end

  # The file module `glob/2` hands `:filelib.wildcard/3`: plain `:file` access, except that a
  # directory listing hides dot entries, so a wildcard never matches one while a literal
  # component can still name one. This is what `Path.wildcard/1` does by default.
  defmodule Glob do
    @moduledoc false

    def escape(path),
      do: String.replace(path, ["\\", "*", "?", "[", "]", "{", "}"], &("\\" <> &1))

    # OTP 27's `:filelib` reads a doubled backslash as `@e`. Compare such a path
    # directly, but only if the whole pattern is the escaped spelling of a literal.
    def literal_with_backslash(pattern) do
      if String.contains?(pattern, "\\\\") do
        path = String.replace(pattern, ~r/\\(.)/s, "\\1")
        if escape(path) == pattern, do: path
      end
    end

    def read_link_info(file), do: :file.read_link_info(file)
    def read_file_info(file), do: :file.read_file_info(file)

    def list_dir(dir) do
      case :file.list_dir(dir) do
        {:ok, names} -> {:ok, Enum.reject(names, &match?([?. | _], &1))}
        error -> error
      end
    end
  end

  @typedoc """
  A module-level `use` the scan could not expand in-process, with the root-relative file it
  sits in (`Mutare.Transform.Uses.degraded_use/0` plus `:file`). `mix mutare --check` prints
  these: a `:call_routes` `:raw` keyed on what such a `use` injects would silently never fire.
  """
  @type degraded_use :: %{
          file: String.t(),
          module: module(),
          line: pos_integer() | nil,
          reason: atom()
        }

  @typedoc """
  A module with a whole-module route (`{Mod, :*, …}`) that could not be loaded during the
  scan, with the files that import it wholesale and hold a bare call that no import, `Kernel`
  or special form answered. The route reaches no bare call there.
  """
  @type unreadable_route_import :: {Mutare.CallRouting.Spec.module_key(), [String.t(), ...]}

  @type t :: %__MODULE__{
          snapshot: Snapshot.t() | nil,
          files: [String.t()],
          sites: [Site.t()],
          metamutants: %{optional(String.t()) => String.t()},
          sources: %{optional(String.t()) => String.t()},
          start_ids: %{optional(String.t()) => pos_integer()},
          dispatch_vars: %{optional(String.t()) => atom()},
          ineffective_ignores: [{String.t(), Directive.t(), pos_integer() | nil}],
          unknown_directives: [{String.t(), pos_integer(), String.t()}],
          ineffective_skip_lifting: [Lifting.skip_entry()],
          ineffective_call_routes: [Mutare.CallRouting.Registry.resolved_entry()],
          ineffective_argument_marks: [Mutare.Mutator.mark_declaration()],
          degraded_uses: [degraded_use()],
          unreadable_route_imports: [unreadable_route_import()]
        }

  defstruct snapshot: nil,
            files: [],
            sites: [],
            metamutants: %{},
            sources: %{},
            start_ids: %{},
            dispatch_vars: %{},
            ineffective_ignores: [],
            unknown_directives: [],
            ineffective_skip_lifting: [],
            ineffective_call_routes: [],
            ineffective_argument_marks: [],
            degraded_uses: [],
            unreadable_route_imports: []

  @doc """
  Build a schema by discovering files under `root`.

  `opts` may be a `Mutare.Run.Context`, a `Mutare.Options` struct, or a keyword
  list. Two options select what the run tests, and what either selects is tested:

    * `:paths` — directories to scan recursively, or individual `.ex` files, each
      selected whole.
    * `:lines` — `file:line` and `file:line:column` locations, such as `--line`.
      Selects mutants at those locations. A file selected only by `:lines` is
      scanned if at least one named line passes `:within_lines`.

  The rest filter what those select:

    * `:exclude` — wildcard patterns to drop.
    * `:within_lines` — `{file, line}` pairs, such as `--since`; only the
      selected mutants on one of those lines are kept.
    * `:max_mutants` — caps the final schema to the first N sites; see
      `from_files/5`.

  In an umbrella, `:paths` are read inside each mutated app and `:lines` from the
  umbrella root; a file outside every mutated app is not scanned either way.
  `:mutators` and the other transform options are forwarded to `Mutare.Transform`.

  Paths are compared as spelled. A file `:lines` names that is also scanned under
  another spelling (in other letter case on a case-insensitive filesystem) raises
  `Mutare.Schema.AliasedPathError`. A scanned file that does not parse raises
  `Mutare.Schema.UnparseableSourceError`.
  """
  @spec build(Path.t(), Context.t() | Options.t() | keyword()) :: t()
  def build(root, opts \\ []) do
    context = Context.new(opts)
    options = context.options
    excluded = excluded_paths(root, options.exclude)

    whole =
      root
      |> discover(scoped_paths(context.project, options.paths), excluded)
      |> restrict_to_lines(options.within_lines)

    selection = Selection.new(whole, options.lines, options.within_lines)
    named = line_files(root, context.project, Selection.named_files(selection), excluded)
    refuse_aliases!(root, whole, named)

    (whole ++ named)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&Path.join(root, &1))
    |> scan(root, context, selection, :build)
  end

  # In an umbrella the source roots live under each mutated app
  # (`apps/foo/lib`), so prefix every `:paths` entry with each scope app's dir.
  # No project, or a single-app project (`dir: "."`), leaves `:paths` untouched —
  # so the non-umbrella pipeline is byte-for-byte unchanged.
  defp scoped_paths(nil, paths), do: paths

  defp scoped_paths(%{mutate_scope: scope}, paths) do
    for %{dir: dir} <- scope, base <- paths, uniq: true, do: join_scope(dir, base)
  end

  @doc """
  The `:paths` entries that match nothing in any scope of the target project,
  then the files `:lines` names that do not exist under it. A directory matches
  even when it contains no Elixir sources.

  Paths resolve against the target project (in an umbrella, `:paths` against each
  mutated app and `:lines` against the umbrella root), not the directory `mix` was
  invoked from, so a path typed relative to the caller names nothing. A scan that
  found no sites uses this to tell that mistake apart from a path that exists but
  holds nothing to mutate.
  """
  @spec missing_paths(Path.t(), Context.t() | Options.t() | keyword()) :: [String.t()]
  def missing_paths(root, opts) do
    context = Context.new(opts)
    scopes = scope_dirs(context.project)

    missing =
      Enum.reject(context.options.paths, fn base ->
        Enum.any?(scopes, &(glob(root, [join_scope(&1, base)]) != []))
      end)

    missing_line_files =
      (context.options.lines || MapSet.new())
      |> LineScope.files()
      |> Enum.sort()
      |> Enum.reject(&File.exists?(Path.join(root, &1)))

    missing ++ missing_line_files
  end

  defp scope_dirs(nil), do: ["."]
  defp scope_dirs(%{mutate_scope: scope}), do: Enum.map(scope, & &1.dir)

  # mutare:ignore[string, clause_drop] equivalent — join_scope only feeds discover's Path.wildcard/relative_to, which normalize the "./" that Path.join(".", base) adds, so "./" <> base and base discover identical files under identical relative paths
  defp join_scope(".", base), do: base
  defp join_scope(dir, base), do: Path.join(dir, base)

  # The files `:lines` names (root-relative, as the report spells them: `Mutare.Options`
  # parses them so) when each is a `.ex` file that exists, lies in a mutated app (an umbrella's chosen apps filter a named line as
  # they filter a path), and no `:exclude` glob drops. Line entries are root-relative, so unlike
  # `:paths` they are not read inside each app.
  defp line_files(root, project, files, excluded) do
    scopes = scope_dirs(project)

    for file <- files,
        Path.extname(file) == ".ex",
        Enum.any?(scopes, &in_scope?(file, &1)),
        not excluded?(file, excluded),
        File.regular?(Path.join(root, file)),
        do: file
  end

  defp in_scope?(_file, "."), do: true
  defp in_scope?(file, dir), do: String.starts_with?(file, dir <> "/")

  # Under `:within_lines` (`--since`), only a file holding one of those lines can hold a selected
  # mutant, so only those files need transforming — narrowing the scan to them keeps the
  # metamutant small and the one compile fast. `nil` leaves the file set untouched. The per-line
  # site filter happens later, in the count pass and `restrict_selection/2`; this only prunes
  # whole files.
  defp restrict_to_lines(files, nil), do: files

  defp restrict_to_lines(files, within_lines) do
    line_files = LineScope.files(within_lines)
    Enum.filter(files, &(&1 in line_files))
  end

  @doc """
  Build a schema from an explicit list of files (paths recorded relative to `root`).

  Each file is selected whole. `:exclude` applies only during discovery in `build/2`.
  To omit a file here, remove it from the list. `:within_lines` and `:max_mutants` filter the
  selection as they do under `build/2`; `:lines`, a selection, is `build/2`'s to
  read, and passing it here raises. Duplicate file entries are collapsed by
  root-relative path so each source file has one stable id range.

  `skip_ids` is poison-recovery state: ids to leave out of the emitted
  metamutant while still advancing the id counter. It is passed separately from
  `Options` because it is run state, not user configuration. `skip_regions` is the same kind
  of state for clean regions (`Mutare.Transform.CleanRegion`): `{file, range}` pairs, as
  `Mutare.Poison.attribution/4` reports them, whose uninstrumented copy is left out. It
  changes no id and no site.

  The selection filters the finished sites to the selected files, lines and
  positions. `:max_mutants` then caps those sites in source order. Both are applied
  here so poison recovery can rebuild from the same inputs and still return the
  same visible slice. Every candidate reserves its id, including skipped ids,
  but only selected candidates that are neither ignored nor poisoned emit code. Poisoned and ignored
  sites still occupy their places inside the cap, as they do in the report.
  Files with no emitted mutants retain their exact original source. Changing selection
  can therefore change the metamutant and invalidate a retained sandbox's build.
  """
  @spec from_files(
          [Path.t()],
          Path.t(),
          Context.t() | Options.t() | keyword(),
          MapSet.t(),
          MapSet.t(Mutare.Poison.clean_region())
        ) :: t()
  def from_files(
        files,
        root \\ ".",
        opts \\ [],
        skip_ids \\ MapSet.new(),
        skip_regions \\ MapSet.new()
      ) do
    context = Context.new(opts)

    if context.options.lines do
      raise ArgumentError,
            "Schema.from_files/5 selects each given file whole; `:lines` is a selection " <>
              "`Schema.build/2` reads. Filter lines with `:within_lines` instead"
    end

    # Dedup the input by relative path. A file passed more than once would otherwise be
    # rendered twice under different `:start_id`s but collapse to a single relative-path
    # key in `render_files/4` (only the last render kept, then reused for *every*
    # occurrence) — minting duplicate, overlapping site ids and violating the
    # globally-unique-id invariant. `build/2` already dedups via `discover`; the
    # public/`rebuild` entry must too, so each source is rendered once under one id range.
    # By *relative* path, so `lib/a.ex` and `./lib/a.ex` count as one.
    files = Enum.uniq_by(files, &relative(&1, root))
    rels = Enum.map(files, &relative(&1, root))
    selection = Selection.new(rels, nil, context.options.within_lines)

    scan(files, root, context, selection, :from_files, skip_ids, skip_regions)
  end

  defp scan(
         files,
         root,
         %Context{} = context,
         %Selection{} = selection,
         entry_point,
         skip_ids \\ MapSet.new(),
         skip_regions \\ MapSet.new()
       ) do
    # Phase 1 — count (parallel, heap-isolated per worker): read each file and count its
    # mutants without rendering, firing `:on_scan` per file with the running mutant tally
    # as results stream back in input order (the live-progress contract
    # `Mutare.Report.Live` reads — mutants are discovered here, where they're counted; the
    # render-bound phase 2 shows the spinner). A tool bug raised here (e.g. a custom
    # mutator) is re-raised faithfully.
    counted = count_files(files, root, context, selection, entry_point)

    render_snapshot(Snapshot.new(counted, context, selection), skip_ids, skip_regions)
  end

  defp render_snapshot(
         %Snapshot{files: counted, context: context, selection: selection},
         skip_ids,
         skip_regions
       ) do
    options = context.options

    # Phase 2 — render (parallel, heap-isolated per worker): prefix-sum the counts so
    # each sited file knows its `:start_id` up front, then emit + render it. A failure
    # here is a tool bug (the file already parsed in phase 1) — re-raised faithfully.
    jobs = render_jobs(counted, options.max_mutants)
    rendered = render_files(jobs, context, skip_ids, skip_regions)

    counted
    |> assemble(rendered, context, selection)
    |> finalize()
    |> detect_directive_diagnostics(counted)
    |> detect_ineffective_config(counted, options)
    |> record_degraded_uses(counted)
    |> record_unreadable_route_imports(counted)
    |> restrict_selection(selection)
    |> exclude_previous()
    |> limit(options.max_mutants)
    |> verify_selection!(jobs)
  end

  @doc """
  Rebuild from the schema's captured source and build inputs, adding poison skips.

  No files are read or counted again. File order, source bytes, count facts, static
  selection and rendering choices belong to the snapshot, so editing or deleting
  project files cannot redirect an existing mutant ID during recovery. Render workers
  still check their counts against the original scan, and emit no repeated advisories.
  """
  @spec rebuild(t(), MapSet.t(), MapSet.t(Mutare.Poison.clean_region())) :: t()
  def rebuild(schema, skip_ids, skip_regions \\ MapSet.new())

  def rebuild(%__MODULE__{snapshot: %Snapshot{} = snapshot}, skip_ids, skip_regions),
    do: render_snapshot(snapshot, skip_ids, skip_regions)

  @doc """
  Compatibility entry for callers supplying the original root and options.

  The root is no longer read. Transform and selection options must match the
  snapshot; changing them requires a new build. Rendering choices and hooks remain
  those of the snapshot (which retains no hooks).
  """
  @spec rebuild(
          t(),
          Path.t(),
          Context.t() | Options.t() | keyword(),
          MapSet.t(),
          MapSet.t(Mutare.Poison.clean_region())
        ) :: t()
  def rebuild(schema, root, opts, skip_ids, skip_regions \\ MapSet.new())

  def rebuild(
        %__MODULE__{snapshot: %Snapshot{context: original}} = schema,
        _root,
        opts,
        skip_ids,
        skip_regions
      ) do
    options = Context.new(opts).options

    unless rebuild_inputs(options) == rebuild_inputs(original.options) do
      raise ArgumentError,
            "rebuild requires the snapshot's transform and selection options; build a new schema to change them"
    end

    rebuild(schema, skip_ids, skip_regions)
  end

  defp rebuild_inputs(options),
    do:
      {transform_opts(options), options.paths, options.lines, options.within_lines,
       options.max_mutants}

  @doc false
  @spec source_records(t()) :: %{optional(String.t()) => Source.t()}
  def source_records(%__MODULE__{snapshot: %Snapshot{files: files}}),
    do: Map.new(files, &{&1.rel, &1})

  @doc false
  @spec rendered_files(t()) :: %{optional(String.t()) => Rendered.t()}
  def rendered_files(%__MODULE__{snapshot: %Snapshot{files: files}}),
    do:
      for(
        %Source{rel: rel, rendered: %Rendered{} = rendered} <- files,
        into: %{},
        do: {rel, rendered}
      )

  @doc false
  @spec materialized_sources(t()) :: %{optional(String.t()) => String.t()}
  def materialized_sources(%__MODULE__{} = schema),
    do: Map.new(materialized_files(schema), fn {rel, {content, _origin}} -> {rel, content} end)

  @doc """
  Every scanned file as the sandbox gets it, with the source it was generated from: a sited
  file's metamutant, any other file as it is, each beside the source the scan captured. The
  origin is what the run consumed, so it is what a later run's record of the sandbox compares
  against (`Mutare.Sandbox.Mirror.override/0`), never a second read of the project.
  """
  @spec materialized_files(t()) :: %{
          optional(String.t()) => {String.t(), String.t() | :generated}
        }
  def materialized_files(%__MODULE__{snapshot: %Snapshot{files: files}}) do
    Map.new(files, fn
      %Source{rel: rel, source: source, rendered: %Rendered{metamutant: metamutant}} ->
        {rel, {metamutant, source}}

      %Source{rel: rel, source: source} ->
        {rel, {source, source}}
    end)
  end

  # Hand-built schemas remain supported by the sandbox's public API. A scanned
  # schema always takes the snapshot branch, including its zero-site files.
  def materialized_files(%__MODULE__{snapshot: nil, sources: sources, metamutants: metamutants}) do
    sources
    |> Map.new(fn {rel, source} -> {rel, {source, source}} end)
    |> Map.merge(
      Map.new(metamutants, fn {rel, metamutant} ->
        {rel, {metamutant, Map.get(sources, rel, :generated)}}
      end)
    )
  end

  @doc "Total number of mutants in the schema."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{sites: sites}), do: length(sites)

  # --- internals -----------------------------------------------------------

  # === phase 1: count ========================================================

  # Read and count every file's mutants in parallel throwaway workers (`count_one/3`),
  # yielding one `%Source{}` per file in **input order**. As each file's
  # result streams back it fires `:on_scan` with the running mutant tally — so live
  # progress flows *during* the (potentially long) count phase rather than in a burst
  # after it. The heavy short-lived ASTs each `count_string/2` builds die with their
  # worker, off the scan's long-lived heap. A tool bug captured by a worker is re-raised
  # here, faithfully.
  #
  # Each worker is handed only what its file needs: a task copies its element and everything
  # its function captures, so a value captured whole is copied once per file. The selection
  # holds every file selected whole and the options every line `--since` changed, so each
  # worker gets its own file's part of the selection (`Selection.by_file/2`), and the transform
  # options are resolved once, here.
  defp count_files(files, root, context, selection, entry_point) do
    on_scan = Context.hook(context, :on_scan)
    total = length(files)
    rels = Enum.map(files, &relative(&1, root))
    transform_opts = transform_opts(context.options)
    progress = Enum.map(rels, &Mutare.Rerun.for_file(context.progress, &1))

    {outcomes, _progress} =
      [files, rels, Selection.by_file(selection, rels), progress]
      |> Enum.zip()
      |> async_stream(fn {file, rel, file_selection, history} ->
        opts = count_opts(transform_opts, rel, file_selection, history)
        count_one(file, rel, opts)
      end)
      |> Enum.map_reduce({0, 0}, fn result, {done, found} ->
        counted = reraise_if_raised(result)
        done = done + 1
        found = found + mutants_found(counted)

        # Recovery never enters this pass; only the initial scan fires these hooks.
        on_scan.(%{done: done, total: total, found: found})
        {counted, {done, found}}
      end)

    # Every file is counted before any is refused, so one error names them all.
    case Enum.split_with(outcomes, &is_struct(&1, Source)) do
      {counted, []} ->
        counted

      {_counted, unparseable} ->
        raise UnparseableSourceError,
          entry_point: entry_point,
          files: Enum.map(unparseable, fn {:unparseable, rel, error} -> {rel, error} end)
    end
  end

  # Count one file. The parse is a step of its own (`Mutare.Transform.parse/1`), so a source
  # that is not Elixir is told apart from every failure after it: the first is the user's
  # input, reported with the others of its kind (`count_files/5`), and the count takes the
  # parsed tree, so it has no malformed source left to meet. Any exception out of the count
  # therefore means the source parsed and we then failed while analyzing — a bug in this tool
  # (a bad clause, a misbehaving custom mutator), a parser exception a mutator raised over
  # its own text included — so it is captured with its stacktrace and re-raised in the parent
  # (`reraise_if_raised/1`); the mutators run during the count, so a `RaisingMutator`
  # surfaces here, not at render. Reading such failures as bad input is exactly how the two
  # compile-poisoning bugs hid (see NOTES.md); let them crash so they surface.
  defp count_one(file, rel, count_opts) do
    try do
      source = File.read!(file)

      case Mutare.Transform.parse(source) do
        {:ok, parsed} ->
          report = Mutare.Transform.count_report(parsed, count_opts)
          %Source{rel: rel, source: source, report: report}

        {:error, error} ->
          {:unparseable, rel, error}
      end
    rescue
      other ->
        {:raise, other, __STACKTRACE__}
    catch
      kind, reason ->
        {:exit, kind, reason, __STACKTRACE__}
    end
  end

  # Count opts forward the same transform config as a render (`transform_opts/1`) so the
  # two passes count identically; `:start_id`/`:skip_ids` are omitted because the count is
  # independent of both (a skipped id still advances the counter). `selection` is the file's
  # part of the run's (`Mutare.Selection.by_file/2`), `nil` when every mutant there is selected.
  defp count_opts(transform_opts, rel, selection, history) do
    # mutare:ignore[operand_swap] equivalent — disjoint keyword keys read by key, so order is irrelevant
    transform_opts ++ [file: rel, selection: selection, progress: history]
  end

  # The mutant count a file contributes to the running `:on_scan` tally (0 for a file that
  # did not parse), summed per file as `count_files/5` consumes the stream.
  defp mutants_found(%Source{report: %CountReport{mutants: n}}), do: n
  defp mutants_found({:unparseable, _rel, _error}), do: 0

  # === phase 2: render =======================================================

  # Prefix-sum the phase-1 counts into one `%Job{}` per **sited** file, handing each file the
  # globally-unique `:start_id` it would have received under sequential threading (`next_id`
  # starts at 1 and advances by each file's count, in input order). A file with no sites
  # contributes no job (and no ids).
  defp render_jobs(counted, max_mutants) do
    {jobs, _state} =
      Enum.flat_map_reduce(counted, {1, max_mutants}, fn
        %Source{report: %CountReport{mutants: count} = report} = file, {next_id, remaining}
        when count > 0 ->
          {emit_ids, remaining} = select_ids(report.selected_ids, count, next_id, remaining)

          job = %Job{
            rel: file.rel,
            source: file.source,
            start_id: next_id,
            count: count,
            emit_ids: emit_ids
          }

          {[job], {next_id + count, remaining}}

        %Source{}, state ->
          {[], state}
      end)

    jobs
  end

  # Counts reserve the full file range. Selection consumes the cap in exactly the
  # same order as restrict_selection/2, exclude_previous/1 then limit/2.
  # Ignored sites count unless --rerun excludes them. Poisoned sites count because
  # recovery must not replace a selected poisoned site with an unselected one.
  defp select_ids(nil, _count, _start_id, nil), do: {nil, nil}

  defp select_ids(local_ids, count, start_id, remaining) do
    local_ids = local_ids || 1..count//1
    selected = if is_nil(remaining), do: local_ids, else: Enum.take(local_ids, remaining)
    emit_ids = MapSet.new(selected, &(&1 + start_id - 1))
    remaining = if remaining, do: remaining - MapSet.size(emit_ids), else: nil
    {emit_ids, remaining}
  end

  # Emit + render every sited file in parallel throwaway workers (`render_one/3`),
  # returning `%{rel => {Rendered.t(), sites}}`. The ID origin and dispatch variable
  # stay paired with the rendered source. The dominant `Sourceror.to_string` heap dies with each
  # worker. A tool bug captured by a worker is re-raised here.
  #
  # As in `count_files/5`, each worker is handed only what its file needs: the context's options
  # hold every line `--since` changed, so the render options are resolved once, here, and each
  # job is paired with its own dropped regions.
  defp render_files(jobs, %Context{} = context, skip_ids, skip_regions) do
    # Each file's dropped regions, by the interval alone: within a file that is the identity.
    regions_by_file =
      Enum.group_by(skip_regions, fn {file, _range} -> file end, fn {_file, range} -> range end)

    render_opts =
      transform_opts(context.options) ++
        [
          skip_ids: skip_ids,
          render_site_code: not context.defer_site_code,
          summarize_sites: context.summarize_sites,
          # The count pass already ran this source through the same pipeline and printed any
          # advisory warnings (there, so a zero-site file — counted but never rendered — still
          # warns); re-printing them here would double every warning for sited files.
          warnings: false
        ]

    jobs
    |> Enum.map(&{&1, MapSet.new(Map.get(regions_by_file, &1.rel, []))})
    |> async_stream(fn {job, job_regions} -> render_one(job, render_opts, job_regions) end)
    |> Enum.map(&reraise_if_raised/1)
    |> Map.new(fn {rel, output, sites} -> {rel, {output, sites}} end)
  end

  # Render one job's file at its assigned `:start_id`. The file already parsed in phase 1, so any
  # exception here is a tool bug (a bad clause, a Sourceror formatter crash) — captured and
  # re-raised faithfully, never swallowed. `verify_count!/3` guards the load-bearing id
  # invariant: the rendered `next_id - start_id` must equal phase 1's count, or files would
  # silently overlap ids (the two passes are the same deterministic pipeline, so they agree).
  #
  # Each site's diff is rendered eagerly unless the run deferred it (`context.defer_site_code`)
  # — a `mix mutare` run with reporters that only show survivors, which re-derive their code at
  # report time (`Mutare.Runner.Hydrate`). Deferral changes no id/tree/count — only whether each
  # `Mutare.Site` carries rendered code now or `nil`. Independently, the cheap `Macro` live
  # `summary` is built per site when a live reporter will show the in-flight mutant
  # (`context.summarize_sites`, set for animating reporters with deferred code); unlike the diff,
  # the live line can't defer — it shows every mutant as it runs.
  defp render_one(%Job{} = job, render_opts, skip_regions) do
    # mutare:ignore[operand_swap] equivalent — disjoint keyword keys read by key, so order is irrelevant
    opts =
      render_opts ++
        [
          file: job.rel,
          start_id: job.start_id,
          runtime_namespace: job.rel,
          skip_regions: skip_regions,
          emit_ids: job.emit_ids
        ]

    try do
      %{metamutant: meta, sites: sites, next_id: next_id, dispatch_var: var} =
        Mutare.Transform.transform_string_with_sites(job.source, opts)

      verify_count!(job.rel, next_id - job.start_id, job.count)

      output = %Rendered{
        start_id: job.start_id,
        metamutant: meta,
        dispatch_var: var,
        emit_ids: job.emit_ids,
        skip_ids: for(site <- sites, site.poisoned, into: MapSet.new(), do: site.id)
      }

      {job.rel, output, sites}
    rescue
      other -> {:raise, other, __STACKTRACE__}
    catch
      kind, reason -> {:exit, kind, reason, __STACKTRACE__}
    end
  end

  defp verify_count!(_rel, count, count), do: :ok

  defp verify_count!(rel, rendered, counted) do
    raise "Mutare.Schema: mutant-count drift for #{rel} — counted #{counted}, rendered #{rendered}. " <>
            "The two-phase build runs the same analyze→plan→emit pipeline twice (count, then " <>
            "render), so the counts agree only if that pipeline is deterministic for one source — " <>
            "a nondeterministic custom mutator or `Mutare.UseExpansion.expand_use/3` (both run in each " <>
            "pass) is the usual cause. Cross-file id stability depends on the counts matching."
  end

  # `verify_count!/3` for the *slice*: the sites the report will show must be exactly the ids
  # `render_jobs/2` handed the renderer to emit. Both narrow the same `--line`/`--max-mutants`
  # selection, from different material — emission from the count pass's matching local ids and a
  # running cap remainder, the report from `restrict_selection/2` + `limit/2` over the finished sites —
  # and they land on the same slice only because files and ids reach both in one order. No
  # structure enforces that order, so a plausible tidy-up (sorting `:sites`, reordering
  # `assemble/3`, moving a filter) slides the two apart silently, and a reported site whose mutant
  # never reached the metamutant runs the suite unmutated: every one of them scores as a
  # *survivor*. Compare the sets rather than trust the order — NOTES "The reported slice and the
  # emitted slice are checked against each other".
  defp verify_selection!(%__MODULE__{sites: sites} = schema, jobs) do
    reported = MapSet.new(sites, & &1.id)
    selected = Enum.reduce(jobs, MapSet.new(), &MapSet.union(&2, job_ids(&1)))
    unemitted = MapSet.difference(reported, selected)
    unreported = MapSet.difference(selected, reported)

    if MapSet.size(unemitted) == 0 and MapSet.size(unreported) == 0 do
      schema
    else
      raise "Mutare.Schema: selection drift — the reported sites and the emitted mutants " <>
              "disagree. " <>
              unemitted_clause(sites, unemitted) <>
              unreported_clause(unreported) <>
              "`render_jobs/2` picks the ids the metamutant emits and `restrict_selection/2` + " <>
              "`limit/2` pick the sites the report shows; the two derive one slice separately and " <>
              "agree only while sites stay in file/id order. A reported site with no emitted " <>
              "mutant runs the suite unmutated and is scored a survivor."
    end
  end

  # A render job's selected ids: the explicit `emit_ids`, or — for a file no line filter or cap
  # narrowed — its whole reserved range.
  defp job_ids(%Job{emit_ids: nil, start_id: start_id, count: count}),
    do: MapSet.new(start_id..(start_id + count - 1)//1)

  defp job_ids(%Job{emit_ids: emit_ids}), do: emit_ids

  # The two directions read differently, so name each: a reported id nothing emitted is the false
  # survivor; an emitted id nothing reports is a mutant the run compiled but will never test.
  defp unemitted_clause(sites, ids) do
    case MapSet.size(ids) do
      0 ->
        ""

      size ->
        located =
          sites
          |> Enum.filter(&MapSet.member?(ids, &1.id))
          |> Enum.take(3)
          |> Enum.map_join(", ", &"#{&1.id} at #{&1.file}:#{&1.line}")

        "#{size} reported site(s) have no emitted mutant (#{located}). "
    end
  end

  defp unreported_clause(ids) do
    case MapSet.size(ids) do
      0 ->
        ""

      size ->
        listed = ids |> Enum.sort() |> Enum.take(3) |> Enum.join(", ")
        "#{size} emitted id(s) reach no reported site (#{listed}). "
    end
  end

  # === assembly ==============================================================

  # Fold the phase-1 outcomes (in input order) into the schema, slotting each sited file's
  # rendered metamutant + sites + `:start_id` + dispatch variable (from `rendered`), keeping a
  # site-less file as sources-only.
  # Sites accumulate reversed (O(1) prepend per file); `finalize/1` flips them back to order once.
  # We store the rendered metamutant (and the name its generated code reads) but no precomputed
  # manifest — that's read only on a failed compile, so `Mutare.Poison` re-derives it lazily
  # (see `Mutare.Poison.ids/4`).
  defp assemble(counted, rendered, context, selection) do
    # The public maps are compatibility views derived alongside the canonical file
    # records. A sited file must have an output; a missing render is an internal error.
    {files, schema} =
      Enum.map_reduce(counted, %__MODULE__{}, fn
        %Source{rel: rel, source: source, report: %CountReport{mutants: 0}} = file, schema ->
          {%{file | rendered: nil}, %{schema | sources: Map.put(schema.sources, rel, source)}}

        %Source{rel: rel, source: source, report: report} = file, schema ->
          {%Rendered{} = output, sites} = Map.fetch!(rendered, rel)

          # Only here are *all* sites still together with their ignore and
          # recovery decisions. A later selection or stop can hide either.
          inactive =
            if report.progress do
              for site <- sites, site.ignored or site.poisoned, do: Mutare.RuntimeId.local(site)
            else
              []
            end

          file = %{file | rendered: %{output | inactive_ids: inactive}}

          schema = %{
            schema
            | sites: Enum.reverse(sites, schema.sites),
              metamutants: Map.put(schema.metamutants, rel, output.metamutant),
              sources: Map.put(schema.sources, rel, source),
              start_ids: Map.put(schema.start_ids, rel, output.start_id),
              dispatch_vars: Map.put(schema.dispatch_vars, rel, output.dispatch_var)
          }

          {file, schema}
      end)

    %{
      schema
      | snapshot: Snapshot.new(files, context, selection),
        files: Enum.map(files, & &1.rel)
    }
  end

  # === shared worker plumbing ================================================

  # Run `fun` over `enum` in parallel throwaway workers, **ordered** (so callers see input
  # order for id threading, scan progress, and site assembly) and untimed (a big file can
  # take seconds). Returns a **lazy** stream the caller forces — `count_files/5` via
  # `Enum.map_reduce` (so it can fire `:on_scan` per file *as results arrive*, not in one
  # end-of-phase burst), `render_files/4` via `Enum.map`. Each worker classifies its own
  # outcome — a result tuple or a captured `{:raise, error, stacktrace}` — so it never
  # crashes the stream; `reraise_if_raised/1` surfaces a captured tool bug in the parent,
  # with its original type and trace, rather than as an opaque `Task` exit. A worker that
  # *exits* (a `throw`/`exit`, not an exception) re-exits the parent with the same reason,
  # matching `Task.await`'s behaviour.
  defp async_stream(enum, fun) do
    enum
    |> Task.async_stream(fun,
      ordered: true,
      max_concurrency: scan_concurrency(),
      timeout: :infinity
    )
    |> Stream.map(fn
      {:ok, result} -> result
      {:exit, reason} -> exit(reason)
    end)
  end

  defp reraise_if_raised({:raise, error, stacktrace}), do: reraise(error, stacktrace)

  defp reraise_if_raised({:exit, kind, reason, stacktrace}),
    do: :erlang.raise(kind, reason, stacktrace)

  defp reraise_if_raised(result), do: result

  # The scan is CPU-bound (parse + analyze + render), so size both passes to the
  # schedulers — independent of the runner's `:workers`, which bounds the per-mutant
  # `mix test` OS processes (a different resource).
  defp scan_concurrency, do: System.schedulers_online()

  # Forward `:mutators` (when set), `:call_routes`, `:skip_lifting`, and `:extensions` to
  # the transform. A `nil` `:mutators` lets `Mutare.Transform` use its default set (we never hard-code that default
  # here); when set it carries the resolved `Mutare.Mutator.Spec`s — including any
  # `{module, opts}` config (e.g. a mutator's `call_option_keys: false`). `:call_routes` carries the
  # resolved `Mutare.CallRouting.Spec`s (known-macro argument routing; the option groups them per
  # entry, the transform takes them flat), `[]` when none; `:extensions`
  # carries non-mutating modules implementing `Mutare.CallRouting`, `Mutare.UseExpansion`, or both;
  # the transform merges those capabilities with built-ins and enabled mutator capabilities.
  # `:expand_uses` carries the `use`-expansion toggle (default `true`), and `:verify_invariants`
  # the render's self-check (default `false`; see `Mutare.Transform.Invariants`), which therefore
  # also covers every poison rebuild.
  defp transform_opts(%Options{
         mutators: mutators,
         call_routes: macros,
         argument_marks: argument_marks,
         skip_lifting: skip_lifting,
         extensions: extensions,
         expand_uses: expand_uses,
         verify_invariants: verify_invariants
       }) do
    mutator_opts = if mutators == nil, do: [], else: [mutators: mutators]

    # `macro_opts`'s `if false` mutant is equivalent (`[call_routes: []]` behaves as no `:call_routes`), but
    # `if true` is a real kill (macros then never reach the transform) on the same [conditional]
    # family/line — so it is deliberately *not* ignored (a line filter would hide the kill).
    macro_opts = if macros == [], do: [], else: [call_routes: Enum.concat(macros)]
    extension_opts = if extensions == [], do: [], else: [extensions: extensions]

    # mutare:ignore[operand_swap] equivalent — disjoint keyword keys read by key, so order is irrelevant
    mutator_opts ++
      macro_opts ++
      extension_opts ++
      [
        argument_marks: argument_marks,
        skip_lifting: skip_lifting,
        expand_uses: expand_uses,
        verify_invariants: verify_invariants
      ]
  end

  @doc """
  Transform options for re-rendering one file's sites.

  The returned keyword list is `transform_opts/1` plus `:file`, `:start_id`, and
  the file's `:runtime_namespace`.
  `Mutare.Runner.Hydrate` uses it when a scan deferred site-code rendering and a
  report later needs the original/mutated code for one displayed site.

  The `:start_id` must be the schema's recorded `:start_ids` entry for `file` —
  the pre-filter origin of its id range — so the re-rendered sites line up with
  the original scan even when the selection or `:max_mutants` narrowed `:sites`.
  Hydration also passes the file's `:emit_ids` and `:skip_ids` so a capture sees
  exactly the branches it had at compile time.
  """
  @spec render_opts(Options.t(), String.t(), pos_integer()) :: keyword()
  def render_opts(%Options{} = options, file, start_id) do
    transform_opts(options) ++ [file: file, start_id: start_id, runtime_namespace: file]
  end

  defp finalize(%__MODULE__{} = schema), do: %{schema | sites: Enum.reverse(schema.sites)}

  # Record the scan-time directive diagnostics, so the Mix task can warn — and
  # `--strict-ignores` can fail — on a comment that silently did nothing:
  #
  #   * every `# mutare:ignore` directive that suppressed no mutant
  #     (`Mutare.Ignore.ineffective/2` — a typo'd / misplaced / family-less
  #     directive), each with a misplacement hint (`Ignore.misplacement_hint/3`,
  #     or `nil`): the line inside the same multi-line expression that has the
  #     mutants the directive named — the "directive on the pipe's first line" miss;
  #   * every comment claiming the reserved `mutare:` namespace with no recognized
  #     directive (the container's `unknown` — a typo'd or future verb).
  #
  # Run after `finalize/1` (sites in order) but *before* `restrict_lines`/`limit`,
  # so detection sees the full mutation set: a `--line`/`--max-mutants` trim must
  # not make a real directive look ineffective.
  #
  # Pure over the count pass's facts: each file's directive container — its directives,
  # unknown verbs, and the expression end lines the hint is bounded by — was harvested by
  # the worker that parsed the file (`Mutare.Ignore.directives_from_ast/1`), so nothing here
  # touches a source or an AST. A file with nothing to diagnose (the common case) carries an
  # empty container and is skipped outright.
  defp detect_directive_diagnostics(%__MODULE__{sites: sites} = schema, counted) do
    sites_by_file = Enum.group_by(sites, & &1.file)

    diagnostics =
      for %Source{rel: file, report: %CountReport{directives: directives}} <- counted,
          not Ignore.Directives.empty?(directives),
          do: {file, file_diagnostics(directives, Map.get(sites_by_file, file, []))}

    ineffective =
      for {file, {ineffective, _unknown}} <- diagnostics,
          {directive, hint} <- ineffective,
          do: {file, directive, hint}

    unknown =
      for {file, {_ineffective, unknown}} <- diagnostics,
          {line, head} <- unknown,
          do: {file, line, head}

    %{
      schema
      | ineffective_ignores: Enum.sort_by(ineffective, fn {f, d, _h} -> {f, d.line} end),
        unknown_directives: Enum.sort_by(unknown, fn {f, l, _h} -> {f, l} end)
    }
  end

  # One container serves both diagnostics: `{ineffective_with_hints, unknown_verbs}`.
  defp file_diagnostics(%Ignore.Directives{} = directives, sites) do
    occupied = Enum.map(sites, &{&1.line, &1.mutator, &1.variant})

    ineffective =
      directives
      |> Ignore.ineffective(occupied)
      |> Enum.map(&{&1, Ignore.misplacement_hint(directives, &1, occupied)})

    {ineffective, directives.unknown}
  end

  # The configuration mirror of the ineffective-ignore diagnostic: record every configured
  # entry that reached nothing anywhere in the scan, so the Mix task can warn — otherwise a
  # typo'd module or a wrong arity leaves the entry silently inert. Three facilities, one
  # mechanism: a `:skip_lifting` entry that matched no function (`def parse(input, opts \\ [])`
  # is arity 2 — the *written* head, not a caller's); a declarative `call_routes:` entry none of
  # whose keys (`Mutare.CallRouting.Spec.key/1`, wildcards included — a concrete call reaching a
  # wildcard route through the lookup cascade counts as that route's match) a resolved call hit —
  # a name list is one entry, ineffective only when no name in it matched, as a `:*` is; and an
  # `argument_marks:` entry whose `{module, function, arity}` no resolved call carried a mark for.
  # Matches are read off the resolver's stamps (`Mutare.Transform.ConfigMatches`) and unioned from
  # the count pass, which sees every scanned file (a zero-site file included).
  #
  # Only a *full* scan can prove an entry ineffective (`full_scan?/1`): `--since` and a `--line`
  # run without `--only` narrow the file set, so absence there proves nothing and the
  # diagnostic is suppressed. A
  # poison rebuild re-records the same (deterministic) result; the Mix task warns once, after the
  # initial build.
  defp detect_ineffective_config(schema, counted, %Options{} = options) do
    if full_scan?(options) do
      matched = union_matches(counted)

      %{
        schema
        | ineffective_skip_lifting:
            options.skip_lifting
            |> MapSet.difference(matched.skip_lifting)
            |> Enum.sort_by(&Lifting.format_entry/1),
          ineffective_call_routes:
            Enum.reject(options.call_routes, fn specs ->
              Enum.any?(specs, &MapSet.member?(matched.routes, Mutare.CallRouting.Spec.key(&1)))
            end),
          ineffective_argument_marks:
            Enum.reject(options.argument_marks, fn {module, fun, arity, _positions, _label} ->
              MapSet.member?(
                matched.marks,
                {Mutare.Transform.Aliases.from_module(module), fun, arity}
              )
            end)
      }
    else
      schema
    end
  end

  # Whether the scan covered the whole configured file set, so an entry absent from every
  # file's matches is provably ineffective: the selection is the configured one, not one
  # `--only`/`--line` put in its place; no `--since` line filter applies; and `:paths` selects
  # something (`lines:` alone only adds the files it names).
  defp full_scan?(%Options{
         selection_from_flags: from_flags,
         within_lines: within_lines,
         paths: paths
       }),
       do: not from_flags and is_nil(within_lines) and paths != []

  # The configured entries reached anywhere in the scan: every parsed file's matches, unioned.
  defp union_matches(counted) do
    Enum.reduce(counted, %ConfigMatches{}, fn %Source{report: %CountReport{matches: matches}},
                                              acc ->
      ConfigMatches.union(acc, matches)
    end)
  end

  # The module-level `use`s the scan couldn't expand in-process, across every counted file —
  # read by the count pass off the tree it annotated (`Mutare.Transform.Uses.degraded_uses/1`),
  # each stamped with its file here. `mix mutare --check` prints them; a normal run carries
  # the (normally empty) list for the cost of one prewalk per file. Empty under
  # `expand_uses: false`: nothing was expanded, so nothing degraded.
  defp record_degraded_uses(%__MODULE__{} = schema, counted) do
    degraded =
      for %Source{rel: rel, report: %CountReport{degraded_uses: uses}} <- counted,
          entry <- uses,
          do: Map.put(entry, :file, rel)

    %{schema | degraded_uses: degraded}
  end

  # The whole-module routes that reached no bare call because their module could not be loaded:
  # per module, the files where the count pass noted an unresolved bare call under a whole
  # import of it (`Mutare.Transform.ConfigMatches`, `unreadable_imports`). What was observed
  # holds for the files scanned, so a narrowed scan reports it too. When to say it is
  # `Mutare.CLI.Diagnostics`'s.
  defp record_unreadable_route_imports(%__MODULE__{} = schema, counted) do
    unreadable =
      for %Source{rel: rel, report: %CountReport{matches: matches}} <- counted,
          module_key <- matches.unreadable_imports,
          reduce: %{} do
        acc -> Map.update(acc, module_key, [rel], &[rel | &1])
      end

    %{
      schema
      | unreadable_route_imports:
          unreadable
          |> Enum.map(fn {module_key, files} -> {module_key, Enum.sort(files)} end)
          |> Enum.sort()
    }
  end

  # Cap the schema to at most `max` mutants (`--max-mutants`), keeping the first
  # `max` sites in source order. `nil` means no cap. Applied after `finalize/1`
  # (so the sites are already in order) and inside every `from_files/4` (so a
  # poison rebuild stays capped). render_jobs/2 applies this same selection to
  # emission; the full site list survives until here for directive diagnostics.
  defp limit(%__MODULE__{} = schema, nil), do: schema

  # mutare:ignore[relational, conditional, logical] equivalent — Options validates :max_mutants as a positive integer or nil, so this defensive guard (limit/2 is private) never sees the values that would distinguish these
  defp limit(%__MODULE__{sites: sites} = schema, max) when is_integer(max) and max > 0,
    do: %{schema | sites: Enum.take(sites, max)}

  # Keep only the sites the run's `Mutare.Selection` selects: those in a file selected whole, or
  # on a named `file:line` or `file:line:column`, and on a `--since` line when that filter is set.
  # Applied here — inside *every* render of a snapshot — so a poison rebuild reapplies it,
  # exactly like `limit/2` (`--max-mutants`). The count pass records matching local ids through
  # the same `Selection.selects?/4`, so emission applies the same selection before rendering. A
  # site's line and column are its recorded original location (as the report prints it), so a
  # location copied from a survivor header matches.
  defp restrict_selection(%__MODULE__{sites: sites} = schema, %Selection{} = selection),
    do: %{
      schema
      | sites: Enum.filter(sites, &Selection.selects?(selection, &1.file, &1.line, &1.column))
    }

  # Keep the same slice through recovery. Count facts use local ids, so a
  # change to the preceding file's count cannot move the omission.
  defp exclude_previous(%__MODULE__{snapshot: %{files: files}, sites: sites} = schema) do
    excluded =
      for %Source{rel: file, report: %{progress: %{omitted: ids}}} <- files,
          MapSet.size(ids) > 0,
          into: %{},
          do: {file, ids}

    if map_size(excluded) == 0 do
      schema
    else
      %{
        schema
        | sites:
            Enum.reject(sites, fn site ->
              ids = excluded[site.file]
              ids && MapSet.member?(ids, Mutare.RuntimeId.local(site))
            end)
      }
    end
  end

  # The root-relative paths each `:exclude` glob matches.
  defp excluded_paths(root, exclude) do
    Enum.flat_map(exclude, fn pattern ->
      case Glob.literal_with_backslash(pattern) do
        nil -> glob(root, [pattern])
        path -> [path]
      end
    end)
  end

  # The root-relative files the `:paths` entries select that no `:exclude` glob drops.
  defp discover(root, paths, excluded) do
    paths
    |> Enum.flat_map(&expand(root, &1))
    |> Enum.uniq()
    |> Enum.reject(&excluded?(&1, excluded))
  end

  # An `:exclude` glob drops each file it matches and everything under each directory it
  # matches, so `lib/legacy` excludes what `--only lib/legacy` would include.
  defp excluded?(file, excluded),
    do: Enum.any?(excluded, &(&1 == "." or file == &1 or String.starts_with?(file, &1 <> "/")))

  # A `:paths` entry (`--only`) is either a directory to scan recursively for
  # `.ex` sources or a single `.ex` file (a glob in either position is honoured
  # by `Path.wildcard`). The check is purely on the `.ex` extension, so it is
  # additive: a directory entry globs `**/*.ex` exactly as before, while a `.ex`
  # entry — which previously expanded to `<file>/**/*.ex` and matched nothing —
  # is now taken verbatim. A non-existent entry yields nothing either way.
  defp expand(root, path) do
    if Path.extname(path) == ".ex" do
      glob(root, [path])
    else
      glob(root, [path, "**", "*.ex"])
    end
  end

  # The root is a directory, not a pattern: a checkout at `~/src/app[old]` must not read as a
  # character class, and no escape spells every directory name (`:filelib` decodes an escaped
  # backslash wrongly). So only the user's pattern is globbed, relative to the root as its
  # literal base directory, and the matches come back root-relative (`.`-free, as a site spells
  # its file). `Path.wildcard/1` takes no base directory, so this calls `:filelib.wildcard/3`
  # with the same file module it uses (`Glob`, hiding dot entries from wildcard matches). A
  # pattern joins onto `.` as `Path.join/2` joined it onto the root, so an empty pattern names
  # the root.
  defp glob(root, pattern) do
    ["." | pattern]
    |> Path.join()
    |> String.to_charlist()
    |> :filelib.wildcard(String.to_charlist(root), Glob)
    |> Enum.map(&List.to_string/1)
  end

  # Paths are compared as spelled, but a case-insensitive filesystem (macOS's and Windows'
  # default) opens a file under any letter case, and a hard link under another name: a named
  # line's file spelled `LIB/a.ex` beside a discovered `lib/a.ex` would be scanned twice, and
  # the sandbox would write one metamutant over the other, leaving the first one's mutants to
  # run unmutated and survive. Only a named file the user spelled, beyond the files selected
  # whole, is checked: with none, nothing is stat'ed, and two discovered names for one file
  # (a hard link under `lib`) are left as they were before `:lines` could add files. `lstat`,
  # since the sandbox writes a real file over a symlink at its own path, so a symlinked source
  # is a file of its own. Where `stat` reports no inode (Windows reports 0 for every file),
  # nothing is compared.
  defp refuse_aliases!(root, whole, named) do
    whole_set = MapSet.new(whole)
    added = named |> Enum.reject(&MapSet.member?(whole_set, &1)) |> MapSet.new()

    if MapSet.size(added) > 0 do
      (whole ++ Enum.to_list(added))
      |> Enum.group_by(&identity(Path.join(root, &1)), & &1)
      |> Enum.each(fn {identity, files} ->
        if identity != nil and length(files) > 1 and Enum.any?(files, &(&1 in added)),
          do: raise(AliasedPathError, files: Enum.sort(files))
      end)
    end
  end

  defp identity(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{inode: inode, major_device: major, minor_device: minor}} when inode != 0 ->
        {major, minor, inode}

      _ ->
        nil
    end
  end

  defp relative(file, root) do
    file |> Path.relative_to(root) |> to_string()
  end
end
