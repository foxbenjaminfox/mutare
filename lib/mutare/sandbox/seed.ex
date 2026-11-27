defmodule Mutare.Sandbox.Seed do
  @moduledoc false
  # Seed a freshly-materialised sandbox's `_build` with already-compiled artifacts from the
  # original project, so the one `mix compile` rebuilds the minimum. Two independent seeds,
  # both best-effort and fail-safe (they can only ever fall back to a cold compile):
  #
  #   * `dep_build/3` — the dependencies' beams (`@excluded` keeps `_build` out of the copy,
  #     so without this every test-env dep recompiles cold each run).
  #   * `app_build/6` — the *mutated app's own* beams, so a narrow run (`--line`/`--since`/
  #     `--only`, a `paths:` narrowing, or a sparse-site full run) recompiles only the
  #     metamutant file(s), not the whole app. In an umbrella it decides per app, so one
  #     app's partial miss cold-compiles only that app, not its cleanly-seeded siblings.
  #
  # Extracted from `Mutare.Sandbox`; called from its `prepare/4` after materialisation.

  require Logger

  alias Mutare.{Options, Project, Schema}
  alias Mutare.Sandbox.{CompilerOptions, Mirror}
  alias Mutare.Sandbox.Command.Invocation

  # Where the sandbox records, per dependency, the `mix.lock` entry its build answers to —
  # written in `mix.lock`'s own format and read back by the same reader. It lives in
  # `_build/<env>` so it travels with the builds it describes: a CI cache of the sandbox's
  # `_build` (the cache pattern the `mix mutare` docs give) carries it along.
  @lock_record ".mutare_mix.lock"

  # Seed the sandbox's `_build` with the dependencies' already-compiled artifacts
  # from the original project, so the one `mix compile` doesn't rebuild every
  # dependency from scratch.
  #
  # `@excluded` (in `Mutare.Sandbox`) keeps `_build` out of the copy, so a fresh sandbox
  # would otherwise recompile *all* test-env deps cold on every run — pure waste, since
  # their sources are copied byte-for-byte from a project the user already compiled (same
  # `mix.lock`). On a dependency-heavy app that cold rebuild dominates the whole
  # "compile once" step (often seconds to minutes). We copy each dep's build dir
  # (`ebin` + its `.mix` manifest), which is all mix needs to treat it as built: mix
  # judges a built fetchable dep by the manifests in its `.mix` dir, never by its
  # sources' mtimes, so the copy's bumped mtimes don't provoke a rebuild (verified).
  #
  # Scoped deliberately to *dependencies*, never the mutated app(s): we copy only
  # the dirs named in the original's `deps/`, so we never seed an app's own beam.
  # An original app beam seeded over the metamutant could silently win and make
  # mutation testing a no-op (the hazard `keep_sandbox` guards), whereas leaving the
  # app dir absent forces mix to compile the freshly-written metamutant — what we
  # want.
  #
  # A dep already built in the sandbox (a kept sandbox's preserved `_build`) is not
  # copied over: `kept?` says the sandbox is kept, and then `relock/2` first drops each
  # such build `mix.lock` has moved (NOTES "A kept sandbox must do what `deps.get`
  # did"). A dep with no compiled artifacts (`only: :dev`, or an original that was never
  # compiled in the test env) is simply absent — falling back to a cold compile, never
  # an error.
  @spec dep_build(Path.t(), Path.t(), boolean()) :: :ok
  def dep_build(root, sandbox, kept?) do
    deps_lib = Path.join([root, "_build", Invocation.mix_env(), "lib"])
    sandbox_lib = Path.join([sandbox, "_build", Invocation.mix_env(), "lib"])
    dep_names = dep_names(root)

    if kept?, do: relock(sandbox, dep_names)

    for dep <- dep_names,
        src = Path.join(deps_lib, dep),
        File.dir?(src),
        dst = Path.join(sandbox_lib, dep),
        not File.exists?(dst) do
      File.mkdir_p!(Path.dirname(dst))
      File.cp_r!(src, dst)
    end

    :ok
  end

  # Record that every dependency build in `sandbox` answers to the sandbox's `mix.lock`.
  # Called once a kept sandbox's `mix compile` has succeeded: Mix checked each dep's
  # sources against that lock and rebuilt every build `deps.get` had marked stale, so
  # whatever `dep_build/3` copied in is now vouched for too.
  @spec record_lock(Path.t()) :: :ok
  def record_lock(sandbox), do: write_record(sandbox, sandbox_lock(sandbox))

  # Before Elixir 1.20, Mix's only sign that a built fetchable dep is stale is a missing
  # `_build/<env>/lib/<dep>/.mix/compile.elixir_scm` (`compile.fetch` before 1.19), and
  # `deps.get` creates that sign by deleting the file — in the original project's
  # `_build`, which is the only one it knows. A kept sandbox's build keeps it, so Mix
  # would trust the old `.app` and beams against the new sources: a hard `does not match
  # the requirement` when the version requirement moved too, a silently stale dependency
  # when it did not. So drop the sandbox's build of every dep whose lock entry differs
  # from the one recorded for its build; `dep_build/3` then reseeds it from the original
  # (whose own build `deps.get` has already invalidated if it is behind) or Mix compiles
  # it cold. From 1.20 Mix stores each build's lock entry and rebuilds on a mismatch
  # itself, which makes this redundant there (NOTES "A kept sandbox must do what
  # `deps.get` did").
  #
  # Then record the entries whose builds are still present: each was recorded for its
  # build, and the lock still says the same. Everything else was dropped or never built
  # here, and a build `dep_build/3` copies in for it answers to whatever lock the original
  # was last compiled under — not the current one if the user has not run `deps.get`
  # since `mix.lock` changed. Only a compile Mix accepts under the current lock vouches
  # for such a build (`record_lock/1`).
  defp relock(sandbox, dep_names) do
    # The mirror preserves `_build` untouched. Replace any linked build parent before
    # reading the record or deleting caches; guarding only the record write is too late.
    Mirror.ensure_directory!(sandbox, Path.join(["_build", Invocation.mix_env(), "lib"]))
    sandbox_lib = Path.join([sandbox, "_build", Invocation.mix_env(), "lib"])
    recorded = read_record(sandbox)
    lock = sandbox_lock(sandbox)

    drop_relocked_deps(sandbox_lib, recorded, lock, dep_names)
    write_record(sandbox, kept_entries(sandbox_lib, recorded, lock))
  end

  # A dep with no recorded entry has no build anything vouches for, so a lock entry for it
  # always differs. A dep that is in neither (a path dep) is kept: Mix recompiles path
  # deps on its own. No record at all (a first kept run, or a sandbox kept from before
  # the record existed) or a lock Mutare cannot read drops every dep build present. Mix
  # keys the lock by dep name and builds a dep under `_build/<env>/lib/<name>` (whatever
  # its `app:` option says), so a lock key names its build dir; the lock is read at the
  # root of the project's mirror, the layout `dep_names/1` assumes.
  defp drop_relocked_deps(sandbox_lib, {:ok, recorded}, {:ok, lock}, _dep_names) do
    for name <- Enum.uniq(Map.keys(recorded) ++ Map.keys(lock)),
        Map.get(recorded, name) != Map.get(lock, name),
        do: File.rm_rf!(Path.join(sandbox_lib, name))
  end

  defp drop_relocked_deps(sandbox_lib, recorded, lock, dep_names) do
    known = fn
      {:ok, entries} -> Map.keys(entries)
      :error -> []
    end

    for name <- Enum.uniq(known.(recorded) ++ known.(lock) ++ dep_names),
        do: File.rm_rf!(Path.join(sandbox_lib, name))
  end

  # The lock entries whose sandbox builds `drop_relocked_deps/4` left in place.
  defp kept_entries(sandbox_lib, {:ok, recorded}, {:ok, lock}) do
    {:ok,
     Map.filter(lock, fn {name, entry} ->
       Map.get(recorded, name) == entry and File.dir?(Path.join(sandbox_lib, name))
     end)}
  end

  defp kept_entries(_sandbox_lib, :error, {:ok, _lock}), do: {:ok, %{}}
  defp kept_entries(_sandbox_lib, _recorded, :error), do: :error

  defp record_rel, do: Path.join(["_build", Invocation.mix_env(), @lock_record])

  # The record is Mutare's own, in a kept sandbox: read only as a regular file there.
  defp read_record(sandbox) do
    case Mirror.read_contained(sandbox, record_rel()) do
      {:ok, contents} -> parse_lock(contents, Path.join(sandbox, record_rel()))
      :error -> :error
    end
  end

  # The `mix.lock` the sandbox's Mix reads — the original's, mirrored — as a map from dep
  # name to entry. A project with no lock has no locked deps; a lock Mutare cannot read is
  # `:error` (unknown), and the sandbox's own `mix deps` check reports it.
  defp sandbox_lock(sandbox) do
    path = Path.join(sandbox, "mix.lock")

    if File.exists?(path), do: read_lock(path), else: {:ok, %{}}
  end

  # The lock file is an Elixir map literal; Mix reads it the same way. The record is
  # parsed with it too.
  defp read_lock(path) do
    case File.read(path) do
      {:ok, contents} -> parse_lock(contents, path)
      {:error, _reason} -> :error
    end
  end

  defp parse_lock(contents, path) do
    with {:ok, quoted} <- Code.string_to_quoted(contents, file: path, emit_warnings: false),
         {%{} = lock, _binding} <- Code.eval_quoted(quoted) do
      {:ok, Map.new(lock, fn {name, entry} -> {to_string(name), entry} end)}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # Unknown leaves no record, so the next run drops again rather than trusting builds it
  # cannot vouch for.
  defp write_record(sandbox, {:ok, entries}) do
    Mirror.put_file_if_changed(
      sandbox,
      record_rel(),
      inspect(entries, limit: :infinity, printable_limit: :infinity)
    )
  end

  defp write_record(sandbox, :error) do
    Mirror.ensure_directory!(sandbox, Path.join("_build", Invocation.mix_env()))
    File.rm_rf!(Path.join(sandbox, record_rel()))
    :ok
  end

  # Dependency names — the entries under the project's `deps/`, each a dep whose
  # compiled output lives at `_build/<env>/lib/<name>`. Umbrella in-project apps
  # live under `apps/`, never `deps/`, so this can never name a mutated app. A
  # dependency-free project (no `deps/`) yields none.
  defp dep_names(root) do
    case File.ls(Path.join(root, "deps")) do
      {:ok, entries} -> entries
      {:error, _} -> []
    end
  end

  # The largest fraction of the app's modules we'll recompile and still bother seeding.
  # Above it (nearly the whole app is being mutated) the reuse shrinks to ~nothing while the
  # O(N) copy still runs, so we fall back to a plain cold compile.
  #
  # Set from measurement (NOTES "Tuning the app-build-seed fraction gate"): the seed's
  # overhead — copying `_build/<env>/lib/<app>` plus the `:beam_lib` scan of every beam — is
  # ~0.1 ms/beam (≈15-20 ms total on 120-200-module apps, scale-invariant per beam), which is
  # negligible against the ~8-11 ms *wall* it costs to cold-compile each reused original. The
  # crossover where overhead outweighs the saving is ~0.98; seeding is a clear win for narrow
  # runs and at worst a ~15-20 ms wash near f=1. 0.9 keeps essentially all the benefit
  # (including typical *full* runs, which sit at f≈0.85-0.95 because siteless files exist)
  # while leaving margin for a very large app, where the copy overhead grows toward ~1 s.
  @seed_app_build_max_fraction 0.9

  # Seed the sandbox's `_build` with the *mutated app's own* already-compiled beams,
  # so a run that rewrites only a few files (`--line`/`--since`/`--only`, a `paths:`
  # narrowing, or a full run with sparse sites) recompiles just the metamutant file(s) —
  # not the whole application.
  #
  # `dep_build/3` deliberately never seeds the app, because mix decides app-source
  # staleness from its compile manifest, which **embeds the absolute project path**:
  # transplanted to the sandbox (a different dir) the recorded paths don't match, so
  # mix treats every source as new and recompiles the lot. (Deps escape this: mix gates
  # a built dep as a *unit* on the lock, never re-running its per-source compile.) The
  # bigger hazard is the opposite one — seed an app's *original* beam and it can silently
  # win over the freshly-written metamutant, making mutation testing a no-op.
  #
  # We get both right:
  #
  #   * **Relocate the manifest** (`relocate_manifests/3`): rewrite the recorded project
  #     path to the sandbox path so mix accepts the seeded beams as the sandbox's own and
  #     reuses the unchanged files. The rewrite walks the decoded term replacing path
  #     binaries, without depending on mix's private manifest layout. Separately, and *only*
  #     for an app whose `mix.exs` the sandbox actually wrapped (`wrapped_apps/2`),
  #     `CompilerOptions.seed_manifest/1` aligns the inference cache entry with that wrapper;
  #     unknown layouts may cold-compile.
  #   * **Delete the metamutant's beam** (`delete_metamutant_beams/2`): a *structural*
  #     guard against the no-op — a module with no beam *must* be recompiled, from the only
  #     source available (the metamutant), regardless of any mtime/checksum heuristic.
  #     Relocating the manifest restamps it to "now", so by mtime alone mix would consider
  #     the metamutant fresh and serve the stale beam (verified); the deletion is what
  #     forces the recompile.
  #
  # Fail-safe **per app**: an app's seed is kept only if every metamutant *attributed to
  # it* (by source-file location) was positively found and deleted (`MapSet.subset?`); on
  # any shortfall — a beam whose recorded source we couldn't match, or any error at all —
  # only that app's seed is torn back down (`teardown_one/1`), and it alone cold-compiles.
  # Its cleanly-seeded siblings keep their incremental build (in an umbrella, one app's
  # miss no longer sinks the whole umbrella). Deletion still scans the **global** metamutant
  # set in every app, so no stale metamutant beam can survive a kept app even if attribution
  # were wrong — attribution only ever governs keep-vs-teardown, never which beams are
  # deleted. So a bug here can lose one app's speed-up, never produce a wrong result.
  #
  # `--no-seed-app-build` opts out wholesale (force a cold compile — a debugging escape
  # hatch for the no-op surface, or a paranoid CI).
  #
  # Returns a `t:summary/0` describing what it did, which `Mutare.Sandbox.prepare/4` hands
  # back and `Mutare.Runner.Compile` relays on the `:on_phase` hook, so `--verbose` can
  # surface both the speed-up and an otherwise-silent fallback. `project` (a `Mutare.Project` or `nil` for a single-app run) attributes each
  # metamutant to its owning app.
  @typedoc """
  App-build seeding results for `--verbose` output:

    * `:seeded` — every seedable app was seeded; `reused`/`recompiled` are the summed kept vs
      deleted (→ recompiling) beam counts.
    * `:partial` — some apps seeded, `fell_back` others cold-compiled (an umbrella per-app
      miss). `reused`/`recompiled` cover the apps that were kept.
    * `:fallback` — every app containing a metamutant was torn back down to a cold compile
      (a metamutant beam couldn't be matched, or the seed raised). The otherwise-*silent*
      case worth surfacing; the sole outcome for a single-app miss.
    * `:skipped` — never attempted: opted out, nothing built to reuse, or too much of the
      app mutated to be worth it. The expected default for a broad run.
  """
  @type summary ::
          %{outcome: :seeded, reused: non_neg_integer(), recompiled: non_neg_integer()}
          | %{
              outcome: :partial,
              reused: non_neg_integer(),
              recompiled: non_neg_integer(),
              fell_back: pos_integer()
            }
          | %{outcome: :fallback, reason: String.t()}
          | %{outcome: :skipped}

  @spec app_build(
          Path.t(),
          Path.t(),
          Schema.t(),
          Options.t(),
          Project.t() | nil,
          MapSet.t(String.t())
        ) :: summary()
  def app_build(_root, _sandbox, _schema, %Options{seed_app_build: false}, _project, _wrapped),
    do: %{outcome: :skipped}

  # Gated on the actual *outcome* (`worth_seeding?/2`), not on which flag scoped the run:
  # Changed `metamutants` reflect every narrowing, so the gate can't miss one (a `--only`
  # / `paths:` narrowing has no `:only_*` field to check). Idempotent like the dep seed
  # (only fills an app the sandbox lacks), so a `keep_sandbox` re-run's preserved `_build`
  # is untouched and only the first run seeds.
  def app_build(
        root,
        sandbox,
        %Schema{metamutants: metamutants, sources: sources} = schema,
        %Options{},
        project,
        wrapped
      ) do
    # Selection/recovery can leave entries byte-identical to their originals.
    # They need neither forced recompilation nor a completeness check. If the
    # original is unknown, retain the conservative beam-deletion requirement.
    metamutants = Map.reject(metamutants, fn {rel, source} -> sources[rel] == source end)
    # A zero-site or statically unselected file is also overwritten from the snapshot.
    # If the checkout changed since capture, its current beam cannot stand in for those
    # older bytes. Treat that file like a metamutant for the seed's deletion proof.
    metamutants = Map.merge(changed_since_capture(schema, root), metamutants)
    mix_env = Invocation.mix_env()
    src_lib = Path.join([root, "_build", mix_env, "lib"])
    dst_lib = Path.join([sandbox, "_build", mix_env, "lib"])

    to_seed =
      for app <- app_names(root, src_lib),
          src = Path.join(src_lib, app),
          File.dir?(src),
          dst = Path.join(dst_lib, app),
          not File.exists?(dst),
          do: {app, src, dst}

    # `total` (the app's compiled-beam count) drives the worth-it gate; the reused count the
    # `--verbose` summary reports is summed per kept app. Compute `total` once, here.
    total = total_beams(to_seed)

    if worth_seeding?(map_size(metamutants), total) do
      expanded_root = Path.expand(root)
      expanded_sandbox = Path.expand(sandbox)
      meta_sources = MapSet.new(Map.keys(metamutants), &Path.join(expanded_root, &1))

      # Attribute each metamutant to its owning app so a partial miss tears down only that
      # app. `nil` ⇒ an unattributable shape (below); skip seeding rather than risk a no-op
      # we can't reason about.
      case expected_by_app(metamutants, expanded_root, project, to_seed) do
        nil ->
          %{outcome: :skipped}

        expected ->
          wrapped_apps = wrapped_apps(project, to_seed, wrapped)

          to_seed
          |> Enum.map(fn {app, src, dst} ->
            expected_app = Map.get(expected, app, MapSet.new())

            seed_one(src, dst, expected_app, meta_sources, expanded_root, expanded_sandbox,
              realign_inference?: app in wrapped_apps
            )
          end)
          |> aggregate()
      end
    else
      %{outcome: :skipped}
    end
  end

  defp changed_since_capture(%Schema{snapshot: nil}, _root), do: %{}

  defp changed_since_capture(%Schema{} = schema, root) do
    for {rel, file} <- Schema.source_records(schema),
        File.read(Path.join(root, rel)) != {:ok, file.source},
        into: %{},
        do: {rel, file.source}
  end

  # Seed one app: copy its build in, delete every metamutant beam (matched against the
  # **global** `meta_sources`, so no stale metamutant beam can survive a kept app), relocate
  # its manifest, then keep it only if every metamutant *attributed to this app*
  # (`expected_app`) was positively deleted. On any shortfall — an unmatched beam, or an
  # exception — tear this app's seed back down (`teardown_one/1`) and report a `:fallback`,
  # so it alone cold-compiles. Returns a per-app `{:seeded, reused, recompiled}` (reused =
  # beams kept in this app, recompiled = beams deleted) or `{:fallback, reason}`.
  defp seed_one(src, dst, expected_app, meta_sources, expanded_root, expanded_sandbox, opts) do
    File.mkdir_p!(Path.dirname(dst))
    File.cp_r!(src, dst)
    {deleted, recompiled} = delete_metamutant_beams(dst, meta_sources)
    relocate_manifests(dst, expanded_root, expanded_sandbox, opts[:realign_inference?])

    if MapSet.subset?(expected_app, deleted) do
      reused = length(Path.wildcard(Path.join([dst, "ebin", "*.beam"])))
      {:seeded, reused, recompiled}
    else
      teardown_one(dst)
      {:fallback, "a metamutant beam's recorded source could not be matched"}
    end
  rescue
    e ->
      teardown_one(dst)
      {:fallback, "the seed raised: " <> Exception.message(e)}
  catch
    kind, reason ->
      teardown_one(dst)
      {:fallback, "the seed aborted (#{kind} #{inspect(reason)})"}
  end

  # Fold the per-app results into one summary for the `--verbose` line: all-seeded (sum the
  # reused/recompiled counts), a mix (`:partial` — the per-app win: some kept while others
  # cold-compile), all-fallback (`:fallback`, one reason), or nothing at all (`:skipped`).
  defp aggregate(results) do
    seeded = for {:seeded, reused, recompiled} <- results, do: {reused, recompiled}
    reasons = for {:fallback, reason} <- results, do: reason
    reused = seeded |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    recompiled = seeded |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    cond do
      seeded != [] and reasons != [] ->
        Logger.debug(
          "Mutare: app-build seed kept #{length(seeded)} app(s); " <>
            "#{length(reasons)} fell back to a cold compile"
        )

        %{outcome: :partial, reused: reused, recompiled: recompiled, fell_back: length(reasons)}

      reasons != [] ->
        fallback(hd(reasons))

      seeded != [] ->
        %{outcome: :seeded, reused: reused, recompiled: recompiled}

      true ->
        %{outcome: :skipped}
    end
  end

  # Map each metamutant to the OTP-app name (its `_build/<env>/lib/<app>` dir) that owns its
  # source, so `seed_one` can check per-app completeness. Umbrella: attribute by the
  # `Mutare.Project` app whose `dir` is a path-prefix of the source (longest wins); a
  # metamutant under no app dir (pathological) collapses the whole map to `nil` so the caller
  # skips rather than risk an unreasoned no-op. Single app (or no/plain project): the lone
  # seedable app owns every metamutant. `nil` for any other shape (no umbrella project yet
  # more than one seedable app) — again, skip.
  defp expected_by_app(
         metamutants,
         expanded_root,
         %Project{umbrella?: true, apps: apps},
         _to_seed
       ) do
    dirs =
      apps
      |> Enum.map(fn %{app: app, dir: dir} -> {dir, to_string(app)} end)
      |> Enum.sort_by(fn {dir, _app} -> -byte_size(dir) end)

    Enum.reduce_while(metamutants, %{}, fn {rel, _source}, acc ->
      case Enum.find(dirs, fn {dir, _app} -> under?(rel, dir) end) do
        {_dir, app} -> {:cont, add_source(acc, app, Path.join(expanded_root, rel))}
        nil -> {:halt, nil}
      end
    end)
  end

  defp expected_by_app(metamutants, expanded_root, _project, [{app, _src, _dst}]) do
    %{app => MapSet.new(metamutants, fn {rel, _source} -> Path.join(expanded_root, rel) end)}
  end

  defp expected_by_app(_metamutants, _expanded_root, _project, _to_seed), do: nil

  defp under?(rel, dir), do: rel == dir or String.starts_with?(rel, dir <> "/")

  defp add_source(acc, app, source),
    do: Map.update(acc, app, MapSet.new([source]), &MapSet.put(&1, source))

  # Log the abandoned-seed cause (opt-in debug) and return the summary, so `--verbose` can
  # surface the otherwise-silent fall back to a cold compile. The tear-down itself already
  # happened per app in `seed_one/6`.
  defp fallback(reason) do
    Logger.debug("Mutare: app-build seed fell back to a cold compile — " <> reason)
    %{outcome: :fallback, reason: reason}
  end

  # Worth seeding when the changed metamutant files are a small enough fraction of the app's
  # compiled modules (`total`) — i.e. we'd reuse far more than we recompile. Gating on the
  # file count (not a flag) means `--line`/`--since`/`--only`/a `paths:` narrowing, and a
  # sparse-site full run, are all handled uniformly, with no scoping mechanism to forget.
  # `total` of 0 (nothing seedable — a fresh checkout, or an app never compiled) declines.
  # A count of 0 does *not*: no sandbox source differs from the target, so every seeded beam
  # stays valid and the compile does nothing — the best case for seeding, not a reason to skip.
  defp worth_seeding?(_meta_count, 0), do: false
  defp worth_seeding?(meta_count, total), do: meta_count <= total * @seed_app_build_max_fraction

  # The app's compiled-beam count across every seedable app dir — beam *names* are listed
  # (a cheap directory read, not a `:beam_lib` parse), so the check stays cheap even on a
  # large app. Drives the worth-it gate and the reused-beam count `--verbose` reports.
  defp total_beams(to_seed) do
    to_seed
    |> Enum.map(fn {_app, src, _dst} ->
      length(Path.wildcard(Path.join([src, "ebin", "*.beam"])))
    end)
    |> Enum.sum()
  end

  # The mutated app(s): every entry under the original's compiled `_build/<env>/lib`
  # that is *not* a dependency. Works for a single app and an umbrella alike (both put
  # in-project apps here; deps are listed under `deps/`). Absent build (never compiled)
  # yields none, so we simply skip the seed.
  defp app_names(root, src_lib) do
    case File.ls(src_lib) do
      {:ok, entries} -> entries -- dep_names(root)
      {:error, _} -> []
    end
  end

  # Delete every beam in `app_build`'s ebin whose recorded source is a metamutant file,
  # returning `{sources_set, beam_count}` — the set of sources whose beam we deleted (for the
  # subset? completeness gate) and how many beams that was (for the `--verbose` recompiled
  # count; one source can yield several beams via nested modules / `defimpl`s). The source is
  # read from the beam's `compile_info` chunk via `:beam_lib` (a public, stable Erlang API),
  # so the match is on what mix actually compiled — not a guess from module names that nested
  # modules, `defimpl`s, or dynamic names could make incomplete.
  defp delete_metamutant_beams(app_build, meta_sources) do
    deleted =
      for beam <- Path.wildcard(Path.join([app_build, "ebin", "*.beam"])),
          source = beam_source(beam),
          source != nil and MapSet.member?(meta_sources, source) do
        File.rm!(beam)
        source
      end

    {MapSet.new(deleted), length(deleted)}
  end

  defp beam_source(beam) do
    case :beam_lib.chunks(to_charlist(beam), [:compile_info]) do
      {:ok, {_module, [compile_info: info]}} ->
        case Keyword.get(info, :source) do
          nil -> nil
          source -> Path.expand(to_string(source))
        end

      _ ->
        nil
    end
  end

  # Which of the seedable apps had their `mix.exs` wrapped by `Mutare.Sandbox`, and so will
  # actually compile with inference off. Only those manifests may have their inference cache
  # entry realigned: stamping an app we did not wrap leaves inference on *and* invents a
  # cache-key mismatch that cold-compiles it, so the seed reports reuse for a build Mix then
  # throws away.
  #
  # `wrapped` holds the mix.exs paths the rewrite actually hooked, not the ones it was offered
  # — `Project.project_dirs/1` is the list both sides *try*, and three paths decline it
  # (see `CompilerOptions.project_source/1`). Each app's key is rebuilt with the same
  # `Project.project_file/2` that produced them. The clauses mirror `expected_by_app/4` — an
  # umbrella attributes by its declared apps, a lone seedable app is the root project, and any
  # other shape never reaches here (that arm returns `nil`).
  defp wrapped_apps(%Project{umbrella?: true, apps: apps} = project, _to_seed, wrapped) do
    for %{app: app, dir: dir} <- apps,
        MapSet.member?(wrapped, Project.project_file(project, dir)),
        into: MapSet.new(),
        do: to_string(app)
  end

  defp wrapped_apps(project, [{app, _src, _dst}], wrapped) do
    if MapSet.member?(wrapped, Project.project_file(project, ".")),
      do: MapSet.new([app]),
      else: MapSet.new()
  end

  defp wrapped_apps(_project, _to_seed, _wrapped), do: MapSet.new()

  # Rewrite the compile manifests so their recorded project path points at the sandbox.
  # The manifest stores per-source paths *relative* to the project (already portable) plus
  # an *absolute* project-root reference — and that bare root is the staleness gate: left
  # pointing at the original dir, mix decides the build doesn't belong here and recompiles
  # everything. `File.write!` also restamps the manifest to "now" (>= the just-copied
  # sources), which is what makes the unchanged files non-stale and thus reused.
  defp relocate_manifests(app_build, root, sandbox, realign_inference?) do
    for manifest <- Path.wildcard(Path.join([app_build, ".mix", "compile.{elixir,erlang}"])) do
      rewritten =
        manifest
        |> File.read!()
        |> :erlang.binary_to_term()
        |> rewrite_paths(root, sandbox)

      rewritten =
        if realign_inference? and Path.basename(manifest) == "compile.elixir",
          do: CompilerOptions.seed_manifest(rewritten),
          else: rewritten

      File.write!(manifest, :erlang.term_to_binary(rewritten))
    end
  end

  # Replace the project root with the sandbox in every path binary anywhere in `term`.
  # Structure-agnostic: it recurses through lists/tuples/maps and only ever touches
  # binaries, so it never has to understand the manifest's field layout. A binary is
  # rewritten only when it *is* the root or has it as a `/`-delimited prefix — so a sibling
  # project sharing a name prefix (`/p/app` vs `/p/app2`, a `path:` dep) is never touched.
  # Structs are left *whole* (the `%_{}` clause): the manifest's own path fields are plain
  # maps/lists/tuples/binaries, and any struct here is a captured `compile_env` value (a
  # `Regex`, `Range`, `MapSet`, …) — data we must not rewrite, and which would crash the
  # generic map clause besides.
  defp rewrite_paths(term, root, sandbox) when is_binary(term) do
    cond do
      term == root -> sandbox
      String.contains?(term, root <> "/") -> String.replace(term, root <> "/", sandbox <> "/")
      true -> term
    end
  end

  # Cons-recurse rather than `Enum.map/2` so an improper list (a non-list tail) is walked
  # too, not crashed.
  defp rewrite_paths([head | tail], from, to),
    do: [rewrite_paths(head, from, to) | rewrite_paths(tail, from, to)]

  defp rewrite_paths([], _from, _to), do: []

  defp rewrite_paths(term, from, to) when is_tuple(term) do
    term
    |> Tuple.to_list()
    |> Enum.map(&rewrite_paths(&1, from, to))
    |> List.to_tuple()
  end

  # A struct is captured `compile_env` data, not a manifest path field, so leave it whole.
  # Rewriting its internals risks corrupting a non-path binary, and a genuine path missed
  # inside one is fail-safe (it just provokes a recompile). This also sidesteps the
  # `Map.new/2` blowups the map clause hits on a struct, whose `Enumerable` is either
  # unimplemented (`Regex`, `Version`) or yields non-`{k, v}` elements (`Range`, `MapSet`).
  defp rewrite_paths(%_{} = term, _from, _to), do: term

  defp rewrite_paths(term, from, to) when is_map(term),
    do: Map.new(term, fn {k, v} -> {rewrite_paths(k, from, to), rewrite_paths(v, from, to)} end)

  defp rewrite_paths(term, _from, _to), do: term

  # Remove one app's seeded build, returning it to its unseeded (cold-compile) state.
  defp teardown_one(dst), do: File.rm_rf!(dst)
end
