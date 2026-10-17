defmodule Mutare.Sandbox.Mirror do
  @moduledoc false
  # The sandbox mirror, extracted from `Mutare.Sandbox`: materialise a project tree into an owned
  # sandbox *in place*, touching only what changed — a kept sandbox from its last run, a fresh one
  # from empty, through the same sync. `sync/4` mirrors every source entry under `root` (file
  # bytes, symlinks as symlinks, empty directories as directories), overlays the generated
  # `overrides`, mirrors permission bits, and prunes whatever is left that nothing owns.
  # `put_file_if_changed/3` is the byte-aware, symlink-safe writer every sandbox file goes
  # through, the ownership marker included, so "write a file into the sandbox" has one
  # definition; a mirrored project file takes its streaming form (`copy_file_if_changed/3`),
  # which never holds a whole file in memory: a project may keep a fixture of gigabytes.
  #
  # The invariants everything here is built around (NOTES "`--keep-sandbox`: incremental
  # materialisation for CI caching"):
  #
  #   * an unchanged file is never written, so it keeps its mtime — what mix's incremental
  #     compiler keys staleness on (an unconditional copy or write would bump it to now);
  #   * a changed regular file is replaced with a completed sibling file, so even a read-only
  #     copy can be refreshed and keeps its permissions until the mode pass;
  #   * nothing is read from or written *through* a symlink: `lstat` everywhere, a source link is
  #     recreated with the same raw target and never followed, and a path a generated file must
  #     land on replaces whatever link (or linked parent directory) sits there;
  #   * the `exclude`d top-level entries (`_build`, `.git`, …) are never mirrored or
  #     pruned, so compiled artifacts survive between runs; the manifest's own path is
  #     still written through the same symlink-safe writer;
  #   * a real mode change re-applies the file's mtime afterwards, since `File.chmod/2` resets
  #     it to now.
  #
  # The mirror carries each source's *shape*, not just its bytes — permission modes and
  # symlinks, which a content-only sync would silently flatten (a `0755` script arriving
  # `0644`, a symlink vanishing).

  # The permission bits of a `File.Stat` mode, masking off the file-type bits, so a
  # mirrored mode compares and chmods cleanly (`0o100755` → `0o755`).
  @permission_bits 0o7777

  @typedoc """
  A mirrorable source entry, keyed by its root-relative path: a regular file with its permission
  bits, a symlink with its raw target, or a directory with nothing in it (a non-empty directory
  is implied by the entries under it).
  """
  @type entry :: {Path.t(), {:regular, non_neg_integer()} | {:symlink, Path.t()} | :directory}

  @typedoc """
  A generated file at a source path: its `content`, and the bytes it was generated from — the
  project file's content as the run read it — or `:generated` when it derives from no project
  file (the coverage helper, say). The manifest records the origin's digest, never a second
  read of the root: the file the sandbox holds is a function of the bytes the run consumed,
  which a later edit to the root does not change.
  """
  @type override :: {content :: binary(), origin :: binary() | :generated}

  @doc """
  Re-materialise `root` into the owned `sandbox` in place, overlaying the generated `overrides`
  (`%{rel => t:override/0}`, keyed like the source entries).

  Options:

    * `:exclude` — top-level entries of `root` (and of `sandbox`) never read, written, or
      pruned, e.g. `_build`;
    * `:managed` — extra sandbox-relative paths to keep, though they are neither mirrored nor
      overridden (the ownership marker).

  Steps, in an order that matters:

  1. mirror every source entry without a generated override — file contents byte-aware,
     symlinks as symlinks (never followed), empty directories as directories;
  2. write every override. Deliberately *after* the mirror, so an override always wins over a
     copied symlink at its own path or at one of its parents, and lands as a real file inside
     the sandbox instead of being written through the link;
  3. mirror permission bits, last: a suite may invoke a project script or native helper, which
     needs its executable bit. Applied to overridden paths too — the metamutant of an executable
     script keeps the script's mode;
  4. remove entries absent from the source, overrides, and managed paths.

  With `:manifest` (a path inside an excluded directory), the sync also keeps a digest of
  every source and skips the files nothing touched since the last sync (see "The manifest"
  below), and returns `{:ok, digests}`; without it, `:ok`.

  ## The manifest

  A sync reads every source to compare it with the sandbox's copy, which on a project
  holding a few hundred megabytes of JavaScript or build output costs seconds on every run.
  The manifest records, for each mirrored file, its stat in the root, the stat of the
  sandbox's copy once it matched, its content digest, and its permission bits. The digests
  returned to coverage combine content and permissions, so a mode change invalidates coverage.
  A later sync takes a file as unchanged without reading it when both stats are as recorded
  (size, mtime, ctime and inode: an editor's atomic save makes a new inode, and an in-place
  rewrite that restores the mtime still moves the ctime) and both mtimes and ctimes are older
  than the second the recorded sync began. That second is the racy window, on either side: a
  write in it — to the root by an editor, or to the sandbox's copy by a test — may leave
  every stat field as it was. Anything else is read, compared and re-recorded, so a lost or
  foreign manifest costs one full read. The rule assumes the filesystem's clock and the
  system's agree, as Mix's own staleness check does.

  Sandbox parents are repaired before trusting those stats: `lstat` alone follows symlinks
  in parent components, even when the file itself is regular.

  A source a generated override replaces is recorded by its origin's digest (`t:override/0`),
  even when the root no longer holds it — the sandbox does; the override itself is compared
  byte for byte on every sync, so nothing vouches for its copy.
  """
  @spec sync(Path.t(), Path.t(), %{Path.t() => override()},
          exclude: [String.t()],
          managed: [Path.t()],
          manifest: Path.t()
        ) ::
          :ok | {:ok, %{Path.t() => binary()}}
  def sync(root, sandbox, overrides, opts) do
    exclude = Keyword.fetch!(opts, :exclude)
    managed_extras = Keyword.get(opts, :managed, [])
    manifest = Keyword.get(opts, :manifest)
    started = System.os_time(:second)
    # `:none` without a manifest; an empty record when the manifest is new or unreadable.
    known =
      cond do
        is_nil(manifest) -> :none
        known = read_manifest(sandbox, manifest) -> known
        true -> %{started: 0, entries: %{}}
      end

    sources = source_entries(root, exclude)
    source_set = MapSet.new(sources, fn {rel, _kind} -> rel end)
    managed = MapSet.union(source_set, MapSet.new(managed_extras ++ Map.keys(overrides)))

    mirrored =
      for {rel, kind} <- sources, not Map.has_key?(overrides, rel), into: %{} do
        {rel, mirror_source(root, sandbox, rel, kind, known)}
      end

    for {rel, {content, _origin}} <- overrides, do: put_file_if_changed(sandbox, rel, content)

    for {rel, {:regular, mode}} <- sources,
        do: mirror_mode_if_changed(Path.join(sandbox, rel), mode)

    # A source the run read and the root no longer holds (deleted or renamed since the scan)
    # is still in the sandbox, as its override, so it is recorded as one. Take each override's
    # mode after materialisation: its source may be absent or a symlink replaced by a file.
    entries =
      for {rel, {_content, origin} = override} <- overrides,
          is_binary(origin) or MapSet.member?(source_set, rel),
          into: mirrored,
          do: {rel, record_override(sandbox, rel, override)}

    prune(sandbox, managed, exclude)

    if manifest do
      write_manifest(sandbox, manifest, started, entries)
      {:ok, Map.new(entries, fn {rel, entry} -> {rel, entry_digest(entry)} end)}
    else
      :ok
    end
  end

  @doc """
  The source digests the last sync of `sandbox` with `manifest` (sandbox-relative) recorded,
  or `nil` when there is none.
  """
  @spec digests(Path.t(), Path.t()) :: %{Path.t() => binary()} | nil
  def digests(sandbox, manifest) do
    case read_manifest(sandbox, manifest) do
      %{entries: entries} ->
        Map.new(entries, fn {rel, entry} -> {rel, entry_digest(entry)} end)

      nil ->
        nil
    end
  end

  # A manifest entry: a mirrored regular file with the stats that vouch for it; an overridden
  # source, which nothing vouches for; or an entry whose digest is its whole content (a symlink's
  # target, an empty directory), which needs no stat. Regular entries record permissions
  # beside the content digest; both enter the digest coverage sees.
  @typep manifest_entry ::
           {:mirrored, stat_key(), stat_key(), non_neg_integer(), binary()}
           | {:overridden, non_neg_integer(), binary()}
           | {:fixed, binary()}
  # Size, mtime, ctime and inode. The ctime is what no tool can set: an in-place rewrite that
  # restores the old mtime (`touch -d`, `rsync -a --inplace`) still moves it.
  @typep stat_key :: {non_neg_integer(), integer(), integer(), non_neg_integer()}

  @spec entry_digest(manifest_entry()) :: binary()
  defp entry_digest({:mirrored, _root, _sandbox, mode, digest}), do: file_digest(mode, digest)
  defp entry_digest({:overridden, mode, digest}), do: file_digest(mode, digest)
  defp entry_digest({:fixed, digest}), do: digest

  defp file_digest(mode, content_digest),
    do: digest(:erlang.term_to_binary({mode, content_digest}))

  @manifest_format 4

  defp read_manifest(sandbox, manifest) do
    with {:ok, binary} <- read_contained(sandbox, manifest),
         {@manifest_format, started, entries} <- decode(binary) do
      %{started: started, entries: entries}
    else
      _ -> nil
    end
  end

  defp decode(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> :error
  end

  defp write_manifest(sandbox, manifest, started, entries) do
    put_file_if_changed(
      sandbox,
      manifest,
      :erlang.term_to_binary({@manifest_format, started, entries})
    )
  end

  # The recorded entry of a mirrored `rel` when the manifest vouches for it, else `nil`: its
  # root file and the sandbox's copy both stat as recorded, and both recorded mtimes and ctimes
  # are older than the recorded sync's start, outside the second a write may leave no trace in.
  @spec vouched(:none | map(), Path.t(), Path.t(), Path.t()) ::
          {:mirrored, stat_key(), stat_key(), non_neg_integer(), binary()} | nil
  defp vouched(:none, _root, _sandbox, _rel), do: nil

  defp vouched(%{started: started, entries: entries}, root, sandbox, rel) do
    ensure_parent!(sandbox, rel)

    with {:mirrored, root_key, sandbox_key, _mode, _digest} = entry <- Map.get(entries, rel),
         true <- settled?(root_key, started) and settled?(sandbox_key, started),
         ^root_key <- stat_key(Path.join(root, rel)),
         ^sandbox_key <- stat_key(Path.join(sandbox, rel)) do
      entry
    else
      _ -> nil
    end
  end

  defp settled?({_size, mtime, ctime, _inode}, started), do: mtime < started and ctime < started

  defp stat_key(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, size: size, mtime: mtime, ctime: ctime, inode: inode}} ->
        {size, mtime, ctime, inode}

      _ ->
        nil
    end
  end

  defp digest(content), do: :crypto.hash(:sha256, content)

  # `put_file_if_changed/3` for the regular file at `rel` under `root`, a chunk at a time:
  # compared with the sandbox's copy when the sizes agree, copied over it otherwise or where
  # they differ. Returns the digest of the bytes the sandbox now holds, as read in the pass
  # that left them there, so a source edited mid-sync is recorded as copied.
  @chunk_bytes 1_048_576

  defp copy_file_if_changed(root, sandbox, rel) do
    source = Path.join(root, rel)
    path = Path.join(sandbox, rel)
    ensure_parent!(sandbox, rel)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size, mode: mode}} ->
        with %File.Stat{size: ^size} <- File.lstat!(source),
             {:same, digest} <- compare(source, path) do
          digest
        else
          _differs -> copy(source, path, {:replace, mode})
        end

      {:ok, %File.Stat{type: type}} ->
        remove_existing_path!(path, type)
        copy(source, path)

      {:error, :enoent} ->
        copy(source, path)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "inspect sandbox file", path: path
    end
  end

  defp compare(source, path) do
    File.open!(source, [:read, :raw, :binary], fn from ->
      File.open!(path, [:read, :raw, :binary], fn to ->
        compare_chunks(from, to, :crypto.hash_init(:sha256))
      end)
    end)
  end

  defp compare_chunks(from, to, hash) do
    case {:file.read(from, @chunk_bytes), :file.read(to, @chunk_bytes)} do
      {:eof, :eof} ->
        {:same, :crypto.hash_final(hash)}

      {{:ok, chunk}, {:ok, chunk}} ->
        compare_chunks(from, to, :crypto.hash_update(hash, chunk))

      _differs ->
        :differs
    end
  end

  defp copy(source, path, destination \\ :new) do
    File.open!(source, [:read, :raw, :binary], fn from ->
      write_file!(path, destination, fn to ->
        copy_chunks(from, to, :crypto.hash_init(:sha256))
      end)
    end)
  end

  defp copy_chunks(from, to, hash) do
    case :file.read(from, @chunk_bytes) do
      :eof ->
        :crypto.hash_final(hash)

      {:ok, chunk} ->
        write_bytes!(to, chunk)
        copy_chunks(from, to, :crypto.hash_update(hash, chunk))
    end
  end

  @doc """
  The content of the regular file at `rel` inside `sandbox`, or `:error` when anything else
  is there — nothing, a link, a FIFO — or when one of its parents is not a real directory.
  The read-side counterpart of `put_file_if_changed/3`, for what a kept sandbox holds of
  Mutare's own: a link left at it, or above it, would redirect the read outside the sandbox,
  and a FIFO would block it.
  """
  @spec read_contained(Path.t(), Path.t()) :: {:ok, binary()} | :error
  def read_contained(sandbox, rel) do
    if real_parents?(sandbox, rel),
      do: read_regular(Path.join(sandbox, rel)),
      else: :error
  end

  @doc "Whether `read_contained/2` would find a regular file, without reading its contents."
  @spec contains_regular_file?(Path.t(), Path.t()) :: boolean()
  def contains_regular_file?(sandbox, rel),
    do: real_parents?(sandbox, rel) and regular_file?(Path.join(sandbox, rel))

  defp real_parents?(sandbox, rel) do
    {parents, [_name]} = rel |> Path.split() |> Enum.split(-1)

    parents
    |> Enum.scan(sandbox, &Path.join(&2, &1))
    |> Enum.all?(&match?({:ok, %File.Stat{type: :directory}}, File.lstat(&1)))
  end

  @doc """
  Write `content` at `rel` inside `sandbox`, only when the bytes differ.

  A size check skips the read when the sizes differ. An unchanged file keeps its mtime,
  and a replacement keeps the previous file's permission bits. A symlink at the path or
  one of its parents is replaced with a regular file or directory so the write stays
  inside the sandbox.
  """
  @spec put_file_if_changed(Path.t(), Path.t(), binary()) :: :ok
  def put_file_if_changed(sandbox, rel, content) do
    path = Path.join(sandbox, rel)
    ensure_parent!(sandbox, rel)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size, mode: mode}} ->
        unless size == byte_size(content) and File.read(path) == {:ok, content} do
          write_file!(path, {:replace, mode}, &write_bytes!(&1, content))
        end

      {:ok, %File.Stat{type: type}} ->
        remove_existing_path!(path, type)
        write_file!(path, :new, &write_bytes!(&1, content))

      {:error, :enoent} ->
        write_file!(path, :new, &write_bytes!(&1, content))

      {:error, reason} ->
        raise File.Error, reason: reason, action: "inspect sandbox file", path: path
    end

    :ok
  end

  @new_file_modes [:write, :raw, :binary, :exclusive]

  defp write_file!(path, :new, write) do
    file = File.open!(path, @new_file_modes)
    write_and_close!(file, path, write)
  end

  # Keep the old mode for callers without a mode pass (e.g. poison recovery). Rename only
  # after closing the sibling file, so a failed write leaves the previous copy intact.
  defp write_file!(path, {:replace, mode}, write) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    temporary = Path.join(Path.dirname(path), ".mutare-#{suffix}.tmp")
    file = File.open!(temporary, @new_file_modes)

    try do
      result = write_and_close!(file, path, write)

      mirror_mode_if_changed(temporary, Bitwise.band(mode, @permission_bits))
      File.rename!(temporary, path)
      result
    after
      File.rm(temporary)
    end
  end

  # Raw writes can report failure on close. Keep the destination in the
  # exception even when writing a temporary sibling for atomic replacement.
  defp write_and_close!(file, path, write) do
    try do
      write.({file, path})
    after
      check_io!(File.close(file), "close", path)
    end
  end

  defp write_bytes!({file, path}, bytes),
    do: check_io!(:file.write(file, bytes), "write to", path)

  defp check_io!(:ok, _, _), do: :ok

  defp check_io!({:error, reason}, action, path),
    do: raise(File.Error, reason: reason, action: action, path: path)

  @doc """
  Materialise `rel` and every parent component as ordinary directories inside the
  owned sandbox, replacing symlinks without following them.
  """
  @spec ensure_directory!(Path.t(), Path.t()) :: :ok
  def ensure_directory!(sandbox, rel) do
    ensure_parent!(sandbox, rel)
    ensure_dir!(Path.join(sandbox, rel))
  end

  # --- mirroring one entry -------------------------------------------------

  # Each mirrors one source entry and returns its manifest entry (`t:manifest_entry/0`) — computed only
  # under a manifest (`known` is `:none` without one).
  defp mirror_source(root, sandbox, rel, {:regular, mode}, known) do
    case vouched(known, root, sandbox, rel) do
      nil ->
        root_key = stat_key(Path.join(root, rel))
        digest = copy_file_if_changed(root, sandbox, rel)

        if known == :none,
          do: nil,
          else: {:mirrored, root_key, stat_key(Path.join(sandbox, rel)), mode, digest}

      {:mirrored, root_key, sandbox_key, _old_mode, digest} ->
        {:mirrored, root_key, sandbox_key, mode, digest}
    end
  end

  defp mirror_source(_root, sandbox, rel, {:symlink, target}, _known) do
    put_symlink_if_changed(sandbox, rel, target)
    {:fixed, digest("symlink:" <> target)}
  end

  # An empty source directory: created (or cleared of whatever else sat at its path), and
  # kept by `prune/3` because it is managed, even though nothing under it is.
  defp mirror_source(_root, sandbox, rel, :directory, _known) do
    ensure_directory!(sandbox, rel)
    {:fixed, digest("directory")}
  end

  # A source a generated override replaces: recorded by what the override was generated from,
  # or, for one that derives from no project file, by its content.
  defp record_override(sandbox, rel, {content, origin}) do
    %File.Stat{type: :regular, mode: mode} = File.lstat!(Path.join(sandbox, rel))
    bytes = if origin == :generated, do: content, else: origin
    {:overridden, Bitwise.band(mode, @permission_bits), digest(bytes)}
  end

  # A source symlink is recreated as a symlink carrying the *same* raw target — the link is
  # never followed, so a link pointing outside the project is copied, not chased, and nothing
  # is ever written through it. Generated overrides are overlaid afterwards (see `sync/4`), so
  # a path Mutare owns replaces the link rather than dereferencing it.
  defp put_symlink_if_changed(sandbox, rel, target) do
    path = Path.join(sandbox, rel)
    ensure_parent!(sandbox, rel)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        unless File.read_link(path) == {:ok, target} do
          File.rm!(path)
          File.ln_s!(target, path)
        end

      {:ok, %File.Stat{type: type}} ->
        remove_existing_path!(path, type)
        File.ln_s!(target, path)

      {:error, :enoent} ->
        File.ln_s!(target, path)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "inspect sandbox file", path: path
    end
  end

  # Only ever chmods a regular file, and only when the bits actually differ: the sandbox
  # path may legitimately have become something else (a symlink Mutare no longer owns is
  # pruned, not chmodded), and a no-op chmod is not free — `File.chmod/2` is Erlang's
  # `write_file_info` with only the mode filled in, which resets the file's mtime to *now*.
  # That would hand mix a spuriously-changed file on every sync and undo the whole point of
  # the byte-aware mirror, so the mtime is put back after a real mode change.
  defp mirror_mode_if_changed(path, mode) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mode: current, mtime: mtime}}
      when Bitwise.band(current, @permission_bits) != mode ->
        File.chmod!(path, mode)
        File.touch!(path, mtime)

      _ ->
        :ok
    end
  end

  # Recreate every parent component of `rel` as an ordinary directory inside the sandbox,
  # replacing a symlink (or anything else) sitting where a directory must be.
  defp ensure_parent!(sandbox, rel) do
    rel
    |> Path.dirname()
    |> Path.split()
    |> Enum.reject(&(&1 in [".", ""]))
    |> Enum.reduce(sandbox, fn part, parent ->
      path = Path.join(parent, part)
      ensure_dir!(path)
      path
    end)
  end

  defp ensure_dir!(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:ok, %File.Stat{type: type}} ->
        remove_existing_path!(path, type)
        File.mkdir!(path)

      {:error, :enoent} ->
        File.mkdir!(path)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "inspect sandbox directory", path: path
    end
  end

  defp remove_existing_path!(path, :directory), do: File.rm_rf!(path)
  defp remove_existing_path!(path, :symlink), do: File.rm!(path)
  defp remove_existing_path!(path, _type), do: File.rm!(path)

  # --- reading the source tree ---------------------------------------------

  # Every mirrorable entry under `root` (skipping `exclude` at the top level) as a `t:entry/0`, with `rel` keyed exactly like `Schema.metamutants`
  # (`rel_path/2`). A non-empty directory is walked but is not itself an entry — it is implied
  # by the files under it (`ensure_parent!/2`). An *empty* one has nothing to imply it, so it
  # is an entry of its own; without that a shallow git checkout under `deps/` loses its empty
  # `.git/refs/heads` and `.git/refs/tags`, git stops recognising the checkout, and Mix reports
  # every git dependency as a lock mismatch — a Phoenix app's `heroicons`/`daisyui` (NOTES "The
  # kept sandbox is the default"). A symlink is recorded, never descended, so its subtree is
  # mirrored only where it also lives under `root` in its own right. Anything else (device,
  # socket, unreadable) is skipped.
  @doc false
  @spec source_entries(Path.t(), [String.t()]) :: [entry()]
  def source_entries(root, exclude) do
    repository = repository(Path.expand(root))

    for entry <- File.ls!(root),
        entry not in exclude,
        source <- walk(root, Path.join(root, entry), repository) do
      source
    end
  end

  @doc """
  Whether the mirror leaves out `rel`, a path relative to `root`, or a directory on the way
  to it: an `exclude`d top-level entry, or one `source_entries/2` would not walk into
  (another checkout of the project's repository, a tagged cache).

  Each component is read as the OS reaches it. A link is followed to its target, since the
  mirror copies a link as a link and the target's tree only where it lies under `root` in
  its own right, so a path linked through a directory the mirror skips names nothing in
  the sandbox. The caller has established with `Path.safe_relative/2` that no link leaves
  `root`, loops, or is absolute.
  """
  @spec excluded_path?(Path.t(), Path.t(), [String.t()]) :: boolean()
  def excluded_path?(root, rel, exclude) do
    excluded_components?(Path.split(rel), root, root, exclude, repository(root))
  end

  defp excluded_components?([], _, _, _, _), do: false

  defp excluded_components?([part | rest], parent, root, exclude, repository) do
    path = Path.join(parent, part)

    cond do
      part == "." ->
        excluded_components?(rest, parent, root, exclude, repository)

      part == ".." ->
        excluded_components?(rest, Path.dirname(parent), root, exclude, repository)

      parent == root and part in exclude ->
        true

      true ->
        case File.read_link(path) do
          {:ok, link} ->
            excluded_components?(Path.split(link) ++ rest, parent, root, exclude, repository)

          {:error, _} ->
            (File.dir?(path) and foreign?(root, path, File.ls!(path), repository)) or
              excluded_components?(rest, path, root, exclude, repository)
        end
    end
  end

  defp walk(root, path, repository) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        case File.ls!(path) do
          [] ->
            [{rel_path(root, path), :directory}]

          children ->
            if foreign?(root, path, children, repository),
              do: [],
              else:
                for(
                  child <- children,
                  source <- walk(root, Path.join(path, child), repository),
                  do: source
                )
        end

      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        [{rel_path(root, path), {:regular, Bitwise.band(mode, @permission_bits)}}]

      {:ok, %File.Stat{type: :symlink}} ->
        case File.read_link(path) do
          {:ok, target} -> [{rel_path(root, path), {:symlink, target}}]
          {:error, _} -> []
        end

      _ ->
        []
    end
  end

  defp rel_path(root, path), do: path |> Path.relative_to(root) |> to_string()

  # A directory inside the project that is no part of it, so never mirrored (NOTES "The mirror
  # skips other checkouts and caches"): another checkout of the project's own repository (an
  # agent's linked worktree, under `.claude/worktrees`), or a directory tagged as a cache by the
  # Cache Directory Tagging Specification's `CACHEDIR.TAG` (a Rust `target/`), whose contents
  # are by definition regenerable. Neither `deps` nor anything under it is judged: Mix owns
  # that tree, and a git dependency's checkout is needed.
  defp foreign?(root, path, children, repository) do
    rel = rel_path(root, path)

    rel != "deps" and not String.starts_with?(rel, "deps/") and
      (own_worktree?(path, children, repository) or cache_dir?(path, children))
  end

  # A checkout below the project that shares the project's repository is a linked worktree of
  # it, never compiled or tested as part of this one. A checkout of any other repository may be
  # part of the project — a submodule, or a dependency's worktree at a declared `path:` — and is
  # mirrored like any directory.
  defp own_worktree?(path, children, repository) do
    repository != nil and ".git" in children and same_directory?(common_dir(path), repository)
  end

  # Whether two paths name one directory. Git writes a physical path into a worktree's `.git`
  # file, while the project root may be reached through a link, so two spellings of one
  # repository can differ; its device and inode cannot. A filesystem that reports no inode
  # leaves only the spelling.
  defp same_directory?(nil, _other), do: false
  defp same_directory?(path, path), do: true

  defp same_directory?(one, other) do
    case {directory_id(one), directory_id(other)} do
      {{_device, inode} = id, id} when inode != 0 -> true
      _ -> false
    end
  end

  defp directory_id(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, major_device: device, inode: inode}} -> {device, inode}
      _ -> nil
    end
  end

  # The repository the project at `dir` is checked out from: the common git directory of the
  # nearest checkout at or above it, or `nil` outside one.
  defp repository(dir) do
    case {common_dir(dir), Path.dirname(dir)} do
      {nil, ^dir} -> nil
      {nil, parent} -> repository(parent)
      {common, _parent} -> common
    end
  end

  # The common git directory of the checkout at `dir`, the one every worktree of a repository
  # shares (gitrepository-layout(5)): its `.git` directory; or, when `.git` is a file naming a
  # git directory, the directory that one's `commondir` names — a linked worktree's — or the
  # git directory itself — a submodule's, a repository of its own. `nil` when `dir` holds no
  # readable checkout. Only a regular file or a real directory is read as `.git`.
  defp common_dir(dir) do
    dot_git = Path.join(dir, ".git")

    case File.lstat(dot_git) do
      {:ok, %File.Stat{type: :directory}} ->
        Path.expand(dot_git)

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(dot_git) do
          {:ok, "gitdir: " <> gitdir} ->
            gitdir = gitdir |> String.trim() |> Path.expand(dir)

            case read_regular(Path.join(gitdir, "commondir")) do
              {:ok, common} -> common |> String.trim() |> Path.expand(gitdir)
              :error -> gitdir
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  @cachedir_signature "Signature: 8a477f597d28d172789f06886806bc55"

  defp cache_dir?(path, children) do
    "CACHEDIR.TAG" in children and
      match?({:ok, @cachedir_signature <> _}, read_regular(Path.join(path, "CACHEDIR.TAG")))
  end

  # A marker is read only when it is a regular file: a link is not followed, as nowhere in the
  # mirror, and a FIFO would block the scan.
  defp regular_file?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  defp read_regular(path) do
    with true <- regular_file?(path),
         {:ok, content} <- File.read(path) do
      {:ok, content}
    else
      _ -> :error
    end
  end

  # --- pruning -------------------------------------------------------------

  # Delete sandbox files and symlinks not in `managed`, then any directory left empty —
  # unless the empty directory is itself managed (an empty source directory, mirrored on
  # purpose). Never descends an `exclude`d dir, so `_build`/`cover` and their artifacts
  # survive — nor a symlink (`lstat` types it as `:symlink`), so pruning removes the link
  # itself and never walks into whatever it points at.
  defp prune(sandbox, managed, exclude) do
    for entry <- File.ls!(sandbox), entry not in exclude do
      prune_path(Path.join(sandbox, entry), entry, managed)
    end

    :ok
  end

  defp prune_path(path, rel, managed) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        for child <- File.ls!(path),
            do: prune_path(Path.join(path, child), Path.join(rel, child), managed)

        if File.ls!(path) == [] and not MapSet.member?(managed, rel), do: File.rmdir!(path)

      {:ok, %File.Stat{type: type}} when type in [:regular, :symlink] ->
        unless MapSet.member?(managed, rel), do: File.rm!(path)

      _ ->
        :ok
    end
  end
end
