defmodule Mutare.Sandbox.PathsTest do
  use ExUnit.Case, async: true

  alias Mutare.Sandbox.Paths

  @moduletag :tmp_dir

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
