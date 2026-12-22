defmodule Mutare.Transform.RenderTest do
  use ExUnit.Case, async: true

  import Mutare.Test.SourcePatch, only: [assert_patches: 3]

  alias Mutare.AST
  alias Mutare.Transform.Render

  describe "to_source/1" do
    test "literal module names remain atoms in the syntax a macro receives" do
      for source <- [
            ~S|[{:"Elixir.Post", p}]|,
            ~S|{:"Elixir", v}|,
            ~S|%{:"Elixir.Post" => v}|,
            ~S|%{"Elixir.Post": v}|,
            ~S/%{m | "Elixir.Post": v}/,
            ~S|opts(a: 1, "Elixir.Post": v, b: 2)|,
            ~S|[{"Elixir.Post", p}, "Elixir.Post": v]|,
            ~S|{:"\\", v}|,
            ~S|["\\": v]|
          ],
          render <- [&Render.to_source/1, &AST.to_string/1] do
        rendered = source |> AST.parse!() |> render.()
        assert syntax(rendered) == syntax(source), "#{source} became #{rendered}"
      end
    end

    test "quoted charlists stay literal, including non-ASCII text and escaped quotes" do
      for source <- [~S|'é\n'|, ~S|{'a\"b', x}|, ~S|quote do: 'abc'|, "'''\n雪\\n\n'''"],
          render <- [&Render.to_source/1, &AST.to_string/1] do
        rendered = source |> AST.parse!() |> render.()
        assert syntax(rendered) == syntax(source), "#{source} became #{rendered}"
      end
    end

    test "a macro sees the same operators, operands and call arguments" do
      for source <- [
            "!(case x do _ -> false end) and flag",
            "not not (if x do true end) or flag",
            "2 * -(receive do after 0 -> 3 end) + a",
            "-(if x do 1 end)..-(if y do 2 end)//2",
            "^(case x do _ -> 3 end) < field",
            "f.(x) do x end",
            "f.(x, do: x)",
            "for x <- xs, do: x, into: []"
          ],
          render <- [&Render.to_source/1, &AST.to_string/1] do
        rendered = source |> AST.parse!() |> render.()
        assert syntax(rendered) == syntax(source), "#{source} became #{rendered}"
      end
    end

    test "an alias cannot capture an atom key, including beside a generated selector" do
      source = ~S"""
      defmodule Fixture do
        alias Example.Post
        def run(x) do
          {Post, [{:"Elixir.Post", x + 1}], %{"Elixir.Post": x + 2}, opts("Elixir.Post": x + 3)}
        end
        defp opts(values), do: values
      end
      """

      assert [_, _, _] = assert_patches(source, [:arithmetic], run: [5])
    end

    test "unwraps block-wrapped pair keys into valid list entries" do
      assert Render.to_source([{{:__block__, [format: :keyword], [:foo]}, 1}]) == "[foo: 1]"

      assert Render.to_source([{{:__block__, [], [:foo]}, 1}]) == "[foo: 1]"
      assert Render.to_source([{{:__block__, [line: 1], [:foo]}, 1}]) == "[foo: 1]"

      non_atom_key = {:foo, [], nil}

      assert Render.to_source([{{:__block__, [format: :keyword], [non_atom_key]}, 1}]) ==
               "[{foo, 1}]"

      assert Render.to_source([{{:__block__, [], [non_atom_key]}, 1}]) == "[{foo, 1}]"
    end
  end

  defp syntax(source),
    do: source |> Code.string_to_quoted!(emit_warnings: false) |> Sourceror.strip_meta()
end
