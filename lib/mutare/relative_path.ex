defmodule Mutare.RelativePath do
  @moduledoc false
  # The lexical reading of a path relative to a project root, shared by `:test_paths` as the user
  # writes it (`Mutare.Options`) and as Mix reports it (`Mutare.Project.MixEval`), and by the
  # decoder that matches a script Mix names against them (`Mutare.Sandbox.Command.Output`).
  # Lexical on purpose: symlinks are the sandbox's to resolve, against the one root it has.

  @doc """
  `path` with its `.` and `..` components folded away, or `nil` when it is empty, not
  relative, or a `..` climbs above where it starts. A path that folds to nothing is `"."`.

      iex> Mutare.RelativePath.fold("./test//unit/")
      "test/unit"
      iex> Mutare.RelativePath.fold("apps/web/../core/test")
      "apps/core/test"
      iex> Mutare.RelativePath.fold("test/..")
      "."
      iex> Mutare.RelativePath.fold("../sibling")
      nil
      iex> Mutare.RelativePath.fold("/abs/test")
      nil
  """
  @spec fold(String.t()) :: String.t() | nil
  def fold(path) when is_binary(path) do
    if path != "" and Path.type(path) == :relative do
      path
      |> Path.split()
      |> Enum.reduce_while([], fn
        ".", kept -> {:cont, kept}
        "..", [] -> {:halt, nil}
        "..", [_ | kept] -> {:cont, kept}
        part, kept -> {:cont, [part | kept]}
      end)
      |> case do
        nil -> nil
        [] -> "."
        kept -> kept |> Enum.reverse() |> Path.join()
      end
    end
  end

  @doc """
  Whether the folded relative path `path` is `dir` or lies beneath it (`"."` holds everything).

      iex> Mutare.RelativePath.within?("spec/unit/x_test.exs", "spec")
      true
      iex> Mutare.RelativePath.within?("specs/x_test.exs", "spec")
      false
      iex> Mutare.RelativePath.within?("x_test.exs", ".")
      true
  """
  @spec within?(String.t(), String.t()) :: boolean()
  def within?(_path, "."), do: true
  def within?(path, dir), do: List.starts_with?(Path.split(path), Path.split(dir))
end
