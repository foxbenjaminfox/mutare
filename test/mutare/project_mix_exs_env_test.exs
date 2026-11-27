defmodule Mutare.ProjectMixExsEnvTest do
  # Not async: `MIX_EXS` is VM-wide, and every `Project.resolve/2` that leaves out
  # `:project_file` reads it.
  use ExUnit.Case, async: false

  alias Mutare.Project

  setup do
    saved = System.get_env("MIX_EXS")

    on_exit(fn ->
      if saved, do: System.put_env("MIX_EXS", saved), else: System.delete_env("MIX_EXS")
    end)
  end

  test "a resolve that leaves out :project_file reads MIX_EXS, as Mix does" do
    %{project: project} = Mutare.Test.Project.build(:project_file_env, %{})
    File.rename!(Path.join(project, "mix.exs"), Path.join(project, "mix.ci.exs"))

    System.put_env("MIX_EXS", "mix.ci.exs")
    assert Project.resolve(project).project_file == "mix.ci.exs"

    # An explicit option wins, `nil` included.
    assert Project.resolve(project, project_file: nil).project_file == nil
    assert Project.resolve(project, project_file: "other.exs").project_file == "other.exs"

    System.delete_env("MIX_EXS")
    assert Project.resolve(project).project_file == nil
  end
end
