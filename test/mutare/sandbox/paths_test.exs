defmodule Mutare.Sandbox.PathsTest do
  use ExUnit.Case, async: true
  use PropCheck

  alias Mutare.Sandbox.Paths

  @moduletag :tmp_dir

  # The OS is the oracle for `resolve/1`: generated symbolic links among real directories,
  # and a generated path among them that a shell is asked to follow. A link's target and
  # the path are written in the same few words, so links lead through links, and `.` and
  # `..` come before and after them. Quick enough for the fast loop, so untagged.
  @dirs ~w(a b a/a a/b b/a b/b)
  @link_names ~w(l m n)

  # The words of a path or a link's target. A link's name is the rarer word: each one
  # written must lead somewhere for the OS to follow the whole path.
  defp words do
    let n <- integer(1, 5) do
      vector(n, frequency([{3, oneof(~w(a b ..))}, {1, oneof(["." | @link_names])}]))
    end
  end

  # Every real directory may hold a link of every name, so that a link's name written in a
  # path or a target mostly finds one: its target is written relative to its directory, or
  # absolute from the root of the tree.
  @slots for dir <- ["." | @dirs], name <- @link_names, do: {dir, name}

  defp links do
    target = frequency([{1, nil}, {3, {oneof([:relative, :absolute]), words()}}])

    let targets <- vector(length(@slots), target) do
      for {{dir, name}, {kind, words}} <- Enum.zip(@slots, targets), do: {dir, name, kind, words}
    end
  end

  # Several paths for one set of links: links cost more to write than a path does to follow,
  # and only two paths in five lead anywhere. A list, so that a failure shrinks to one path.
  defp paths, do: resize(10, non_empty(list(words())))

  property "resolve/1 reaches the directory the OS reaches, through any chain of links",
           [numtests: 150],
           %{tmp_dir: root} do
    shell = shell()
    # Made once: only the links differ between cases, and making and removing the
    # directories for each took most of the property's time.
    for dir <- @dirs, do: File.mkdir_p!(Path.join(root, dir))

    # A list, not a tuple: PropCheck takes a failing pair for a parallel state-machine
    # run, and its report of the counterexample then raises.
    forall [links, paths] <- [links(), paths()] do
      outcomes =
        with_links(root, links, fn ->
          for words <- paths,
              path = Path.join([root | words]),
              {:ok, real} <- [os_resolve(shell, path)] do
            {real, Paths.resolve(path), Paths.resolve(Path.join(path, "new/x"))}
          end
        end)

      # A path the OS cannot follow (a dangling link, a loop) has no oracle.
      implies outcomes != [] do
        Enum.all?(outcomes, fn {real, resolved, beyond} ->
          # What does not exist yet is joined as written, below what does.
          resolved == real and beyond == Path.join(real, "new/x")
        end)
      end
    end
  end

  defp with_links(root, links, fun) do
    for {dir, name, kind, target} <- links do
      target = if kind == :absolute, do: Path.join([root | target]), else: Path.join(target)
      File.ln_s!(target, Path.join([root, dir, name]))
    end

    try do
      fun.()
    after
      for {dir, name, _kind, _target} <- links, do: File.rm!(Path.join([root, dir, name]))
    end
  end

  # One shell for the whole property, answering a path a line: a process per case costs
  # more than the rest of the case together. `cd -P` hands the path to `chdir(2)` unedited,
  # where a plain `cd` would first cancel each `..` against the word before it. An empty
  # line says the path leads nowhere.
  @follow ~S"""
  while IFS= read -r path; do (cd -P -- "$path" 2>/dev/null && pwd -P) || echo; done
  """

  defp shell do
    Port.open({:spawn_executable, System.find_executable("sh")}, [
      :binary,
      {:line, 8192},
      args: ["-c", @follow]
    ])
  end

  defp os_resolve(shell, path) do
    Port.command(shell, [path, "\n"])

    receive do
      {^shell, {:data, {:eol, ""}}} -> :error
      {^shell, {:data, {:eol, real}}} -> {:ok, real}
    after
      5_000 -> raise "the shell did not answer for #{path}"
    end
  end

  test "a link target takes .. from the directory its preceding link reached", %{tmp_dir: base} do
    File.mkdir_p!(Path.join(base, "real/inside"))
    project = Path.join(base, "real/parent")
    File.mkdir_p!(project)
    File.ln_s!("real/inside", Path.join(base, "sub"))
    File.ln_s!("sub/../parent", Path.join(base, "relative"))
    File.ln_s!(Path.join(base, "sub/../parent"), Path.join(base, "absolute"))

    for path <- ["relative", "absolute", "sub/../parent"] do
      sandbox = Path.join([base, path, "sandbox"])
      assert Paths.resolve(sandbox) == Path.join(Paths.resolve(project), "sandbox")

      assert_raise ArgumentError, ~r/inside the project root/, fn ->
        Paths.validate!(project, sandbox)
      end
    end
  end

  test "resolve/1 spells a path as a VM started there reports its working directory", %{
    tmp_dir: tmp_dir
  } do
    real = Path.join(tmp_dir, "real")
    File.mkdir_p!(Path.join(real, "sandbox"))
    File.ln_s!(real, Path.join(tmp_dir, "absolute"))
    File.ln_s!("real", Path.join(tmp_dir, "relative"))

    {cwd, 0} =
      System.cmd("elixir", ["-e", "IO.write(File.cwd!())"],
        cd: Path.join(tmp_dir, "absolute/sandbox")
      )

    assert Paths.resolve(Path.join(tmp_dir, "absolute/sandbox")) == cwd
    assert Paths.resolve(Path.join(tmp_dir, "relative/sandbox")) == cwd
    # A component that does not exist yet is joined as written.
    assert Paths.resolve(Path.join(tmp_dir, "relative/sandbox/new/x")) == Path.join(cwd, "new/x")
  end
end
