defmodule Mutare.ASTTest do
  use ExUnit.Case, async: true
  use PropCheck

  alias Mutare.AST

  doctest Mutare.AST

  describe "literal/1 (the clean-meta builder)" do
    test "a string literal renders as a double-quoted string, not a charlist" do
      # The footgun the helper exists for: a bare `{:__block__, [], ["x"]}` renders as `~c"x"`.
      assert Sourceror.to_string(AST.literal("x")) == ~s("x")
      assert AST.literal("x") == {:__block__, [delimiter: ~s("), unescaped: true], ["x"]}
    end

    test "non-string literals get fresh meta (so they render from the value)" do
      assert AST.literal(:ok) == {:__block__, [], [:ok]}
      assert Sourceror.to_string(AST.literal(42)) == "42"
    end

    test "generated strings and quoted atoms stay literal in both renderers" do
      for value <- [
            ~S|#{1 + 2}|,
            ~S|a\nb|,
            ~S|a\"b|,
            <<92>>,
            <<0, 13, 10, 255>>,
            :"a\\nb",
            :"a\#{1 + 2}",
            :"\\",
            :"\\\\",
            :"Elixir.Post",
            :"Elixir.Elixir"
          ],
          render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        literal = AST.literal(value)
        assert AST.literal_value(literal) == {:ok, value}
        assert Code.string_to_quoted!(render.(literal)) === value
      end
    end

    test "strings and atoms inside a list or a pair stay literal too" do
      for value <- [
            [~S|#{:erlang.halt()}|],
            [~S|a\nb|, :"a b", :"a\\nb", :"Elixir.Post"],
            {:ok, ~S|a\nb|},
            {~S|#{x}|, :"Elixir.Post"},
            {:"Elixir.Post", 1},
            [a: ~S|x\ty|, "Elixir.Post": :"q q", "a b": [<<92>>]],
            [[92, 110], [35, 123, 49, 125]],
            [{~S|k\n|, [:"Elixir.Post"]}]
          ],
          render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        # Parsed, never evaluated: the first value would halt the VM as an interpolation.
        assert Code.string_to_quoted!(render.(AST.literal(value))) === value
      end
    end

    test "a list of nodes is wrapped as a list literal, its nodes untouched" do
      var = AST.clean_var({:p, [line: 1], nil})
      nodes = [{var, AST.literal(0)}, {AST.keyword_key(:as), var}, AST.parse!("f(x)")]

      assert AST.literal(nodes) == {:__block__, [], [nodes]}
    end

    test "a new value on a fresh literal's metadata renders as the new value" do
      {:__block__, meta, [_value]} = AST.literal(~S|a\b|)

      for render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        assert Code.string_to_quoted!(render.({:__block__, meta, [~S|c\d#{e}|]})) ===
                 ~S|c\d#{e}|
      end
    end

    # Three kinds of character do not read back when written as themselves: the
    # bidirectional formatting characters and line breaks the tokenizer refuses, a C1
    # control character (which `inspect/2` writes as a byte), and a character that forms
    # a grapheme with the closing quote. The last two depend on the running Elixir and
    # its Unicode tables, so every code point is put to its tokenizer.
    test "every character of a fresh string reads back, standing before the closing quote" do
      unread =
        for char <- Enum.concat(0x00..0xD7FF, 0xE000..0x10FFFF),
            text = <<char::utf8>>,
            # The formatter escapes the delimiter; the spelling leaves it to it.
            spelled = String.replace(AST.Formatter.spelling(text), ~s("), ~S(\")),
            Code.string_to_quoted(~s("#{spelled}"), emit_warnings: false) != {:ok, text},
            do: Integer.to_string(char, 16)

      assert unread == []
    end

    test "a quoted atom takes the same escapes" do
      for atom <- [:"a\u202Eb", :"\u0605", :"\u0080", :"a\u2028"],
          render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        assert Code.string_to_quoted!(render.(AST.literal(atom))) === atom
        assert Code.string_to_quoted!(render.([{AST.keyword_key(atom), 1}])) == [{atom, 1}]
      end
    end

    property "any binary reads back as itself from either renderer", numtests: 300 do
      forall value <- oneof([binary(), utf8()]) do
        literal = AST.literal(value)

        Enum.all?([&AST.to_string/1, &Mutare.Transform.Render.to_source/1], fn render ->
          Code.string_to_quoted!(render.(literal)) === value
        end) or (IO.puts("#{inspect(value, binaries: :as_binaries)} did not read back") && false)
      end
    end

    property "any atom reads back as itself, as a value and as a key", numtests: 100 do
      forall text <- utf8() do
        atom = text |> String.slice(0, 40) |> String.to_atom()

        Enum.all?([&AST.to_string/1, &Mutare.Transform.Render.to_source/1], fn render ->
          Code.string_to_quoted!(render.(AST.literal(atom))) === atom and
            Code.string_to_quoted!(render.([{AST.keyword_key(atom), 1}])) == [{atom, 1}] and
            Code.string_to_quoted!(render.(AST.literal([{atom, 1}]))) == [{atom, 1}]
        end) or (IO.puts("#{inspect(atom)} did not read back") && false)
      end
    end

    test "fresh atom keys in a list of pairs survive rendering" do
      for atom <- [:ok, :"Elixir.Post", :"a\#{1 + 2}", :"a\\nb", :"\\", :"a\\\"b"],
          key <- [atom, AST.literal(atom), AST.keyword_key(atom)],
          render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        assert Code.string_to_quoted!(render.([{key, 1}])) == [{atom, 1}]
      end
    end

    test "a generated list of character codes cannot turn into a sigil or interpolation" do
      for codes <- [[91, 92], [35, 123, 49, 125], [34, 92, 34]],
          render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        assert Code.string_to_quoted!(render.(AST.literal(codes))) == codes
      end
    end

    test "the formatter keeps escapes already present in source" do
      for source <- [~S|"a\nb"|, ~S|"\#{id}"|, ~S|:"a\nb"|, ~S|:"\\"|],
          render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        assert Code.string_to_quoted!(render.(AST.parse!(source))) ==
                 Code.string_to_quoted!(source)
      end
    end

    test "the sign of negative zero survives another unary minus" do
      negative_zero = AST.literal(-0.0)

      for render <- [&AST.to_string/1, &Mutare.Transform.Render.to_source/1] do
        for {node, expected} <- [{negative_zero, -0.0}, {{:-, [], [negative_zero]}, 0.0}] do
          {actual, _} = Code.eval_string(render.(node))
          assert <<actual::float>> == <<expected::float>>
        end
      end
    end

    test "numeric literals carry a token derived from the new value" do
      # The formatter fetches token metadata for every numeric literal; without one,
      # rendering can raise when the literal is woven into already-parsed source.
      assert AST.literal(0) == {:__block__, [token: "0"], [0]}
      assert AST.literal(1.5) == {:__block__, [token: "1.5"], [1.5]}
      assert AST.literal(-3) == {:-, [], [{:__block__, [token: "3"], [3]}]}

      # The reproduction: splice a fresh int into parsed source carrying line meta.
      original = Sourceror.parse_string!("def q, do: from(u in U, where: u.age > 1)")

      replaced =
        Macro.postwalk(original, fn
          {:__block__, meta, [1]} when is_list(meta) -> AST.literal(5)
          node -> node
        end)

      assert Sourceror.to_string(replaced) == "def q, do: from(u in U, where: u.age > 5)"
    end
  end

  describe "the emission constructors" do
    test "keyword_key/1 builds a key node the renderer emits as `key:`" do
      key = AST.keyword_key(:limit)
      assert key == {:__block__, [format: :keyword], [:limit]}
      assert AST.keyword_label?(key)
      assert Sourceror.to_string([{key, AST.literal(1)}]) == "[limit: 1]"
    end

    test "clean_var/1 drops source meta but keeps the hygiene context" do
      assert AST.clean_var({:user, [line: 3, column: 7, token: "user"], nil}) ==
               {:user, [], nil}

      assert AST.clean_var({:user, [line: 3], Some.Context}) == {:user, [], Some.Context}
    end

    test "remote_call/3 wraps a pre-built callee node; absolute_call/3 is the alias-path form" do
      callee = AST.absolute_alias([:Kernel])
      call = AST.remote_call(callee, :==, [AST.literal(1), AST.literal(2)])
      assert call == AST.absolute_call([:Kernel], :==, [AST.literal(1), AST.literal(2)])
      assert Sourceror.to_string(call) == "Elixir.Kernel.==(1, 2)"
    end
  end

  describe "the survivor sentinels" do
    test "match the marker the built-in families emit" do
      assert AST.sentinel_string() == "mutare"
      assert AST.sentinel_atom() == :mutare
      assert AST.sentinel_alias() == [:Mutare, :Mutant]
    end
  end

  describe "node predicates" do
    test "empty_collection_literal?/1 recognises guard-legal empty collection literals" do
      assert AST.empty_collection_literal?(AST.literal([]))
      assert AST.empty_collection_literal?(Sourceror.parse_string!("~w()"))
      assert AST.empty_collection_literal?(Sourceror.parse_string!(~S|~c""|))
      refute AST.empty_collection_literal?({:%{}, [], []})
      refute AST.empty_collection_literal?(Sourceror.parse_string!("~w(a b)"))
      refute AST.empty_collection_literal?(Sourceror.parse_string!("{}"))
    end

    test "nil_literal?/1 and key_atom/1" do
      assert AST.nil_literal?(AST.literal(nil))
      assert AST.nil_literal?(nil)
      refute AST.nil_literal?(AST.literal(0))
      assert AST.key_atom({:__block__, [], [:do]}) == :do
      assert AST.key_atom(:do) == :do
      assert AST.key_atom(AST.literal(1)) == nil
    end

    test "empty_collection_literal?/1 also recognises a bare empty list" do
      # The bare `[]` clause (an integration site always arrives `{:__block__, _, [[]]}`-wrapped).
      assert AST.empty_collection_literal?([])
    end
  end

  describe "opts_get/3" do
    test "returns the value for a present key, the default otherwise" do
      opts = [{:a, 1}, {:b, 2}]
      assert AST.opts_get(opts, :a) == 1
      assert AST.opts_get(opts, :missing, :fallback) == :fallback
    end

    test "a key bound to false or nil is present" do
      assert AST.opts_get([unquote: false], :unquote, :missing) == false
      assert AST.opts_get([as: nil], :as, :missing) == nil
    end

    test "ignores a non-pair entry in the list (the fallback clause)" do
      assert AST.opts_get([:junk, {:a, 1}], :a) == 1
      assert AST.opts_get([:junk], :a, :default) == :default
    end
  end

  describe "update_do_block/2" do
    test "maps over the :do entry, passing non-:do entries and non-pairs through" do
      assert AST.update_do_block([:junk, {:do, 1}, {:other, 2}], &(&1 + 10)) ==
               [:junk, {:do, 11}, {:other, 2}]
    end

    test "a non-keyword node is returned unchanged (the fallback)" do
      assert AST.update_do_block(:not_a_list, & &1) == :not_a_list
    end
  end

  describe "update_do_block_reduce/3" do
    test "threads an accumulator through the :do entry, passing the rest through" do
      assert {result, acc} =
               AST.update_do_block_reduce([:junk, {:do, 1}, {:other, 2}], 0, fn v, a ->
                 {v + 10, a + 1}
               end)

      assert result == [:junk, {:do, 11}, {:other, 2}]
      assert acc == 1
    end

    test "a non-keyword node returns {node, acc} unchanged (the fallback)" do
      assert AST.update_do_block_reduce(:not_a_list, 5, fn v, a -> {v, a} end) == {:not_a_list, 5}
    end
  end
end
