defmodule Mutare.SourcePatchParensTest do
  # A site's range covers the node, not the parentheses written around it: the text a Site
  # renders never includes them, so a patch over the wider span shows a different program from
  # the mutant that ran (`Mutare.Transform.NodeRange`). Checked against real patches.
  use ExUnit.Case, async: true

  import Mutare.Test.SourcePatch

  test "a clause declaring a default can remain after a drop but cannot itself be dropped" do
    source = ~S"""
    defmodule Fixture do
      def f(0, x \\ 1), do: x
      def f(_, x), do: x + 10
    end
    """

    assert [%{line: 3}] =
             assert_patches(source, [:clause_drop], f: [0], f: [1], f: [0, 5], f: [1, 5])
  end

  test "a dropped clause takes the semicolon after it when a statement follows on its line" do
    source =
      "defmodule Fixture do\n  def g, do: 0; def f(1), do: 1; def f(x), do: x; def h, do: 3\nend"

    assert [first, second] = assert_patches(source, [:clause_drop], g: [], f: [1], f: [2], h: [])

    assert patch(source, first) ==
             "defmodule Fixture do\n  def g, do: 0;  def f(x), do: x; def h, do: 3\nend"

    assert patch(source, second) ==
             "defmodule Fixture do\n  def g, do: 0; def f(1), do: 1;  def h, do: 3\nend"
  end

  test "a parenthesized operand keeps its parentheses" do
    source = """
    defmodule Fixture do
      def run(a, b, c), do: (a + b) * c
    end
    """

    sites = assert_patches(source, [:arithmetic], run: [2, 3, 4])
    assert patch(source, Enum.find(sites, &(&1.original_code == "a + b"))) =~ "(a - b) * c"
  end

  test "a capture's body keeps the parentheses the capture requires" do
    source = """
    defmodule Fixture do
      def run(xs), do: Enum.reject(xs, &(&1 > 2))
    end
    """

    assert [_ | _] = assert_patches(source, [:relational, :integer], run: [[1, 2, 3]])
  end

  test "doubled, padded and multi-line parentheses" do
    source = """
    defmodule Fixture do
      def run(a, b, c) do
        x = ((a + b)) * c
        y = ( a + b ) * c

        z =
          (a +
             b) * c

        {x, y, z, -(a + b)}
      end
    end
    """

    sites = assert_patches(source, [:arithmetic], run: [2, 3, 4])

    # Every layer stays: a range stopping one layer short would still patch to a correct
    # program, so behaviour alone cannot tell.
    patched = patch(source, Enum.find(sites, &(&1.line == 3 and &1.original_code == "a + b")))
    assert patched =~ "x = ((a - b)) * c"
  end

  test "a mutant that lowers an operator's precedence is patched as the program that ran" do
    source = """
    defmodule Fixture do
      def run(a, b, c), do: a - b * c
    end
    """

    assert [_ | _] = assert_patches(source, [:arithmetic], run: [20, 3, 4])
  end

  test "a node that begins with a call on a parenthesized callee starts at that parenthesis" do
    # Sourceror ranges `(callee).(args)` from *inside* the callee's parentheses, and so every
    # node that begins with one: a whole-expression replacement would leave the `(` behind.
    source = """
    defmodule Fixture do
      def run(a) do
        if a > 0 do
          (fn x -> x + a end).(1) |> Integer.to_string()
        else
          (&(&1 * a)).(2) + 1
        end
      end
    end
    """

    sites = assert_patches(source, [:return_value, :arithmetic], run: [3], run: [-3])

    whole = Enum.find(sites, &(&1.mutator == :return_value and &1.original_code =~ "|>"))
    assert patch(source, whole) =~ ~r/do\n\s+(nil|:mutare|"")\n\s+else/
  end

  test "a node that ends with a parenthesized operand ends at that parenthesis" do
    source = """
    defmodule Fixture do
      def run(a) do
        if 0 == (if a > 0, do: 0, else: 1) do
          -(a + 1)
        else
          a * (a - 1)
        end
      end
    end
    """

    assert [_ | _] =
             assert_patches(source, [:relational, :conditional, :arithmetic, :return_value],
               run: [3],
               run: [-3]
             )
  end

  test "a comparison includes the parentheses around each negated operand" do
    source = ~S"""
    defmodule Fixture do
      def run(a, b), do: (!a) == (!b)
      def prefix(a, b), do: ( not a ) == b
      def membership(a, b), do: (a not in [b]) == false
      def multiline(a, b), do: ( # ignore this (
        !a
      ) == (!b)
    end
    """

    sites =
      assert_patches(source, [:conditional],
        run: [true, false],
        prefix: [false, true],
        membership: [1, 2],
        multiline: [false, true]
      )

    assert Enum.any?(sites, &(patch(source, &1) =~ "def run(a, b), do: true"))
  end

  test "a call with no closing token ends where its last argument ends" do
    # `abs (x)` and `Keyword.get [a: x], :a, (0)` have no `)` of their own: the node ends at
    # its last argument's. A range that stops inside it leaves that `)` behind (`nil)`).
    for {body, mutators} <- [
          {"abs (x)", [:return_value]},
          {"Keyword.get [a: x], :a, (0)", [:return_value]},
          {"x + abs (x)", [:arithmetic]},
          {"hd [abs (x)]", [:return_value, :call_removal]},
          {"Keyword.get([a: x], :a) |> Kernel.+(1) |> max (0)", [:return_value, :arithmetic]}
        ] do
      source = "defmodule Fixture do\n  def f(x), do: #{body}\n  def g, do: 1\nend"
      assert [_ | _] = assert_patches(source, mutators, f: [2], f: [-3], g: [])
    end
  end

  test "a literal that spans lines, and a node it ends, are patched over exactly their text" do
    # Sourceror counts such a literal's end column from where it started: the patch took
    # what followed it on its last line (`"" x`), or the line break after it. A replacement
    # that holds one must not have the literal's own lines indented with the rest.
    for {body, mutators} <- [
          {~s|"abc\n  de" <> to_string(x)|, [:string, :operand_swap]},
          {~s|case x do\n      2 -> "x\ny\\"z"\n      _ -> "z"\n    end|, [:string]},
          {~s|x + String.length "a\n\#{x}b\nc"|, [:string, :arithmetic]},
          {~s|x + String.length ~s(a\n  b\\))|, [:arithmetic]},
          {~s|x + String.length """\n      a\#{x}\n      """|, [:string, :arithmetic]},
          {~s|x + (case x do\n      2 -> "p\n  q"\n      _ -> "r"\n    end \|> String.length())|,
           [:arithmetic]},
          {~s|g = fn (a, b) -> "\#{a}\n" <> "\n\#{b}" end\n    g.(x, 1)|, [:string]}
        ] do
      source = "defmodule Fixture do\n  def f(x) do\n    #{body}\n  end\nend"
      assert [_ | _] = assert_patches(source, mutators, f: [2], f: [-3])
    end
  end

  test "a parenthesized call that is a statement keeps both its parentheses" do
    for {body, mutators} <- [
          {"(abs(x))", [:return_value]},
          {"(abs x)", [:return_value]},
          {"(Kernel.abs(x))", [:return_value]},
          {"(abs(x))\n    x + 1", [:call_removal, :arithmetic]},
          {"(abs(x)); x + 1", [:call_removal]}
        ] do
      source = "defmodule Fixture do\n  def f(x) do\n    #{body}\n  end\nend"
      assert [_ | _] = assert_patches(source, mutators, f: [2], f: [-3])
    end
  end

  test "a dropped clause in parentheses of its own leaves them, and the `;` after them" do
    source = "defmodule Fixture do\n  (def f(1), do: 1); def f(x), do: x\nend"
    assert [first, _] = assert_patches(source, [:clause_drop], f: [1], f: [2])
    assert patch(source, first) == "defmodule Fixture do\n  (); def f(x), do: x\nend"
  end

  test "a bitstring that ends a clause body stops at its `>>`" do
    # Sourceror ranges a `<<…>>` carrying `end_of_expression` meta one column too far — over
    # the line break, so the patch joined the next clause onto this one.
    source = """
    defmodule Fixture do
      def run(a) do
        cond do
          a -> <<0>>
          true -> <<1, 2>>
        end
      end
    end
    """

    sites = assert_patches(source, [:bitstring, :integer], run: [true], run: [false])
    assert Enum.any?(sites, &(&1.mutator == :bitstring))
  end

  describe "a replacement that needs parentheses where it lands gets them" do
    test "an operand that binds looser than the expression it replaces" do
      # `!(a == b)` → `a == b`: bare beside `|>` it would read `a == (b |> …)`.
      source = """
      defmodule Fixture do
        def run(a, b) do
          piped = !(a == b) |> to_string()
          compared = !(a == b) == b
          {piped, compared, to_string(a + b) <> "!"}
        end
      end
      """

      sites = assert_patches(source, [:logical, :call_removal], run: [1, 1], run: [1, 2])

      piped = Enum.find(sites, &(&1.mutator == :logical and &1.line == 3))
      assert piped.mutated_code == "(a == b)"
      assert patch(source, piped) =~ "piped = (a == b) |> to_string()"
    end

    test "a do-block call the user parenthesized, in the head of a block call" do
      source = """
      defmodule Fixture do
        def run(a) do
          case 1 +
                 (if a > 0 do
                    1
                  else
                    2
                  end) do
            2 -> :two
            _ -> :other
          end
        end
      end
      """

      # The parentheses stay where they were written, around the call.
      sites = assert_patches(source, [:arithmetic], run: [3], run: [-3])
      assert Enum.any?(sites, &(&1.mutated_code =~ ~r/\A1 -\s+\(/))
    end

    test "a remote do-block call the user parenthesized, in the head of a block call" do
      source = """
      defmodule Fixture do
        def run(a) do
          case 1 +
                 (Kernel.if a > 0 do
                    1
                  else
                    2
                  end) do
            2 -> :two
            _ -> :other
          end
        end
      end
      """

      # The parentheses stay where they were written, around the call.
      sites = assert_patches(source, [:arithmetic], run: [3], run: [-3])
      assert Enum.any?(sites, &(&1.mutated_code =~ ~r/\A1 -\s+\(/))
    end

    test "a do-block call the user parenthesized, under an operator in such a head" do
      source = """
      defmodule Fixture do
        def run(a) do
          with w <-
                 (if a > 0 do
                    1
                  else
                    2
                  end) + (a + 0) do
            w
          end
        end
      end
      """

      assert [_ | _] = assert_patches(source, [:arithmetic], run: [3], run: [-3])
    end

    test "a do-block call the user parenthesized, in a clause head; a clause body needs nothing" do
      source = """
      defmodule Fixture do
        def run(a) do
          cond do
            1 +
                (if a > 0 do
                   1
                 else
                   2
                 end) == 2 ->
              !(a == 3)

            true ->
              -a
          end
        end
      end
      """

      sites = assert_patches(source, [:arithmetic, :logical], run: [3], run: [-3])
      assert "a == 3" in Enum.map(sites, & &1.mutated_code)
    end

    test "a do-block call whose parentheses went with the operator around it" do
      source = """
      defmodule Fixture do
        def run(a) do
          if !(if a > 0 do
                 true
               else
                 false
               end) do
            :no
          else
            :yes
          end
        end
      end
      """

      assert [_ | _] = assert_patches(source, [:logical], run: [3], run: [-3])
    end

    test "a keyword `do:` call the user parenthesized, ending an argument others follow" do
      # Bare, its `do:` and `else:` would be read with the arguments after them.
      for operand <- [
            "-(if a > 0, do: 10, else: 20)",
            "-(with v <- a, do: v)",
            "!(for v <- [a], do: v)"
          ] do
        source = """
        defmodule Fixture do
          def keep(kept, rest), do: {kept, rest}
          def run(a), do: keep(a > #{operand}, a)
        end
        """

        sites = assert_patches(source, [:relational], run: [3], run: [-30])

        whole = Enum.filter(sites, &(&1.original_code == "a > #{operand}"))
        assert Enum.map(whole, & &1.mutated_code) == ["a >= #{operand}", "a < #{operand}"]
      end
    end

    test "a keyword `do:` call whose parentheses went with the operator around it" do
      source = """
      defmodule Fixture do
        def keep(kept, rest), do: {kept, rest}
        def run(a), do: keep(!(if a > 0, do: true, else: false), a)
      end
      """

      sites = assert_patches(source, [:logical], run: [3], run: [-3])
      assert Enum.map(sites, & &1.mutated_code) == ["(if a > 0, do: true, else: false)"]
    end

    test "a pinned keyword `do:` call, as a query macro's argument holds one" do
      # A pin is legal only where a macro takes it, so the patch is checked as text: it is
      # the source with the operator changed, and nothing else.
      for call <- ["if true, do: 10, else: 20", "with {:ok, v} <- p, do: v", "for v <- xs, do: v"] do
        source = """
        defmodule Fixture do
          def run(p, xs), do: keep(xs, p.views > ^(#{call}), limit: 1)
        end
        """

        Mutare.Test.isolate_selector()

        sites =
          Mutare.Test.Metamutant.family_sites(source, [Mutare.Mutators.Relational], :relational)

        assert Enum.map(sites, &patch(source, &1)) == [
                 String.replace(source, "p.views >", "p.views >="),
                 String.replace(source, "p.views >", "p.views <")
               ]

        assert Enum.all?(sites, &(&1.original_code == "p.views > ^(#{call})"))
      end
    end

    test "a call the renderer closes itself keeps no parentheses of the user's" do
      source = """
      defmodule Fixture do
        def run(a), do: (max a, 2) > a
      end
      """

      sites = assert_patches(source, [:relational], run: [3], run: [1])
      assert "max(a, 2) >= a" in Enum.map(sites, & &1.mutated_code)
    end

    test "a multi-expression block whose parentheses went with a negation" do
      source = """
      defmodule Fixture do
        def identity(value), do: value
        def run(t, b), do: identity(!(t = b; b))
      end
      """

      sites = assert_patches(source, [:logical], run: [true, false], run: [false, true])
      assert Enum.any?(sites, &(&1.mutated_code == "(t = b; b)"))
    end

    test "a negative literal under a written minus" do
      source = """
      defmodule Fixture do
        def run(a), do: {-0.75 * a, a - 0.75}
      end
      """

      sites = assert_patches(source, [:float], run: [2])

      under_minus = Enum.filter(sites, &(&1.mutated_code =~ "-0.25"))
      assert Enum.map(under_minus, & &1.mutated_code) == ["(-0.25)", "-0.25"]
    end

    test "a unary minus applies to the selector alone, leaving the addition outside" do
      source = """
      defmodule Fixture do
        def run(a), do: -3 + a
      end
      """

      assert [_ | _] = assert_patches(source, [:integer], run: [2])
    end

    test "negating a selector keeps the following connective outside the negation" do
      source = """
      defmodule Fixture do
        def run(flag), do: {!false and flag, not false and flag}
      end
      """

      assert [_, _] = assert_patches(source, [:boolean], run: [false], run: [true])
    end

    test "an arithmetic replacement preserves a unary minus over a written case" do
      source = """
      defmodule Fixture do
        def run(a), do: -(case a do 1 -> 1; _ -> 3 end) + a
      end
      """

      sites = assert_patches(source, [:arithmetic], run: [1], run: [2])
      # Both renderers can agree on the wrong grouping. The replacement must compute
      # (-3) - 2, even when read outside the surrounding function.
      swap = Enum.find(sites, &("-" in &1.variant))
      assert {-5, _bindings} = Code.eval_string(swap.mutated_code, a: 2)
    end

    test "and nothing else does: an operand under a unary operator that reads the same" do
      source = """
      defmodule Fixture do
        def run(a), do: {-7, !a}
      end
      """

      sites = assert_patches(source, [:integer], run: [true])
      assert "8" in Enum.map(sites, & &1.mutated_code)
      refute Enum.any?(sites, &String.starts_with?(&1.mutated_code, "("))
    end

    test "and nothing else does: a statement, an argument, a slot already parenthesized" do
      source = """
      defmodule Fixture do
        def run(a, b) do
          x = !(a == b)
          y = Enum.max([!(a == b), (a - b) * 0])
          !(x == y)
        end
      end
      """

      sites = assert_patches(source, [:logical, :arithmetic, :integer], run: [1, 1], run: [1, 2])

      codes = Enum.map(sites, & &1.mutated_code)
      assert "a == b" in codes and "x == y" in codes and "a + b" in codes
      refute Enum.any?(codes, &(&1 in ["(a == b)", "(x == y)", "(a + b)", "(-1)"]))
      assert Enum.any?(sites, &(&1.mutated_code == "-1"))
    end
  end

  test "a parenthesized pipe" do
    source = """
    defmodule Fixture do
      import Mutare.Test.PipeSyntaxDSL
      def run(n), do: (n |> plus(1)) * 2
    end
    """

    assert [_ | _] =
             assert_patches(source, [Mutare.Test.PipeSyntaxMutator, :integer, :arithmetic],
               run: [5]
             )
  end
end
