defmodule Mutare.Transform.Meta do
  @moduledoc false
  # The read/write surface for the internal `:mutare_*` annotations the transform stamps onto an
  # AST node's `meta` keyword list. Two families of metadata cross module boundaries, and both
  # used to be reached with hand-written `Keyword.get(meta, :mutare)` / `[{:mutare_tag, t} | meta]`
  # literals scattered across the analyze and emit modules — a silent-drift hazard the key
  # registry (`Mutare.Transform.MetaKeys`) alone can't close, because nothing forces a call site to
  # go through it. This module *is* that forcing function: it owns the operations, names every key
  # only through `MetaKeys`, and is the single thing any other module calls. AST metadata is then
  # an implementation detail — rename a key in `MetaKeys` and every operation follows; no module
  # outside here and `MetaKeys` spells a `:mutare_*` atom.
  #
  #   * **candidate delivery** — the lists of `Mutare.Transform.Candidate` structs an emit path
  #     consumes, keyed by *logical kind* (`:in_place`/`:case`/`:hosted`) so the API never exposes
  #     the raw delivery atom. `candidates/2`, `put_candidates/3`, `append_candidates/3`,
  #     `take_candidates/2`, `update_candidates/3`, and `strip_delivery/1`.
  #   * **call-routing stamps** — the routing `Mutare.Transform.Resolve` writes and
  #     the analyzer reads (`:mutare_route`/`:mutare_route_piped`/`:mutare_route_call`), the one
  #     resolution family that was being read by raw literal in several modules. Typed reader/writer
  #     per stamp.
  #   * **tag** — the replace-by-tag discovery marker (`:mutare_tag`), which had no `MetaKeys`
  #     accessor at all and was the worst offender: read *and* written by raw literal in
  #     `Mutare.Transform.Tag`.
  #
  # The remaining resolution stamps (`alias`/`import`/`witness`/`kernel_displaced`/`nid`/
  # `behaviours`/`use_*`) already have typed readers/writers in their cohesive owning modules
  # (`Aliases`/`Imports`/`Resolve.NodeIds`/`Behaviours`/`Uses`), each naming its key through a
  # `MetaKeys` accessor — so they are drift-safe and stay there; only the cross-cutting and
  # raw-literal families move here.
  #
  # Lifecycle transitions live in `Meta.Lifecycle`: invalidating call resolution,
  # restoring written syntax, consuming delivery, and releasing analysis capabilities.
  # `strip_delivery/1` remains a compatibility delegate to that policy.
  #
  # Every function is **total** over a bare literal node (a node with no keyword metadata):
  # readers return the empty/`nil` default, writers return the node unchanged. So a caller walking
  # mixed AST never needs its own shape guard.

  alias Mutare.Transform.Bindings.Stamp
  alias Mutare.Transform.MetaKeys

  @typedoc "A logical candidate-delivery kind, mapped to its meta key by `MetaKeys`."
  @type kind :: :in_place | :case | :hosted

  # --- candidate delivery ----------------------------------------------------

  @doc """
  The candidate list a node carries for `kind`, or `[]` for a bare literal or an absent key.

  The three kinds (`:in_place`/`:case`/`:hosted`) each drive a different emit but share this read.
  """
  @spec candidates(Macro.t(), kind()) :: [struct()]
  def candidates({_form, meta, _args}, kind) when is_list(meta),
    do: Keyword.get(meta, delivery_key(kind), [])

  def candidates(_node, _kind), do: []

  @doc """
  Set `kind`'s candidate list, replacing any already present.

  An empty list **removes** the key (so an emptied list is indistinguishable from an absent one —
  the meta stays minimal). A bare literal node is returned unchanged.
  """
  @spec put_candidates(Macro.t(), kind(), [struct()]) :: Macro.t()
  def put_candidates({form, meta, args}, kind, []) when is_list(meta),
    do: {form, Keyword.delete(meta, delivery_key(kind)), args}

  def put_candidates({form, meta, args}, kind, candidates) when is_list(meta),
    do: {form, Keyword.put(meta, delivery_key(kind), candidates), args}

  def put_candidates(node, _kind, _candidates), do: node

  @doc """
  Append `candidates` to `kind`'s list, **preserving** any already there (so an operator candidate
  keeps its id before a return/condition one at a shared node). A bare literal node, or an empty
  append, is a no-op.
  """
  @spec append_candidates(Macro.t(), kind(), [struct()]) :: Macro.t()
  def append_candidates(node, kind, candidates),
    do: put_candidates(node, kind, candidates(node, kind) ++ candidates)

  @doc """
  Pop `kind`'s candidates off a node: `{candidates, node_without_key}`. `{[], node}` for a bare
  literal or an absent key.
  """
  @spec take_candidates(Macro.t(), kind()) :: {[struct()], Macro.t()}
  def take_candidates({form, meta, args}, kind) when is_list(meta) do
    key = delivery_key(kind)
    {Keyword.get(meta, key, []), {form, Keyword.delete(meta, key), args}}
  end

  def take_candidates(node, _kind), do: {[], node}

  @doc """
  Apply `fun` to `kind`'s candidate list in place, splicing the result back. A **no-op** (the node
  is returned unchanged) when the key is absent — so a caller that only ever narrows (`Enum.reject`)
  or re-flags (`Enum.map`) an existing list needs no nil/shape handling of its own.
  """
  @spec update_candidates(Macro.t(), kind(), ([struct()] -> [struct()])) :: Macro.t()
  def update_candidates({form, meta, args} = node, kind, fun) when is_list(meta) do
    key = delivery_key(kind)

    case Keyword.fetch(meta, key) do
      {:ok, candidates} -> {form, Keyword.put(meta, key, fun.(candidates)), args}
      :error -> node
    end
  end

  def update_candidates(node, _kind, _fun), do: node

  @doc """
  Drop **every** candidate-delivery key from a node, leaving its other metadata. The emit-time
  scrub run once a node's candidates are consumed and before the bare node is rebuilt. Total over a
  bare literal.
  """
  @spec strip_delivery(Macro.t()) :: Macro.t()
  defdelegate strip_delivery(node), to: Mutare.Transform.Meta.Lifecycle, as: :consume_delivery

  defp delivery_key(:in_place), do: MetaKeys.in_place_key()
  defp delivery_key(:case), do: MetaKeys.case_key()
  defp delivery_key(:hosted), do: MetaKeys.hosted_key()

  # --- call-routing stamps ---------------------------------------------------

  @doc """
  The routing `Mutare.Transform.Resolve` stamped on a call the route registry matched
  (`Mutare.CallRouting.Registry`): the per-argument position list, or the bare `:skip` for a call
  routed as an inert leaf. `nil` for an unrouted call. The reader of the `:mutare_route` contract key.
  """
  @spec routing(keyword() | term()) :: term()
  def routing(meta) when is_list(meta), do: Keyword.get(meta, MetaKeys.route_key())
  def routing(_meta), do: nil

  @doc """
  Whether a node carries the call-level `:skip` route — an inert leaf to every walk: the
  `Mutare.Transform.Analyze` dispatcher, `Mutare.Transform.Tag`'s guard and pattern walks, and
  the structural pattern discovery (through `contains_skipped?/1`).
  """
  @spec skipped?(Macro.t()) :: boolean()
  def skipped?({_form, meta, args}) when is_list(meta) and is_list(args),
    do: routing(meta) == :skip

  def skipped?(_node), do: false

  @doc """
  Whether `ast` (a node or a list of nodes) holds a `:skip`-routed node anywhere, itself
  included. The structural pattern families restructure a *whole* pattern, so a pattern holding
  a skipped form is not offered to them at all (`Mutare.Transform.PatternStructure`).
  """
  @spec contains_skipped?(Macro.t() | [Macro.t()]) :: boolean()
  def contains_skipped?(ast) do
    {_ast, found} = Macro.prewalk(ast, false, fn node, acc -> {node, acc or skipped?(node)} end)
    found
  end

  @typedoc """
  A routed call's resolved identity: the module key (`nil` for a name-only match whose module the
  resolver could not see), the name, and the arity the route matched at.
  """
  @type routed_call :: {Mutare.CallRouting.Spec.module_key() | nil, atom(), non_neg_integer()}

  @doc """
  The `t:routed_call/0` identity stamped on a call (`:mutare_route_call`), or `nil` when the node
  was never matched against the macro registry (or carries anything but a well-formed stamp). Read
  by `Mutare.Transform.Calls.resolved_routed_call/1` and `Mutare.Transform.ConfigMatches`.
  """
  @spec routed_call(keyword() | term()) :: routed_call() | nil
  def routed_call(meta) when is_list(meta) do
    case Keyword.get(meta, MetaKeys.route_call_key()) do
      {_module_key, name, arity} = identity
      when is_atom(name) and is_integer(arity) and arity >= 0 ->
        identity

      _absent_or_malformed ->
        nil
    end
  end

  def routed_call(_meta), do: nil

  @doc "Stamp visible-argument macro routing onto a call's meta (`:mutare_route`)."
  @spec stamp_routing(keyword(), term()) :: keyword()
  def stamp_routing(meta, routing), do: [{MetaKeys.route_key(), routing} | meta]

  @doc """
  What a `:skip`-routed call's arguments mean, where the configured skip displaced or
  shadowed a declaration (`:mutare_displaced_route`): that declaration's per-argument
  positions, or `:unknown` where they could not be obtained (a classifier the skip withholds,
  or providers that disagreed). `nil` where the skip displaced nothing — an ordinary call. Read
  through `Mutare.Transform.Resolve.effective_routing/2`; never a mutation route.
  """
  @spec displaced_routing(keyword() | term()) :: [term()] | :unknown | nil
  def displaced_routing(meta) when is_list(meta),
    do: Keyword.get(meta, MetaKeys.displaced_route_key())

  def displaced_routing(_meta), do: nil

  @doc "Stamp the displaced declaration's reading onto a skipped call's meta (`:mutare_displaced_route`)."
  @spec stamp_displaced_routing(keyword(), [term()] | :unknown) :: keyword()
  def stamp_displaced_routing(meta, routing),
    do: [{MetaKeys.displaced_route_key(), routing} | meta]

  @doc """
  Make a call the call-level `:skip`'s inert leaf, whatever route its own head took — for the
  call a skipped `Kernel.|>/2` becomes (`Mutare.Transform.Resolve`).
  """
  @spec stamp_skip(keyword()) :: keyword()
  def stamp_skip(meta) do
    meta
    |> Keyword.delete(MetaKeys.route_key())
    |> stamp_routing(:skip)
  end

  @doc "Stamp the `t:routed_call/0` identity onto a call's meta (`:mutare_route_call`)."
  @spec stamp_routed_call(keyword(), routed_call()) :: keyword()
  def stamp_routed_call(meta, {_module_key, _name, _arity} = identity),
    do: [{MetaKeys.route_call_key(), identity} | meta]

  @doc """
  Drop every route stamp from a call's meta — the positions or `:skip` (`routing/1`), the
  displaced declaration (`displaced_routing/1`) and the identity (`routed_call/1`) — leaving
  the retained environment, so the call can be routed again as the call it now is
  (`Mutare.Transform.Resolve.reroute/2`).
  """
  @spec drop_routing(keyword()) :: keyword()
  def drop_routing(meta) do
    meta
    |> Keyword.delete(MetaKeys.route_key())
    |> Keyword.delete(MetaKeys.displaced_route_key())
    |> Keyword.delete(MetaKeys.route_call_key())
  end

  @doc """
  The meta of the `|>` a call was written as, or `nil` for a call written directly.
  `Mutare.Transform.Resolve` turns a piped call into the direct call `Kernel.|>/2` would build
  (`Mutare.Transform.WrittenPipe.direct/2`), so routing, hosting, mutation and delivery read one
  call shape; this stamp is what lets a Site keep the user's spelling and footprint. It holds
  the operator's meta alone — the call holds the operands — and
  `Mutare.Transform.WrittenPipe.written/1` is the reader that puts the pipe back together.
  """
  @spec written_pipe_meta(Macro.t()) :: keyword() | nil
  def written_pipe_meta({_form, meta, args}) when is_list(meta) and is_list(args),
    do: Keyword.get(meta, MetaKeys.written_pipe_key())

  def written_pipe_meta(_node), do: nil

  @doc "Stamp a direct call with the meta of the `|>` it was written as (`written_pipe_meta/1`)."
  @spec stamp_written_pipe(keyword(), keyword()) :: keyword()
  def stamp_written_pipe(meta, pipe_meta) when is_list(pipe_meta),
    do: [{MetaKeys.written_pipe_key(), pipe_meta} | meta]

  @doc "Drop the `written_pipe_meta/1` stamp from a node's own meta."
  @spec drop_written_pipe(Macro.t()) :: Macro.t()
  def drop_written_pipe({form, meta, args}) when is_list(meta),
    do: {form, Keyword.delete(meta, MetaKeys.written_pipe_key()), args}

  # --- replace-by-tag discovery marker ---------------------------------------

  @doc """
  The replace-by-tag marker (`:mutare_tag`) on a node, or `nil` for a bare literal or an unmarked
  node. `Mutare.Transform.Tag` walks a guard/pattern stamping a unique tag per mutatable node, then
  materialises one mutant by matching it.
  """
  @spec tag(Macro.t()) :: term()
  def tag({_form, meta, _args}) when is_list(meta), do: Keyword.get(meta, MetaKeys.tag_key())
  def tag(_node), do: nil

  @doc "Stamp the replace-by-tag marker `tag` onto a node (`:mutare_tag`); total over a bare literal."
  @spec put_tag(Macro.t(), term()) :: Macro.t()
  def put_tag({form, meta, args}, tag) when is_list(meta),
    do: {form, [{MetaKeys.tag_key(), tag} | meta], args}

  def put_tag(node, _tag), do: node

  @doc "Remove the replace-by-tag marker from a node; total over a bare literal or an untagged node."
  @spec delete_tag(Macro.t()) :: Macro.t()
  def delete_tag({form, meta, args}) when is_list(meta),
    do: {form, Keyword.delete(meta, MetaKeys.tag_key()), args}

  def delete_tag(node), do: node

  # --- emitted-selector marker -----------------------------------------------

  @doc """
  Mark a `case` node as a selector the emit built (`:mutare_selector`), so a later emit step
  that must tell it from a user's own `case` — `Mutare.Transform.Render`, keeping a generated
  pin over a selector the argument of its call — recognises it by this handoff rather than by
  its shape. Stamped
  by the one builder, `Mutare.Transform.Render.selector_case/2`; total over a bare literal.
  """
  @spec put_selector(Macro.t()) :: Macro.t()
  def put_selector({form, meta, args}) when is_list(meta),
    do: {form, Keyword.put(meta, MetaKeys.selector_key(), true), args}

  def put_selector(node), do: node

  @doc "Whether `node` is a selector `case` the emit built (`put_selector/1`); `false` for a bare literal."
  @spec selector?(Macro.t()) :: boolean()
  def selector?({_form, meta, _args}) when is_list(meta),
    do: Keyword.get(meta, MetaKeys.selector_key(), false)

  def selector?(_node), do: false

  # --- mutator-requested position marks --------------------------------------

  @doc """
  The set of position-mark labels stamped on a node (`:mutare_marks`), or an empty set for an
  unmarked node or a bare literal. Stamped by `Mutare.Transform.Resolve.ArgumentMarks` at a position
  some enabled mutator asked to mark (`c:Mutare.Mutator.argument_marks/1`) and surfaced to the
  mutators as `context.marks` by `Mutare.Transform.Analyze.Attach.offer/4`.
  """
  # A shared empty set so the common *unmarked* node — every node but the few a mutator asked to
  # mark — costs no allocation on the per-node offer path (the scan is heap-sensitive; NOTES "Scan
  # is transform-bound").
  @empty_marks MapSet.new()

  @spec marks(Macro.t()) :: MapSet.t(atom())
  def marks({_form, meta, _args}) when is_list(meta),
    do: Keyword.get(meta, MetaKeys.marks_key(), @empty_marks)

  def marks(_node), do: @empty_marks

  @doc """
  Add `labels` (an enumerable of atoms) to a node's position-mark set (`:mutare_marks`), unioning
  with any already present. Total over a bare literal that carries no metadata (nothing to stamp).
  """
  @spec add_marks(Macro.t(), Enumerable.t()) :: Macro.t()
  def add_marks({form, meta, args}, labels) when is_list(meta) do
    merged =
      MapSet.union(Keyword.get(meta, MetaKeys.marks_key(), MapSet.new()), MapSet.new(labels))

    {form, [{MetaKeys.marks_key(), merged} | Keyword.delete(meta, MetaKeys.marks_key())], args}
  end

  def add_marks(node, _labels), do: node

  @doc """
  The `{module_key, fun, arity}` of a call some argument-mark declaration matched
  (`:mutare_mark_call`), or `nil`. Stamped by `Mutare.Transform.Resolve` on the call node (and on a
  pipe's RHS when a receiver mark applied) purely so `Mutare.Transform.ConfigMatches` can tell which
  configured `argument_marks:` entries reached a call — the ineffective-entry diagnostic.
  """
  @spec mark_call(keyword() | term()) :: term()
  def mark_call(meta) when is_list(meta), do: Keyword.get(meta, MetaKeys.mark_call_key())
  def mark_call(_meta), do: nil

  @doc "Stamp the matched mark-declaration key onto a call's meta (`:mutare_mark_call`)."
  @spec stamp_mark_call(keyword(), term()) :: keyword()
  def stamp_mark_call(meta, key) when is_list(meta), do: [{MetaKeys.mark_call_key(), key} | meta]

  @doc """
  The module keys noted on a bare call that no import, `Kernel` or special form answered
  (`:mutare_unreadable_imports`): the whole-imported modules that can't be loaded and that a
  whole-module route covers, so the call may be one the route was meant for. Stamped by `Mutare.Transform.Resolve` purely so
  `Mutare.Transform.ConfigMatches` can report the routes that reached no bare call.
  """
  @spec unreadable_imports(keyword() | term()) :: [term()]
  def unreadable_imports(meta) when is_list(meta),
    do: Keyword.get(meta, MetaKeys.unreadable_imports_key(), [])

  def unreadable_imports(_meta), do: []

  @doc "Note the unreadable routed imports on a bare call's meta."
  @spec stamp_unreadable_imports(keyword(), [term(), ...]) :: keyword()
  def stamp_unreadable_imports(meta, [_ | _] = module_keys) when is_list(meta),
    do: [{MetaKeys.unreadable_imports_key(), module_keys} | meta]

  @doc """
  The dispatch `context` enriched with `node`'s position marks (`marks/1`) under `:marks`, or the
  context unchanged when the node carries none.

  The single definition of "surface a node's marks to the mutators as `context.marks`", so both
  paths that offer a node to the mutator set agree: the in-place offer
  (`Mutare.Transform.Analyze.Attach.offer/4`) and the tag-based guard/pattern dispatch
  (`Mutare.Transform.Tag`). The empty-set short-circuit keeps the overwhelmingly common *unmarked*
  node off the `Map.put` path (the scan is heap-sensitive; NOTES "Scan is transform-bound").
  """
  @spec context_with_marks(map(), Macro.t()) :: map()
  def context_with_marks(context, node) do
    marks = marks(node)
    if MapSet.size(marks) == 0, do: context, else: Map.put(context, :marks, marks)
  end

  # --- unit-return tails ------------------------------------------------------

  @doc """
  Whether `node` is a leaf return tail of a **unit-returning** function — one whose every return
  path, across all its clauses, is literally `:ok` or `nil` (`:mutare_unit_tail`, stamped by
  `Mutare.Transform.UnitReturns`). Such a tail is not a value position: the analyzer never offers
  it to the mutators (`Mutare.Transform.Analyze.Attach.offer/4`) and the return-tail walk attaches
  no return candidate there (`Mutare.Transform.Analyze.Returns`). `false` for a bare literal.
  """
  @spec unit_tail?(Macro.t()) :: boolean()
  def unit_tail?({_form, meta, _args}) when is_list(meta),
    do: Keyword.get(meta, MetaKeys.unit_tail_key(), false)

  def unit_tail?(_node), do: false

  @doc """
  Stamp `node` as a unit-returning function's leaf return tail (`unit_tail?/1`). Total over a bare
  literal that carries no metadata (nothing to stamp — and nothing mutates a bare `nil` either).
  """
  @spec put_unit_tail(Macro.t()) :: Macro.t()
  def put_unit_tail({form, meta, args}) when is_list(meta),
    do: {form, Keyword.put(meta, MetaKeys.unit_tail_key(), true), args}

  def put_unit_tail(node), do: node

  @doc """
  The scope `node` stands in, as `Mutare.Transform.Bindings` stamped it — or, for a node it
  did not stamp (one binding nothing, or a host's island), the one-sided default
  (`Mutare.Transform.Bindings.Stamp.unstamped/0`).
  """
  @spec bindings(Macro.t()) :: Stamp.t()
  def bindings({_form, meta, _args}) when is_list(meta),
    do: Keyword.get_lazy(meta, MetaKeys.bindings_key(), &Stamp.unstamped/0)

  def bindings(_node), do: Stamp.unstamped()

  @doc "Stamp `meta` with its `bindings/1` scope."
  @spec put_bindings(keyword(), Stamp.t()) :: keyword()
  def put_bindings(meta, %Stamp{} = stamp) when is_list(meta),
    do: Keyword.put(meta, MetaKeys.bindings_key(), stamp)
end
