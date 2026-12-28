defmodule Mutare.Transform.ModulePlan do
  @moduledoc false

  # The plan for one statement sequence (a module body, or any block that defines
  # functions): each statement classified into how emission should handle it.
  #
  # This is the "module planning" stage, split out of the emission loop. It is
  # pure and id-free: it groups consecutive same-signature clauses into runs,
  # decides per run whether to lift (delegating to `FunctionPlan.plan/3`), and
  # leaves everything else for `Mutare.Transform`'s module-statement classifier.
  # `Mutare.Transform` then walks `items` in order, threading ids and rendering each.
  #
  # An item is one of:
  #
  #   * `{:lift, %FunctionPlan{}}` — a clause group to duplicate behind a dispatcher;
  #   * `{:in_place, [clause]}`    — a clause group whose clauses stay put (bodies
  #     still mutate); used for groups that can't or needn't lift, and for
  #     non-consecutive clauses, single clauses with spliced arguments, and every
  #     clause inside a parenthesized statement block (`parenthesized/2`);
  #   * `{:statement, node}`       — any other statement, classified by
  #     `Mutare.Transform` as a nested scope, a statement block, a macro block, or
  #     compile-time scaffold.

  alias Mutare.Transform.Diagnostics

  alias Mutare.Lifting
  alias Mutare.Transform.Calls
  alias Mutare.Transform.Config
  alias Mutare.Transform.FunctionPlan
  alias Mutare.Transform.Meta

  @type item ::
          {:lift, FunctionPlan.t()}
          | {:in_place, [Macro.t()]}
          | {:statement, Macro.t()}

  @type t :: %__MODULE__{
          items: [item()],
          skip_lifting_matches: MapSet.t(Lifting.skip_entry())
        }

  defstruct items: [], skip_lifting_matches: MapSet.new()

  @doc """
  Plan a statement sequence into classified `items`.

  `config` supplies the `file` (attributing the advisory warnings), the
  `skip_lifting` entry set, and the `warnings` gate — the scan/count pass warns;
  the render pass, report-time re-derivation, and poison rebuilds re-run the same
  pipeline and pass `warnings: false` so each advisory is printed once.

  `skip_lifting_matches` records the normalized entries this sequence matched, so
  `Mutare.Schema` can union them across the count pass and surface configured
  entries that matched nothing anywhere.
  """
  @spec build([Macro.t()], [Mutare.Mutator.Spec.t()], Config.t(), Lifting.enclosing()) :: t()
  def build(statements, mutators, %Config{} = config, module) do
    chunks = chunk_clause_runs(statements)
    skipped = skipped_signatures(chunks, module, config.skip_lifting)
    non_consecutive = non_consecutive_signatures(chunks)
    metaprogrammed = metaprogrammed_heads(chunks)
    delegated = delegated_heads(chunks)
    piped = piped_signatures(chunks)

    # Each blocked signature gets exactly one warning, for its binding reason.
    # User-requested `:skip_lifting` wins the diagnosis: it is the most direct
    # explanation and intentionally suppresses the other lifting warnings for
    # that signature.
    # Delegation wins the diagnosis when it applies — the delegate is a concrete,
    # named sibling clause, the most specific thing we can tell the user, and no
    # other remedy restores lifting while it exists. Metaprogramming wins over
    # non-consecutive: grouping the clauses can't enable lifting (the generated
    # clauses still force in-place), so the non-consecutive advice ("group the
    # clauses") would mislead.
    if config.warnings do
      warn_skipped(skipped, module, config.file)

      warn_delegated(
        delegated_signatures(chunks, delegated) |> without_skipped(skipped),
        config.file
      )

      warn_metaprogrammed(
        metaprogrammed_signatures(chunks, metaprogrammed, delegated) |> without_skipped(skipped),
        config.file
      )

      warn_non_consecutive(
        non_consecutive_only(non_consecutive, metaprogrammed, delegated, skipped),
        config.file
      )

      warn_piped(without_skipped(piped, skipped), config.file)
    end

    items =
      Enum.map(chunks, fn
        {:other, statement} ->
          plan_ungrouped(statement)

        {:clauses, clauses} ->
          plan_clause_group(
            clauses,
            skipped,
            non_consecutive,
            metaprogrammed,
            delegated,
            piped,
            mutators
          )
      end)

    %__MODULE__{items: items, skip_lifting_matches: matched_entries(skipped, module)}
  end

  @doc """
  Plan the statements inside parentheses: every clause stays in place.

  Parentheses around module statements introduce no scope, so a function's
  clauses can sit on both sides of one. A dispatcher planned for the clauses
  inside would shadow those outside with no mutant active. The enclosing
  sequence already declines to lift a signature defined in here, since it
  reads these heads as it reads any definition nested in a statement.
  """
  @spec parenthesized([Macro.t()], Config.t()) :: t()
  def parenthesized(statements, %Config{} = config) do
    chunks = chunk_clause_runs(statements)
    if config.warnings, do: warn_parenthesized(clause_group_signatures(chunks), config.file)

    items =
      Enum.map(chunks, fn
        {:other, statement} -> plan_ungrouped(statement)
        {:clauses, clauses} -> {:in_place, clauses}
      end)

    %__MODULE__{items: items}
  end

  # A splice leaves the clause outside fixed-arity runs, so the head
  # collector blocks lifting every arity of its name. Its body still has
  # all the semantics of an ordinary function, including return positions.
  defp plan_ungrouped({vis, _, [head | _]} = node) when vis in [:def, :defp] do
    if definition_form(node) == vis and match?({_, :unknown}, name_arity(head)),
      do: {:in_place, [node]},
      else: {:statement, node}
  end

  defp plan_ungrouped(statement), do: {:statement, statement}

  @doc """
  The `{visibility, name, arity}` of a bare, fixed-arity `def`/`defp` clause, or `nil` for anything
  else. Public so `Mutare.Transform` can tell a clause-bearing block apart from a
  plain one without re-deriving the shape.
  """
  @spec clause_signature(Macro.t()) :: FunctionPlan.signature() | nil
  def clause_signature({vis, _meta, [head | _rest]} = node) when vis in [:def, :defp] do
    if Calls.kernel_call?(node) do
      case name_arity(head) do
        {name, arity} when is_integer(arity) -> {vis, name, arity}
        _ -> nil
      end
    end
  end

  def clause_signature(_), do: nil

  # --- clause-group classification ------------------------------------------

  defp plan_clause_group(
         clauses,
         skipped,
         non_consecutive,
         metaprogrammed,
         delegated,
         piped,
         mutators
       ) do
    signature = clause_signature(hd(clauses))
    {_vis, name, arity} = signature

    # Non-consecutive heads can't be lifted (for now). A dispatcher is a catch-all
    # for the whole signature, so lifting one run would shadow the others; and
    # lifting every run as one unit relocates each clause's body to the
    # dispatcher's position — which silently changes semantics when a compile-time
    # `@attr` read between the heads resolves differently there
    # (`@a 1; def f(0), do: @a; @a 2; def f(1), do: @a`). Fall back to in-place;
    # guard/clause-drop mutants are simply not offered for such functions.
    #
    # Same hazard, different source: a function whose clause set is *augmented by
    # compile-time metaprogramming* — a module-level `for`/macro that `def`s the
    # same signature (`def code(integer) when …` beside `for … do def code(atom) …`).
    # Those generated clauses are invisible here (they live inside an `{:other}`
    # statement), so the run looks complete and consecutive; lifting it installs a
    # dispatcher that shadows every metaprogrammed clause and forwards to a lifted
    # group missing them — a guaranteed `FunctionClauseError`. Refuse to lift any
    # signature whose head is also generated inside a non-`def` statement.
    #
    # A `defdelegate` sharing the name/arity is the same shadowing hazard in its
    # most idiomatic form ("one explicit clause for the special case, delegate the
    # rest" — hit for real on `Phoenix.Controller.assign/2`): the delegate expands
    # to a sibling `def` clause invisible to this grouping, so the lifted run's
    # unconditional public wrapper would shadow it and the delegate's inputs would
    # crash *at baseline*, no mutant active.
    #
    # Both sets are keyed by exact {name, arity} — a same-named function at
    # another arity keeps its lifted mutants — degrading to an arity-wildcard on
    # the bare name only where `unquote_splicing` makes a generated head's arity
    # unknowable. `collect_heads/3` owns the walk, its keying, and its pruning
    # rules (including why macro bodies — `__using__` boilerplate above all —
    # don't count).
    #
    # A clause written as a pipe (`f(x) |> def(do: x)`) is declined for a different
    # reason: lifting would have to respell the definition, and its footprint is the
    # pipe's (`piped_signatures/1`).
    if signature in skipped or signature in non_consecutive or signature in piped or
         blocked?({name, arity}, metaprogrammed) or blocked?({name, arity}, delegated) do
      {:in_place, clauses}
    else
      case FunctionPlan.plan(signature, clauses, mutators) do
        {:lift, plan} -> {:lift, plan}
        :in_place -> {:in_place, clauses}
      end
    end
  end

  # The definition macros a statement can invoke *qualified*. Checked by name before resolving,
  # so an ordinary `String.upcase(x)` costs nothing.
  @definition_macros [:def, :defp, :defdelegate]
  @kernel_key Calls.module_key(Kernel)

  @doc false
  # The definition macro a statement invokes, seeing through a **qualified** call
  # (`Kernel.def f(x)`, or an aliased `K.def` — `Resolve` has already stamped the module), or
  # `nil` for a node that invokes none. A qualified clause is as real as a bare one: invisible,
  # the literal run beside it looks complete, and lifting installs a dispatcher that shadows it —
  # a `FunctionClauseError` at *baseline*, no mutant active. Public for
  # `Mutare.Transform.UnitReturns`, which blocks such a signature for the same reason.
  #
  # Only the definition forms are read through a qualifier. A qualified `Kernel.defmacro` is left
  # unrecognised on purpose: missing a scope *boundary* only over-blocks (its quoted defs read as
  # metaprogrammed heads), and over-blocking costs mutants where under-blocking crashes.
  @spec definition_form(Macro.t()) :: atom() | nil
  def definition_form({form, _meta, args} = node) when is_atom(form) and is_list(args),
    do: if(Calls.kernel_call?(node), do: form)

  def definition_form({{:., _, [_module, fun]}, _meta, args} = node)
      when fun in @definition_macros and is_list(args) do
    case Calls.resolved_call(node) do
      {@kernel_key, ^fun, _args, _rebuild} -> fun
      _other -> nil
    end
  end

  def definition_form(_node), do: nil

  @doc false
  # The head(s) one `defdelegate` names. It historically accepted a **list** of them (deprecated
  # but still compiling), and Sourceror wraps a list literal in a single-child `:__block__` — so
  # unwrap that first, or the whole list reads as one opaque head called `__block__/1` and the
  # signatures it defines go unseen. Public for `Mutare.Transform.UnitReturns`, which blocks
  # those signatures.
  @spec delegate_heads(Macro.t()) :: [Macro.t()]
  def delegate_heads({:__block__, _meta, [heads]}) when is_list(heads), do: heads
  def delegate_heads(funs), do: List.wrap(funs)

  @doc false
  # A spliced argument list hides the arity but leaves the name visible.
  # Only a dynamic name prevents even name-wide blocking. UnitReturns
  # and the import and lifting safeguards all need the same distinction.
  @spec name_arity(Macro.t()) :: {atom(), non_neg_integer() | :unknown} | :error
  def name_arity({:when, _, [call | _guards]}), do: name_arity(call)

  # `def unquote(head)` splices the *whole* head in — name and arity both unknowable, and
  # `:unquote` is not a definable name, so this is the `def unquote(name)(…)` hole in its other
  # spelling rather than a function called `unquote/1`.
  def name_arity({:unquote, _, [_head]}), do: :error

  def name_arity({name, _, args}) when is_atom(name) and is_list(args) do
    if Enum.any?(args, &match?({:unquote_splicing, _, [_]}, &1)),
      do: {name, :unknown},
      else: {name, length(args)}
  end

  def name_arity({name, _, context}) when is_atom(name) and is_atom(context), do: {name, 0}
  def name_arity(_), do: :error

  # --- clause-run chunking ---------------------------------------------------

  # Group maximal runs of consecutive clauses that share {visibility, name, arity}.
  # A signature appearing in more than one run is "non-consecutive" (see
  # non_consecutive_signatures/1) and is never lifted.
  defp chunk_clause_runs(statements) do
    statements
    |> Enum.reduce([], fn statement, acc ->
      case {clause_signature(statement), acc} do
        {nil, acc} ->
          [{:other, statement} | acc]

        {sig, [{:clauses, sig, clauses} | rest]} ->
          [{:clauses, sig, [statement | clauses]} | rest]

        {sig, acc} ->
          [{:clauses, sig, [statement]} | acc]
      end
    end)
    |> Enum.map(fn
      {:clauses, _sig, clauses} -> {:clauses, Enum.reverse(clauses)}
      other -> other
    end)
    |> Enum.reverse()
  end

  # The deduplicated signatures of all top-level clause groups.
  defp clause_group_signatures(chunks) do
    chunks
    |> Enum.flat_map(fn
      {:clauses, clauses} -> [clause_signature(hd(clauses))]
      {:other, _statement} -> []
    end)
    |> Enum.uniq()
  end

  # Signatures whose clauses are split across more than one consecutive run —
  # something (another definition, a module attribute) appears between them.
  # These are the functions Transform refuses to lift.
  defp non_consecutive_signatures(chunks) do
    chunks
    |> Enum.flat_map(fn
      {:clauses, clauses} -> [clause_signature(hd(clauses))]
      {:other, _statement} -> []
    end)
    |> Enum.frequencies()
    |> Enum.flat_map(fn
      {signature, count} when count > 1 -> [signature]
      {_signature, _count} -> []
    end)
    |> MapSet.new()
  end

  # The non-consecutive signatures whose binding reason really *is* being
  # non-consecutive — i.e. not also skipped, metaprogrammed, or delegated.
  # Dropping those here avoids a misleading "group the clauses" suggestion that
  # grouping would not honour.
  defp non_consecutive_only(non_consecutive, metaprogrammed, delegated, skipped) do
    Enum.reject(non_consecutive, fn {vis, name, arity} ->
      {vis, name, arity} in skipped or blocked?({name, arity}, metaprogrammed) or
        blocked?({name, arity}, delegated)
    end)
  end

  # `Lifting.skip?/4` is `false` for a `nil` (top-level) or unresolved-sentinel module,
  # so those scopes yield the empty set with no special clause here.
  defp skipped_signatures(chunks, module, skip_lifting) do
    chunks
    |> clause_group_signatures()
    |> Enum.filter(fn {_vis, name, arity} -> Lifting.skip?(skip_lifting, module, name, arity) end)
    |> MapSet.new()
  end

  # The normalized entries the skip set matched here. `skipped` is non-empty only for a
  # real (resolved) module, so `module` is never `nil`/the sentinel when this builds an
  # entry.
  defp matched_entries(skipped, module) do
    MapSet.new(skipped, fn {_vis, name, arity} -> {module, Atom.to_string(name), arity} end)
  end

  # Warn once per blocked signature, file-prefixed. Each caller supplies the message body for a
  # `{name, arity}` — the four lift-refusal diagnoses differ only in that text.
  defp warn(signatures, file, message_fn) do
    Enum.each(signatures, fn {_vis, name, arity} ->
      Diagnostics.warn(fn -> "#{file}: " <> message_fn.(name, arity) end, :log)
    end)
  end

  defp warn_skipped(signatures, module, file) do
    warn(signatures, file, fn name, arity ->
      "#{inspect(module)}.#{name}/#{arity} matched :skip_lifting — not lifting " <>
        "(no guard, head-pattern, or clause-drop mutants for it)"
    end)
  end

  defp without_skipped(signatures, skipped),
    do: Enum.reject(signatures, &MapSet.member?(skipped, &1))

  # Lifting is silently disabled for non-consecutive clauses, which costs that
  # function its guard and clause-drop mutants. Warn once per signature so the
  # gap is visible (and actionable — grouping the clauses restores lifting).
  defp warn_non_consecutive(signatures, file) do
    warn(signatures, file, fn name, arity ->
      "clauses of #{name}/#{arity} are non-consecutive — not lifting " <>
        "(no guard or clause-drop mutants for it); group the clauses to enable lifting"
    end)
  end

  # The clause groups holding a definition written as a pipe: `f(x) |> def(do: x)` is
  # `def(f(x), do: x)` to every pass, the planner included. Its body mutates in place like
  # any other; a lifted copy would be rendered as that pipe again, and a dropped clause's
  # deletion would have to cover the pipe. Nobody writes one outside a test, so the group is
  # left in place and the warning names the spelling that lifts.
  defp piped_signatures(chunks) do
    for {:clauses, clauses} <- chunks,
        Enum.any?(clauses, &Meta.written_pipe_meta/1),
        uniq: true,
        do: clause_signature(hd(clauses))
  end

  defp warn_piped(signatures, file) do
    warn(signatures, file, fn name, arity ->
      "a clause of #{name}/#{arity} is written as a pipe into `def` — not lifting " <>
        "(no guard, head-pattern, or clause-drop mutants for it); " <>
        "write it as `def #{name}(…)` to enable lifting"
    end)
  end

  # A clause inside parentheses is never lifted, and the enclosing sequence declines to
  # lift the clauses beside it. Removing the parentheses is the whole remedy, so say so.
  defp warn_parenthesized(signatures, file) do
    warn(signatures, file, fn name, arity ->
      "clauses of #{name}/#{arity} are inside parentheses — not lifting them or the " <>
        "function's other clauses (no guard, head-pattern, or clause-drop mutants for it); " <>
        "remove the parentheses to enable lifting"
    end)
  end

  # --- metaprogramming-augmented signatures ----------------------------------

  # Heads `def`/`defp`'d *inside* a non-clause statement (a module-level `for`,
  # `if`, `Enum.each`, macro body, …). A function with such a head may gain
  # clauses at compile time that aren't visible as top-level `def` statements, so
  # its top-level run is not the whole function and must not be lifted (the
  # dispatcher would shadow the generated clauses). Collected by the shared
  # `collect_heads/4` walk — see its comment for the pruning and keying rules.
  defp metaprogrammed_heads(chunks), do: collect_chunk_heads(chunks, [:def, :defp])

  # The top-level clause-group signatures blocked from lifting by metaprogramming,
  # for the warning. Deduplicated by signature. Metaprogramming outranks
  # non-consecutiveness as the diagnosis, but yields to delegation — see the
  # precedence note in `build/4`.
  defp metaprogrammed_signatures(chunks, metaprogrammed, delegated) do
    chunks
    |> clause_group_signatures()
    |> Enum.filter(fn {_vis, name, arity} ->
      blocked?({name, arity}, metaprogrammed) and not blocked?({name, arity}, delegated)
    end)
  end

  # Mirror of warn_non_consecutive/2 for the metaprogramming case. Not user-fixable
  # (the generated clauses are intentional), but the coverage gap should still be
  # visible.
  defp warn_metaprogrammed(signatures, file) do
    warn(signatures, file, fn name, arity ->
      "clauses of #{name}/#{arity} are augmented by compile-time " <>
        "metaprogramming — not lifting (no guard or clause-drop mutants for it)"
    end)
  end

  # --- defdelegate siblings ---------------------------------------------------

  # Heads defined by a `defdelegate` anywhere in this statement sequence (top
  # level, or nested inside a non-clause statement — the same `collect_heads/4`
  # walk the metaprogrammed set uses). A delegate expands to a plain `def` clause
  # of its head's exact name/arity, but its AST form is `:defdelegate`, invisible
  # to clause_signature/1 — so a sibling top-level run of the same signature
  # looks complete and would lift, installing an unconditional public wrapper
  # that shadows the delegate clause and crashes the delegate's inputs at
  # *baseline*, no mutant active.
  defp delegated_heads(chunks), do: collect_chunk_heads(chunks, [:defdelegate])

  # The top-level clause-group signatures blocked from lifting by a defdelegate
  # sibling, for the warning. Delegation is the binding diagnosis whenever it
  # applies — see the precedence note in `build/4`.
  defp delegated_signatures(chunks, delegated) do
    chunks
    |> clause_group_signatures()
    |> Enum.filter(fn {_vis, name, arity} -> blocked?({name, arity}, delegated) end)
  end

  # Mirror of warn_metaprogrammed/2 for the defdelegate case: the delegate is an
  # invisible sibling clause, so lifting is refused and the mutant gap should be
  # visible.
  defp warn_delegated(signatures, file) do
    warn(signatures, file, fn name, arity ->
      "#{name}/#{arity} is also defined by a defdelegate — not lifting " <>
        "(no guard or clause-drop mutants for it)"
    end)
  end

  # --- nested-head collection (the shared walk) -------------------------------

  # Both safety-net sets — metaprogrammed def/defp heads and defdelegate heads —
  # come from this one walk over the non-clause statements, returning
  # `{exact, wildcard}`: a MapSet of `{name, arity}` pairs plus a MapSet of bare
  # names blocked at *every* arity. Query with `blocked?/2`.
  #
  # Keying: a head found inside a `for`/`if`/`Enum.each` body usually has a
  # statically certain arity — `def code(unquote(atom))` is arity 1 no matter
  # what `atom` unquotes to — so it blocks only its own `{name, arity}` and
  # same-named functions at other arities keep their lifted mutants (the
  # Phoenix.Presence collateral: `__using__` boilerplate reusing short names at
  # a shifted arity cost real functions their guard/clause-drop mutants).
  # `unquote_splicing` in the args is the exception — the real arity is
  # unknowable — so such a head degrades to the bare-name wildcard. A fully
  # dynamic name (`def unquote(name)(…)`, or the whole-head `def unquote(head)`)
  # is statically invisible and
  # contributes nothing: the accepted residual hole (see NOTES
  # "Metaprogramming-augmented clauses"). Defaults in a generated head
  # contribute only the full arity — an explicit def at an implied lower arity
  # cannot legally coexist with the defaults anyway ("def f/1 conflicts with
  # defaults from f/2" is a compile error).
  #
  # Pruned as scope boundaries — their defs can't add clauses here:
  #
  #   * nested `defmodule`/`defimpl`/`defprotocol` — a different module scope;
  #   * `defmacro`/`defmacrop` bodies — a macro's body runs (all but the
  #     definition-time exception below) only
  #     where the macro is *invoked*, and no invocation can target this module's
  #     own top level: a local macro call in the module body does not compile
  #     ("undefined function" — the module's own macros don't exist until it is
  #     compiled, the same principle that forbids `use __MODULE__` and
  #     `@before_compile __MODULE__`), and inside a function body a generated
  #     `def` is illegal ("cannot invoke def inside function"). All verified
  #     empirically; the `use`-boilerplate shape this recovers is pinned in
  #     lift_test. So quoted defs in `__using__`/`__before_compile__`/any
  #     def-generating macro target only *other* modules.
  #
  # A bare module-level `quote` (outside any macro definition) is NOT pruned:
  # its AST can be fed to `Module.eval_quoted(__MODULE__, …)`, which really does
  # inject defs into this module — scanning it is what keeps that shape safe.
  #
  # Known hole, pre-existing and left open: a **definition-time `unquote`** in a
  # `def`/`defmacro` body — `defmacro g, do: unquote((def f(:bad), do: :pending;
  # :ok))` — is evaluated while *this* module compiles, so it really does add a
  # clause, invocation-only reasoning notwithstanding. This walk never sees it
  # (a clause chunk's interior is not scanned, and a macro body is pruned), so a
  # run beside it can still be lifted and shadow it. See NOTES
  # "Metaprogramming-augmented clauses"; `Mutare.Transform.UnitReturns` does
  # account for it (`nesting_kind/2`), because a miss there is only lost mutants.
  #
  # Accepted limitation: only literal def nodes in *this module's source* are
  # visible. A def manufactured by an opaque module-level macro call (`use
  # SomeLib`, `defmemo f(x) do … end`, a remote def-generating macro) is a call
  # node with no def AST inside — nothing static here can see the clauses it
  # mints. See NOTES "Metaprogramming-augmented clauses" for why that is
  # accepted and the half-built `Uses`-expansion mitigation if it ever bites.
  defp collect_chunk_heads(chunks, forms) do
    Enum.reduce(chunks, {MapSet.new(), MapSet.new()}, fn
      {:other, statement}, acc -> collect_heads(statement, forms, acc)
      {:clauses, _clauses}, acc -> acc
    end)
  end

  # Whether `{name, arity}` is blocked by a collected `{exact, wildcard}` set.
  defp blocked?({name, arity}, {exact, wildcard}),
    do: name in wildcard or {name, arity} in exact

  @scope_boundaries [:defmodule, :defimpl, :defprotocol, :defmacro, :defmacrop]

  @doc false
  # Whether `node` opens a scope whose definitions belong to *something other than* the enclosing
  # module body — and really is the `Kernel` macro it looks like. `import Kernel, except:
  # [defmodule: 2]` puts somebody else's `defmodule/2` in scope, which may splice its block
  # straight into the caller; treated as a boundary, its definitions go unseen, the run beside
  # them reads as complete, and the lifted dispatcher shadows them — `FunctionClauseError` at
  # *baseline*. Declining to prune a displaced one only ever over-blocks, which costs mutants.
  # Public for `Mutare.Transform.UnitReturns`, whose walk prunes the same set.
  @spec scope_boundary?(Macro.t()) :: boolean()
  def scope_boundary?({form, _meta, _args} = node) when form in @scope_boundaries,
    do: Calls.kernel_call?(node)

  def scope_boundary?(_node), do: false

  defp collect_heads(statement, forms, initial) do
    {_ast, acc} =
      Macro.prewalk(statement, initial, fn
        node, acc when is_tuple(node) and tuple_size(node) == 3 ->
          # A boundary is pruned by returning a leaf, so prewalk does not descend into it.
          if scope_boundary?(node),
            do: {:__mutare_pruned__, acc},
            else: collect_if_definition(node, forms, acc)

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp collect_if_definition({_form, _meta, [_ | _]} = node, forms, acc) do
    form = definition_form(node)
    if form in forms, do: {node, collect_node(form, node, acc)}, else: {node, acc}
  end

  defp collect_if_definition(node, _forms, acc), do: {node, acc}

  defp collect_node(:defdelegate, {_form, _meta, [funs | _opts]}, acc) do
    funs |> delegate_heads() |> Enum.reduce(acc, &classify_head/2)
  end

  defp collect_node(form, {_form, _meta, [head | _rest]}, acc) when form in [:def, :defp] do
    classify_head(head, acc)
  end

  defp collect_node(_form, _node, acc), do: acc

  defp classify_head(head, {exact, wildcard} = acc) do
    case name_arity(head) do
      # A dynamic name — statically invisible; the accepted residual hole.
      :error ->
        acc

      {name, :unknown} ->
        {exact, MapSet.put(wildcard, name)}

      signature ->
        {MapSet.put(exact, signature), wildcard}
    end
  end

  # --- local definitions, for import rebuilds ----------------------------------

  @typedoc """
  What a module body may define: the exact `{name, arity}` pairs, the names defined at an
  arity the source does not show, or `:any` when a head's name is spliced in.
  """
  @type definitions :: {MapSet.t({atom(), arity()}), MapSet.t(atom())} | :any

  @doc false
  # Every function, macro and guard `body` may define, for `Mutare.Transform.Imports`: a
  # renamed bare call to an import stays bare only when no local definition shares the
  # import's names, since a bare call that both answer does not compile. That reader needs the
  # opposite bias from the lifting walk above. Over-reading here only qualifies a mutant that
  # could have stayed bare; missing a definition leaves a mutant that fails to compile and is
  # recovered as poison. So this walk:
  #
  #   * reads every statement, the top-level clauses included;
  #   * records `defmacro`/`defmacrop`/`defguard`/`defguardp` heads beside `def`/`defp` and
  #     `defdelegate`;
  #   * expands a head's defaults to every arity it defines;
  #   * answers `:any` for a head whose name it cannot read (`def unquote(name)(…)`, the
  #     whole-head `def unquote(head)`), since that could be any name.
  #
  # A definition's body is pruned (it defines nothing in this module, bar the definition-time
  # `unquote` hole the lifting walk describes), and so is a nested module, whose definitions
  # are its own. A module-level `quote` is read, as the lifting walk reads it. What stays
  # invisible is what no static reading sees: a definition minted by an opaque macro call
  # (`use SomeLib`, a custom `defthing`) or by `Module.eval_quoted` over an AST held in a
  # variable.
  #
  # `Mutare.Transform.Resolve` calls this before it walks the body, so `definition_form/1` sees
  # no displacement stamps yet and reads every bare definition head as `Kernel`'s. A displaced
  # one is therefore over-read, which is the safe direction.
  @spec definitions(Macro.t()) :: definitions()
  def definitions(body) do
    {_ast, definitions} =
      Macro.prewalk(body, {MapSet.new(), MapSet.new()}, &collect_definition/2)

    definitions
  end

  @doc false
  # Whether the reading shows `name/arity` defined, for `Mutare.Transform.Resolve`: a bare call
  # to it is that definition, not an import's. Only an exact pair shows it. A name defined at
  # an arity the source hides, or `:any`, shows nothing about this arity. The reading's bias
  # carries over: a head it over-reads (a displaced `def`, one in a module-level `quote`) is
  # taken for a definition here too.
  @spec defines?(definitions(), atom(), arity()) :: boolean()
  def defines?({exact, _wildcard}, name, arity), do: MapSet.member?(exact, {name, arity})
  def defines?(:any, _name, _arity), do: false

  @own_definitions [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp]
  @nested_scopes [:defmodule, :defimpl, :defprotocol]

  # Once some name is unreadable, nothing further can narrow the answer.
  defp collect_definition(_node, :any), do: {:__mutare_pruned__, :any}

  defp collect_definition({_form, _meta, [head | _rest]} = node, acc) do
    case definition_form(node) do
      form when form in @own_definitions ->
        {:__mutare_pruned__, add_head(head, acc)}

      :defdelegate ->
        {:__mutare_pruned__, head |> delegate_heads() |> Enum.reduce(acc, &add_head/2)}

      form when form in @nested_scopes ->
        {:__mutare_pruned__, acc}

      _other ->
        {node, acc}
    end
  end

  defp collect_definition(node, acc), do: {node, acc}

  defp add_head(_head, :any), do: :any

  defp add_head(head, {exact, wildcard}) do
    case name_arity(head) do
      :error ->
        :any

      {name, :unknown} ->
        {exact, MapSet.put(wildcard, name)}

      {name, arity} ->
        {Enum.into((arity - default_count(head))..arity, exact, &{name, &1}), wildcard}
    end
  end

  # `def f(a, b \\ 1)` defines `f/1` as well as `f/2`.
  defp default_count({:when, _, [call | _guards]}), do: default_count(call)

  defp default_count({_name, _, args}) when is_list(args),
    do: Enum.count(args, &match?({:\\, _, _}, &1))

  defp default_count(_head), do: 0
end
