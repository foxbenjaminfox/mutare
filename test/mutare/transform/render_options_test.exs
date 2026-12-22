defmodule Mutare.Transform.RenderOptionsTest do
  use ExUnit.Case, async: true

  import Mutare.Test.SourcePatch, only: [assert_patches: 3]

  test "an ordinary call can take two do options in the same keyword list" do
    source = """
    defmodule Fixture do
      def run(x), do: options(do: x, do: x + 1)
      defp options(opts), do: opts
    end
    """

    assert [_ | _] = assert_patches(source, [:arithmetic], run: [4])
  end

  test "the order of a comprehension's options is observable in a quote" do
    source = """
    defmodule Fixture do
      def run(x) do
        {:for, _, [_, opts]} = quote do: for(n <- [1], do: n, into: [])
        {Keyword.keys(opts), x + 1}
      end
    end
    """

    assert [_ | _] = assert_patches(source, [:arithmetic], run: [4])
  end

  test "an anonymous call keeps the function and its positional argument in both spellings" do
    for call <- ["f.(x, do: x + 1)", "f.(x) do x + 1 end"] do
      source = """
      defmodule Fixture do
        def run(x) do
          f = fn value, opts -> {value, opts} end
          #{call}
        end
      end
      """

      assert [_ | _] = assert_patches(source, [:arithmetic], run: [4])
    end
  end

  test "an anonymous call can take just a do option containing a function" do
    source = """
    defmodule Fixture do
      def run(x) do
        f = fn [do: fun] -> fun.(x) end
        f.(do: fn n -> n + 1 end)
      end
    end
    """

    assert [_ | _] = assert_patches(source, [:arithmetic], run: [4])
  end
end
