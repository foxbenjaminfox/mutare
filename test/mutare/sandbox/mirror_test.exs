defmodule Mutare.Sandbox.MirrorTest do
  use ExUnit.Case, async: true

  alias Mutare.Sandbox.Mirror

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "root")
    sandbox = Path.join(dir, "sandbox")
    File.mkdir_p!(root)
    File.mkdir_p!(sandbox)
    %{root: root, sandbox: sandbox, manifest: Path.join([sandbox, "_build", "manifest"])}
  end

  defp put(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  # The FIFO goes when the test does. ExUnit clears a `tmp_dir` only before reusing it, and
  # one left in the tree blocks whatever opens it next: a backup run hung on such a tag.
  defp mkfifo(path) do
    {_, 0} = System.cmd("mkfifo", [path])
    on_exit(fn -> File.rm(path) end)
  end

  defp digests(%{sandbox: sandbox, manifest: manifest}),
    do: Mirror.digests(sandbox, Path.relative_to(manifest, sandbox))

  defp sync(%{root: root, sandbox: sandbox, manifest: manifest}, overrides \\ %{}) do
    Mirror.sync(root, sandbox, overrides,
      exclude: ["_build"],
      manifest: Path.relative_to(manifest, sandbox)
    )
  end

  # Wait out the current second. A manifest vouches for a file only when both its stats are
  # older than the second the recording sync began, and nothing can back-date a ctime.
  defp next_second do
    Process.sleep(1_000 - rem(System.os_time(:millisecond), 1_000) + 10)
  end

  # Sync until the manifest vouches for every mirrored file: the first sync writes the
  # sandbox's copies, in its own second, so only a sync in a later one records stats the
  # next may take on trust.
  defp settle(ctx, overrides \\ %{}) do
    assert {:ok, digests} = sync(ctx, overrides)
    next_second()
    assert {:ok, ^digests} = sync(ctx, overrides)
    digests
  end

  describe "the manifest" do
    test "rebuilds an older manifest that recorded content alone", ctx do
      put(ctx.root, "lib/a.ex", "a")
      File.mkdir_p!(Path.dirname(ctx.manifest))

      File.write!(
        ctx.manifest,
        :erlang.term_to_binary({2, System.os_time(:second), %{}})
      )

      assert digests(ctx) == nil
      assert {:ok, digests} = sync(ctx)
      assert Map.keys(digests) == ["lib/a.ex"]
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "a"
      assert digests(ctx) == digests
    end

    test "replaces a manifest symlink without changing its target", ctx do
      outside = Path.join(ctx.tmp_dir, "outside")
      File.write!(outside, "leave me alone")
      File.mkdir_p!(Path.dirname(ctx.manifest))
      File.ln_s!(outside, ctx.manifest)
      put(ctx.root, "lib/a.ex", "a")

      assert {:ok, digests} = sync(ctx)

      assert File.read!(outside) == "leave me alone"
      assert File.lstat!(ctx.manifest).type == :regular
      assert digests(ctx) == digests
    end

    test "replaces a manifest's symlinked parent without writing outside the sandbox", ctx do
      outside = Path.join(ctx.tmp_dir, "outside")
      put(outside, "manifest", "leave me alone")
      File.ln_s!(outside, Path.dirname(ctx.manifest))
      put(ctx.root, "lib/a.ex", "a")

      assert {:ok, digests} = sync(ctx)

      assert File.read!(Path.join(outside, "manifest")) == "leave me alone"
      assert File.lstat!(Path.dirname(ctx.manifest)).type == :directory
      assert digests(ctx) == digests
    end

    test "is read only as a regular file below real directories", ctx do
      put(ctx.root, "lib/a.ex", "a")
      assert {:ok, digests} = sync(ctx)
      assert digests(ctx) == digests

      # A link at the manifest, or at its parent, would read a file outside the sandbox.
      outside = Path.join(ctx.tmp_dir, "outside")
      File.mkdir_p!(outside)
      File.rename!(ctx.manifest, Path.join(outside, "manifest"))
      File.ln_s!(Path.join(outside, "manifest"), ctx.manifest)
      assert digests(ctx) == nil

      File.rm!(ctx.manifest)
      File.rm_rf!(Path.dirname(ctx.manifest))
      File.ln_s!(outside, Path.dirname(ctx.manifest))
      assert digests(ctx) == nil

      # A FIFO would block the read.
      File.rm!(Path.dirname(ctx.manifest))
      File.mkdir_p!(Path.dirname(ctx.manifest))
      mkfifo(ctx.manifest)
      assert digests(ctx) == nil
    end

    test "records the digest of every source, an overridden one's of its origin", ctx do
      put(ctx.root, "lib/a.ex", "a")
      put(ctx.root, "test/a_test.exs", "t")
      assert {:ok, original} = sync(ctx)

      assert {:ok, digests} = sync(ctx, %{"lib/a.ex" => {"generated", "a"}})

      assert digests == original
      assert Map.keys(digests) |> Enum.sort() == ["lib/a.ex", "test/a_test.exs"]
      assert digests(ctx) == digests
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "generated"
    end

    test "an override is recorded by the bytes it was generated from, not the root's", ctx do
      put(ctx.root, "lib/a.ex", "old")
      assert {:ok, original} = sync(ctx)

      # The scan read "old" and generated the override from it; the file has been edited since.
      put(ctx.root, "lib/a.ex", "new")

      assert {:ok, digests} = sync(ctx, %{"lib/a.ex" => {"metamutant of old", "old"}})
      assert digests == original
    end

    test "an override whose source the root no longer holds is recorded by its origin", ctx do
      put(ctx.root, "lib/a.ex", "a")
      put(ctx.root, "test/a_test.exs", "t")
      assert {:ok, original} = sync(ctx)

      # The scan read lib/a.ex; it was deleted before the sandbox was materialised.
      File.rm!(Path.join(ctx.root, "lib/a.ex"))
      File.rmdir!(Path.join(ctx.root, "lib"))

      assert {:ok, digests} =
               sync(ctx, %{
                 "lib/a.ex" => {"metamutant of a", "a"},
                 "test/bootstrap.exs" => {"generated", :generated}
               })

      assert digests == original
      assert digests(ctx) == digests
    end

    test "a file the last sync overrode is mirrored again, even when its copy is gone", ctx do
      put(ctx.root, "lib/a.ex", "a")
      assert {:ok, _} = sync(ctx, %{"lib/a.ex" => {"generated", "a"}})

      File.rm!(Path.join(ctx.sandbox, "lib/a.ex"))
      assert {:ok, _} = sync(ctx)

      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "a"
    end

    test "a sandbox copy rewritten in the second the last sync began is restored", ctx do
      put(ctx.root, "priv/data", "aaa")
      # The root's file is older than the sync, so only the copy is in doubt.
      next_second()
      assert {:ok, _} = sync(ctx)

      # The copy was written in the sync's own second; a test then rewrote it in place, the
      # same length, and in the same second: every stat field is as the sync recorded it.
      copy = Path.join(ctx.sandbox, "priv/data")
      %File.Stat{mtime: mtime} = File.stat!(copy, time: :posix)
      File.write!(copy, "bbb")
      File.touch!(copy, mtime)

      assert {:ok, _} = sync(ctx)
      assert File.read!(copy) == "aaa"
    end

    test "a settled file is taken on the manifest's word, unread", ctx do
      put(ctx.root, "lib/a.ex", "a")
      digests = settle(ctx)

      # The file's bytes are the same whether or not a sync reads them, so nothing in the
      # sandbox shows which it did. Record another content's digest in the manifest instead:
      # a sync that takes the file on trust reports that one.
      {format, started, entries} = ctx.manifest |> File.read!() |> :erlang.binary_to_term()

      entries =
        Map.new(entries, fn {rel, {:mirrored, root, sandbox, mode, _digest}} ->
          {rel, {:mirrored, root, sandbox, mode, :crypto.hash(:sha256, "another content")}}
        end)

      File.write!(ctx.manifest, :erlang.term_to_binary({format, started, entries}))

      assert {:ok, trusted} = sync(ctx)
      refute trusted["lib/a.ex"] == digests["lib/a.ex"]
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "a"
    end

    test "a later sync changes a settled file's digest with its permissions", ctx do
      put(ctx.root, "lib/a.ex", "a")
      digests = settle(ctx)

      # The size, mtime and inode stay as they were; the ctime moves, so the file is read
      # again, and the permissions change the digest coverage sees.
      File.chmod!(Path.join(ctx.root, "lib/a.ex"), 0o755)

      assert {:ok, changed} = sync(ctx)
      refute changed["lib/a.ex"] == digests["lib/a.ex"]
      assert digests(ctx) == changed
    end

    test "a later sync mirrors an in-place edit that restores the mtime", ctx do
      put(ctx.root, "lib/a.ex", "old")
      original = settle(ctx)

      # `rsync -a --inplace`: the same size, inode and mtime, so only the ctime tells.
      path = Path.join(ctx.root, "lib/a.ex")
      %File.Stat{mtime: mtime} = File.stat!(path, time: :posix)
      File.write!(path, "new")
      File.touch!(path, mtime)

      assert {:ok, changed} = sync(ctx)
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "new"
      refute changed["lib/a.ex"] == original["lib/a.ex"]
    end

    test "an in-place edit in the second the last sync began is mirrored, old mtime or not",
         ctx do
      put(ctx.root, "lib/a.ex", "aaa")
      original = settle(ctx)
      path = Path.join(ctx.root, "lib/a.ex")
      %File.Stat{mtime: mtime} = File.stat!(path, time: :posix)

      # Within one second: something moves the file's ctime, a sync records it, and an
      # in-place rewrite restores the mtime. The copy is settled and every stat field is as
      # recorded, so only the recorded ctime's second says the file may have changed since.
      next_second()
      File.touch!(path, mtime)
      assert {:ok, ^original} = sync(ctx)
      File.write!(path, "bbb")
      File.touch!(path, mtime)

      assert {:ok, digests} = sync(ctx)
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "bbb"
      refute digests["lib/a.ex"] == original["lib/a.ex"]
    end

    test "a later sync mirrors an edit to a settled file", ctx do
      put(ctx.root, "lib/a.ex", "old")
      original = settle(ctx)

      put(ctx.root, "lib/a.ex", "new content")
      assert {:ok, digests} = sync(ctx)

      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "new content"
      refute digests["lib/a.ex"] == original["lib/a.ex"]
    end

    test "a read-only file of several chunks is copied, refreshed and digested whole", ctx do
      rel = "priv/fixture.bin"
      source = Path.join(ctx.root, rel)
      sandboxed = Path.join(ctx.sandbox, rel)
      # Two and a half of the mirror's 1 MiB chunks; the edit lands in the last.
      big = :binary.copy(<<0>>, 2_621_440)
      edited = binary_part(big, 0, 2_621_439) <> <<1>>
      put(ctx.root, rel, big)
      File.chmod!(source, 0o444)

      assert {:ok, first} = sync(ctx)
      assert File.read!(sandboxed) == big
      assert Bitwise.band(File.stat!(sandboxed).mode, 0o7777) == 0o444
      assert {:ok, ^first} = sync(ctx)

      # An editor replaces the read-only source with another of the same size and mode.
      put(ctx.root, "edited.bin", edited)
      replacement = Path.join(ctx.root, "edited.bin")
      File.chmod!(replacement, 0o444)
      File.rename!(replacement, source)

      assert {:ok, second} = sync(ctx)
      assert File.read!(sandboxed) == edited
      assert Bitwise.band(File.stat!(sandboxed).mode, 0o7777) == 0o444
      content_hash = :crypto.hash(:sha256, edited)
      assert second[rel] == :crypto.hash(:sha256, :erlang.term_to_binary({0o444, content_hash}))
      refute second[rel] == first[rel]
      assert digests(ctx) == second

      File.touch!(sandboxed, {{2000, 1, 1}, {0, 0, 0}})
      %File.Stat{mtime: mtime} = File.stat!(sandboxed)
      assert {:ok, ^second} = sync(ctx)
      assert %File.Stat{mtime: ^mtime} = File.stat!(sandboxed)
    end

    test "a later sync updates an override of a read-only source", ctx do
      rel = "lib/a.ex"
      sandboxed = Path.join(ctx.sandbox, rel)
      put(ctx.root, rel, "source")
      File.chmod!(Path.join(ctx.root, rel), 0o444)

      assert {:ok, original} = sync(ctx)
      assert {:ok, ^original} = sync(ctx, %{rel => {"generated v1", "source"}})
      assert File.read!(sandboxed) == "generated v1"
      assert Bitwise.band(File.stat!(sandboxed).mode, 0o7777) == 0o444

      override = %{rel => {"generated v2", "source"}}
      assert {:ok, ^original} = sync(ctx, override)
      assert File.read!(sandboxed) == "generated v2"
      assert Bitwise.band(File.stat!(sandboxed).mode, 0o7777) == 0o444
      assert digests(ctx) == original

      File.touch!(sandboxed, {{2000, 1, 1}, {0, 0, 0}})
      %File.Stat{mtime: mtime} = File.stat!(sandboxed)
      assert {:ok, ^original} = sync(ctx, override)
      assert %File.Stat{mtime: ^mtime} = File.stat!(sandboxed)

      # Poison recovery writes the metamutant without another permission-mirroring pass.
      assert :ok = Mirror.put_file_if_changed(ctx.sandbox, rel, "recovered")
      assert File.read!(sandboxed) == "recovered"
      assert Bitwise.band(File.stat!(sandboxed).mode, 0o7777) == 0o444
    end

    test "a later sync restores a sandbox copy something else changed", ctx do
      put(ctx.root, "priv/data.json", "{}")
      settle(ctx)

      File.write!(Path.join(ctx.sandbox, "priv/data.json"), "{\"written by a test\": 1}")
      assert {:ok, _} = sync(ctx)

      assert File.read!(Path.join(ctx.sandbox, "priv/data.json")) == "{}"
    end

    test "a settled copy behind a replaced parent is restored inside the sandbox", ctx do
      rel = "priv/tools/nested/helper"
      put(ctx.root, rel, "helper")
      File.chmod!(Path.join(ctx.root, rel), 0o644)
      settle(ctx)

      # Moving the whole directory preserves every cached file stat. lstat on the file
      # alone follows the new parent link and would still vouch for the displaced copy:
      # the root's file is untouched, so nothing else sends this sync to the copy.
      parent = Path.join(ctx.sandbox, "priv/tools")
      outside = Path.join(ctx.tmp_dir, "displaced")
      File.rename!(parent, outside)
      File.ln_s!(outside, parent)
      displaced = Path.join(outside, "nested/helper")
      before = File.stat!(displaced, time: :posix)

      assert {:ok, _} = sync(ctx)

      assert File.lstat!(parent).type == :directory
      assert File.read!(Path.join(ctx.sandbox, rel)) == "helper"
      assert File.read!(displaced) == "helper"
      after_sync = File.stat!(displaced, time: :posix)
      assert {after_sync.mode, after_sync.mtime} == {before.mode, before.mtime}
    end

    test "permission changes alter digests of mirrored and overridden files", ctx do
      overrides = %{"lib/a.ex" => {"metamutant", "a"}}

      for rel <- ["priv/helper", "lib/a.ex"] do
        put(ctx.root, rel, "a")
        File.chmod!(Path.join(ctx.root, rel), 0o644)
      end

      original = settle(ctx, overrides)

      mtimes =
        Map.new(original, fn {rel, _digest} ->
          {rel, File.stat!(Path.join(ctx.sandbox, rel), time: :posix).mtime}
        end)

      for mode <- [0o755, 0o600, 0o644] do
        for {rel, _digest} <- original do
          path = Path.join(ctx.root, rel)
          mtime = File.stat!(path, time: :posix).mtime
          File.chmod!(path, mode)
          File.touch!(path, mtime)
        end

        assert {:ok, changed} = sync(ctx, overrides)
        assert digests(ctx) == changed

        for {rel, digest} <- changed do
          assert digest == original[rel] == (mode == 0o644)
          stat = File.stat!(Path.join(ctx.sandbox, rel), time: :posix)
          assert Bitwise.band(stat.mode, 0o7777) == mode
          assert stat.mtime == mtimes[rel]
        end
      end
    end

    test "a file written in the second the last sync began is read again", ctx do
      put(ctx.root, "lib/a.ex", "aaa")
      assert {:ok, original} = sync(ctx)

      # Same size, and an mtime in the second the sync began: only the content tells.
      path = Path.join(ctx.root, "lib/a.ex")
      %File.Stat{mtime: mtime} = File.stat!(path, time: :posix)
      File.write!(path, "bbb")
      File.touch!(path, mtime)

      assert {:ok, digests} = sync(ctx)
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "bbb"
      refute digests["lib/a.ex"] == original["lib/a.ex"]
    end

    test "a sync without a manifest records nothing", %{root: root, sandbox: sandbox} do
      put(root, "lib/a.ex", "a")
      assert :ok = Mirror.sync(root, sandbox, %{}, exclude: ["_build"])
      assert File.read!(Path.join(sandbox, "lib/a.ex")) == "a"
    end
  end

  describe "what is not part of the project" do
    test "another worktree of the project's repository is not mirrored; a submodule is", ctx do
      root = ctx.root
      put(root, ".git/HEAD", "ref: refs/heads/main\n")
      put(root, ".git/worktrees/agent/commondir", "../..\n")
      put(root, ".git/modules/sub/HEAD", "ref: refs/heads/main\n")

      put(root, "lib/a.ex", "a")
      put(root, ".claude/worktrees/agent/.git", "gitdir: #{root}/.git/worktrees/agent\n")
      put(root, ".claude/worktrees/agent/lib/a.ex", "a")
      put(root, "vendor/sub/.git", "gitdir: #{root}/.git/modules/sub\n")
      put(root, "vendor/sub/mix.exs", "sub")

      assert {:ok, digests} =
               Mirror.sync(root, ctx.sandbox, %{},
                 exclude: ["_build", ".git"],
                 manifest: ctx.manifest
               )

      assert Map.keys(digests) |> Enum.sort() ==
               ["lib/a.ex", "vendor/sub/.git", "vendor/sub/mix.exs"]

      refute File.exists?(Path.join(ctx.sandbox, ".claude/worktrees/agent"))
    end

    test "a worktree of the project's repository is known through a linked root", ctx do
      # git writes the physical path into a worktree's `.git` file, whichever spelling the
      # project was reached by.
      root = ctx.root
      put(root, ".git/HEAD", "ref: refs/heads/main\n")
      put(root, ".git/worktrees/agent/commondir", "../..\n")
      put(root, "lib/a.ex", "a")
      put(root, ".claude/worktrees/agent/.git", "gitdir: #{root}/.git/worktrees/agent\n")
      put(root, ".claude/worktrees/agent/lib/a.ex", "a")

      linked = Path.join(ctx.tmp_dir, "linked")
      File.ln_s!(root, linked)

      assert {:ok, digests} =
               Mirror.sync(linked, ctx.sandbox, %{},
                 exclude: ["_build", ".git"],
                 manifest: ctx.manifest
               )

      assert Map.keys(digests) == ["lib/a.ex"]
    end

    test "a worktree of another repository is mirrored: it may be a path dependency", ctx do
      put(ctx.root, ".git/HEAD", "ref: refs/heads/main\n")
      dep = Path.join(ctx.tmp_dir, "my_dep")
      put(dep, ".git/worktrees/branch/commondir", "../..\n")
      put(ctx.root, "vendor/my_dep/.git", "gitdir: #{dep}/.git/worktrees/branch\n")
      put(ctx.root, "vendor/my_dep/mix.exs", "dep")

      assert {:ok, digests} =
               Mirror.sync(ctx.root, ctx.sandbox, %{},
                 exclude: ["_build", ".git"],
                 manifest: ctx.manifest
               )

      assert Map.keys(digests) |> Enum.sort() == ["vendor/my_dep/.git", "vendor/my_dep/mix.exs"]
    end

    test "a submodule of a project that is itself a linked worktree is mirrored", ctx do
      # git keeps such a submodule's repository under the worktree's own git directory, so
      # its path runs through `worktrees/`; only a `commondir` marks a linked worktree.
      repo = Path.join(Path.dirname(ctx.root), "repo")
      put(repo, ".git/worktrees/wt/commondir", "../..\n")
      put(repo, ".git/worktrees/wt/modules/vendor/sub/HEAD", "ref: refs/heads/main\n")

      put(ctx.root, ".git", "gitdir: #{repo}/.git/worktrees/wt\n")
      put(ctx.root, "vendor/sub/.git", "gitdir: #{repo}/.git/worktrees/wt/modules/vendor/sub\n")
      put(ctx.root, "vendor/sub/mix.exs", "sub")

      assert {:ok, digests} =
               Mirror.sync(ctx.root, ctx.sandbox, %{},
                 exclude: ["_build", ".git"],
                 manifest: ctx.manifest
               )

      assert Map.keys(digests) |> Enum.sort() == ["vendor/sub/.git", "vendor/sub/mix.exs"]
    end

    test "a directory tagged as a cache is not mirrored, except under deps", ctx do
      tag = "Signature: 8a477f597d28d172789f06886806bc55\n# a cache\n"
      put(ctx.root, "lib/a.ex", "a")
      put(ctx.root, "cli/target/CACHEDIR.TAG", tag)
      put(ctx.root, "cli/target/debug/build.bin", "bin")
      put(ctx.root, "cli/src/main.rs", "fn main() {}")
      # `deps` itself may be tagged (to keep it out of a backup, say), as well as a dependency.
      put(ctx.root, "deps/CACHEDIR.TAG", tag)
      put(ctx.root, "deps/dep/CACHEDIR.TAG", tag)
      put(ctx.root, "deps/dep/mix.exs", "dep")
      put(ctx.root, "notes/CACHEDIR.TAG", "not the signature")

      assert {:ok, digests} = sync(ctx)

      assert Map.keys(digests) |> Enum.sort() == [
               "cli/src/main.rs",
               "deps/CACHEDIR.TAG",
               "deps/dep/CACHEDIR.TAG",
               "deps/dep/mix.exs",
               "lib/a.ex",
               "notes/CACHEDIR.TAG"
             ]
    end

    test "only a regular file marks a cache or a checkout", ctx do
      tag = Path.join(ctx.tmp_dir, "tag")
      File.write!(tag, "Signature: 8a477f597d28d172789f06886806bc55\n")
      put(ctx.root, "linked/data", "kept")
      File.ln_s!(tag, Path.join(ctx.root, "linked/CACHEDIR.TAG"))

      # Reading either would block the scan.
      for dir <- ["fifo_tag", "fifo_git"], do: put(ctx.root, Path.join(dir, "data"), "kept")
      mkfifo(Path.join(ctx.root, "fifo_tag/CACHEDIR.TAG"))
      mkfifo(Path.join(ctx.root, "fifo_git/.git"))

      assert {:ok, digests} = sync(ctx)

      assert Map.keys(digests) |> Enum.sort() ==
               ["fifo_git/data", "fifo_tag/data", "linked/CACHEDIR.TAG", "linked/data"]
    end
  end
end
