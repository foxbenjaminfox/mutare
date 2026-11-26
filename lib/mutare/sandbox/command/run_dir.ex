defmodule Mutare.Sandbox.Command.RunDir do
  @moduledoc """
  A directory private to one mutant's `mix test`, holding the files its run options name
  (`Mutare.Sandbox.Command.FailureWitness`, `Mutare.Sandbox.Command.TestNames`).

  They live outside the sandbox, so neither mode's materialisation ever sees them, and so in
  the system temporary directory, which other users of the machine can write. A name there
  that no other run of Mutare picks can still be one another user has taken: a file or a
  link planted at it would be truncated or followed by a write, or read back as this run's
  evidence. So `with_dir/1` creates the directory exclusively — `mkdir` fails on any
  existing entry, a link included, and follows none — makes it the user's alone, and
  removes it with what the run left in it.
  """

  @doc """
  Call `fun` with a fresh private directory, removed, with its contents, once `fun` returns
  or raises.
  """
  @spec with_dir((Path.t() -> result)) :: result when result: term()
  def with_dir(fun) do
    dir = create!()

    try do
      fun.(dir)
    after
      File.rm_rf(dir)
    end
  end

  defp create! do
    dir =
      Path.join(
        System.tmp_dir!(),
        "mutare_run_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    case File.mkdir(dir) do
      :ok ->
        File.chmod!(dir, 0o700)
        # Under a umask that lets others write, the directory was theirs to fill until the
        # chmod; anything in it now is not this run's.
        [] = File.ls!(dir)
        dir

      {:error, :eexist} ->
        create!()
    end
  end
end
