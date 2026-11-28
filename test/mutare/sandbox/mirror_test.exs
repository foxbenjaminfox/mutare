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

  defp sync(%{root: root, sandbox: sandbox, manifest: manifest}, overrides \\ %{}) do
    Mirror.sync(root, sandbox, overrides, exclude: ["_build"], manifest: manifest)
  end

  # Back-date every file under `root`, so a sync made now is more than a second after each
  # was written and its manifest may vouch for them.
  defp age(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true), File.regular?(path) do
      File.touch!(path, System.os_time(:second) - 10)
    end
  end

  describe "the manifest" do
    test "records the digest of every source, an overridden one's of its origin", ctx do
      put(ctx.root, "lib/a.ex", "a")
      put(ctx.root, "test/a_test.exs", "t")

      assert {:ok, digests} = sync(ctx, %{"lib/a.ex" => {"generated", "a"}})

      assert digests == %{
               "lib/a.ex" => :crypto.hash(:sha256, "a"),
               "test/a_test.exs" => :crypto.hash(:sha256, "t")
             }

      assert Mirror.digests(ctx.manifest) == digests
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "generated"
    end

    test "an override is recorded by the bytes it was generated from, not the root's", ctx do
      # The scan read "old" and generated the override from it; the file has been edited since.
      put(ctx.root, "lib/a.ex", "new")

      assert {:ok, digests} = sync(ctx, %{"lib/a.ex" => {"metamutant of old", "old"}})
      assert digests["lib/a.ex"] == :crypto.hash(:sha256, "old")
    end

    test "an override whose source the root no longer holds is recorded by its origin", ctx do
      # The scan read lib/a.ex; it was deleted before the sandbox was materialised.
      put(ctx.root, "test/a_test.exs", "t")

      assert {:ok, digests} =
               sync(ctx, %{
                 "lib/a.ex" => {"metamutant of a", "a"},
                 "test/bootstrap.exs" => {"generated", :generated}
               })

      assert digests == %{
               "lib/a.ex" => :crypto.hash(:sha256, "a"),
               "test/a_test.exs" => :crypto.hash(:sha256, "t")
             }

      assert Mirror.digests(ctx.manifest) == digests
    end

    test "a file the last sync overrode is mirrored again, even when its copy is gone", ctx do
      put(ctx.root, "lib/a.ex", "a")
      age(ctx.root)
      assert {:ok, _} = sync(ctx, %{"lib/a.ex" => {"generated", "a"}})

      File.rm!(Path.join(ctx.sandbox, "lib/a.ex"))
      assert {:ok, _} = sync(ctx)

      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "a"
    end

    test "a sandbox copy rewritten in the second the last sync began is restored", ctx do
      put(ctx.root, "priv/data", "aaa")
      age(ctx.root)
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

    test "a later sync does not read an aged file nothing touched", ctx do
      put(ctx.root, "lib/a.ex", "a")
      age(ctx.root)
      assert {:ok, digests} = sync(ctx)

      # The copy the sync wrote is as young as the sync, so the next sync reads the file once
      # more and records the copy's stat once it has aged.
      age(ctx.sandbox)
      assert {:ok, ^digests} = sync(ctx)

      # Unreadable now, so a sync that read it would raise. The size, mtime and inode stay
      # as they were (`File.chmod!/2` resets the mtime, so it is put back).
      path = Path.join(ctx.root, "lib/a.ex")
      %File.Stat{mtime: mtime} = File.stat!(path, time: :posix)
      File.chmod!(path, 0o000)
      File.touch!(path, mtime)
      on_exit(fn -> File.chmod(path, 0o644) end)

      assert {:ok, ^digests} = sync(ctx)
    end

    test "a later sync mirrors an edit to an aged file", ctx do
      put(ctx.root, "lib/a.ex", "old")
      age(ctx.root)
      assert {:ok, _} = sync(ctx)

      put(ctx.root, "lib/a.ex", "new content")
      assert {:ok, digests} = sync(ctx)

      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "new content"
      assert digests["lib/a.ex"] == :crypto.hash(:sha256, "new content")
    end

    test "a later sync restores a sandbox copy something else changed", ctx do
      put(ctx.root, "priv/data.json", "{}")
      age(ctx.root)
      assert {:ok, _} = sync(ctx)

      File.write!(Path.join(ctx.sandbox, "priv/data.json"), "{\"written by a test\": 1}")
      assert {:ok, _} = sync(ctx)

      assert File.read!(Path.join(ctx.sandbox, "priv/data.json")) == "{}"
    end

    test "a file written in the second the last sync began is read again", ctx do
      put(ctx.root, "lib/a.ex", "aaa")
      assert {:ok, _} = sync(ctx)

      # Same size, and an mtime in the second the sync began: only the content tells.
      path = Path.join(ctx.root, "lib/a.ex")
      %File.Stat{mtime: mtime} = File.stat!(path, time: :posix)
      File.write!(path, "bbb")
      File.touch!(path, mtime)

      assert {:ok, digests} = sync(ctx)
      assert File.read!(Path.join(ctx.sandbox, "lib/a.ex")) == "bbb"
      assert digests["lib/a.ex"] == :crypto.hash(:sha256, "bbb")
    end

    test "a sync without a manifest records nothing", %{root: root, sandbox: sandbox} do
      put(root, "lib/a.ex", "a")
      assert :ok = Mirror.sync(root, sandbox, %{}, exclude: ["_build"])
      assert File.read!(Path.join(sandbox, "lib/a.ex")) == "a"
    end
  end

  describe "what is not part of the project" do
    test "another linked worktree is not mirrored; a submodule is", ctx do
      repo = Path.join(Path.dirname(ctx.root), "repo")
      put(repo, ".git/worktrees/agent/commondir", "../..\n")
      put(repo, ".git/modules/sub/HEAD", "ref: refs/heads/main\n")

      put(ctx.root, "lib/a.ex", "a")
      put(ctx.root, ".claude/worktrees/agent/.git", "gitdir: #{repo}/.git/worktrees/agent\n")
      put(ctx.root, ".claude/worktrees/agent/lib/a.ex", "a")
      put(ctx.root, "vendor/sub/.git", "gitdir: #{repo}/.git/modules/sub\n")
      put(ctx.root, "vendor/sub/mix.exs", "sub")

      assert {:ok, digests} = sync(ctx)

      assert Map.keys(digests) |> Enum.sort() ==
               ["lib/a.ex", "vendor/sub/.git", "vendor/sub/mix.exs"]

      refute File.exists?(Path.join(ctx.sandbox, ".claude/worktrees/agent"))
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
      put(ctx.root, "deps/dep/CACHEDIR.TAG", tag)
      put(ctx.root, "deps/dep/mix.exs", "dep")
      put(ctx.root, "notes/CACHEDIR.TAG", "not the signature")

      assert {:ok, digests} = sync(ctx)

      assert Map.keys(digests) |> Enum.sort() == [
               "cli/src/main.rs",
               "deps/dep/CACHEDIR.TAG",
               "deps/dep/mix.exs",
               "lib/a.ex",
               "notes/CACHEDIR.TAG"
             ]
    end
  end
end
