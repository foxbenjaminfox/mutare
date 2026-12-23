defmodule Mutare.Transform.ParseTest do
  use ExUnit.Case, async: true

  alias Mutare.Transform
  alias Mutare.Transform.Parsed

  @source "defmodule A do\n  def f(x), do: x + 1\nend\n"

  test "a source that parses comes back with its tree, and counts as the source does" do
    assert {:ok, %Parsed{source: @source} = parsed} = Transform.parse(@source)

    opts = [mutators: [:arithmetic], file: "lib/a.ex"]
    assert Transform.count_report(parsed, opts) == Transform.count_report(@source, opts)
    assert Transform.count_report(parsed, opts).mutants > 0
  end

  for {name, source, exception} <- [
        {"a mismatched delimiter", "defmodule M do\n  def ( oops\nend\n",
         MismatchedDelimiterError},
        {"a syntax error", "x = %{a: }\n", SyntaxError},
        {"a missing terminator", "[1, 2", TokenMissingError},
        {"bytes that are not UTF-8", <<"x = ", 0xFF>>, UnicodeConversionError}
      ] do
    test "#{name} is returned, not raised" do
      assert {:error, %unquote(exception){}} = Transform.parse(unquote(source))
    end
  end
end
