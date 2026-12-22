defmodule Mutare.TransformBindingHoistTest do
  # Context routing for a condition that binds a variable escaping into the body:
  # cond-clause pruning and if/unless hoisting (the binding lifted so the decision can be
  # delivered). Split from transform_test.exs.
  use ExUnit.Case, async: true

  # Transforms and selects outside `Mutare.Test`'s helpers, so every process that does
  # takes this module execution's private selection key first.
  setup {Mutare.Test, :isolate_selector}
  import Mutare.Test.Metamutant

  alias Mutare.Site
  alias Mutare.Transform.Analyze.Conditions

  # Pin context-routing probes to the two operator-swap families (stable site counts).
  @probe [Mutare.Mutators.Arithmetic, Mutare.Mutators.Relational]

  describe "a condition that binds a variable escaping into the body" do
    # A binding made in an `if`/`unless`/`cond` condition (`(name = f()) != nil`)
    # *leaks* into the clause body. The in-place selector is a `case`, which would
    # scope that binding to one branch — leaving the body's reference unbound, a hard
    # compile error independent of the active mutant. So a node that is an *ancestor*
    # of the binding gets no in-place mutant, while binding-free siblings and the body
    # still mutate. (Regression: `mix mutare` on `Mutare.Transform.Aliases`.)
    @binding [
      Mutare.Mutators.Relational,
      Mutare.Mutators.Conditional,
      Mutare.Mutators.IfCondition,
      Mutare.Mutators.MapKeyword
    ]

    test "a cond clause's binding condition is left un-wrapped; siblings and the body still mutate" do
      source = """
      defmodule Bind do
        def f(opts, env) do
          cond do
            length(opts) > 0 -> env
            (name = Keyword.get(opts, :n)) != nil -> Map.put(env, name, 1)
            true -> env
          end
        end
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source, mutators: @binding)

      # The binding condition yields no site (any selector would trap `name`).
      refute Enum.any?(sites, &(&1.original_code =~ "name = Keyword"))
      # The binding-free sibling condition still mutates (Relational + Conditional).
      assert Enum.any?(sites, &(&1.original_code == "length(opts) > 0"))
      # The binding clause's body still mutates (MapKeyword put → put_new/…).
      assert Enum.any?(sites, &(&1.mutator == :map_keyword))
      # The metamutant compiles — the whole point.
      assert_compiles(meta)
    end

    test "an if condition with a nested binding is hoisted, not pruned (cond can't be)" do
      # Unlike `cond` (above), an `if`/`unless` condition is evaluated once and
      # unconditionally, so the binding is *hoisted* out and the now-binding-free
      # condition carries the decision (see the dedicated hoist describe below). The
      # decision diff is ranged on the original condition and keeps its binding.
      source = """
      defmodule BindIf do
        def f(opts, env) do
          if (name = Keyword.get(opts, :n)) != nil do
            Map.put(env, name, 1)
          else
            env
          end
        end
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source, mutators: @binding)

      assert Enum.filter(sites, &(&1.mutator == :if_condition))
             |> Enum.map(&{&1.original_code, &1.mutated_code}) ==
               [
                 {"(name = Keyword.get(opts, :n)) != nil",
                  "(name = Keyword.get(opts, :n); true)"},
                 {"(name = Keyword.get(opts, :n)) != nil",
                  "(name = Keyword.get(opts, :n); false)"}
               ]

      assert Enum.any?(sites, &(&1.mutator == :map_keyword))
      assert_compiles(meta)
    end

    test "a binding isolated inside a closure does not suppress the surrounding condition" do
      # The `fn` scopes `y`, so it never reaches the cond body — the surrounding
      # `Enum.any?(...)` condition is still a normal boolean decision and mutates.
      source = """
      defmodule BindClosure do
        def f(xs) do
          cond do
            Enum.any?(xs, fn x -> (y = abs(x)) > 0 end) -> :hit
            true -> :miss
          end
        end
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert Enum.any?(sites, &(&1.mutator == :if_condition))
      assert_compiles(meta)
    end

    test "an if condition with a closure is a plain decision (the fn's binding is isolated)" do
      # A closure in an `if`/`unless` condition is common real code. Unlike the `cond`
      # above, an `if` condition runs the hoist analysis (`escaping_binding?`), which
      # must treat the `fn`'s internals as isolated — its `y` never escapes to the body
      # — so the condition stays a plain boolean decision (neither hoisted nor pruned)
      # and the metamutant compiles. (The `cond` path never reaches this clause; without
      # this case the if-hoist path's binding-isolating-form handling is untested.)
      source = """
      defmodule IfClosure do
        def f(xs) do
          if Enum.any?(xs, fn x -> (y = abs(x)) > 0 end) do
            :hit
          else
            :miss
          end
        end
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # The whole condition gets the IfCondition true/false pair — not hoisted, not pruned.
      assert Enum.map(sites, &{&1.mutator, &1.mutated_code}) ==
               [{:if_condition, "true"}, {:if_condition, "false"}]

      assert hd(sites).original_code == "Enum.any?(xs, fn x -> (y = abs(x)) > 0 end)"
      assert_compiles(meta)
    end
  end

  describe "if/unless condition hoisting (binding lifted so the decision can be delivered)" do
    alias Mutare.Selector

    test "a bare-variable binding is hoisted; the condition reads it and carries the decision" do
      source = """
      defmodule HoistBare do
        def f(opts) do
          if x = Keyword.get(opts, :n) do
            x
          else
            0
          end
        end
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # The binding is lifted to a preceding statement; the decision selects on the bare var.
      assert meta =~ "x = Keyword.get(opts, :n)\n"

      assert Enum.map(sites, &{&1.original_code, &1.mutated_code}) ==
               [
                 {"x = Keyword.get(opts, :n)", "(x = Keyword.get(opts, :n); true)"},
                 {"x = Keyword.get(opts, :n)", "(x = Keyword.get(opts, :n); false)"}
               ]

      assert_compiles(meta)
    end

    test "a refutable pattern keeps MatchError semantics via a temp, and compiles" do
      source = """
      defmodule HoistRefutable do
        def f(opts) do
          if {:ok, v} = fetch(opts) do
            v
          else
            :none
          end
        end
        def fetch(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # The match lifts whole (so a non-match still raises MatchError exactly as the
      # original `=` did) and its value is bound to a temp, which the condition reads. The
      # decision diff keeps the match, and names no temp: a forced condition reads none.
      assert meta =~ "= fetch(opts)"
      assert meta =~ "{:ok, v} ="

      assert Enum.map(sites, &{&1.original_code, &1.mutated_code}) ==
               [
                 {"{:ok, v} = fetch(opts)", "({:ok, v} = fetch(opts); true)"},
                 {"{:ok, v} = fetch(opts)", "({:ok, v} = fetch(opts); false)"}
               ]

      assert_compiles(meta)
    end

    test "multiple bare-variable spine bindings all hoist (distinct names, no temp)" do
      source = """
      defmodule HoistMulti do
        def f(a, b) do
          if (x = first(a)) != (y = first(b)) do
            {x, y}
          else
            :equal
          end
        end
        def first(z), do: hd(z)
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # Both bindings lift to their own statements (operands of `!=`, both on the spine).
      assert meta =~ "x = first(a)"
      assert meta =~ "y = first(b)"

      assert Enum.map(sites, &{&1.original_code, &1.mutated_code}) ==
               [
                 {"(x = first(a)) != (y = first(b))", "(x = first(a); y = first(b); true)"},
                 {"(x = first(a)) != (y = first(b))", "(x = first(a); y = first(b); false)"}
               ]

      assert_compiles(meta)
    end

    test "the hoisted EXPR still mutates in its lifted statement" do
      source = """
      defmodule HoistExpr do
        def f(xs) do
          if (s = Enum.sort(xs)) != [] do
            s
          else
            []
          end
        end
      end
      """

      %{sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition, Mutare.Mutators.CallRemoval]
        )

      # CallRemoval reaches Enum.sort in the lifted `s = Enum.sort(xs)` statement …
      assert Enum.any?(
               sites,
               &(&1.mutator == :call_removal and &1.original_code == "Enum.sort(xs)")
             )

      # … and the decision is still delivered on the (binding-free) condition.
      assert Enum.any?(sites, &(&1.mutator == :if_condition))
    end

    test "a binding under a short-circuit right operand is left in place (not hoisted)" do
      # `ok?` short-circuits, so `x = …` runs conditionally; hoisting it would change
      # *when* it evaluates. So the off-spine case falls back to the prune path — the
      # binding stays inside the condition. (Bound-but-unused in the body, so the source
      # itself is valid Elixir: a body that *read* `x` would be an unsafe-variable error.)
      source = """
      defmodule HoistOffspine do
        def f(opts) do
          if ok?(opts) and (x = Keyword.get(opts, :n)) != nil do
            :yes
          else
            :no
          end
        end
        def ok?(_), do: true
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # Not hoisted: the binding stays inline in the condition (no lifted `x = …` stmt).
      assert meta =~ "(x = Keyword.get(opts, :n))"
      assert Enum.filter(sites, &(&1.mutator == :if_condition)) == []
      assert_compiles(meta)
    end

    test "a binding preceded by a side-effecting sibling is not hoisted (no reorder)" do
      # The binding is on the spine, but `check(state)` is evaluated *before* it in the
      # original. Hoisting `x = compute()` to before the `if` would move `compute()`
      # ahead of `check(state)`, changing the order of side effects on the baseline
      # (mutant 0 must match the original program). So this falls back to the sound prune
      # path: the binding stays inline and no decision mutant is delivered.
      source = """
      defmodule HoistReorder do
        def f(state) do
          if check(state) == (x = compute()) do
            x
          else
            :no
          end
        end
        def check(s), do: s
        def compute, do: 1
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      # Not hoisted: the binding stays inline (no lifted `x = …` statement, no selector).
      assert meta =~ "(x = compute())"
      refute meta =~ "persistent_term.get(:mutare_active"
      assert Enum.filter(sites, &(&1.mutator == :if_condition)) == []
      assert_compiles(meta)
    end

    test "runtime: the baseline preserves the original side-effect order" do
      # The regression for the reorder veto: a hoist would have evaluated the binding's
      # RHS before the LHS sibling. The baseline (mutant 0) must observe the *original*
      # order, so the side-effect log is `[:lhs, :binding]`, not `[:binding, :lhs]`.
      source = """
      defmodule Mutare.HoistOrderFixture do
        def run do
          if log(:lhs) == (x = log(:binding)) do
            x
          else
            :no
          end
        end

        def log(tag) do
          Process.put(:order, [tag | Process.get(:order, [])])
          tag
        end
      end
      """

      %{metamutant: meta} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      [{mod, _}] = assert_compiles(meta)

      Selector.put(Selector.baseline())
      Process.put(:order, [])
      mod.run()
      assert Enum.reverse(Process.get(:order)) == [:lhs, :binding]
    after
      Selector.put(Selector.baseline())
    end

    test "runtime: the hoisted binding stays bound while the decision is forced" do
      source = """
      defmodule Mutare.HoistRuntimeFixture do
        def classify(opts) do
          if v = Keyword.get(opts, :v) do
            {:has, v}
          else
            :none
          end
        end
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      [{mod, _}] = assert_compiles(meta)

      true_id = Enum.find(sites, &(&1.mutated_code =~ "; true)")).id
      false_id = Enum.find(sites, &(&1.mutated_code =~ "; false)")).id

      Selector.put(Selector.baseline())
      assert mod.classify(v: 7) == {:has, 7}
      assert mod.classify([]) == :none

      # Forcing the decision true always takes the then-branch — and `v` is still bound
      # (the hoist made it a real preceding statement), so there is no unbound-variable
      # crash; it is simply `nil` here.
      Selector.put(true_id)
      assert mod.classify([]) == {:has, nil}

      Selector.put(false_id)
      assert mod.classify(v: 7) == :none
    after
      Selector.put(Selector.baseline())
    end

    test "runtime: the binding leaks when the if is a match RHS (not a statement)" do
      # The hoist replaces the `if` with a `__block__`. When the `if` is the RHS of a
      # match (an expression position, not a bare statement), the block must still
      # evaluate to the `if`'s value *and* leak the condition's binding — a `__block__`
      # introduces no scope, so `x` is read after the match exactly as the source's was.
      source = """
      defmodule Mutare.HoistExprPosFixture do
        def f(opts) do
          y = if x = Keyword.get(opts, :n), do: x * 2, else: 0
          {y, x}
        end
      end
      """

      %{metamutant: meta} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      [{mod, _}] = assert_compiles(meta)

      Selector.put(Selector.baseline())
      assert mod.f(n: 5) == {10, 5}
      assert mod.f([]) == {0, nil}
    after
      Selector.put(Selector.baseline())
    end

    test "runtime: the binding leaks when the if is a call argument" do
      # Same as above for the other non-statement position: the `if` is an argument to
      # `wrap/1`, and `x` is read after the call. The block leaks `x` past the call.
      source = """
      defmodule Mutare.HoistArgPosFixture do
        def f(opts) do
          wrap(if x = Keyword.get(opts, :n), do: x, else: 0)
          x
        end
        def wrap(v), do: v
      end
      """

      %{metamutant: meta} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      [{mod, _}] = assert_compiles(meta)

      Selector.put(Selector.baseline())
      assert mod.f(n: 5) == 5
      assert mod.f([]) == nil
    after
      Selector.put(Selector.baseline())
    end
  end

  describe "if/unless hoisting — decision gate and spine-walk edge cases" do
    alias Mutare.Selector

    test "a binding condition is hoisted only when a condition mutator is enabled" do
      # `hoist_if?/2` gates the whole hoist on some `condition_replacements` implementer
      # being on (the hoist exists only to deliver a condition offer). With none enabled the
      # condition is left on the prune path — inline, no lifted statement, no decision
      # selector.
      source = """
      defmodule HoistGate do
        def f(o) do
          if x = get(o) do
            x
          else
            0
          end
        end
        def get(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.CallRemoval]
        )

      assert meta =~ "if x = get(o)"
      refute meta =~ ":persistent_term.get(#{inspect(Selector.key())}"
      assert Enum.filter(sites, &(&1.mutator == :if_condition)) == []
    end

    test "a custom condition mutator alone gates the hoist and is offered the hoisted condition" do
      # The gate is the hook, not `IfCondition`'s identity: a custom `condition_replacements/1`
      # mutator with IfCondition off still hoists, and is asked with the *rewritten*
      # (binding-free) condition — its replacement stands in for `x`, not for `x = get(o)` —
      # while its Site, like IfCondition's, is ranged on the original condition and writes
      # the lifted binding ahead of the replacement.
      source = """
      defmodule HoistCustomGate do
        def f(o) do
          if x = get(o) do
            x
          else
            0
          end
        end
        def get(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Test.ConditionMutator]
        )

      assert meta =~ "x = get(o)\n"

      assert Enum.map(sites, &{&1.mutator, &1.original_code, &1.mutated_code}) ==
               [{:custom_condition, "x = get(o)", "(x = get(o); true)"}]

      assert_compiles(meta)
    end

    test "a custom condition mutator and IfCondition both deliver on one hoisted condition" do
      # Both offers ride the same rewritten root: IfCondition's synthesized pair (its hook
      # would decline the `!=` root as `Conditional`-owned, an ownership void here since the
      # pruned ancestor carries no `Conditional` candidate) plus the custom hook's answer.
      source = """
      defmodule HoistBothConditions do
        def f(o) do
          if (name = get(o)) != nil do
            name
          else
            :none
          end
        end
        def get(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition, Mutare.Test.ConditionMutator]
        )

      assert meta =~ "name = get(o)\n"

      assert sites
             |> Enum.map(&{&1.mutator, &1.original_code, &1.mutated_code})
             |> Enum.sort() ==
               [
                 {:custom_condition, "(name = get(o)) != nil", "(name = get(o); true)"},
                 {:if_condition, "(name = get(o)) != nil", "(name = get(o); false)"},
                 {:if_condition, "(name = get(o)) != nil", "(name = get(o); true)"}
               ]

      assert_compiles(meta)
    end

    test "two refutable spine bindings are not hoisted (kept on the prune path)" do
      # `refutable_spine_count/1 <= 1` caps the hoist at a single refutable binding (each
      # needs its own temp). Two refutable spine bindings fall back to the prune path, so no
      # decision is delivered.
      source = """
      defmodule HoistTwoRef do
        def f(a, b) do
          if ({:ok, x} = pa(a)) != ({:ok, y} = pb(b)) do
            x - y
          else
            0
          end
        end
        def pa(a), do: a
        def pb(b), do: b
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert Enum.filter(sites, &(&1.mutator == :if_condition)) == []
      # the bindings stay inline in the condition (no lifted `{:ok, x} = pa(a)` statement)
      assert meta =~ "({:ok, x} = pa(a))"
      assert_compiles(meta)
    end

    test "a bare binding nested in a call argument on the spine is hoisted" do
      # The spine walk recurses into call arguments, so a binding buried in one is still
      # lifted out (and the now-binding-free condition carries the decision).
      source = """
      defmodule HoistInCall do
        def f(o) do
          if wrap(x = compute(o)) do
            x
          else
            0
          end
        end
        def wrap(v), do: v
        def compute(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert meta =~ "x = compute(o)"
      assert Enum.any?(sites, &(&1.mutator == :if_condition))
      assert_compiles(meta)
    end

    test "a bare binding nested in a tuple on the spine is hoisted" do
      # The spine walk recurses into 2-tuples too.
      source = """
      defmodule HoistInTuple do
        def f(o) do
          if {x = first(o), :tag} == {1, :tag} do
            x
          else
            0
          end
        end
        def first(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert meta =~ "x = first(o)"
      assert Enum.any?(sites, &(&1.mutator == :if_condition))
      assert_compiles(meta)
    end

    test "runtime: a binding hoisted out of a call argument stays bound and the decision flips" do
      source = """
      defmodule Mutare.HoistInCallRuntime do
        def classify(o) do
          if wrap(v = lookup(o)) do
            {:has, v}
          else
            :none
          end
        end
        def wrap(x), do: x
        def lookup(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      [{mod, _}] = assert_compiles(meta)

      true_id = Enum.find(sites, &(&1.mutated_code =~ "; true)")).id
      false_id = Enum.find(sites, &(&1.mutated_code =~ "; false)")).id

      Selector.put(Selector.baseline())
      assert mod.classify(7) == {:has, 7}
      assert mod.classify(nil) == :none

      Selector.put(true_id)
      assert mod.classify(nil) == {:has, nil}

      Selector.put(false_id)
      assert mod.classify(7) == :none
    after
      Selector.put(Selector.baseline())
    end

    test "a bare binding under a short-circuit LEFT operand (on the spine) is hoisted" do
      # `x = compute(o)` is the left operand of `&&`, so it is unconditionally evaluated and on
      # the spine; the spine walk recurses through the short-circuit's left side.
      source = """
      defmodule HoistShortCircuit do
        def f(o) do
          if (x = compute(o)) && positive?(x) do
            x
          else
            0
          end
        end
        def compute(o), do: o
        def positive?(n), do: n > 0
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert meta =~ "x = compute(o)"
      assert Enum.any?(sites, &(&1.mutator == :if_condition))
      assert_compiles(meta)
    end

    test "a bare binding inside a list literal on the spine is hoisted" do
      # The spine walk recurses into list literals too.
      source = """
      defmodule HoistInList do
        def f(o) do
          if [x = first(o), 1] == [2, 1] do
            x
          else
            0
          end
        end
        def first(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert meta =~ "x = first(o)"
      assert Enum.any?(sites, &(&1.mutator == :if_condition))
      assert_compiles(meta)
    end

    test "a pure literal preceding a spine binding does not veto the hoist" do
      # `spine_reorders?/1` only vetoes when an *impure* (`:other`) expression is evaluated
      # before the binding. A literal is `:pure`, so `:ok == (x = compute(o))` still hoists —
      # this pins `eval_steps/1`'s `:pure` classification (misreading the literal as `:other`
      # would spuriously veto, dropping the decision via the prune path).
      source = """
      defmodule HoistPureBefore do
        def f(o) do
          if :ok == (x = compute(o)) do
            x
          else
            :no
          end
        end
        def compute(o), do: o
      end
      """

      %{metamutant: meta, sites: sites} =
        Mutare.Transform.transform_string_with_sites(source,
          mutators: [Mutare.Mutators.IfCondition]
        )

      assert meta =~ "x = compute(o)\n"
      assert Enum.any?(sites, &(&1.mutator == :if_condition))
      assert_compiles(meta)
    end

    test "a binding in a position its callee evaluates at its discretion vetoes the hoist" do
      # `pick/2` is routed `[:lazy_expression, :expression]`: it runs `s = 0` inside an `if`
      # of its own, whose binding does not leak, so the original returns the outer `true`.
      # Hoisting read the call's arguments as the spine and lifted `s = 0` ahead of the `if`,
      # so the baseline evaluated `0 and 0` and raised. The call beneath a skipped `same/1`
      # is read through the environment the skip retained, as the binding readers read it.
      for call <- ["RoutedSoak.pick(s = 0, 0)", "RoutedSoak.same(RoutedSoak.pick(s = 0, 0))"] do
        source = """
        defmodule HoistLazy do
          alias Mutare.Test.RoutedSoak
          require RoutedSoak

          def run do
            s = :outer

            if (
                 s = true
                 #{call}
                 s and 0
               ) do
              s
            else
              :no
            end
          end
        end
        """

        {[module], _mutants} =
          Mutare.Test.compile_metamutant(source, [Mutare.Mutators.IfCondition],
            call_routes: Mutare.Test.RoutedSoak.call_routes()
          )

        assert module.run() == true
      end
    end

    test "a binding in a Kernel conditional's branch vetoes the hoist however it is spelled" do
      # The spine walks recognise `if` by its spelling, so a qualified `Kernel.if` read as an
      # ordinary call, and `y = send(…)` in its unselected branch was lifted ahead of the
      # outer `if` — the baseline sent a message the original never sends.
      source = """
      defmodule HoistQualifiedIf do
        def run do
          if (
               x = 1
               Kernel.if(false, do: _y = send(self(), :ran))
               x > 0
             ) do
            x
          else
            :no
          end
        end
      end
      """

      {[module], _mutants} = Mutare.Test.compile_metamutant(source, [Mutare.Mutators.IfCondition])

      assert module.run() == 1
      refute_received :ran
    end
  end

  defmodule EqualityAnd do
    @moduledoc false
    import Kernel, except: [and: 2]
    def unquote(:and)(left, right), do: left == right
  end

  defmodule OldCallee do
    @moduledoc false
    def verdict(_argument), do: false
  end

  defmodule NewCallee do
    @moduledoc false
    def verdict(_argument), do: true
  end

  describe "if/unless hoisting preserves what the condition reads" do
    # The hoist lifts spine bindings ahead of the `if`. Unconditional evaluation says each
    # binding runs; it does not say that moving it leaves every read denoting the same
    # binding, or that nothing ran before it. Each case compiles the original (no mutators)
    # and the metamutant without clean copies, and compares them under mutant 0. The hazards
    # may be met by withholding the decision; the controls must keep it.

    defp assert_baseline(source, examples, opts \\ []) do
      opts = Keyword.put(opts, :clean_functions, false)
      {[original], []} = Mutare.Test.compile_metamutant(source, [], opts)

      {[instrumented], sites} =
        Mutare.Test.compile_metamutant(source, [Mutare.Mutators.IfCondition], opts)

      for {arguments, expected} <- examples do
        assert baseline_outcome(original, arguments) == expected
        assert baseline_outcome(instrumented, arguments) == expected
      end

      sites
    end

    # A refutable condition's `MatchError` is part of what the baseline must keep.
    defp baseline_outcome(module, arguments) do
      Mutare.Test.with_active_mutant(0, fn -> apply(module, :run, arguments) end)
    rescue
      error in MatchError -> {:match_error, error.term}
    end

    defp comparison_source(condition, form \\ "if") do
      """
      defmodule HoistReads do
        def run(x) do
          #{form} #{condition}, do: :yes, else: :no
        end
      end
      """
    end

    defp effect_source(condition) do
      """
      defmodule HoistCallee do
        def run do
          Process.put(:hoist_callee_events, [])
          result = if #{condition}, do: :yes, else: :no
          {result, Enum.reverse(Process.get(:hoist_callee_events))}
        end

        defp record(event) do
          Process.put(:hoist_callee_events, [event | Process.get(:hoist_callee_events, [])])
          1
        end

        defp receiver do
          record(:receiver)
          __MODULE__
        end

        defp callee do
          record(:callee)
          &Function.identity/1
        end

        def accept?(_value), do: true
      end
      """
    end

    test "a read beside a sibling rebinding still reads the incoming value" do
      # Elixir resets reads between an operator's operands: both sides of `==` read the `x`
      # bound before the condition, whichever side rebinds it.
      for condition <- ["x == (x = 1)", "(x = 1) == x"] do
        assert_baseline(comparison_source(condition), [{[0], :no}, {[1], :yes}, {[2], :no}])
      end

      assert_baseline(comparison_source("x == (x = 1)", "unless"), [{[0], :yes}, {[1], :no}])
    end

    test "two bindings of one name keep their distinct values" do
      # Each lifted `x = e` leaves a read of `x` for `e`'s value; a second lift overwrote it.
      assert_baseline(comparison_source("(x = 1) == (x = 2)"), [{[0], :no}])
    end

    test "a later binding's right-hand side reads the incoming value, not a sibling's" do
      assert_baseline(comparison_source("(x = 1) == (y = x)"), [{[0], :no}, {[1], :yes}])
    end

    test "a dynamic callee still runs before the binding in its arguments" do
      assert_baseline(effect_source("receiver().accept?(x = record(:argument))"), [
        {[], {:yes, [:receiver, :argument]}}
      ])

      assert_baseline(effect_source("callee().(x = record(:argument))"), [
        {[], {:yes, [:callee, :argument]}}
      ])
    end

    test "a refutable match keeps the pin environment from before its right-hand side" do
      # `^x` matches against the `x` in force before the right side rebinds it. Split into
      # `tmp = rhs; pattern = tmp`, the pin would read the rebound `x`: a match error where
      # the original matches, and a match where the original raises.
      assert_baseline(
        """
        defmodule HoistPinned do
          def run(value) do
            x = 1
            if {^x, y} = {1, x = value}, do: {x, y}, else: :no
          end
        end
        """,
        [{[1], {1, 1}}, {[2], {2, 2}}, {[0], {0, 0}}]
      )

      assert_baseline(
        """
        defmodule HoistPinned do
          def run(value) do
            x = 1
            if {^x, y} = {x = value, :ok}, do: {x, y}, else: :no
          end
        end
        """,
        [{[1], {1, :ok}}, {[2], {:match_error, {2, :ok}}}]
      )
    end

    test "a function imported as `and` reads its operands as siblings" do
      # Only Kernel's `and` lets its right operand see the left's binding; an ordinary
      # function's arguments both read the incoming `x`, however it is spelled or routed.
      imported = """
      defmodule HoistForeignAnd do
        import Kernel, except: [and: 2]
        import #{inspect(EqualityAnd)}, only: [and: 2]

        def run(x) do
          if (x = 1) and x, do: :equal, else: :different
        end
      end
      """

      qualified = """
      defmodule HoistForeignAnd do
        def run(x) do
          if #{inspect(EqualityAnd)}.and(x = 1, x), do: :equal, else: :different
        end
      end
      """

      examples = [{[0], :different}, {[1], :equal}, {[2], :different}]
      assert_baseline(imported, examples)

      assert_baseline(imported, examples,
        call_routes: [{EqualityAnd, :and, 2, [:expression, :expression]}]
      )

      assert_baseline(qualified, examples)
    end

    # Where a lifted binding's right-hand side may hold a directive: the value itself, the
    # receiver of a remote call, or the expression an anonymous call applies.
    defp redirecting_rhs(directive, module, value) do
      [
        "(#{directive} #{module}, as: Local; #{value})",
        "(#{directive} #{module}, as: Local; Elixir.Function).identity(#{value})",
        "(#{directive} #{module}, as: Local; &Elixir.Function.identity/1).(#{value})"
      ]
    end

    test "a directive in a lifted binding does not reach the names written before it" do
      # A directive governs what follows it. Lifted, it precedes the whole condition, and a
      # module reference or a static receiver the original resolved without it would change.
      comparison = fn form, rhs ->
        """
        defmodule HoistLexical do
          alias Elixir.List, as: Local

          def run do
            #{form} Local == (value = #{rhs}),
              do: :equal,
              else: :different
          end
        end
        """
      end

      for directive <- ["alias", "require"],
          rhs <- redirecting_rhs(directive, "Elixir.Enum", "Elixir.Enum") do
        assert Conditions.lifts_directive?(Code.string_to_quoted!("Local == (value = #{rhs})")),
               rhs

        assert_baseline(comparison.("if", rhs), [{[], :different}])
        assert_baseline(comparison.("unless", rhs), [{[], :equal}])
      end
    end

    test "a directive in a lifted argument does not reach the receiver written before it" do
      # Elixir resolves a remote call's receiver before expanding its arguments.
      for rhs <- redirecting_rhs("alias", inspect(NewCallee), ":payload") do
        assert_baseline(
          """
          defmodule HoistLexical do
            alias #{inspect(OldCallee)}, as: Local

            def run do
              if Local.verdict(value = #{rhs}),
                do: :new,
                else: :old
            end
          end
          """,
          [{[], :old}]
        )
      end
    end

    test "controls: bindings the original reads the same way still hoist" do
      controls = [
        # One fresh binding; two with different names.
        {"def run(x), do: if((y = abs(x)) > 0, do: {:yes, y}, else: {:no, y})",
         [{[0], {:no, 0}}, {[-2], {:yes, 2}}]},
        {"def run(x), do: if((l = x) != (r = 2), do: {:yes, l, r}, else: {:no, l, r})",
         [{[2], {:no, 2, 2}}, {[1], {:yes, 1, 2}}]},
        # A short-circuit's right operand sees its left operand's binding.
        {"def run(x), do: if((x = x + 1) > 0 and x < 3, do: {:yes, x}, else: {:no, x})",
         [{[0], {:yes, 1}}, {[5], {:no, 6}}]},
        # A block's later statement sees its earlier one.
        {"def run(x), do: if((x = x * 2; x > 2), do: {:yes, x}, else: {:no, x})",
         [{[1], {:no, 2}}, {[2], {:yes, 4}}]},
        # A binding reading the name it writes moves whole.
        {"def run(x), do: if((x = x - 1) > 0, do: {:yes, x}, else: {:no, x})",
         [{[1], {:no, 0}}, {[3], {:yes, 2}}]},
        # A pinned refutable match moves whole too, raising where the original raises.
        {"def run(x), do: if({^x, y} = {1, x}, do: {:yes, y}, else: :no)",
         [{[1], {:yes, 1}}, {[2], {:match_error, {1, 2}}}]}
      ]

      for {definition, examples} <- controls do
        source = "defmodule HoistControl do\n  #{definition}\nend\n"
        sites = assert_baseline(source, examples)
        assert Enum.any?(sites, &(&1.mutator == :if_condition)), definition
      end

      sites =
        assert_baseline(effect_source("Function.identity(x = record(:argument))"), [
          {[], {:yes, [:argument]}}
        ])

      assert Enum.any?(sites, &(&1.mutator == :if_condition))

      # A module reference or an aliased receiver, with no directive lifted past it — the
      # binding's own callee dynamic or not.
      lexical_controls = [
        {"alias Elixir.List, as: Local",
         "if Local == (value = Elixir.Enum), do: :equal, else: :different", :different},
        {"alias Elixir.List, as: Local",
         "if Local == (value = receiver().identity(Elixir.Enum)), do: :equal, else: :different",
         :different},
        {"alias Elixir.List, as: Local",
         "if Local == (value = callee().(Elixir.Enum)), do: :equal, else: :different",
         :different},
        {"alias #{inspect(OldCallee)}, as: Local",
         "if Local.verdict(value = :payload), do: :new, else: :old", :old}
      ]

      for {directive, condition, expected} <- lexical_controls do
        source = """
        defmodule HoistLexicalControl do
          #{directive}
          def run, do: #{condition}
          def receiver, do: Elixir.Function
          def callee, do: &Elixir.Function.identity/1
        end
        """

        sites = assert_baseline(source, [{[], expected}])
        assert Enum.any?(sites, &(&1.mutator == :if_condition)), condition
      end
    end
  end

  test "with/else blocks are walked without corrupting the metamutant" do
    source = """
    defmodule W do
      def f(m) do
        with {:ok, n} <- m do
          n + 1
        else
          _ -> 0
        end
      end
    end
    """

    %{metamutant: meta, sites: sites} =
      Mutare.Transform.transform_string_with_sites(source, mutators: @probe)

    assert [%Site{mutator: :arithmetic, original_form: :+}] = sites
    assert {:ok, _} = Code.string_to_quoted(meta)
  end

  describe "a hoisted condition's source patch keeps what the hoist lifted" do
    # The metamutant runs the lifted binding whichever way the decision is forced, so the
    # Site's text has to as well: `if v = g(x)` → `if true` leaves `v` unbound in the body
    # (a patch that does not compile) and never calls `g(x)`. Each site's patch is compiled
    # and compared with the metamutant under that mutant (`SourcePatch.assert_patches/4`).
    import Mutare.Test.SourcePatch, only: [assert_patches: 3, patch: 2]

    @values [run: [nil], run: [false], run: [3], run: [{:ok, 4}], run: [:error]]

    defp hoisted_patches(body, mutators \\ [:if_condition]) do
      source = """
      defmodule Fixture do
        def run(x) do
          Process.put(:calls, 0)
          result = (
            #{body}
          )
          {result, Process.get(:calls)}
        end

        def g(x) do
          Process.put(:calls, Process.get(:calls) + 1)
          x
        end
      end
      """

      {source, assert_patches(source, mutators, @values)}
    end

    test "a bare binding, written with keyword branches" do
      {source, [forced_true, forced_false]} = hoisted_patches("if v = g(x), do: v, else: 1")

      assert {forced_true.original_code, forced_true.mutated_code} ==
               {"v = g(x)", "(v = g(x); true)"}

      assert patch(source, forced_true) =~ "if (v = g(x); true), do: v, else: 1"
      assert patch(source, forced_false) =~ "if (v = g(x); false), do: v, else: 1"
    end

    test "a binding under an operator" do
      {source, [forced_true, _false]} =
        hoisted_patches(
          "if (v = g(x)) != nil do\n        v\n      else\n        :none\n      end"
        )

      assert patch(source, forced_true) =~ "if (v = g(x); true) do"
    end

    test "a condition the user parenthesized keeps those parentheses, and gains none" do
      {source, [forced_true, _false]} = hoisted_patches("if (v = g(x)), do: v, else: 1")
      assert patch(source, forced_true) =~ "if (v = g(x); true), do: v, else: 1"
    end

    test "unless" do
      assert {_source, [_true, _false]} = hoisted_patches("unless v = g(x), do: :none, else: v")
    end

    test "a refutable match raises as it did, and its patch names no temp" do
      {_source, sites} = hoisted_patches("if {:ok, v} = g(x), do: v, else: :none")

      assert Enum.map(sites, & &1.mutated_code) ==
               ["({:ok, v} = g(x); true)", "({:ok, v} = g(x); false)"]
    end

    test "two bindings, in the order they run" do
      {_source, [forced_true, _false]} =
        hoisted_patches("if (v = g(x)) != (w = g(1)), do: {v, w}, else: {w, v}")

      assert forced_true.mutated_code == "(v = g(x); w = g(1); true)"
    end

    test "a binding in a call argument, and one a pipe carries" do
      assert {_source, [_true, _false]} = hoisted_patches("if is_nil(v = g(x)), do: v, else: 1")

      assert {_source, [_true, _false]} =
               hoisted_patches("if (v = g(x)) |> is_nil(), do: v, else: 1")
    end

    test "a condition written over several lines" do
      body =
        "if is_nil(\n        v = g(x)\n      ) do\n        v\n      else\n        1\n      end"

      assert {_source, [_true, _false]} = hoisted_patches(body)
    end

    test "directly under a capture, where the hoist folds into the condition" do
      body = "Enum.map([x, 1], &if(v = g(&1), do: v, else: 0))"
      {source, [forced_true, _false]} = hoisted_patches(body)
      assert patch(source, forced_true) =~ "&if((v = g(&1); true), do: v, else: 0)"
    end

    test "under a capture, a placeholder the forced condition drops is still restated" do
      # The binding keeps `&1`; `&2` goes with the comparison, so the patch is the `fn` the
      # capture stands for, the lifted binding inside its condition.
      body = "(&if((v = g(&1)) != &2, do: v, else: 0)).(x, nil)"
      {_source, [forced_true, _false]} = hoisted_patches(body)
      assert forced_true.mutated_code =~ ~r/^fn arg1, _ ->/
      assert forced_true.mutated_code =~ "v = g(arg1)"
    end

    test "a replacement that keeps the condition reads the lifted variable" do
      {_source, [negated]} =
        hoisted_patches("if v = g(x), do: v, else: 1", [Mutare.Test.NegatingConditionMutator])

      assert negated.mutated_code == "(v = g(x); !v)"
    end

    test "a replacement that reads a refutable match's value is written with its temp" do
      {_source, [negated]} =
        hoisted_patches("if {:ok, v} = g(x), do: v, else: :none", [
          Mutare.Test.NegatingConditionMutator
        ])

      assert negated.mutated_code =~ ~r/^\((mutare_cond\w*) = \{:ok, v\} = g\(x\); !\1\)$/
    end
  end
end
