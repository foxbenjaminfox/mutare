defmodule Mutare.TransformCaptureTest do
  # Mutation of `&Mod.fun/N` reference captures (a call *value*): the same call families
  # that match a written call match the capture, via re-capture (rename/removal). Split
  # from transform_test.exs.
  use ExUnit.Case, async: true

  # Transforms and selects outside `Mutare.Test`'s helpers, so every process that does
  # takes this module execution's private selection key first.
  setup {Mutare.Test, :isolate_selector}
  import Mutare.Test.Metamutant

  alias Mutare.Site

  describe "capture mutation (a `&Mod.fun/N` reference is a call value)" do
    alias Mutare.Selector

    test "a remote capture is renamed, kept in capture form (&String.first/1 → &String.last/1)" do
      source = "defmodule Cap do\n  def f(l), do: Enum.map(l, &String.first/1)\nend\n"

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.StringCall]
        )

      assert [
               %Site{
                 mutator: :string_call,
                 kind: :in_place,
                 original_code: "&String.first/1",
                 mutated_code: "&String.last/1"
               }
             ] = sites

      # Baseline branch is the *verbatim* capture (a real external fun — identity preserved),
      # the mutant a re-built capture (not an eta-expanded `fn`).
      assert meta =~ "&String.first/1"
      assert meta =~ "&String.last/1"
      assert {:ok, _} = Code.string_to_quoted(meta)
    end

    test "a transparent-transform capture earns a removal (&String.upcase/1 → &Function.identity/1)" do
      source = "defmodule Cap do\n  def f(l), do: Enum.map(l, &String.upcase/1)\nend\n"

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.CallRemoval]
        )

      # Removal of an arity-1 capture is the named, alias-proof identity capture.
      assert [
               %Site{
                 mutator: :call_removal,
                 original_code: "&String.upcase/1",
                 mutated_code: "&Elixir.Function.identity/1"
               }
             ] = sites
    end

    test "an arity-N removal becomes the arity-N first-arg projection (no named identity/N)" do
      source = "defmodule Cap do\n  def f(l), do: Enum.map(l, &String.slice/3)\nend\n"

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.CallRemoval]
        )

      assert [%Site{mutator: :call_removal, original_code: "&String.slice/3"} = site] = sites
      assert site.mutated_code == "fn mutare_capture_arg, _, _ -> mutare_capture_arg end"
      assert {:ok, _} = Code.string_to_quoted(meta)
    end

    test "an Erlang-atom-module capture resolves and mutates (&:string.trim/1)" do
      source = "defmodule Cap do\n  def f(l), do: Enum.map(l, &:string.trim/1)\nend\n"

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.CallRemoval]
        )

      assert [
               %Site{
                 mutator: :call_removal,
                 original_code: "&:string.trim/1",
                 mutated_code: "&Elixir.Function.identity/1"
               }
             ] = sites
    end

    test "an aliased capture resolves through the alias and keeps the written alias in the diff" do
      source =
        "defmodule Cap do\n  alias String, as: S\n  def f(l), do: Enum.map(l, &S.first/1)\nend\n"

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.StringCall]
        )

      assert [
               %Site{
                 mutator: :string_call,
                 original_code: "&S.first/1",
                 mutated_code: "&S.last/1"
               }
             ] =
               sites
    end

    test "a whole-imported bare capture is renamed and kept bare" do
      source = """
      defmodule Cap do
        import Enum
        def f(l), do: Enum.map(l, &filter/2)
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.Collection]
        )

      assert [
               %Site{
                 mutator: :collection,
                 original_code: "&filter/2",
                 mutated_code: "&reject/2"
               }
             ] = sites

      assert meta =~ "&filter/2"
      assert meta =~ "&reject/2"
      assert_compiles(meta)
    end

    test "a whole-imported bare capture witnesses a renamed bare sibling" do
      %{metamutant: meta, sites: sites, dispatch_var: var} =
        Mutare.Transform.transform_string_with_sites(
          """
          defmodule HiddenCaptureRejectReplacement do
            def reject(xs, fun), do: Enum.map(xs, fun)

            defmacro __using__(_) do
              quote do
                import Enum, except: [reject: 2]
                import HiddenCaptureRejectReplacement, only: [reject: 2]
              end
            end
          end

          defmodule CapHiddenRejectReplacement do
            import Enum
            use HiddenCaptureRejectReplacement

            def f(l), do: Enum.map(l, &filter/2)
          end
          """,
          mutators: [Mutare.Mutators.Collection]
        )

      assert [
               %Site{
                 mutator: :collection,
                 original_code: "&filter/2",
                 mutated_code: "&reject/2"
               } = site
             ] = sites

      assert meta =~ "import Elixir.Enum, only: [filter: 2]"
      assert meta =~ "import Elixir.Enum, only: [reject: 2]"

      stderr =
        compile_error_output(
          meta,
          ["reject/2", "Enum", "HiddenCaptureRejectReplacement"],
          "lib/hidden_capture_reject_replacement.ex"
        )

      assert Mutare.Poison.ids(stderr, %{"lib/hidden_capture_reject_replacement.ex" => meta}, %{
               "lib/hidden_capture_reject_replacement.ex" => var
             }) ==
               MapSet.new([site.id])
    end

    test "a selectively-imported bare capture qualifies a renamed sibling" do
      source = """
      defmodule Cap do
        import Enum, only: [filter: 2]
        def f(l), do: Enum.map(l, &filter/2)
      end
      """

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.Collection]
        )

      assert [
               %Site{
                 mutator: :collection,
                 original_code: "&filter/2",
                 mutated_code: "&Elixir.Enum.reject/2"
               }
             ] = sites
    end

    test "a bare imported transparent-transform capture earns a removal" do
      source = """
      defmodule Cap do
        import String, only: [upcase: 1]
        def f, do: &upcase/1
      end
      """

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.CallRemoval]
        )

      assert [
               %Site{
                 mutator: :call_removal,
                 original_code: "&upcase/1",
                 mutated_code: "&Elixir.Function.identity/1"
               }
             ] = sites
    end

    test "a bare local capture is still pruned (no import stamp to resolve it)" do
      source =
        "defmodule Cap do\n  def f(l), do: Enum.map(l, &local/1)\n  def local(x), do: x\nend\n"

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source, mutators: Mutare.Mutators.all())

      # No site mutates the capture *itself* (the enclosing `Enum.map(...)` still mutates,
      # so check the capture form exactly, not as a substring).
      refute Enum.any?(sites, &(&1.original_code == "&local/1"))
    end

    test "a capture in a module-level scaffold is inert (compile-time, mutant 0), runtime captures still mutate" do
      # The `for` generator runs once at compile time with mutant 0 active, so a selector
      # wrapping the scaffold's own `&String.first/1` could never activate or record coverage
      # at test time — it would only mint an inert no-coverage mutant. The capture must stay
      # raw there, while a capture in an ordinary `def` body (`:runtime`) still mutates.
      source = """
      defmodule ScaffoldCap do
        for _fun <- [&String.first/1] do
          def generated, do: :ok
        end

        def runtime_cap, do: &String.first/1
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.StringCall]
        )

      # The scaffold's capture renders verbatim — not wrapped in a selector. Only the runtime
      # `def runtime_cap` capture is a site (without the context guard both would be).
      assert meta =~ "for _fun <- [&String.first/1] do"
      assert [%Site{mutator: :string_call, original_code: "&String.first/1"}] = sites
      assert_compiles(meta)
    end

    test "an arity-changing family can't re-capture, so it leaves the capture alone" do
      # CollectionArity *drops* an argument — the output reuses fewer args, so it is not
      # re-capturable at the original arity and is dropped. A same-arity swap it can express
      # (`Enum.sort/1` → `Enum.reverse/1`) *is* re-captured, so assert against a drop-only case.
      source = "defmodule Cap do\n  def f(l), do: Enum.map(l, &Enum.take/2)\nend\n"

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.CollectionArity]
        )

      refute Enum.any?(sites, &(&1.original_code == "&Enum.take/2"))
    end

    test "runtime: baseline keeps the verbatim capture's identity; the mutant is a real external fun" do
      source = "defmodule Mutare.CaptureRuntimeFixture do\n  def fun, do: &String.first/1\nend\n"

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.StringCall]
        )

      # Bind the module from the compile result (not a literal) so the compiler can't
      # constant-fold a reference to a not-yet-defined module into an "undefined" warning.
      [{mod, _}] = assert_compiles(meta)
      site = Enum.find(sites, &(&1.mutator == :string_call))

      Selector.put(Selector.baseline())
      base = mod.fun()
      # External funs compare by MFA, so the mutant-0 value is *equal* to a hand-written
      # capture — `==` / map-key / MapSet identity is preserved at baseline.
      assert base == (&String.first/1)
      assert base.("hi") == "h"

      Selector.put(site.id)
      mutant = mod.fun()
      # A real external fun (`&String.last/1`), not an eta-expanded `fn`: it compares equal to
      # the hand-written swap and unequal to the original, and behaves like String.last.
      assert mutant == (&String.last/1)
      refute mutant == (&String.first/1)
      assert mutant.("hi") == "i"
    after
      Selector.put(Selector.baseline())
    end
  end

  describe "expression captures (`&(… &1 … &2 …)`): the body is ordinary runtime code" do
    alias Mutare.Selector

    test "an operator in the capture body is mutated (`&(&1 && &2)` → `&(&1 || &2)`)" do
      # Distinct from a `&Mod.fun/N` *reference* capture (above): an expression capture's
      # body is not a call value, so it does not route through `Captures.offer`. It falls
      # through to ordinary `:runtime` analysis, and the `&&` is offered to Logical like any
      # other body operator.
      source = "defmodule Cap do\n  def both, do: &(&1 && &2)\nend\n"

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source, mutators: [Mutare.Mutators.Logical])

      assert [
               %Site{
                 mutator: :logical,
                 kind: :in_place,
                 original_form: :&&,
                 mutated_form: :||,
                 original_code: "&1 && &2",
                 mutated_code: "&1 || &2"
               }
             ] = sites

      assert_compiles(meta)
    end

    test "the woven selector lands *inside* the capture and compiles + activates at runtime" do
      # The in-place selector `case` is hoisted into the `&(…)` body — an unusual construct
      # that `Code.string_to_quoted` (parse-only) would wave through but a real compile must
      # validate. Prove the capture still produces a working 2-arity fun: the baseline keeps
      # `&&` semantics (short-circuit on a falsy LHS) and flipping the mutant swaps to `||`.
      source = "defmodule Mutare.CaptureBodyFixture do\n  def both, do: &(&1 && &2)\nend\n"

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source, mutators: [Mutare.Mutators.Logical])

      # Bind the module from the compile result (not a literal) so the compiler can't fold a
      # reference to a not-yet-defined module into an "undefined" warning.
      [{mod, _}] = assert_compiles(meta)
      site = Enum.find(sites, &(&1.mutator == :logical))

      Selector.put(Selector.baseline())
      base = mod.both()
      assert base.(true, :x) == :x
      # `&&` short-circuits on a falsy LHS, returning it unevaluated.
      assert base.(nil, :x) == nil

      Selector.put(site.id)
      mutant = mod.both()
      # `||` returns the truthy RHS where `&&` returned the falsy LHS — a real behaviour change.
      assert mutant.(nil, :x) == :x
      assert mutant.(false, nil) == nil
    after
      Selector.put(Selector.baseline())
    end

    test "a binding-escaping if condition folds its hoist into the condition (no block under &)" do
      # `&if(v = pos(&1), do: v, else: neg(&1))`: the ordinary hoist would deliver
      # `(v = pos(&1); if …)` — a `__block__` as the *direct* capture argument, the one
      # expression position Elixir rejects ("block expressions are not allowed inside the
      # capture operator &"), sinking the single compile. Under `&` the hoists fold into
      # the condition instead — `if((v = pos(&1); <sel>), do: …)` — a legal nested
      # position with identical semantics, and the decision mutant is still delivered.
      source = """
      defmodule Mutare.CaptureHoistFixture do
        def go(list), do: Enum.map(list, &if(v = pos(&1), do: v, else: neg(&1)))
        def pos(x), do: x + 1
        def neg(x), do: x - 1
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # The decision pair is delivered, ranged on the original condition, binding kept.
      assert Enum.map(sites, &{&1.original_code, &1.mutated_code}) ==
               [{"v = pos(&1)", "(v = pos(&1); true)"}, {"v = pos(&1)", "(v = pos(&1); false)"}]

      # It compiles (the whole point), and the capture still works: the baseline keeps
      # the original semantics and flipping the forced-`false` mutant takes the else branch.
      [{mod, _}] = assert_compiles(meta)

      Selector.put(Selector.baseline())
      assert mod.go([1, -5]) == [2, -4]

      false_site = Enum.find(sites, &(&1.mutated_code =~ "; false)"))
      Selector.put(false_site.id)
      assert mod.go([1, -5]) == [0, -6]
    after
      Selector.put(Selector.baseline())
    end

    test "a refutable-pattern hoist (temp + whole match) also folds under &, and compiles" do
      # The refutable shape lifts `tmp = {:ok, v} = fetch(&1)`, which folds into the
      # condition, preserving the MatchError-on-non-match semantics.
      source = """
      defmodule Mutare.CaptureHoistRefutableFixture do
        def go(list), do: Enum.map(list, &if({:ok, v} = fetch(&1), do: v, else: :none))
        def fetch(x), do: {:ok, x}
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # The condition holds the capture's only placeholder, and the reported replacement
      # keeps it with the match, so the patch is still a capture: nothing is restated as a
      # `fn` (`Mutare.Transform.Analyze.CaptureForm`).
      assert Enum.map(sites, &{&1.original_code, &1.mutated_code}) ==
               [
                 {"{:ok, v} = fetch(&1)", "({:ok, v} = fetch(&1); true)"},
                 {"{:ok, v} = fetch(&1)", "({:ok, v} = fetch(&1); false)"}
               ]

      [{mod, _}] = assert_compiles(meta)
      Selector.put(Selector.baseline())
      assert mod.go([1, 2]) == [1, 2]
    after
      Selector.put(Selector.baseline())
    end

    test "a hoist *nested* in the capture body (not the direct argument) stays a statement hoist" do
      # Only the direct capture argument rejects a block; a hoisted `if` sitting as a call
      # argument under `&` is legal as-is and keeps the ordinary statement-hoist delivery.
      source = """
      defmodule Mutare.CaptureNestedHoistFixture do
        def go(list), do: Enum.map(list, &pos(if(v = fetch(&1), do: v, else: 0)))
        def pos(x), do: x + 1
        def fetch(x), do: x
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert Enum.any?(sites, &(&1.mutator == :if_condition))
      assert_compiles(meta)
    end

    test "numbered placeholders (`&1`/`&2`) are never mutated as integer literals" do
      # `&1`/`&2` carry a *bare* integer index, not a `{:__block__, _, [n]}` literal node, so
      # the literal families never see them. A body of only placeholders yields no literal
      # site; a real adjacent literal still mutates. This disambiguation is what keeps a
      # capture from being corrupted into an invalid `&0` or a wrong-position `&2`.
      lit = [Mutare.Mutators.IntegerLiteral]

      %{sites: placeholder_only} =
        Mutare.Transform.transform_string_with_sites(
          "defmodule C do\n  def f, do: &(&1 + &2)\nend\n",
          mutators: lit
        )

      assert placeholder_only == []

      %{sites: with_literal} =
        Mutare.Transform.transform_string_with_sites(
          "defmodule C do\n  def f, do: &(&1 + 1)\nend\n",
          mutators: lit
        )

      # Only the standalone `1` mutates (succ `2`, and zero/pred deduped to `0`); the
      # placeholder's `1` contributes nothing. Were it mutated too we would see four sites.
      assert with_literal |> Enum.map(& &1.mutated_code) |> Enum.sort() == ["0", "2"]
    end
  end

  describe "a construct whose delivery records coverage ahead of it, directly under `&`" do
    # `ClauseGuardEmit`, `ReceiveClauseEmit`, `FnClauseEmit` and `RescueEmit` deliver
    # `(<coverage record>; <construct>)`, and a capture's direct argument is the one
    # expression position that takes no block — the metamutant did not compile. Each site
    # is checked against its source patch, which also compiles the metamutant and runs the
    # invariant checks over it (every mutant with a branch and a record the manifest reads).
    import Mutare.Test.SourcePatch, only: [assert_patches: 3]

    #
    # A guard mutant that removes a placeholder's last mention is reported over the whole
    # capture, as a `fn` (`Mutare.Transform.Analyze.CaptureForm`); those patches run here too.
    @guards [:relational, :conditional, :guard_drop]

    defp captured(capture, mutators \\ @guards) do
      source = """
      defmodule Fixture do
        def run(a, b), do: (#{capture}).(a, b)
        def boom(x) when is_integer(x), do: throw(x)
        def boom(x) when is_atom(x), do: raise(ArgumentError, "atom")
        def boom(x), do: hd(x)
      end
      """

      calls =
        for a <- [{:ok, 5}, {:ok, 1}, :error, 5, 1, [5, 1, 3], :atom, []],
            b <- [3, 0],
            do: {:run, [a, b]}

      assert_patches(source, mutators, calls)
    end

    test "the reported shape: a guarded `with` clause, its guard reading a placeholder" do
      assert [_, _] = captured("&with({:ok, v} when v > &2 <- &1, do: v)", [:relational])
    end

    test "the capture as a return tail and as an argument, under every default family" do
      # A whole-node candidate (the tail's `ReturnValue`) puts its selector around the
      # capture, not in it; the sequence under the `&` is still there to re-deliver.
      source = """
      defmodule Mutare.CapturedWithFixture do
        def tail(), do: &with({:ok, v} when v > &2 <- &1, do: v)
        def each(xs, y), do: Enum.map(xs, &with({:ok, v} when v > y <- &1, do: v))
      end
      """

      %{metamutant: meta, sites: sites} = Mutare.Transform.transform_string_with_sites(source, [])
      assert Enum.any?(sites, &(&1.mutator == :return_value and &1.original_code =~ ~r/^&with/))
      assert_compiles(meta)
    end

    test "a guarded `with` clause" do
      assert [_ | _] = captured("&with({:ok, v} when v > &2 <- &1, do: v)")
    end

    test "a guarded `with` clause, written with a do block" do
      assert [_ | _] = captured("&with {:ok, v} when v > &2 <- &1 do\n      v\n    end")
    end

    test "a guarded `with` else clause" do
      assert [_ | _] =
               captured("&with({:ok, v} <- &1, do: v, else: (e when e > &2 -> e; _ -> :none))")
    end

    test "a guarded `for` generator, and a guarded `reduce:` clause" do
      assert [_ | _] = captured("&for(v when v > &2 <- List.wrap(&1), do: v)")

      assert [_ | _] =
               captured(
                 "&for(v <- List.wrap(&1), reduce: &2, do: (acc when acc > 3 -> acc; acc -> acc + 1))"
               )
    end

    test "a guarded `try` catch clause, and a guarded `try` else clause" do
      assert [_ | _] =
               captured(
                 "&try(do: boom(&1), catch: (v when v > &2 -> v; _ -> :low), rescue: (_ -> :raised))"
               )

      assert [_ | _] =
               captured(
                 "&try(do: &1, rescue: (_ -> :raised), else: (v when v > &2 -> v; _ -> :low))"
               )
    end

    test "a `receive` with a guarded clause" do
      assert [_ | _] =
               captured(
                 "&receive(do: ({:never_sent, v} when v > &2 -> v), after: (0 -> {:none, &1}))"
               )
    end

    test "a `try` whose rescue clause is narrowed" do
      assert [_ | _] =
               captured(
                 "&try(do: boom(&1), rescue: (e in [ArgumentError, KeyError] -> {e.__struct__, &2}), catch: (v -> v))",
                 [:rescue_type]
               )
    end

    test "the record is the subject of a one-clause case, and the manifest still reads both" do
      source = """
      defmodule Fixture do
        def build(), do: {:built, &with({:ok, v} when v > &2 <- &1, do: v)}
      end
      """

      %{metamutant: meta, sites: [first | _] = sites, dispatch_var: var} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.Relational]
        )

      # Inside the closure, so reaching the construct is recorded at each call of it.
      assert meta =~ ~r/&case \(case .*:mutare_cov\.hit\(\[1, 2\]\).*end\) do\s+_ ->\s+with\(/s

      # A poisoned guard alternative is still blamed on its own mutant.
      manifest = Mutare.Manifest.from_source(meta, var)
      lines = String.split(meta, "\n")
      line = 1 + Enum.find_index(lines, &(&1 =~ first.mutated_code))
      assert Mutare.Manifest.ids_at_line(manifest, line) == [first.id]
      assert Enum.map(sites, & &1.id) == [1, 2]
    end
  end
end
