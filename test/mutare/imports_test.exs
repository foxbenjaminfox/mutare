defmodule Mutare.ImportsTest do
  use ExUnit.Case, async: true

  alias Mutare.Transform.{Imports, Resolve}

  # Annotate `source` (through the unified resolution walk), then return
  # `%{fun => resolution}` for every bare call, where `resolution` is
  # `{module, :bare | :qualify}` (an imported call), `:kernel_displaced`, or absent (an
  # unresolved local / default-Kernel call) — the contract a mutator reads.
  defp resolved(source) do
    source
    |> Sourceror.parse_string!()
    |> Resolve.annotate()
    |> collect_calls()
  end

  defp collect_calls(ast) do
    {_ast, calls} =
      Macro.prewalk(ast, %{}, fn
        {fun, meta, args} = node, acc when is_atom(fun) and is_list(args) ->
          cond do
            (import_ = Imports.resolved_import(meta)) != nil -> {node, Map.put(acc, fun, import_)}
            Imports.kernel_displaced?(meta) -> {node, Map.put(acc, fun, :kernel_displaced)}
            true -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    calls
  end

  describe "the readers" do
    test "resolved_import/1 returns the stamp or nil" do
      assert Imports.resolved_import(mutare_import: {[:Enum], :bare}) == {[:Enum], :bare}
      assert Imports.resolved_import(line: 1) == nil
      assert Imports.resolved_import(nil) == nil
    end

    test "import_witness/1 returns the compile-time witness or nil" do
      assert Imports.import_witness(mutare_import_witness: {[:Enum], :reject, 2}) ==
               {[:Enum], :reject, 2}

      assert Imports.import_witness(line: 1) == nil
      assert Imports.import_witness(nil) == nil
    end

    test "kernel_displaced?/1 reads the flag, defaulting false" do
      assert Imports.kernel_displaced?(mutare_kernel_displaced: true) == true
      assert Imports.kernel_displaced?(line: 1) == false
      assert Imports.kernel_displaced?(nil) == false
    end
  end

  describe "whole-module import" do
    test "nested statement blocks carry aliases and imports forward within a scope" do
      calls =
        resolved("""
        defmodule M do
          def before(xs), do: reverse(xs)
          ((alias Enum, as: E; :ok); import E)
          def after_block(xs), do: reject(xs, & &1)
          def nested(s) do
            (import String; trim(s))
          end
          def sibling(s), do: upcase(s)
        end
        """)

      refute Map.has_key?(calls, :reverse)
      assert calls[:reject] == {[:Enum], :bare}
      assert {[:String], _} = calls[:trim]
      refute Map.has_key?(calls, :upcase)
    end

    test "a bare call to an exported function resolves to the module (bare rebuild)" do
      calls =
        resolved("""
        defmodule M do
          import Enum
          def f(xs), do: reject(xs, & &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end

    test "a bare call the module does not export is left unresolved (likely a local)" do
      # Enum has no `reject/3`; per Elixir, a coexisting local `reject/3` is legal — so the
      # arity-3 call must NOT be attributed to Enum (it would wrongly fire an arity-blind
      # family). Only the genuine `reject/2` resolves.
      calls =
        resolved("""
        defmodule M do
          import Enum
          def reject(a, b, c), do: {a, b, c}
          def two(xs), do: reject(xs, & &1)
          def three(xs), do: reject(xs, 1, 2)
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end

    test "a same-named local with no import is not resolved" do
      calls =
        resolved("""
        defmodule M do
          def reject(a, b), do: {a, b}
          def f(xs), do: reject(xs, 1)
        end
        """)

      refute Map.has_key?(calls, :reject)
    end

    test "a whole import that is not the sole import qualifies (a sibling could be ambiguous)" do
      # `import Stream, except: [filter: 2]` keeps `Stream.reject` in scope, so a bare swap of
      # `filter`→`reject` would be ambiguous. The whole `import Enum` resolves `filter`, but the
      # rebuild must qualify (not bare) so the swap names the real Enum.
      calls =
        resolved("""
        defmodule M do
          import Stream, except: [filter: 2]
          import Enum
          def f(xs, fun), do: filter(xs, fun)
        end
        """)

      assert calls[:filter] == {[:Enum], :qualify}
    end
  end

  describe "a whole import beside local definitions" do
    # A bare call that both a local definition and an import answer does not compile, so a
    # module defining any name/arity the import provides qualifies its renamed siblings. Each
    # spelling below defines `filter/2` (or might), the sibling a `reject` swap would write.
    for {label, definition} <- [
          {"a def after the call", "def filter(_a, _b), do: :local"},
          {"a defp", "defp filter(_a, _b), do: :local"},
          {"a defmacro", "defmacro filter(_a, _b), do: :local"},
          {"a defguard", "defguard filter(a, b) when a == b"},
          {"a defdelegate", "defdelegate filter(a, b), to: Map, as: :drop"},
          {"defaults reaching the arity", "def filter(_a, _b \\\\ 1, _c \\\\ 2), do: :local"},
          {"a def inside an if", "if true do\n  def filter(_a, _b), do: :local\nend"},
          {"a spliced name",
           "for name <- [:filter] do\n  def unquote(name)(_a, _b), do: :local\nend"},
          {"a spliced argument list",
           "args = Macro.generate_arguments(2, __MODULE__)\n" <>
             "def filter(unquote_splicing(args)), do: :local"}
        ] do
      test "#{label} sharing the import's names qualifies" do
        calls =
          resolved("""
          defmodule M do
            import Enum
            def f(xs, fun), do: reject(xs, fun)
            #{unquote(definition)}
          end
          """)

        assert calls[:reject] == {[:Enum], :qualify}
      end
    end

    test "a local the import does not provide at that arity leaves it bare" do
      calls =
        resolved("""
        defmodule M do
          import Enum
          def f(xs, fun), do: reject(xs, fun)
          def filter(xs), do: xs
          def unrelated(a, b), do: {a, b}
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end

    test "definitions belong to their own module, not to an enclosing or nested one" do
      calls =
        resolved("""
        defmodule Outer do
          import Enum
          def f(xs, fun), do: reject(xs, fun)

          defmodule Inner do
            def filter(_a, _b), do: :local
          end

          defimpl String.Chars do
            def filter(_a, _b), do: :local
            def to_string(_), do: ""
          end
        end

        defmodule Sibling do
          import Enum
          def filter(_a, _b), do: :local

          defmodule Nested do
            def g(xs, fun), do: map(xs, fun)
          end
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
      assert calls[:map] == {[:Enum], :bare}
    end
  end

  describe "bare_sibling?/2" do
    test "a sibling Kernel provides or a special form names is not bare-callable" do
      assert Imports.bare_sibling?(:filter, 2)
      assert Imports.bare_sibling?(:round, 2)
      refute Imports.bare_sibling?(:round, 1)
      refute Imports.bare_sibling?(:max, 2)
      refute Imports.bare_sibling?(:is_integer, 1)
      refute Imports.bare_sibling?(:case, 2)
    end
  end

  describe "selective import (only/except — qualified rebuild)" do
    test "only: lists exact name/arity, resolving them (and only them)" do
      calls =
        resolved("""
        defmodule M do
          import Enum, only: [reject: 2]
          def f(xs), do: reject(xs, & &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :qualify}
    end

    test "except: resolves the module's other exports, not the excepted ones" do
      calls =
        resolved("""
        defmodule M do
          import Enum, except: [reject: 2]
          def keep(xs), do: filter(xs, & &1)
          def gone(xs), do: reject(xs, & &1)
        end
        """)

      assert calls[:filter] == {[:Enum], :qualify}
      refute Map.has_key?(calls, :reject)
    end

    test "an ignored option (warn: false) leaves a whole import" do
      calls =
        resolved("""
        defmodule M do
          import Enum, warn: false
          def f(xs), do: reject(xs, & &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end
  end

  describe "kind filters (only: :functions / :macros)" do
    test "only: :macros resolves a macro export, not a function of the same module" do
      calls =
        resolved("""
        defmodule M do
          import Integer, only: :macros
          def f(n) when is_even(n), do: gcd(n, 2)
        end
        """)

      assert calls[:is_even] == {[:Integer], :qualify}
      refute Map.has_key?(calls, :gcd)
    end

    test "only: :functions resolves a function export, not a macro" do
      calls =
        resolved("""
        defmodule M do
          import Integer, only: :functions
          def f(n) when is_even(n), do: gcd(n, 2)
        end
        """)

      assert calls[:gcd] == {[:Integer], :qualify}
      refute Map.has_key?(calls, :is_even)
    end

    test "only: :sigils resolves nothing (sigils are never attributed) without crashing" do
      # `only: :sigils` becomes a `{:kind, :sigils}` selector; reflection on it is
      # hard-wired to `false` (we never resolve a bare sigil call), so a bare call
      # after it stays unresolved — and crucially the `:sigils` reflection arm must
      # exist (else a FunctionClauseError on the very first lookup).
      calls =
        resolved("""
        defmodule M do
          import String, only: :sigils
          def f(x), do: foo(x)
        end
        """)

      refute Map.has_key?(calls, :foo)
    end
  end

  describe "import on an alias and re-import" do
    test "import of an aliased name resolves through the alias env to the real module" do
      calls =
        resolved("""
        defmodule M do
          alias Enum, as: E
          import E
          def f(xs), do: reject(xs, & &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end

    test "alias and import interleave: an alias rebinds a later import's module" do
      # `import Enum` (the real Enum, captured here); then the *name* `Enum` is rebound to
      # `String`; then `import Enum` imports `String`. Both modules end up imported, so
      # `reject` resolves to the real Enum (String has none) and `split` to String (Enum.split
      # is /2). This only works because aliases and imports fold together, in source order.
      # Two imports are in scope, so the rebuild qualifies (a bare sibling could be ambiguous).
      calls =
        resolved("""
        defmodule M do
          import Enum
          alias String, as: Enum
          import Enum
          def a(xs), do: reject(xs, & &1)
          def b(s), do: split(s)
        end
        """)

      assert calls[:reject] == {[:Enum], :qualify}
      assert calls[:split] == {[:String], :qualify}
    end

    test "a later only: import of the same module replaces the earlier selection" do
      calls =
        resolved("""
        defmodule M do
          import Enum
          import Enum, only: [reject: 2]
          def kept(xs), do: reject(xs, & &1)
          def narrowed(xs), do: map(xs, & &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :qualify}
      refute Map.has_key?(calls, :map)
    end

    test "a later except: subtracts from the prior selection, not from all" do
      # `only [reject, sort]` then `except [reject]` leaves only `sort` — so `reject` is gone
      # *and* `filter` (never in the `only`) must NOT be treated as imported. (The old
      # all-minus-except model would wrongly have resolved `filter` to Enum.)
      calls =
        resolved("""
        defmodule M do
          import Enum, only: [reject: 2, sort: 1]
          import Enum, except: [reject: 2]
          def a(xs), do: sort(xs)
          def b(xs, g), do: reject(xs, g)
          def c(xs, g), do: filter(xs, g)
        end
        """)

      assert calls[:sort] == {[:Enum], :qualify}
      refute Map.has_key?(calls, :reject)
      refute Map.has_key?(calls, :filter)
    end

    test "a later except: of a whole import subtracts (the common all-but-X idiom)" do
      calls =
        resolved("""
        defmodule M do
          import Enum
          import Enum, except: [filter: 2]
          def a(xs, g), do: reject(xs, g)
          def b(xs, g), do: filter(xs, g)
        end
        """)

      assert calls[:reject] == {[:Enum], :qualify}
      refute Map.has_key?(calls, :filter)
    end

    test "a later plain import (only a warn: flag) re-broadens to a whole import" do
      # `import Enum, only: [reject: 2]` then a *plain* `import Enum` (a bare
      # `warn: false` carries no only/except, so it is a whole import) replaces the
      # narrow selection with `:all` — so `map`, absent from the first `only`, is now
      # in scope. This is the `op_from_opts` "neither only nor except ⇒ :all" path.
      calls =
        resolved("""
        defmodule M do
          import Enum, only: [reject: 2]
          import Enum, warn: false
          def b(xs), do: map(xs, & &1)
        end
        """)

      assert calls[:map] == {[:Enum], :bare}
    end
  end

  describe "per-arity resolution" do
    test "only: resolves the listed arity but not a different one" do
      calls =
        resolved("""
        defmodule M do
          import Enum, only: [reject: 2]
          def two(xs), do: reject(xs, & &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :qualify}

      none =
        resolved("""
        defmodule M do
          import Enum, only: [reject: 2]
          def one(xs), do: reject(xs)
        end
        """)

      refute Map.has_key?(none, :reject)
    end

    test "a piped bare call resolves at its effective (one-higher) arity" do
      calls =
        resolved("""
        defmodule M do
          import Enum, only: [reject: 2]
          def f(xs), do: xs |> reject(& &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :qualify}
    end
  end

  describe "a literal of more than 255 elements" do
    # A `%{}`, `{}` or `<<>>` literal is a node with one argument per element, so its argument
    # count is no arity. Each reading of a bare call's provider meets it: the default `Kernel`
    # (`Resolve`), a whole import, and a narrowed `Kernel`.
    elements = fn element -> Enum.map_join(1..256, ", ", element) end

    literals = [
      map: "%{" <> elements.(&"#{&1} => #{&1}") <> "}",
      tuple: "{" <> elements.(&"#{&1}") <> "}",
      binary: "<<" <> elements.(&"#{&1}") <> ">>"
    ]

    scopes = [
      {"the default Kernel", "", %{}},
      {"a whole import", "import Enum", %{reverse: {[:Enum], :bare}}},
      {"a narrowed Kernel", "import Kernel, except: [abs: 1]", %{}}
    ]

    for {form, literal} <- literals, {scope, directive, expected} <- scopes do
      test "a #{form} resolves to nothing under #{scope}" do
        calls =
          resolved("""
          defmodule M do
            #{unquote(directive)}
            def f(xs), do: [reverse(xs), #{unquote(literal)}]
          end
          """)

        assert calls == unquote(Macro.escape(expected))
      end
    end
  end

  describe "lexical scoping" do
    test "an import is textual: it applies only to calls after it" do
      calls =
        resolved("""
        defmodule M do
          def a(xs), do: reject(xs, & &1)
          import Enum
          def b(xs), do: filter(xs, & &1)
        end
        """)

      refute Map.has_key?(calls, :reject)
      assert calls[:filter] == {[:Enum], :bare}
    end

    test "a nested module inherits the enclosing imports" do
      calls =
        resolved("""
        defmodule Outer do
          import Enum
          defmodule Inner do
            def f(xs), do: reject(xs, & &1)
          end
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end

    test "an import inside a nested module does not leak to the outer scope" do
      calls =
        resolved("""
        defmodule Outer do
          defmodule Inner do
            import Enum
          end

          def f(xs), do: reject(xs, & &1)
        end
        """)

      refute Map.has_key?(calls, :reject)
    end

    test "an import inside a function body scopes to the rest of that body" do
      calls =
        resolved("""
        defmodule M do
          def go(xs) do
            import Enum
            reject(xs, & &1)
          end
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end
  end

  describe "Erlang atom-module imports" do
    test "a whole import of an atom module resolves a bare call to the atom (bare rebuild)" do
      calls =
        resolved("""
        defmodule M do
          import :binary
          def f(x), do: split(x, ",")
        end
        """)

      assert calls[:split] == {:binary, :bare}
    end

    test "a selective import of an atom module resolves the listed call (qualified rebuild)" do
      calls =
        resolved("""
        defmodule M do
          import :binary, only: [split: 2]
          def f(x), do: split(x, ",")
        end
        """)

      assert calls[:split] == {:binary, :qualify}
    end
  end

  describe "Kernel displacement" do
    test "a Kernel function excepted from Kernel is marked displaced" do
      calls =
        resolved("""
        defmodule M do
          import Kernel, except: [abs: 1]
          import MyAbs
          def f(x), do: abs(x)
        end
        """)

      assert calls[:abs] == :kernel_displaced
    end

    test "div/rem (operator-named Kernel functions) excepted from Kernel are marked displaced" do
      # `div`/`rem` are *functions* called as `div(a, b)` — not operators like `+` — so excepting
      # them from `Kernel` displaces them like any other bare Kernel call, and the bare-Kernel
      # families (Arithmetic's `div`↔`rem`) then skip the swap. Genuine operator displacement
      # (`import Kernel, except: [+: 2]`) is out of scope, but `div`/`rem` are not operators.
      calls =
        resolved("""
        defmodule M do
          import Kernel, except: [div: 2, rem: 2]
          def f(a, b), do: {div(a, b), rem(a, b)}
        end
        """)

      assert calls[:div] == :kernel_displaced
      assert calls[:rem] == :kernel_displaced
    end

    test "a plain Kernel call is neither resolved nor displaced" do
      calls =
        resolved("""
        defmodule M do
          def f(a, b), do: min(abs(a), b)
        end
        """)

      refute Map.has_key?(calls, :min)
      refute Map.has_key?(calls, :abs)
    end

    test "displacement is precise: only the excepted Kernel names, and macros count too" do
      # `import Kernel, except: [abs: 1, is_nil: 1]` displaces exactly those two —
      # including `is_nil`, which is a Kernel *macro* (so the displacement check must
      # consult `macro_exported?`, not just `function_exported?`). A Kernel function
      # still in scope (`min`) and a plain non-Kernel local (`foo`) are NOT displaced.
      calls =
        resolved("""
        defmodule M do
          import Kernel, except: [abs: 1, is_nil: 1]
          def a(x), do: abs(x)
          def b(x), do: is_nil(x)
          def c(p, q), do: min(p, q)
          def d(x), do: foo(x)
        end
        """)

      assert calls[:abs] == :kernel_displaced
      assert calls[:is_nil] == :kernel_displaced
      refute Map.has_key?(calls, :min)
      refute Map.has_key?(calls, :foo)
    end
  end

  describe "malformed or non-literal import directives (fail safe)" do
    test "options given as a module attribute (not a literal list) are ignored, not crashed" do
      calls =
        resolved("""
        defmodule M do
          @opts [only: [reject: 2]]
          import Enum, @opts
          def f(xs), do: reject(xs, & &1)
        end
        """)

      refute Map.has_key?(calls, :reject)
    end

    test "an atom-module import with attribute options is ignored, not crashed" do
      calls =
        resolved("""
        defmodule M do
          @opts [only: [split: 2]]
          import :binary, @opts
          def f(x), do: split(x, ",")
        end
        """)

      refute Map.has_key?(calls, :split)
    end

    test "a multi-alias import (Foo.{Bar, Baz}) is ignored, not crashed" do
      calls =
        resolved("""
        defmodule M do
          import Foo.{Bar, Baz}
          def f(x), do: bar(x)
        end
        """)

      refute Map.has_key?(calls, :bar)
    end

    test "an import of a non-static module path (__MODULE__.Sub) is ignored, not crashed" do
      # The resolved path is a list containing a non-atom segment, so it is not a
      # valid module key — `module_key?`/`atoms?` must reject it (else `Module.concat`
      # would later crash on the tuple segment).
      calls =
        resolved("""
        defmodule M do
          import __MODULE__.Sub
          def f(x), do: foo(x)
        end
        """)

      refute Map.has_key?(calls, :foo)
    end

    test "a malformed except: value (a bare atom, not a list) is dropped to empty, not crashed" do
      # `except: :foo` can't be parsed into name/arity pairs, so it contributes the
      # empty set — leaving a plain whole import (bare rebuild), never a crash.
      calls =
        resolved("""
        defmodule M do
          import Enum, except: :foo
          def f(xs), do: reject(xs, & &1)
        end
        """)

      assert calls[:reject] == {[:Enum], :bare}
    end

    test "a non-integer arity in only: is dropped (fail safe), not crashed" do
      calls =
        resolved("""
        defmodule M do
          import Enum, only: [reject: bogus]
          def f(xs), do: reject(xs, & &1)
        end
        """)

      refute Map.has_key?(calls, :reject)
    end
  end
end
