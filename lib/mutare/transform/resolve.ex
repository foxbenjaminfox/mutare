defmodule Mutare.Transform.Resolve do
  @moduledoc false
  # The unified lexical name-resolution pre-pass: one walk over the parsed (Sourceror) AST
  # that threads a single scoped environment and stamps every call with the module it refers
  # to, so the call-matching mutator families recognise it. It is the driver; the *rules*
  # live in two cohesive vocabulary modules — `Mutare.Transform.Aliases` (for `alias`,
  # stamping a remote call's `__aliases__` module node) and `Mutare.Transform.Imports` (for
  # `import`, stamping a bare call). `Mutare.Transform.Calls.resolved_call/1` is the reader
  # both feed.
  #
  # ## Why one walk (aliases and imports interleave)
  #
  # `alias` and `import` share one lexical scope and must be folded *together*, in source
  # order, because they interact:
  #
  #     import Foo.B    # imports the module Foo.B
  #     alias A.B       # now the name `B` resolves to A.B
  #     import B        # imports A.B (the alias is in force) — a *different* module
  #
  # A single left-to-right fold over each statement sequence gets this right by construction:
  # `register/2` extends the alias env (via `Aliases.register`) *and* the import env (via
  # `Imports.register`, which resolves its module path through the alias env in force) at each
  # statement, and each statement is walked under the env established by its predecessors.
  # Nested scopes inherit the environment and keep their additions local. Parenthesized
  # statement blocks belong to the surrounding scope. This is also why there is one walk
  # rather than two passes: a second pass would rebuild the same alias env to resolve imports.
  #
  # Environment.Inputs: `aliases` (the alias map), `imports` (`%{module_path => selector}`), `kernel`
  # (the tracked `Kernel` selector, default `:all`), and `module` (the enclosing module, `nil` at the top level — the one piece of module
  # scope this pass tracks, so `Mutare.Transform.ModuleScope` can fold the implicit alias a nested
  # `defmodule` introduces; a call to a sibling nested module by short name then resolves to the
  # module Elixir defines, matching a `:call_routes` entry keyed on it). Bare function captures
  # (`&fun/N`) are not calls syntactically, but when
  # `fun/N` resolves to an import they get the same import stamp a synthesized `fun(args…)` probe
  # needs for capture mutation.

  alias Mutare.CallRouting.Registry, as: Routes
  alias Mutare.CallRouting.Registry.Entry
  alias Mutare.CallRouting.Spec
  alias Mutare.Reflection
  alias Mutare.Transform.{Aliases, Imports, KeywordRouting, Meta, MetaKeys, ModuleScope}
  alias Mutare.Transform.{ModulePlan, QuoteStructure, Uses}
  alias Mutare.Transform.Meta.Lifecycle
  alias Mutare.Transform.Resolve.Environment
  alias Mutare.Transform.WrittenPipe
  alias Mutare.Transform.Resolve.{ArgumentMarks, Arguments, NodeIds, OperandPositions, RouteStamp}
  alias Mutare.Transform.StructuralForms

  @doc "Stamp remote calls, bare imported calls, and bare imported captures with their resolved module."
  @spec annotate(Macro.t()) :: Macro.t()
  def annotate(ast), do: annotate(ast, %Routes{routes: %{}, hosts: []})

  @doc """
  As `annotate/1`, plus stamp each call with a matching route (in the
  `registry` built by `Mutare.CallRouting.Registry.build/3`) with its per-argument routing under
  `meta[:mutare_route]`, so the analyzer routes a pattern/opaque argument correctly
  instead of mutating it. The registry is carried in the env (read-only) and
  consulted at each remote and bare call, for functions and macros alike.

  `opts` carries the pass's diagnostics wiring: `:warnings` (default `true`) gates the
  advisory classifier warnings `RouteStamp` may print, and `:file` labels them. The
  transform's two-phase callers disable warnings on re-runs of the same source so each
  is printed once (see `Mutare.Transform`'s `:warnings` option).
  """
  @spec annotate(Macro.t(), Routes.registry(), keyword()) :: Macro.t()
  def annotate(ast, registry, opts \\ []) do
    ast
    |> NodeIds.stamp()
    |> OperandPositions.stamp(opts[:source])
    |> walk(Environment.new(registry, opts))
  end

  # Every call retains the environment it was resolved in (`retain_environment/2`), and a
  # *routed* call's enters the context here, for a host's explicit re-entry into Elixir:
  # only a route leaves source beneath a call unwalked, so only there is a retained
  # environment the one to read preserved syntax in. Foreign syntax itself is never walked:
  # even an `alias` or `import` inside it belongs to the DSL. Islands start in the
  # environment at the enclosing call, then scope normally. An ordinary call's retained
  # environment is for `reroute/2`, which routes what a mutator rebuilt it into.
  @doc false
  @spec context(Macro.t(), map()) :: map()
  def context({_head, meta, _args}, context) do
    case {routed?(meta), Keyword.fetch(meta, MetaKeys.resolution_key())} do
      {true, {:ok, env}} -> Map.put(context, :resolution, env)
      _unrouted_or_bare -> context
    end
  end

  defp routed?(meta), do: Meta.routing(meta) == :skip or is_list(Meta.routing(meta))

  # Resolve a region in the environment a routed call retained: what `Mutare.Analyze` runs
  # ahead of an island's analysis (`expression_mutations/3`), and offers a host on its own
  # as `Mutare.Analyze.resolve/2` for the calls its DSL embeds.
  @doc false
  @spec expression(Macro.t(), map()) :: Macro.t()
  def expression(subtree, %{resolution: env}) do
    resolved = walk(subtree, env)
    env.on_resolve.(resolved)
    resolved
  end

  def expression(subtree, _context), do: subtree

  # Readers of preserved expressions need local directives in source order, without
  # resolving calls, expanding uses, or invoking classifiers inside the boundary.
  @doc false
  @spec advance_context(Macro.t(), map()) :: map()
  def advance_context(stmt, %{resolution: _} = context),
    do: ModuleScope.reduce_statements(stmt, context, &advance_statement/2)

  def advance_context(_stmt, context), do: context

  defp advance_statement(stmt, %{resolution: env} = context) do
    aliases = register_aliases(stmt, env)

    {imports, kernel} =
      Imports.register(stmt, aliases, env.inputs.module, env.inputs.imports, env.inputs.kernel)

    %{
      context
      | resolution: %{
          env
          | inputs: %{env.inputs | aliases: aliases, imports: imports, kernel: kernel}
        }
    }
  end

  # Relocation and binding analysis must recognize preserved Kernel stages without
  # resolving the surrounding syntax or invoking its classifiers. Read only the operator
  # identity from the boundary's retained environment, advanced by local directives.
  @doc false
  @spec kernel_pipe?(Macro.t(), map()) :: boolean()
  def kernel_pipe?({:|>, meta, args}, %{resolution: env}) do
    {_meta, module_key} = resolve_pipe_call(meta, args, env)
    module_key == [:Kernel]
  end

  def kernel_pipe?(pipe, _context), do: Mutare.Transform.Calls.kernel_call?(pipe)

  # The `Kernel` form a call is, read as `Calls.kernel_form/1` reads a stamped one — by
  # identity, so `Kernel.if` and `K.if` are `:if` — and, for a call this pass did not walk
  # (inside a skipped call's argument), through the boundary's retained environment. Such a
  # call carries no stamp, and its spelling says nothing: a displaced `if/2` would read as
  # Kernel's conditional, an aliased `K.if` or absolute `Elixir.Kernel.if` as another
  # module's function, a `Kernel.if` under `alias Other, as: Kernel` as Kernel's. That
  # `Calls.resolved_call/1` answers is no evidence of a stamp either — it reads any
  # `Mod.fun` receiver's literal path where no stamp says otherwise — so the identity is
  # `preserved_identity/4`'s, which takes a stamp where there is one and resolves the
  # written name where there is none. `nil` for any other call.
  @doc false
  @spec kernel_form(Macro.t(), map()) :: atom() | nil
  def kernel_form({form, meta, args}, %{resolution: env})
      when is_list(meta) and is_list(args) do
    case preserved_identity(form, meta, args, env) do
      {[:Kernel], fun} -> fun
      _other -> nil
    end
  end

  def kernel_form(node, _context), do: Mutare.Transform.Calls.kernel_form(node)

  # A read-only effective call for binding analysis. The preserved source is not
  # rewritten or routed. Grouped RHS nodes are stages, just as in Kernel's expansion.
  @doc false
  @spec preserved_pipe_call(Macro.t(), map()) :: Macro.t() | nil
  def preserved_pipe_call({:|>, meta, [left, right]} = pipe, context) do
    if kernel_pipe?(pipe, context) do
      case right do
        {:|>, _, [_, _]} ->
          preserved_pipe_call(WrittenPipe.flatten_right(meta, left, right), context)

        _ ->
          direct_call(left, right)
      end
    end
  end

  # A read-only route for a call in a preserved region — an argument of a skipped call, which
  # this pass did not walk — so `Mutare.Transform.BindingFacts`' readers can read its
  # declared positions: skip withholds mutation and
  # nested routing, not evaluation, and `destructure/2` binds under a skipped wrapper as it
  # does anywhere — skipped itself or not. The call's identity is resolved through the
  # boundary's retained environment, advanced by local directives, and its meaning read from
  # the registry exactly as `RouteStamp` reads a stamped skip's; only a **static** route
  # answers. A `:routing` classifier is never invoked in a
  # region it was withheld from, and its call reads as `:unknown` — not as unrouted: a
  # declared route whose positions were not obtained may bind names the readers cannot see,
  # so an enclosing binding-sensitive delivery withholds rather than assumes
  # (`BindingFacts.unknown_routing?/1`, `Candidate.Eligibility.gate/2`), and the scope beside and
  # after the call counts every name its arguments mention as a possible write
  # (`BindingFacts.matched_names/1`). The same answer serves a call inside a `:raw`/`:hosted`
  # position, which this pass did not walk either; there the enclosing route declared the
  # region syntax, and `BindingFacts` reads `:unknown` as possible writes alone. Nothing is
  # stamped or rewritten. A stamped call answers from its stamp (`Meta.routing/1`) and never
  # reaches here.
  @doc false
  @spec preserved_routing(Macro.t(), map()) :: :skip | :unknown | [Spec.position()] | nil
  def preserved_routing({form, meta, args}, %{resolution: env})
      when is_list(meta) and is_list(args) do
    case preserved_identity(form, meta, args, env) do
      nil -> nil
      {module_key, fun} -> static_routing(module_key, fun, length(args), env)
    end
  end

  def preserved_routing(_node, _context), do: nil

  # The route the binding readers read a call's arguments by — what the arguments *mean*, as
  # distinct from whether they mutate. A stamped call answers from its stamp; a stamped `:skip`
  # from the declaration the configured skip displaced (`Meta.displaced_routing/1`: positions,
  # or `:unknown`), else as the ordinary call a skip leaves it; an unstamped call — inside a
  # skipped call's argument — from `preserved_routing/2`. "Do not mutate this call" never
  # means "forget what its arguments mean": `destructure/2` binds its pattern skipped or not,
  # and `match?/2`'s pattern binds nothing either way.
  @doc false
  @spec effective_routing(Macro.t(), map()) :: :skip | :unknown | [Spec.position()] | nil
  def effective_routing({_form, meta, _args} = node, context) when is_list(meta) do
    case Meta.routing(meta) do
      nil -> preserved_routing(node, context)
      :skip -> Meta.displaced_routing(meta) || :skip
      routing -> routing
    end
  end

  def effective_routing(_node, _context), do: nil

  # A call's identity through the retained environment: a stamp where the call has one (a
  # walked call under a routed position — `kernel_form/2` asks for those too), the written
  # name resolved in that environment where it has none.
  defp preserved_identity(
         {:., _dot_meta, [{:__aliases__, alias_meta, path}, fun]},
         _meta,
         _args,
         env
       )
       when is_atom(fun),
       do:
         {Aliases.resolved_module(
            alias_meta,
            Aliases.resolve_path(path, env.inputs.aliases, env.inputs.module)
          ), fun}

  defp preserved_identity({:., _dot_meta, [mod, fun]}, _meta, _args, env) when is_atom(fun) do
    case Aliases.resolve_node(mod, %{}, env.inputs.module) do
      nil -> nil
      module -> {Aliases.from_module(module), fun}
    end
  end

  defp preserved_identity(fun, meta, args, env) when is_atom(fun) do
    meta = stamp_import(fun, meta, args, env)
    {bare_module_key(fun, length(args), meta, env), fun}
  end

  defp preserved_identity(_form, _meta, _args, _env), do: nil

  # The one reading a stamped skip is stamped with (`RouteStamp.declared_routing/4`): a call
  # preserved beneath a skipped call, and the skipped call itself, read the same declaration —
  # `hd(destructure([n], [8]))` with both skipped binds `n` as it does with either.
  defp static_routing(module_key, fun, arity, env),
    do: RouteStamp.declared_routing(env.inputs.call_routes, module_key, fun, arity)

  # A stamp is the route's answer for the call it was stamped on. A mutator's `rebuild` reuses
  # the offered call's meta — stamp, identity and retained environment included — and may
  # change anything a route or a classifier reads: the callee, the arity, a keyword key, a
  # value; a mutator's own `quote` returns source no pass has seen at all. So a mutant is
  # resolved as the source it is, by the walk that resolves a written file (`walk/2`): in the
  # environment the offered node retained — a mutant is source at that node's position, and
  # the compiler resolves its patch there — with the resolved calls of `original` (the node
  # the mutator was offered) named (`env.unchanged`), so one the mutator left in place is
  # returned as the identical term, subtree and all, and no classifier runs on what the
  # mutator did not touch. Left in place means three things at once (`resolved_here?/3`):
  # the term is one of the offered node's, so a call `rebuild` made on the offered meta is
  # not it; the walk resolved it there, so a subtree the offered node's route kept as syntax
  # — a `:raw` argument, quoted data — is not it either, and is resolved for the first time
  # where a mutant makes it executable; and it was resolved in the environment now in force,
  # so a call a mutator moved beneath a fresh `alias` is resolved again by that alias, as the
  # compiler resolves the patch. Everything else is
  # source the walk has not seen, and takes the clauses a written node takes: a changed call
  # is routed again for the call it now is, its stale stamps dropped first
  # (`Lifecycle.invalidate_call_resolution/1`) and looked up whether or not the written call
  # was routed — `value(x)`, an ordinary function, rebuilt as `ignored(x)`, a routed macro; a fresh `|>` is made the direct call it is sugar
  # for before its stage is looked up, so the stage is routed at the arity the piped operand
  # gives it, and a desugared pipe the mutant moved under another `|>` is handed back as the
  # pipe it was written (`Lifecycle.for_resolution/1`), since its operator is what changed;
  # a fresh statement sequence folds its `alias`/`import` directives for the
  # statements after them; and the route found bounds the walk beneath it as it does
  # anywhere — a call in a `:raw` position, a skipped call or quoted data of the replacement
  # is that route's syntax, and no classifier is asked about it — it comes back as the source
  # it spells, no stamp of the offered node's left in it (`preserved/2`). A classifier sees the
  # arguments as written, resolved operands spelled back, which `RouteStamp` guarantees at
  # the one place classifiers are invoked. A mutant offered a node no environment reaches is
  # routed no further. Warnings stay off — a misshapen mutant is not the author's call site —
  # and a keyword route the rebuilt pairs no longer fit is read leniently
  # (`keyword_decode/1`), since the misfit is a static route's count against a mutant.
  #
  # Applied where a mutant enters core (`Mutare.Transform.Analyze.Attach.build_candidates/2`),
  # so no later reader meets a stamp computed for another call — NOTES "A rebuilt call is
  # routed as the call it is", "A rebuilt call's route governs its delivery, and its classifier
  # sees written syntax", "A rebuilt call is routed whether or not the written call was", "A
  # replacement is resolved by the walk", "A desugared pipe is re-resolved as the pipe".
  @doc false
  @spec reroute(Macro.t(), Macro.t()) :: Macro.t()
  def reroute(mutant, original) do
    case retained_environment(original) do
      nil ->
        mutant

      env ->
        walk(mutant, Environment.for_replacement(env, resolved_calls_of(original)))
    end
  end

  # The offered node's subtrees the walk resolved: those retaining an environment. A subtree
  # it left as written — beneath a `:raw` or `:hosted` position, a skipped call, quoted data
  # — retains none, and is not one.
  defp resolved_calls_of(original) do
    {_node, calls} =
      Macro.prewalk(original, MapSet.new(), fn
        {_head, meta, args} = node, acc when is_list(meta) and is_list(args) ->
          if retained_environment(node), do: {node, MapSet.put(acc, node)}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    calls
  end

  # Whether the walk returns a mutant's node as it is: one of the offered node's resolved
  # calls, resolved in the environment now in force. The environments are compared on their
  # resolution inputs alone — aliases, imports, the `Kernel` selector, the module, the routes
  # and marks — not on the walk's wiring (`diag`, `on_resolve`, the resolved set), which a
  # mutant's walk sets differently from a file's. Environment.Inputs owns that complete
  # semantic identity; adding an input includes it in the comparison.
  defp resolved_here?(node, unchanged, env) do
    case retained_environment(node) do
      nil -> false
      retained -> MapSet.member?(unchanged, node) and retained.inputs == env.inputs
    end
  end

  defp retained_environment({_head, meta, _args}) when is_list(meta),
    do: Keyword.get(meta, MetaKeys.resolution_key())

  defp retained_environment(_node), do: nil

  # The written call takes the strict reading of a keyword route: a positional list that does
  # not fit the pairs is the route's error, raised there. A mutant's calls take the lenient one
  # every later reader takes (`Mutare.Transform.Resolve.Arguments`).
  defp keyword_decode(%{unchanged: %MapSet{}}), do: &KeywordRouting.decode/2
  defp keyword_decode(_env), do: &KeywordRouting.decode!/2

  # Compatibility entry point; lifecycle policy lives with the other transitions.
  @doc false
  @spec forget(Macro.t()) :: Macro.t()
  defdelegate forget(ast), to: Lifecycle, as: :release_analysis

  @doc """
  The stable node id stamped by the pre-pass, or `nil` for a node carrying no metadata
  (a bare atom — an operator/function-name — or a list — an argument list). Those two
  shapes never receive a nid, which is exactly why `Mutare.Transform.Overlap` treats an
  operator-swap / function-rename / arity-change footprint as non-covering for free.
  """
  @spec nid(Macro.t()) :: non_neg_integer() | nil
  def nid(node), do: NodeIds.get(node)

  # A statement sequence keeps one environment through parentheses. Visit
  # each statement before registering its directives for later siblings.
  # A replacement can reuse a call's metadata on any block wrapper, which
  # never denotes a call and must shed its old stamps too.
  defp walk({:__block__, _, stmts} = block, env) when is_list(stmts) do
    on_block =
      if env.unchanged, do: &Lifecycle.invalidate_call_resolution/1, else: &Function.identity/1

    ModuleScope.map_statements(block, env, &walk_statement/2, on_block)
  end

  # The walk enters source once. Over a mutant (`reroute/2`) the environment names the
  # resolved calls of the offered node: one resolved in the environment now in force comes
  # back as it is, subtree and all (`resolved_here?/3`); any other node is source the walk has
  # not seen here, and takes the clause a written node does.
  defp walk({_form, meta, args} = node, %{unchanged: %MapSet{} = unchanged} = env)
       when is_list(meta) and is_list(args) do
    if resolved_here?(node, unchanged, env),
      do: node,
      else: walk_node(Lifecycle.for_resolution(node), env)
  end

  defp walk(node, env), do: walk_node(node, env)

  defp walk_statement(stmt, env), do: {walk(stmt, env), register(stmt, env)}

  defp preserved(syntax, %{unchanged: %MapSet{}}), do: Lifecycle.preserve_written(syntax)
  defp preserved(syntax, _env), do: syntax

  # A `quote` body is quoted data, not a lexical child scope in the source being transformed.
  # Walk only live quote parts: option values (evaluated where the quote expression runs) and
  # escaping `unquote`/`unquote_splicing` arguments in the quoted block, resolving them under the
  # env at the quote site. That keeps a quoted directive such as `alias List, as: S` from
  # restamping `unquote(S.trim(s))`, whose expression is evaluated in the outer scope.
  defp walk_node({:quote, meta, args}, env) when is_list(args) do
    # The head (`Kernel.SpecialForms.quote`) is stamped like any bare call, so a `:skip` route on
    # it is honoured — the analyzer then leaves the whole quote alone, escaping unquotes included.
    {meta, _module_key} = stamp_bare_call(:quote, meta, args, env)

    {:quote, meta,
     if(Meta.routing(meta) == :skip,
       do: preserved(args, env),
       else: quote_args(args, &walk(&1, env))
     )}
  end

  # `left |> stage(args)` is sugar for `stage(left, args)`, and from here on it *is* that call —
  # `Kernel.|>/2`'s own desugaring (`direct_stage/4`). Nothing in this pass, or after it, knows a
  # call "one argument short": the stage's arity, import, route and argument marks all come out
  # of the clauses that serve a written call, with the left side as argument 0, and every later
  # reader of ordinary Elixir finds the one shape. Routes withhold foreign syntax before descent.
  # That the user wrote a pipe is kept as the operator's meta on the call
  # (`Mutare.Transform.WrittenPipe`), which is what a Site and the rendered metamutant spell it
  # back from.
  #
  # That holds for `Kernel.|>/2` alone. A `|>` displaced out of `Kernel`
  # (`import Kernel, except: [|>: 2]` beside a custom operator) is somebody else's macro or
  # function: whether its right side receives the left as an argument is that definition's
  # business, so the node takes the generic bare-call walk, with the whole routing vocabulary
  # open to it (its head resolves to a `:call`, not the structural `Kernel` pipe).
  # `Mutare.Transform.Calls.kernel_call?/1` is how every later reader of a `|>` node asks the
  # same question.
  defp walk_node({:|>, meta, [lhs, rhs] = args}, env) do
    {resolved_meta, module_key} = resolve_pipe_call(meta, args, env)

    if module_key != [:Kernel] do
      walk_bare_call(:|>, resolved_meta, module_key, args, env)
    else
      meta = stamp_routed(resolved_meta, module_key, :|>, args, env)

      cond do
        Meta.routing(meta) == :skip ->
          {:|>, meta, preserved(args, env)}

        match?({:|>, _, [_, _]}, rhs) ->
          # Kernel flattens grouped right-hand stages before expanding the pipe.
          walk(WrittenPipe.flatten_right(meta, lhs, rhs), env)

        true ->
          direct_stage(meta, lhs, rhs, env) || {:|>, meta, descend(args, env)}
      end
    end
  end

  # A bare function-reference capture `&fun/N` is a call value, but the ref node is
  # `{fun, meta, context}`, not a bare call `{fun, meta, args}`, so the ordinary bare-call
  # clause below never sees it. Stamp the ref with the import metadata a synthesized N-ary
  # `fun(v1, …, vN)` probe would get. The analyzer still decides whether the surrounding
  # runtime context may mutate it; this pass only records lexical resolution.
  #
  # If the right side is not a literal arity, this is an expression capture/body division
  # (`&foo / bar`), not `&fun/N`; fall back to normal descent so `/` remains mutatable there.
  defp walk_node({:&, amp_meta, [{:/, slash_meta, [{fun, ref_meta, context} = ref, right]}]}, env)
       when is_atom(fun) and is_list(ref_meta) and is_atom(context) do
    # The capture head (`Kernel.SpecialForms.&`) is stamped like any bare call, so a `:skip` route
    # on it is honoured here too (the other `&` shapes reach the bare-call clause on their own).
    {amp_meta, _module_key} =
      stamp_bare_call(:&, amp_meta, [{:/, slash_meta, [ref, right]}], env)

    case capture_arity(right) do
      {:ok, arity} ->
        ref_meta =
          stamp_import(fun, ref_meta, placeholder_args(arity), env)

        amp_meta = copy_import_witness(amp_meta, ref_meta)
        {:&, amp_meta, [{:/, slash_meta, [{fun, ref_meta, context}, right]}]}

      :error ->
        {:&, amp_meta, [walk({:/, slash_meta, [ref, right]}, env)]}
    end
  end

  # A remote call `Mod.fun(...)`: stamp its module position with the alias-resolved module
  # (and, when it resolves to a known macro, its argument routing on the call meta), then
  # descend the arguments (they may contain bare imported calls).
  defp walk_node(
         {{:., dot_meta, [{:__aliases__, _am, path} = aliases, fun]}, call_meta, args},
         env
       )
       when is_list(args) do
    stamped = Aliases.stamp_module(aliases, env.inputs.aliases, env.inputs.module)
    module_key = Aliases.resolve_path(path, env.inputs.aliases, env.inputs.module)
    call_node = {{:., dot_meta, [stamped, fun]}, call_meta, args}

    call_meta = RouteStamp.stamp(call_meta, module_key, fun, args, call_node, env)
    call_meta = stamp_mark_call(call_meta, module_key, fun, args, env)
    call_meta = retain_environment(call_meta, env)
    walked = descend_marked(args, module_key, fun, call_meta, env)
    {{:., dot_meta, [stamped, fun]}, call_meta, walked}
  end

  # A direct atom-module remote call `:mod.fun(...)`: the receiver is a bare (or Sourceror-
  # wrapped) atom — never alias-stamped, so the atom names the module outright, and its key is
  # `Aliases.from_module/1`'s encoding: an Erlang atom is its own key, an Elixir module atom
  # (`Elixir.Enum`, what a mutator's `quote do: unquote(mod).f()` writes) its segment path, as
  # the registry keys it. (An *aliased* atom module `alias :binary, as: B; B.fun(...)` is the
  # `__aliases__` shape above, resolved via the alias env.) A `__MODULE__` receiver
  # (`__MODULE__.fun(...)`) names the enclosing module, and is stamped with it, since
  # `Mutare.Transform.Calls.resolved_call/1`'s twin clause has no other way to learn it.
  # `Aliases.resolve_node/3` is consulted without the alias env (`%{}`): the `__aliases__` (Elixir)
  # shape was handled above, so only bare/wrapped-atom, `__MODULE__` (and non-module) receivers
  # reach here, none of which consult it — passing it would be misleading dead input.
  #
  # The receiver splits the two cases cleanly: a non-nil result is a genuine **atom module**, so the
  # call is stamped with its known-macro routing (the module side stays opaque, never walked — same
  # as `Mod.fun`'s `__aliases__` above) — bringing the macro path level with `resolved_call/1`. A
  # `nil` result means the receiver is *not* a module reference but a **runtime sub-expression** — a
  # chained call (`get_config().fetch(k)`, `Repo.get(...).name`), a variable/result dispatch
  # (`obj.fun(...)`), and so on — so it is **walked** (in the same lexical scope), letting
  # an aliased/imported/known-macro call sitting in the receiver get its stamp instead of being
  # silently skipped (the old generic-clause behaviour). The function-name atom `fun` is never
  # touched. (Analyze mirrors this split — `descend_receiver/2` — so such a receiver is also offered
  # to mutators.)
  defp walk_node({{:., dot_meta, [mod, fun]}, call_meta, args}, env)
       when is_atom(fun) and is_list(args) do
    case Aliases.resolve_node(mod, %{}, env.inputs.module) do
      nil ->
        walked = walk(mod, env)
        {{:., dot_meta, [walked, fun]}, retain_environment(call_meta, env), descend(args, env)}

      module ->
        module_key = Aliases.from_module(module)
        call_node = {{:., dot_meta, [mod, fun]}, call_meta, args}
        call_meta = RouteStamp.stamp(call_meta, module_key, fun, args, call_node, env)
        call_meta = stamp_mark_call(call_meta, module_key, fun, args, env)
        call_meta = retain_environment(call_meta, env)
        walked = descend_marked(args, module_key, fun, call_meta, env)

        {{:., dot_meta, [Aliases.stamp_module(mod, %{}, env.inputs.module), fun]}, call_meta,
         walked}
    end
  end

  # An **anonymous call** `callee.(args)` (`f.(x)`, `(fn … end).(x)`): the one-element dot head has
  # no function name and its callee is never a module reference, so walk it like the non-module
  # receiver above — an aliased/imported/known-macro call inside an immediately-invoked `fn` gets its
  # stamp. (Analyze's `descend_receiver/2` has the matching clause.)
  defp walk_node({{:., dot_meta, [callee]}, call_meta, args}, env) when is_list(args) do
    {{:., dot_meta, [walk(callee, env)]}, retain_environment(call_meta, env), descend(args, env)}
  end

  # A `defmodule … do … end`: stamp the head (an `__aliases__` head with its resolved module — the
  # same `:mutare_alias` contract as a remote call's — so `Mutare.Lifting.module_from_alias/2` can
  # resolve a top-level aliased head like `alias Real.Parent, as: RP; defmodule RP.Child`; a dynamic
  # head is *walked* so its interior calls resolve), then — **only for a genuine `Kernel.defmodule`**
  # — open the module scope its body is walked under: the module entered (`ModuleScope.child_module/3`,
  # the unresolved sentinel for a non-static head like `Module.concat(…)`, under which nested modules
  # stay unresolved rather than resolve against the enclosing module) plus the in-body self-alias the
  # head introduces. A **displaced** `defmodule` (a DSL macro imported over Kernel's — `import Kernel,
  # except: [defmodule: 2]` + `import MyDSL, only: [defmodule: 2]`) defines no module named after its
  # head, so it opens NO scope: treating its `do` block as an Elixir module body would resolve/route
  # interior calls against a module that needn't exist. Must precede the bare-call clause below.
  defp walk_node({:defmodule, meta, [head, body] = args}, env) when is_list(body) do
    {meta, module_key} = stamp_bare_call(:defmodule, meta, args, env)

    if kernel_module_definer?(:defmodule, meta, args, env) do
      {:defmodule, meta,
       [defmodule_head(head, env), walk(body, module_body_env(head, body, env))]}
    else
      {:defmodule, meta, descend_marked(args, module_key, :defmodule, meta, env)}
    end
  end

  # `defimpl P, for: T` opens the **impl module** scope `P.T` (absolute — never parent-prefixed), so
  # its body must be walked under `P.T`, not the enclosing module (which would resolve/route a nested
  # module or call inside the impl against the wrong one). Handles all three surface forms —
  # `defimpl P, for: T do … end` (`[proto, opts, do-block]`), the inline `defimpl P, for: T, do: …`
  # (`[proto, [for: …, do: …]]`), and `defimpl P do … end`/`P, do: …` (`for:` inferred, as the
  # compiler does, as the enclosing module) — by scoping only the **last** argument (which always
  # holds the `do` block) to `P.T` and walking the rest (proto, a standalone `for:`) in the
  # enclosing scope; a standalone `for:` value is a module
  # reference, so putting the inline form's `for:` under `P.T` too is harmless (walk never stamps a
  # bare `__aliases__`). Gated on the call still resolving to `Kernel.defimpl` (like the `defmodule`
  # gate): a displaced `defimpl` (a DSL macro over Kernel's) defines no `P.T`, so it falls back to
  # ordinary traversal in the enclosing scope. Must precede the bare-call clause.
  #
  # A genuine `defimpl` is also stamped with the impl module it opens (`:mutare_impl_module` — the
  # sentinel when unresolved), which is what tells `Mutare.Transform` to plan its body as a module
  # body (lifting guards/head literals/clause structure under that module's `:skip_lifting` name)
  # rather than analyze it in place like any other statement. The stamp's *presence* is the
  # "this is Kernel's `defimpl`" signal; a displaced one carries none and stays an expression.
  defp walk_node({:defimpl, meta, args}, env) when is_list(args) and length(args) >= 2 do
    {meta, module_key} = stamp_bare_call(:defimpl, meta, args, env)

    if kernel_module_definer?(:defimpl, meta, args, env) do
      impl = ModuleScope.defimpl_module(args, env.inputs.module, env.inputs.aliases)
      {lead, [last]} = Enum.split(args, -1)

      walked =
        Enum.map(lead, &walk(&1, env)) ++
          [
            walk(last, %{
              env
              | inputs: %{env.inputs | module: impl, definitions: ModulePlan.definitions(last)}
            })
          ]

      {:defimpl, Keyword.put(meta, MetaKeys.impl_module_key(), impl), walked}
    else
      {:defimpl, meta, descend_marked(args, module_key, :defimpl, meta, env)}
    end
  end

  # A bare call `fun(...)`: stamp it with its resolved import (or Kernel-displacement), then —
  # when it resolves to a known macro — its argument routing, then descend the arguments.
  defp walk_node({fun, meta, args}, env) when is_atom(fun) and is_list(args) do
    {meta, module_key} = resolve_bare_call(fun, meta, args, env)
    walk_bare_call(fun, meta, module_key, args, env)
  end

  # Any other n-ary node (`__aliases__`, operators with a tuple form, …): nothing to stamp —
  # descend the arguments.
  defp walk_node({form, meta, args}, env) when is_list(args), do: {form, meta, descend(args, env)}

  defp walk_node({left, right}, env), do: {walk(left, env), walk(right, env)}
  defp walk_node(list, env) when is_list(list), do: Enum.map(list, &walk(&1, env))
  defp walk_node(node, _env), do: node

  # The bare-call stamping shared by the generic bare-call clause and the `defmodule`
  # clause: the resolved import (or Kernel displacement), then — when the call resolves to a
  # known macro — its argument routing. The macro stamp runs *after* `Imports.stamp` so it can read the just-applied
  # import / Kernel-displacement marks. Returns `{meta, module_key}` so the caller can also
  # stamp any argument marks the resolved module/function carries (`descend_marked/5`).
  #
  # This one routes the call with its arguments **as written**, for the heads whose clause walks
  # them its own way (`defmodule`, `defimpl`, `quote`, `Kernel.|>/2`). Genuine structural forms
  # take `:skip` alone; displaced definers instead follow their ordinary argument routes.
  defp stamp_bare_call(fun, meta, args, env) do
    {meta, module_key} = resolve_bare_call(fun, meta, args, env)
    {stamp_routed(meta, module_key, fun, args, env), module_key}
  end

  # Classify the written arguments before interpreting their contents as Elixir. The outer
  # call is resolved (including its effective piped arity); the route owns the boundary.
  defp walk_bare_call(fun, meta, module_key, args, env) do
    meta = stamp_routed(meta, module_key, fun, args, env)
    {fun, meta, descend_marked(args, module_key, fun, meta, env)}
  end

  defp resolve_bare_call(fun, meta, args, env) do
    meta = stamp_import(fun, meta, args, env)
    arity = length(args)

    case bare_resolution(fun, arity, meta, env) do
      {:read, module_key} -> {meta, module_key}
      {:asserted, module_key} -> {note_unreadable_imports(meta, fun, arity, env), module_key}
    end
  end

  defp stamp_import(fun, meta, args, env) do
    %{imports: imports, kernel: kernel, definitions: definitions} = env.inputs
    Imports.stamp(fun, meta, args, imports, kernel, definitions)
  end

  # A macro can inject a custom operator without exposing its imports to this walk. A winning
  # name-only route explicitly names that operator, so trust it over the default Kernel
  # assumption: keep the call at its written arity and route its two operands. Its provider
  # remains unknown. Use the ordinary displacement stamp so later readers agree, and the
  # registry's ordinary lookup so a more specific Kernel route still wins.
  defp resolve_pipe_call(meta, args, env) do
    {meta, module_key} = resolve_bare_call(:|>, meta, args, env)

    case {module_key, Routes.lookup(env.inputs.call_routes, module_key, :|>, 2)} do
      {[:Kernel], %Entry{spec: %Spec{module: :*, name: :|>}}} ->
        {Keyword.put(meta, MetaKeys.kernel_displaced_key(), true), nil}

      _ ->
        {meta, module_key}
    end
  end

  defp stamp_routed(meta, module_key, fun, args, env) do
    meta = RouteStamp.stamp(meta, module_key, fun, args, {fun, meta, args}, env)
    meta |> stamp_mark_call(module_key, fun, args, env) |> retain_environment(env)
  end

  # Every call retains the environment it was resolved in: a routed one for the readers of
  # the syntax its route preserves (`context/2`), any one for `reroute/2`. Released before
  # the tree is retained or rendered (`Lifecycle.release_analysis/1`). The calls a mutant's
  # walk takes as resolved are that walk's business, not the environment's.
  defp retain_environment(meta, env),
    do: Keyword.put_new(meta, MetaKeys.resolution_key(), Environment.retain(env))

  defp descend(args, env), do: Enum.map(args, &walk(&1, env))

  # The head of a `defmodule`: an `__aliases__` head is *stamped* with its resolved module (for
  # `Mutare.Lifting`; no descent — it's a module path), a non-`__aliases__` (dynamic) head is a live
  # expression, so it is walked so its interior calls resolve.
  defp defmodule_head({:__aliases__, _, _} = head, env),
    do: Aliases.stamp_module(head, env.inputs.aliases, env.inputs.module)

  defp defmodule_head(head, env), do: walk(head, env)

  # The env a genuine `Kernel.defmodule` body is walked under: the enclosing env plus the module it
  # enters (`child_module/3` — the unresolved sentinel for a non-static head), the in-body
  # self-alias the head introduces, and what the body may define (read ahead of the walk, since a
  # call may precede the definition it collides with).
  defp module_body_env(head, body, env) do
    child = ModuleScope.child_module(head, env.inputs.module, env.inputs.aliases)

    aliases =
      ModuleScope.register_defined_module(
        {:defmodule, [], [head]},
        env.inputs.module,
        env.inputs.aliases
      )

    %{
      env
      | inputs: %{
          env.inputs
          | module: child,
            aliases: aliases,
            definitions: ModulePlan.definitions(body)
        }
    }
  end

  # `descend/2`, preceded by stamping any argument marks the resolved `{module_key, fun}` carries
  # (`Mutare.Transform.Resolve.ArgumentMarks`), then the marked nodes follow their treatments.
  # The stamp rides through untouched. A `|>` stage reaches here as its direct
  # call, so its piped operand is marked as the argument 0 it is.
  defp descend_marked(args, module_key, fun, meta, env) do
    args
    |> ArgumentMarks.stamp(module_key, fun, env.inputs.marks)
    |> Arguments.walk(Meta.routing(meta), &walk(&1, env),
      decode: keyword_decode(env),
      preserve: &preserved(&1, env)
    )
  end

  # Record on the call's own meta that a mark declaration matched it (`:mutare_mark_call`) — the
  # side channel `Mutare.Transform.ConfigMatches` reads to find configured `argument_marks:` entries
  # that reached no call. Keyed exactly as `ArgumentMarks.stamp/5` looks the declaration up.
  defp stamp_mark_call(meta, module_key, fun, args, env) do
    arity = length(args)
    ArgumentMarks.stamp_call(meta, module_key, fun, arity, env.inputs.marks)
  end

  # A `Kernel.|>/2` as the direct call `Macro.pipe/3` makes of it, walked as any written call
  # is, or `nil` for a right side `Kernel.|>/2` cannot pipe into.
  #
  # Routes choose where this pass walks. Raw/hosted arguments and skipped calls remain
  # written syntax; ordinary Elixir carries the inverse spelling in WrittenPipe's stamp.
  # A skipped Kernel `|>` is withheld before reaching this helper, including its stage.
  defp direct_stage(pipe_meta, lhs, {head, _meta, _written_args} = rhs, env)
       when head not in [:unquote, :unquote_splicing] do
    case direct_call(lhs, rhs) do
      nil ->
        nil

      direct ->
        WrittenPipe.direct(pipe_meta, walk(direct, env))
    end
  end

  defp direct_stage(_pipe_meta, _lhs, _rhs, _env), do: nil

  # `Kernel.|>/2`'s own desugaring. It refuses what cannot be piped into (a literal, a `fn`, a
  # capture, a unary operator) — source that compiles only as a macro's argument, if at all,
  # left exactly as written. Sourceror wraps a literal in a one-child `__block__`, which
  # `Macro.pipe/3` would take for a call and pipe into, making a block of `x |> 1`.
  defp direct_call(_lhs, {:__block__, _meta, [_literal]}), do: nil

  defp direct_call(lhs, rhs) do
    Macro.pipe(lhs, rhs, 0)
  rescue
    ArgumentError -> nil
  end

  # Both import resolution and capture mutation synthesize an argument per
  # position. A literal in parsed syntax need not be a legal BEAM arity.
  @max_arity Reflection.max_arity()
  @doc false
  @spec capture_arity(Macro.t()) :: {:ok, arity()} | :error
  def capture_arity(node) do
    case Mutare.AST.unwrap_literal(node) do
      n when n in 0..@max_arity -> {:ok, n}
      _ -> :error
    end
  end

  defp placeholder_args(0), do: []
  defp placeholder_args(arity), do: List.duplicate({:_, [], nil}, arity)

  # ImportWitness.for_candidate/1 reads from the candidate's original node. Capture candidates
  # are attached to the outer `&` node, not the inner ref, so copy just the witness payload there
  # while keeping the resolution stamp on the ref where `Calls.resolved_call/1` expects it.
  defp copy_import_witness(amp_meta, ref_meta) do
    case Imports.import_witness(ref_meta) do
      nil -> amp_meta
      witness -> Keyword.put(amp_meta, MetaKeys.import_witness_key(), witness)
    end
  end

  # Extend the env from one statement: the alias env (any statement — an explicit `alias`, or the
  # implicit alias a *genuine* nested `defmodule`/`defprotocol` introduces for its following
  # siblings) and then the import env / Kernel selector (no-op unless an `import`). Imports resolve
  # their module through the *just-updated* alias env (an `import` is never an `alias`, so it is the
  # env in force).
  defp register(stmt, env) do
    aliases = stmt |> register_aliases(env) |> maybe_register_defined_module(stmt, env)

    {imports, kernel} =
      Imports.register(stmt, aliases, env.inputs.module, env.inputs.imports, env.inputs.kernel)

    env = %{env | inputs: %{env.inputs | aliases: aliases, imports: imports, kernel: kernel}}
    fold_use_directives(stmt, env)
  end

  defp register_aliases(stmt, env),
    do: Aliases.register(stmt, env.inputs.aliases, env.inputs.module)

  # Fold the implicit alias a nested module definition introduces for its following siblings — but
  # only for a **genuine** `Kernel.defmodule`/`defprotocol`. A displaced definer (a DSL macro over
  # Kernel's) defines no module named after its head, so installing `Head => Parent.Head` would
  # resolve later siblings to a module that needn't exist. Every other statement passes through.
  defp maybe_register_defined_module(aliases, {form, meta, args} = stmt, env)
       when form in [:defmodule, :defprotocol] and is_list(args) do
    stamped = stamp_import(form, meta, args, env)

    if kernel_module_definer?(form, stamped, args, env),
      do: ModuleScope.register_defined_module(stmt, env.inputs.module, aliases),
      else: aliases
  end

  defp maybe_register_defined_module(aliases, _stmt, _env), do: aliases

  # A `use` node stamped by `Mutare.Transform.Uses` carries the `import`/`alias` directives it
  # injects. Fold each through `register/2` in source order (so an injected alias-then-import
  # interleave resolves correctly), as if written inline at the `use` — the directives are
  # normalized to Sourceror form, so the ordinary `Aliases`/`Imports` clauses (and the live
  # reflection that resolves a DSL macro) handle them unchanged. A non-`use` statement, or a
  # `use` with no harvested directives, passes through untouched.
  defp fold_use_directives({:use, meta, _args}, env) when is_list(meta),
    do: Enum.reduce(Uses.directives(meta), env, &register/2)

  defp fold_use_directives(_stmt, env), do: env

  # The module key a *bare* call resolves to, for known-macro matching: the imported module
  # if stamped, else `[:Kernel]` only when the name is a genuine `Kernel` export *and* not
  # displaced (`import Kernel, except:`). A local function — or a displaced name — resolves to
  # `nil` (no match), so a bare call is recognised as `Kernel.match?` exactly when it compiles
  # to it (a local `def match?/2` shadowing the Kernel macro is itself a compile error). A
  # **special form** (`case`, `with`, `fn`, `=`, …) resolves to `Kernel.SpecialForms` by *name*:
  # the compiler recognises them by name, and their nominal arities don't track the AST (a `with`
  # node has one argument per clause plus the block). That lets a route `:skip` one
  # (`{Kernel.SpecialForms, :case, :skip}`); positional routes never apply to them
  # (`Mutare.Transform.StructuralForms`). When none of those resolve, fall back to the
  # **registries** for a call reached through a whole
  # import the Mutare process can't reflect on: a registered macro (`registered_macro_module/3`)
  # first, then a declared argument mark (`marked_import_module/3`).
  defp bare_module_key(fun, arity, meta, env) do
    {_how, module_key} = bare_resolution(fun, arity, meta, env)
    module_key
  end

  # The key, and how it was come by: `:read` off an import, `Kernel` or the special forms, or
  # `:asserted` by a registry where none of those answered — `nil` when no registry did either.
  defp bare_resolution(fun, arity, meta, env) do
    case Imports.resolved_import(meta) do
      {module_key, _kind} ->
        {:read, module_key}

      nil ->
        cond do
          not Imports.kernel_displaced?(meta) and kernel_export?(fun, arity) ->
            {:read, [:Kernel]}

          StructuralForms.special_form?(fun) ->
            {:read, StructuralForms.special_forms_key()}

          true ->
            {:asserted,
             registered_macro_module(fun, arity, env) || marked_import_module(fun, arity, env)}
        end
    end
  end

  # `Imports.stamp` resolves a whole `import Mod` by **reflection**, so a module the Mutare
  # process can't load (a DSL defined only in the target project, a dependency absent from this
  # VM) leaves its bare calls unstamped, and `bare_module_key/4` would answer `nil`: a registered
  # `:raw`/`:pattern` macro is then mutated as an ordinary runtime body, poisoning the very DSL
  # its route meant to exclude. But a route that **names** the function (`Routes.names?/4`)
  # asserts the module provides it, and the compile-unambiguity rule makes a bare call under a
  # whole import of it the module's own. So the registry stands in for reflection — where
  # reflection has no answer, and the source does not give one itself (`asserted_import/4`).
  #
  # A whole-module route (`{Mod, :*, …}`) is no such assertion: it says how the module's calls
  # are treated, not which calls are the module's, and believed here it would claim every call
  # nothing else resolves — another unloadable import's, a `<-` or a `when`. It reaches the
  # module's qualified calls and its selective imports, which name the module in the source,
  # and no bare call under a whole import (`note_unreadable_imports/4` reports that). Nor does
  # a name-only route (`{:*, name, …}`) name a module: it routes the call with the module
  # unresolved.
  #
  # Limited to whole imports: a selective `import Mod, only: [m: 1]` is read straight from the
  # source, so it resolves without reflection and never reaches here.
  #
  # NOTES "A registry stands in for reflection only where reflection has no answer".
  defp registered_macro_module(fun, arity, env),
    do: asserted_import(fun, arity, env, &Routes.names?(env.inputs.call_routes, &1, fun, arity))

  # The marks-registry twin: a mutator's `argument_marks/1` declaration, or an `argument_marks:`
  # entry, names `{module, fun, arity}` and so asserts the module provides it, which lets
  # `descend_marked/5` stamp the configured positions on the imported bare form as on the remote
  # and selective-import forms. A wrong declaration errs only towards suppressing a mutant.
  defp marked_import_module(fun, arity, env) do
    asserted_import(fun, arity, env, &ArgumentMarks.declares?(env.inputs.marks, &1, fun, arity))
  end

  # The whole import a registry `asserts?` the call for. Two answers come before a registry's:
  #
  #   * **The source's** (`local?/3`). A call it shows to be no import's is none, whatever a
  #     registry says of the name.
  #   * **Reflection's** (`Imports.unreadable?/1`). A loadable module's exports say which calls
  #     are its own, and `Imports.stamp` has stamped those; one left unstamped under its whole
  #     import is not that module's. Only a module that can't be loaded leaves the question
  #     open. Asked last: the assertion is a map lookup, and failing to load a module is a
  #     search of the code path.
  #
  # `env.inputs.imports` is a map, so the candidates are sorted: the module stamped feeds
  # `meta[:mutare_route_call]`, which a classifier or a host may key on, and mutant ids must not
  # move between runs. More than one match is degenerate — two whole imports that both export
  # the call make it ambiguous, which does not compile — so any stable pick serves.
  defp asserted_import(fun, arity, env, asserts?) do
    if local?(fun, arity, env) do
      nil
    else
      env.inputs.imports
      |> Enum.sort()
      |> Enum.find_value(fn {module_key, selector} ->
        if Imports.whole?(selector) and asserts?.(module_key) and
             Imports.unreadable?(module_key),
           do: module_key
      end)
    end
  end

  # What the source shows to be no import's. The arrow of a clause is not a call at all, though
  # the walk meets it as a bare head; were it claimed for a routed module, the route would
  # bound the walk and leave the clause's body unresolved. And a call to a name the enclosing
  # module defines at this arity is that definition, since an import providing it too would
  # make the bare call a compile error.
  defp local?(:->, _arity, _env), do: true
  defp local?(fun, arity, env), do: ModulePlan.defines?(env.inputs.definitions, fun, arity)

  # A bare call no import, `Kernel` or special form answered, under a whole import of a module
  # that can't be loaded and that a whole-module route covers: the route does not reach the
  # call, which may be one it was written for. Noted on the call, for the scan to say what to
  # configure instead (`Mutare.Transform.ConfigMatches`, then `Mutare.Schema`) — on one a route
  # then claimed by name as well, so that a user who has named the module's functions is not
  # told their whole-module route "matched no call" in a run where it had no way to.
  defp note_unreadable_imports(meta, fun, arity, env) do
    case unreadable_routed_imports(fun, arity, env) do
      [] -> meta
      module_keys -> Meta.stamp_unreadable_imports(meta, module_keys)
    end
  end

  defp unreadable_routed_imports(fun, arity, env) do
    if local?(fun, arity, env) do
      []
    else
      for {module_key, selector} <- env.inputs.imports,
          Imports.whole?(selector),
          Routes.whole_module?(env.inputs.call_routes, module_key),
          Imports.unreadable?(module_key),
          do: module_key
    end
  end

  defp kernel_export?(fun, arity), do: Reflection.defines?(Kernel, fun, arity, :any)

  # Whether a `defmodule`/`defprotocol` call is the genuine `Kernel` macro — the only form that
  # defines a module Elixir auto-aliases and scopes. `meta` must already carry the `Imports` stamp
  # (`bare_module_key/4` reads it). A displaced definer (`import Kernel, except: [defmodule: 2]` +
  # a DSL's own `defmodule`) resolves to that DSL module (or `nil`), never `[:Kernel]`, so its head
  # neither opens a module scope nor installs an implicit alias.
  defp kernel_module_definer?(form, meta, args, env),
    do: bare_module_key(form, length(args), meta, env) == [:Kernel]

  # === quote data ============================================================

  # `QuoteStructure` says which parts run; the walk resolves those (`resolve`, over a file or
  # a mutant) and leaves data as written. A live escape is a call with a resolvable head
  # (`Kernel.SpecialForms.unquote`), resolved as any bare call is: stamped, so a `:skip` route
  # on it is honoured by `Analyze.QuoteEscape` and its argument stays as written; entered
  # otherwise.
  defp quote_args(args, resolve) do
    {parts, rebuild} = QuoteStructure.parts(args)

    parts
    |> Enum.map(fn
      {value, :live} -> resolve.(value)
      {value, :quoted} -> quoted_data(value, resolve)
      {value, :inert} -> value
    end)
    |> rebuild.()
  end

  defp quoted_data({form, meta, args} = node, resolve) when is_list(args) do
    case QuoteStructure.quoted(node) do
      {:escape, _arg, _rebuild} -> resolve.(node)
      {:options, options, rebuild} -> rebuild.(quoted_data(options, resolve))
      :inert -> node
      :data -> {quoted_data(form, resolve), meta, Enum.map(args, &quoted_data(&1, resolve))}
    end
  end

  defp quoted_data({left, right}, resolve),
    do: {quoted_data(left, resolve), quoted_data(right, resolve)}

  defp quoted_data(list, resolve) when is_list(list),
    do: Enum.map(list, &quoted_data(&1, resolve))

  defp quoted_data(other, _resolve), do: other
end
