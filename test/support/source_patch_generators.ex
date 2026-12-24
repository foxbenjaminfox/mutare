defmodule Mutare.Test.SourcePatchGenerators do
  @moduledoc """
  Bounded, shrinkable source programs for the per-mutant semantic property.

  The case is a small recipe, not an arbitrary AST: shrinking preserves bound variables,
  valid routes and compilable patches. It crosses operand scope/routing, call spelling,
  callee evaluation and selector delivery. An optional identity wrapper adds nesting.
  Values vary independently; the fixed input rows include zero divisors and lazy branches.

  Two names are bound before the expression: `left`, which the `:rebinding` operand rebinds
  (and the `:declared` operands rebind through `destructure/2`'s declared `:binding_pattern`
  position, in the open, beneath a `:lazy_expression` one, beneath a skipped call, with the
  declaration itself skipped, with both skipped, and with an exact skip shadowing a broader
  declaration of the fixture's own `unpack/2`), and `right`, which every stage
  rebinds and the `:dropped` delivery leaves at its incoming value. The deliveries cross two
  emitters: the ordinary selector around the arithmetic (`:retained`, `:moved`, `:split`,
  `:dropped`) and the structural pattern selector, in which the whole expression is the RHS
  of a mutated `=` pattern (`:matched`) or the value of a mutated `destructure/2`
  (`:destructured`) — the same operand bound beneath each does not exercise the same
  implementation. Every fixture has a mutation-bearing `other/1`. SourcePatch probes both functions under
  every mutant, exercising the clean path when a mutant belongs elsewhere as well as the
  baseline and active path. Relational mutations also exercise lifted guard delivery.

  This deliberately small vocabulary complements the broad transform AST generator. It
  does not generate arbitrary recursion or nested definitions. Adding a construct means
  declaring its escaping names, then including it in `operands/0`: `pairwise/0` then
  exercises it against every value of every other dimension. No failed compile is discarded.

  `pairwise/0` is a covering array, not a cross-product: every pair of values from two
  different dimensions appears in at least one recipe. The failures this vocabulary was
  built from were each an interaction of two features, and a chosen pair of dimensions
  leaves the others to chance.
  """
  use PropCheck

  alias Mutare.Test.{HostMutator, SourcePatchDropMutator, SourcePatchDynamicMutator}
  alias Mutare.Test.{SourcePatchFixtures, SourcePatchKeywordRoutes, SourcePatchUnwrapMutator}
  alias Mutare.Test.SourcePatchUnpackRoutes

  def operands,
    do: [
      :plain,
      :binding,
      :rebinding,
      :declared,
      :declared_lazy,
      :declared_skipped,
      :declaration_skipped,
      :declarations_skipped,
      :declaration_shadowed,
      :block,
      :skipped,
      :raw,
      :keyed,
      :keyword,
      :unquote,
      :quoted,
      :lazy,
      :lazy_twice,
      :interior_reversed,
      :hosted,
      :keyed_key,
      :raw_pipe,
      :skipped_pipe,
      :displaced_if,
      :displaced_pipe,
      :injected_pipe,
      :negated,
      :alias_key,
      :charlist,
      :empty_charlist,
      :clustered_name,
      :decomposed_name,
      :marked_string,
      :repeated_do,
      :anonymous_block,
      :capture,
      :hoisted_if,
      :captured_with,
      :parenthesized_keyword_call
    ]

  def spellings, do: [:direct, :piped, :grouped]
  # `:dropped` removes the stage's second argument, and with it the `right` binding it made.
  # `:matched` and `:destructured` mutate a pattern the expression is the value of.
  def deliveries, do: [:retained, :moved, :split, :dropped, :matched, :destructured]

  # `:binding` is a dynamic callee whose receiver expression itself binds a name read later.
  def callees, do: [:static, :dynamic, :binding]

  def dimensions,
    do: [
      operand: operands(),
      spelling: spellings(),
      delivery: deliveries(),
      callee: callees(),
      wrapped?: [false, true]
    ]

  @doc "Recipes that together contain every pair of values from two different dimensions."
  def pairwise, do: Mutare.Test.Pairwise.recipes(dimensions(), %{offset: 0})

  @doc "The cross-dimension value pairs one recipe contains."
  def pairs(recipe), do: Mutare.Test.Pairwise.pairs(recipe, dimensions())

  def recipe do
    let {operand, spelling, delivery, callee, wrapped?, offset} <-
          {elements(operands()), elements(spellings()), elements(deliveries()),
           elements(callees()), boolean(), integer(-3, 3)} do
      %{
        operand: operand,
        spelling: spelling,
        delivery: delivery,
        callee: callee,
        wrapped?: wrapped?,
        offset: offset
      }
    end
  end

  def fixture(recipe) do
    {left, bindings, opts} = operand(recipe.operand)
    {imports, helpers} = scope(recipe.operand)
    left = if recipe.wrapped?, do: "F.identity(#{left})", else: left
    right = "(right = F.tick(divisor, :right))"

    {callee, callee_bindings} =
      case recipe.callee do
        :static -> {"div", []}
        :dynamic -> {"F.receiver().div", []}
        :binding -> {"(receiver = F.receiver()).div", ["receiver"]}
      end

    expression =
      case recipe.spelling do
        :direct -> "abs(#{callee}(#{left}, #{right}))"
        :piped -> "#{left} |> #{callee}(#{right}) |> abs()"
        :grouped -> "#{left} |> (#{callee}(#{right}) |> abs())"
      end

    source = """
    defmodule PatchProgram do
      alias Mutare.Test.SourcePatchFixtures, as: F
      require F
      import Mutare.Test.HostDSL, only: [filter: 2]

      def run(n, divisor, enabled) when n <= 20 do
        F.observe(fn ->
          #{imports}
          #{prelude(recipe.operand)}
          right = :absent
          #{result(recipe.delivery, expression)}
          {result, #{Enum.join(bindings ++ callee_bindings ++ ["right"], ", ")}}
        end)
      end

      def other(n), do: n < 1
      #{helpers}
    end
    """

    # Only `:dropped` deletes a binding, of a name bound before the expression. Arithmetic
    # failures are valid observable outcomes; invalid generated source or source patches are
    # test failures.
    mutators =
      case {recipe.callee, recipe.delivery} do
        {_callee, structural} when structural in [:matched, :destructured] -> [:pattern_swap]
        {:static, :retained} -> [:arithmetic]
        {:static, :moved} -> [:operand_swap]
        {:static, :split} -> [:arithmetic, :operand_swap]
        {:static, :dropped} -> [SourcePatchDropMutator]
        {_dynamic, delivery} -> [{SourcePatchDynamicMutator, delivery: delivery}]
      end

    extra =
      case recipe.operand do
        :hosted -> [HostMutator]
        :block -> [SourcePatchUnwrapMutator]
        :capture -> [:conditional]
        :hoisted_if -> [:if_condition]
        _other -> []
      end

    calls =
      for {n, divisor, enabled} <- [{8, 3, true}, {-7, 2, false}, {0, 0, true}],
          do: {:run, [n + recipe.offset, divisor, enabled]}

    %{
      source: source,
      mutators: mutators ++ extra ++ [:relational],
      calls: calls ++ [other: [-1], other: [2]],
      opts: opts
    }
  end

  # The statement binding `result`: the expression itself, or — under a structural delivery —
  # the value of a pattern the swap mutates, whose two names are then observed together.
  defp result(:matched, expression),
    do: "{result, marker} = {#{expression}, :marker}\n          result = {result, marker}"

  defp result(:destructured, expression),
    do:
      "destructure([result, marker], [#{expression}, :marker])\n          result = {result, marker}"

  defp result(_delivery, expression), do: "result = #{expression}"

  defp operand(:plain), do: {"F.tick(n, :left)", [], []}
  defp operand(:binding), do: {"(left = F.tick(n, :left))", ["left"], []}

  # `left` is bound before the expression (`prelude/1`): what a branch exports for a name
  # bound on entry, closed over or not, is its final value.
  defp operand(:rebinding), do: {"(left = F.tick(n, :left))", ["left"], []}

  # The same rebinding made by a position a route declares binding — no `=` in sight — and
  # then beneath a lazy position, where it is a possible write but no guaranteed binding:
  # `left` ends `:before` when `lazy/2` skips its argument, and the tick as well.
  defp operand(:declared), do: {"hd(destructure([left], [F.tick(n, :left)]))", ["left"], []}

  defp operand(:declared_lazy),
    do:
      {"F.lazy(hd(destructure([left], [F.tick(n, :left)])), enabled)", ["left"],
       [call_routes: [{SourcePatchFixtures, :lazy, 2, [:lazy_expression, :expression]}]]}

  # And beneath a skipped wrapper, whose arguments Resolve never walks: the declared position
  # has no route stamp, and is read through the environment the skipped call retains.
  defp operand(:declared_skipped),
    do:
      {"F.identity(hd(destructure([left], [F.tick(n, :left)])))", ["left"],
       [call_routes: [{SourcePatchFixtures, :identity, 1, :skip}]]}

  # And the declaration itself skipped: the configured skip displaced the registry entry that
  # says the pattern binds, and the readers read the call by the declaration it displaced.
  defp operand(:declaration_skipped),
    do:
      {"hd(destructure([left], [F.tick(n, :left)]))", ["left"],
       [call_routes: [{Kernel, :destructure, 2, :skip}]]}

  # Both at once: the declaration is skipped *and* never walked, so its meaning is read from
  # the registry beneath the wrapper as the stamp would have carried it.
  defp operand(:declarations_skipped),
    do:
      {"F.identity(hd(destructure([left], [F.tick(n, :left)])))", ["left"],
       [
         call_routes: [
           {SourcePatchFixtures, :identity, 1, :skip},
           {Kernel, :destructure, 2, :skip}
         ]
       ]}

  # And a declaration the skip shadows rather than displaces: declared at any arity by an
  # extension, skipped at the exact one — the skip wins the cascade at another key.
  defp operand(:declaration_shadowed),
    do:
      {"hd(F.unpack([left], [F.tick(n, :left)]))", ["left"],
       [
         call_routes: [{SourcePatchFixtures, :unpack, 2, :skip}],
         extensions: [SourcePatchUnpackRoutes]
       ]}

  # A statement sequence, whose parentheses are the negation's: the mutant that removes the
  # negation (`SourcePatchUnwrapMutator`) has to restore them in its replacement text.
  defp operand(:block),
    do: {"-(left = F.tick(n, :left); left)", ["left"], []}

  defp operand(:skipped),
    do:
      {"F.identity(left = F.tick(n, :left))", ["left"],
       [call_routes: [{SourcePatchFixtures, :identity, 1, :skip}]]}

  defp operand(:raw),
    do:
      {"F.raw(div(F.tick(n, :left), 2))", [],
       [call_routes: [{SourcePatchFixtures, :raw, 1, :raw}]]}

  defp operand(:keyed),
    do:
      {"Keyword.get([value: left = F.tick(n, :left)], :value)", ["left"],
       [call_routes: [{Keyword, :get, 2, [[:expression, value: :expression], :expression]}]]}

  defp operand(:keyword),
    do:
      {"Keyword.get([value: left = F.tick(n, :left)], :value)", ["left"],
       [extensions: [SourcePatchKeywordRoutes]]}

  defp operand(:unquote),
    do: {"hd(quote(do: [unquote(left = F.tick(n, :left))]))", ["left"], []}

  defp operand(:quoted),
    do: {"length(quote(do: [hidden = 4, quote(do: unquote(hidden = 9))]))", [], []}

  # A fragment core mutates inside a DSL: the host weaves its selector into `divisor > 1`,
  # and the macro evaluates that condition before its query.
  defp operand(:hosted),
    do: {"List.first(filter([F.tick(n, :left)], F.tick(divisor, :condition) > 1), 0)", [], []}

  # An expression in a keyed refinement's *key*: it runs, and binds, like any other.
  defp operand(:keyed_key),
    do:
      {~S|Keyword.get(["#{key = "value"}": F.tick(n, :left), raw: 0], :value)|, ["key"],
       [call_routes: [{Keyword, :get, 2, [[:expression, raw: :raw], :expression]}]]}

  # A pipe written inside a withheld argument stays as written: no pass may read its stage
  # as a complete call, or take its operator for Kernel's without resolution saying so.
  defp operand(:raw_pipe),
    do:
      {"F.raw(F.tick(n, :left) |> div(2))", [],
       [call_routes: [{SourcePatchFixtures, :raw, 1, :raw}]]}

  defp operand(:skipped_pipe),
    do:
      {"F.identity((left = F.tick(n, :left)) |> abs())", ["left"],
       [call_routes: [{SourcePatchFixtures, :identity, 1, :skip}]]}

  # `if/2` displaced by a *function* (imported in `scope/1`): both branches run, and the
  # condition's binding escapes. Nothing may read it as Kernel's conditional.
  defp operand(:displaced_if),
    do:
      {"elem(if((left = F.tick(n, :left)), do: F.tick(n, :then), else: F.tick(0, :else)), 0)",
       ["left"], []}

  # The displaced pipes live in helper functions, whose imports are their own: the recipe's
  # spelling still writes Kernel's `|>` around the call.
  defp operand(:displaced_pipe), do: {"paired(n)", [], []}

  defp operand(:injected_pipe),
    do: {"injected(n)", [], [call_routes: [{:*, :|>, 2, [:expression, :interior]}]]}

  # The five below are spellings the formatter rereads once a selector stands inside them,
  # or the metamutant's renderer used to re-spell: each changes what the program means, so
  # the baseline already diverges from the source. NOTES "Keyword-`do:` normalization" and
  # "A unary operator over a selector".
  #
  # A negation whose operand alone gets a selector, with an operator after it. `:relational`
  # runs in every recipe and no enabled family mutates `!`, so `!case … end and n < 0` would
  # be read as `!(case … end and n < 0)` and pick the other element.
  defp operand(:negated),
    do: {"Enum.at([F.tick(n, :left), 0], if(!(n > 99) and n < 0, do: 1, else: 0))", [], []}

  # A key that is a module's name, beside an alias of that name (`scope/1`): written as the
  # alias, it would name the aliased module.
  defp operand(:alias_key),
    do:
      {~S|Post.identity(Keyword.get(["Elixir.Post": left = F.tick(n, :left)], :"Elixir.Post"))|,
       ["left"], []}

  # A single-quoted charlist where `~c` is someone else's sigil (`scope/1`): written as the
  # sigil, the lookup would miss.
  defp operand(:charlist),
    do: {"Map.get(%{[97, 98] => left = F.tick(n, :left)}, 'ab')", ["left"], []}

  # An empty single-quoted charlist, the one literal Sourceror has no range for: first in
  # the pair it keys, and last in the call that looks it up.
  defp operand(:empty_charlist),
    do: {"Map.get(%{'' => left = F.tick(n, :left)}, '')", ["left"], []}

  # A name whose graphemes are several code points each, which the tokenizer counts a column
  # apiece and Sourceror a column a grapheme: everything after it on the line is placed by
  # `Mutare.Report.Columns`, and so is the end of a range it ends.
  defp operand(:clustered_name), do: {"(किताब = F.tick(n, :left))", ["किताब"], []}

  # The same name written decomposed, a letter and its combining mark: the token carries the
  # composed spelling, one code point shorter than the source.
  defp operand(:decomposed_name), do: {"(e\u0301tat = F.tick(n, :left))", ["e\u0301tat"], []}

  # A combining mark wherever the tokenizer starts a string's graphemes afresh and a count of
  # the line's does not: after the opening quote, after an escaped quote and after an
  # interpolation. First in the pair it keys, and last in the call that looks it up.
  defp operand(:marked_string) do
    key = ~s("\u0301\\"\u0301\#{0}\u0301")
    {"Map.get(%{#{key} => left = F.tick(n, :left)}, #{key})", ["left"], []}
  end

  # Options led by `do:` that are not a block: a second `do:`, and a call on a function
  # value, which block syntax would turn into a remote call with no parentheses.
  defp operand(:repeated_do),
    do:
      {"List.last(Keyword.get_values(Function.identity(do: 0, do: left = F.tick(n, :left)), :do))",
       ["left"], []}

  defp operand(:anonymous_block),
    do:
      {"((fn value, _block -> value end).(left = F.tick(n, :left)) do\n            :unused\n          end)",
       ["left"], []}

  # A capture whose placeholders a mutant can drop: `conditional` forces the comparison,
  # leaving a gap in the numbering (`&1` gone), or the whole conjunction, leaving a lower
  # arity as well (`&3` gone) — a patch that is no capture of three arguments, so the Site
  # restates the whole capture as a `fn`.
  defp operand(:capture),
    do: {"(&(if &1 > 1 and &3, do: F.tick(&2, :left), else: 0)).(divisor, n, enabled)", [], []}

  # Kernel's `if`, its condition binding a name the branch reads: the binding is lifted
  # ahead of the `if`, and the patch of each forced decision has to keep it.
  defp operand(:hoisted_if),
    do: {"if(left = F.tick(n, :left), do: left, else: 0)", ["left"], []}

  # A guarded clause directly under a capture: its guard mutants are delivered in the guard,
  # with a coverage record ahead of the `with` — in the one position that takes no block.
  defp operand(:captured_with),
    do: {"(&with(v when v > 0 <- &1, do: max(v, 20))).(F.tick(n, :left))", [], []}

  # A keyword-`do:` call the user parenthesized, ending a condition its `if`'s own `do:`
  # follows: the renderer writes that call bare, and the patch has to keep the parentheses.
  defp operand(:parenthesized_keyword_call),
    do: {"if(n > -(if n < 1, do: 1, else: 0), do: F.tick(n, :left), else: 0)", [], []}

  defp operand(:lazy_twice),
    do:
      {"F.twice(F.tick(n, :left))", [],
       [call_routes: [{SourcePatchFixtures, :twice, 1, [:lazy_expression]}]]}

  defp operand(:interior_reversed),
    do:
      {"F.reversed(rem(left = F.tick(n, :left), F.tick(7, :seven)))", ["left"],
       [call_routes: [{SourcePatchFixtures, :reversed, 1, [:interior]}]]}

  defp operand(:lazy),
    do:
      {"F.lazy(F.tick(n, :left), enabled)", [],
       [call_routes: [{SourcePatchFixtures, :lazy, 2, [:lazy_expression, :expression]}]]}

  defp prelude(operand)
       when operand in [
              :rebinding,
              :declared,
              :declared_lazy,
              :declared_skipped,
              :declaration_skipped,
              :declarations_skipped,
              :declaration_shadowed
            ],
       do: "left = :before"

  defp prelude(_operand), do: ""

  # `{imports written at the head of the observed function, helper definitions}`.
  defp scope(:displaced_if),
    do: {"import Kernel, except: [if: 2]\n      import Mutare.Test.TupleConditional", ""}

  defp scope(:displaced_pipe) do
    {"",
     """
     # A `|>` that is a function: both sides are values, and `n < 99` is no stage.
       defp paired(n) do
         import Kernel, except: [|>: 2]
         import Mutare.Test.PairPipe
         elem(F.tick(n, :left) |> (n < 99), 0)
       end
     """}
  end

  defp scope(:injected_pipe) do
    {"",
     """
     # A `|>` macro installed by another macro, which name resolution cannot expand: the
       # name-only route in this operand's options is all that says how to read it.
       defp injected(n) do
         require Mutare.Test.InjectsBindPipe
         Mutare.Test.InjectsBindPipe.install()
         {:ok, F.tick(n, :left)} |> Kernel.+(n - n)
       end
     """}
  end

  defp scope(:alias_key), do: {"alias Mutare.Test.SourcePatchFixtures, as: Post", ""}

  defp scope(:charlist),
    do: {"import Kernel, except: [sigil_c: 2]\n      import Mutare.Test.ForeignCharlistSigil", ""}

  defp scope(_operand), do: {"", ""}
end
