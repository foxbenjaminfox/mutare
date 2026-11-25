# `Mutare.Selection.by_file/2` hands each count worker its own file's part of the run's
# selection, and the site filter asks the whole selection. The two must agree on every
# position in the file, or the metamutant emits a different slice than the report shows
# (`Schema.verify_selection!/2` would catch it, but only on a run that hits the case).
defmodule Mutare.SelectionTest do
  use ExUnit.Case, async: true
  use PropCheck

  alias Mutare.Selection

  @files ["lib/a.ex", "lib/b.ex", "lib/c.ex"]
  @lines 1..3
  @columns 1..2

  defp file, do: oneof(@files)
  defp line, do: integer(Enum.min(@lines), Enum.max(@lines))
  defp column, do: integer(Enum.min(@columns), Enum.max(@columns))

  defp entry, do: oneof([{file(), line()}, {file(), line(), column()}])

  defp selection do
    let {whole, lines, within} <-
          {list(file()), list(entry()), oneof([nil, list({file(), line()})])} do
      Selection.new(whole, MapSet.new(lines), within && MapSet.new(within))
    end
  end

  property "each file's part selects exactly what the whole selection selects there" do
    forall selection <- selection() do
      parts = Selection.by_file(selection, @files)

      Enum.zip(@files, parts)
      |> Enum.all?(fn {file, part} ->
        for line <- @lines, column <- @columns do
          whole = Selection.selects?(selection, file, line, column)
          part? = is_nil(part) or Selection.selects?(part, file, line, column)
          whole == part?
        end
        |> Enum.all?()
      end)
    end
  end

  test "a file selected whole with no line filter has no part to ask" do
    selection = Selection.new(["lib/a.ex"], MapSet.new([{"lib/b.ex", 2}]), nil)

    assert [nil, %Selection{}] = Selection.by_file(selection, ["lib/a.ex", "lib/b.ex"])
  end
end
