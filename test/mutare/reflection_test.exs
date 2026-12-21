defmodule Mutare.ReflectionTest do
  use ExUnit.Case, async: true

  alias Mutare.Reflection

  describe "defines?/4" do
    test "reads a function, a macro, or either" do
      assert Reflection.defines?(Kernel, :abs, 1, :functions)
      refute Reflection.defines?(Kernel, :abs, 1, :macros)
      assert Reflection.defines?(Kernel, :abs, 1, :any)

      assert Reflection.defines?(Kernel, :if, 2, :macros)
      refute Reflection.defines?(Kernel, :if, 2, :functions)
      assert Reflection.defines?(Kernel, :if, 2, :any)

      refute Reflection.defines?(Kernel, :abs, 2, :any)
    end

    # A node's argument count passes 255 where it is a literal's element count, and
    # `macro_exported?/3` has no clause there.
    test "answers false past the largest arity" do
      for kind <- [:functions, :macros, :any], count <- [255, 256, 100_000] do
        refute Reflection.defines?(Kernel, :%{}, count, kind)
      end
    end
  end
end
