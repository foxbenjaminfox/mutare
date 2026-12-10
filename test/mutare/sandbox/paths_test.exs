defmodule Mutare.Sandbox.PathsTest do
  use ExUnit.Case, async: true

  alias Mutare.Sandbox.Paths

  @moduletag :tmp_dir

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
