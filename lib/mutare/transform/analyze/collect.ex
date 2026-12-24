defmodule Mutare.Transform.Analyze.Collect do
  @moduledoc false

  # The **collect mode** of the analyze pass, behind the public
  # `Mutare.Analyze.collect_expression/3`: the logical single-point mutants of one expression
  # subtree, as data — each returned as a rebuild of the whole subtree with exactly one position
  # swapped. Built for the selector-host sub-contract (a host handing an Elixir island inside its
  # DSL fragment — an Ecto pin interior — back to core's families for *generation*, while keeping
  # *delivery* 100% host-owned through its own weave).
  #
  # **The walk is not duplicated** — that is the load-bearing design decision. Collect runs the
  # very same `Mutare.Transform.Analyze.annotate/2` descent the transform runs (so macro-routing
  # stamps, pattern positions, sigil/bitstring/quote special cases, equivalent-sibling
  # suppression, and every future shape rule apply identically and cannot drift), then *reads the
  # annotations back* instead of emitting selectors:
  #
  #   1. filter the specs to the **collect producers** (`mutate/1`/`mutate/2` exporters plus
  #      selector hosts — see below),
  #   2. `annotate/2` the subtree and run the same pre-emission passes emission would
  #      (`Overlap.resolve/1`; the call-option-key gate via `Candidate.Eligibility.gate/2`),
  #   3. walk the annotated tree post-order (mirroring emission's id order), collecting each
  #      surviving `Candidate.InPlace` together with the index path to its host node while
  #      stripping the delivery metadata,
  #   4. rebuild the whole (stripped) subtree once per candidate, substituting the candidate's
  #      replacement at its path and binding the enclosing capture's arguments
  #      in a function when the replacement changes its placeholders.
  #
  # What deliberately does **not** come back:
  #
  #   * **Structural candidates** — def-level, clause-level, and return-value shapes don't apply
  #     to a bare expression subtree. Only `Candidate.InPlace` is collected; the clause-delivery
  #     kinds (`CaseClause`/`FnClause`/`ReceiveClause`/`RescueNarrow`/`MatchPattern`/`MacroPattern`/`RescueDrop`) and the
  #     structural-only families that produce them are dropped. Spec filtering to
  #     `mutate/1`/`mutate/2` exporters removes the structural-only families up front (which also
  #     keeps the `if`-condition hoist inert — it is gated on a `condition_replacements`
  #     implementer being enabled, and the structural callbacks are masked here — so no hoist
  #     ever restructures a rebuild; the env carries no `cond_var` either, so a refutable hoist is
  #     impossible on this path regardless).
  #   * **Hosted delivery is lowered to rebuilds, never woven.** A selector host participates
  #     fully: its ordinary `mutate/1`/`mutate/2` runs like any other node-level producer, and a
  #     nested `{:hosted, …}` stamp inside the subtree attaches the host's `Candidate.Hosted`
  #     through the very same `Routed.analyze_routed_call/4` path the transform uses. The difference is
  #     pure readback: where emission builds one woven selector `case` whose active branch
  #     evaluates `wrap(mutant)` at the position `splice` fills (`Mutare.Transform.HostedEmit`),
  #     collect splices `wrap(mutant)` directly (`lower_hosted/3`) — one whole-call rebuild per
  #     hosted mutant, by construction the exact value the weave takes when that mutant's branch
  #     is selected. So hosted *semantics* come back as data (hosting is a delivery optimization,
  #     not a semantic category) while hosted *delivery* still never nests: no selector is built
  #     here, the hosted argument stays core-raw, and the outer host weaves the rebuilds as
  #     ordinary branches. Termination of the recursion this permits (a sub-contracted interior
  #     hosting again, whose islands sub-contract again) is structural: every sub-contract
  #     recurses on a strict subtree, and an AST is finite.
  #   * **Ids, sites, coverage, emission** — collect builds none. The host folds the rebuilds into
  #     its Target `:mutants` (preserving each mutation's attribution and `producer` spec), and the ordinary hosted
  #     pipeline claims ids and records Sites when the Target flows through `HostedEmit`.
  #
  # **A rebuild keeps the function its capture made.** An expression capture's arity is the
  # placeholders its body mentions, and a replacement can take one away: `&{&1, 5}` with the
  # tuple emptied is `&{}`, which is no capture at all. An in-place selector cannot lose one,
  # because its other branch still mentions them. So a rebuild whose capture no longer
  # mentions the placeholders the written one does has that capture written out as the `fn`
  # it abbreviates (`walk_args/4`, at the arity and under the attribution
  # `Mutare.Transform.Analyze.CaptureForm.patch/2` gives the mutant's Site).
  #
  # Two knowingly-accepted fidelity notes, both cosmetic-only (the rebuild is always
  # compile-equivalent): a bitstring construction's binary-valued literal segments come back
  # `::binary`-pinned (the annotate walk pins them unconditionally), and candidates the analyze
  # pass pruned for selector-specific reasons (escaping-binding ancestors) stay pruned — collect
  # never *out-mutates* what core itself would deliver on the same code, which is the contract.

  alias Mutare.Mutator.{Dispatch, Mutation, Spec}
  alias Mutare.Transform.{Bindings, Candidate, Meta, Overlap, Resolve, UnitReturns}
  alias Mutare.Transform.Analyze
  alias Mutare.Transform.Analyze.{CaptureForm, Env, Syntax}
  alias Mutare.Transform.Candidate.{Eligibility, Report}
  alias Mutare.Transform.Resolve.OperandPositions

  @structural_callbacks Mutare.Mutator.Structural.behaviour_info(:callbacks)

  # The host declares this subtree to be Elixir. Resolve it in the enclosing call's lexical
  # environment before analysis; foreign regions were deliberately left uninterpreted.
  # Resolution separately reports diagnostic matches, including islands with no mutants.
  @spec expression_mutations(Macro.t(), [Spec.t() | module()], map()) ::
          [{Spec.t(), Macro.t(), String.t() | nil, Mutation.variant()}]
  def expression_mutations(subtree, mutators, context \\ %{}) do
    for mutation <- collect_expression(subtree, mutators, context),
        do: {mutation.producer, mutation.node, mutation.note, mutation.variant}
  end

  @spec collect_expression(Macro.t(), [Spec.t() | module()], map()) :: [Mutation.t()]
  def collect_expression(subtree, mutators, context \\ %{}) do
    Mutare.Transform.Diagnostics.with_context(context, fn ->
      do_collect_expression(subtree, mutators, context)
    end)
  end

  defp do_collect_expression(subtree, mutators, context) do
    subtree =
      subtree
      |> prepare(context)
      |> UnitReturns.annotate()
      |> Bindings.annotate(island?: true)

    case node_level_specs(mutators) do
      [] ->
        []

      specs ->
        annotated = subtree |> Analyze.annotate(%Env{mutators: specs}) |> Overlap.resolve()
        {stripped, collected} = walk(annotated, [], [])

        for {rev_path, mutation} <- collected do
          Mutation.map_node(mutation, &replace_at(stripped, Enum.reverse(rev_path), &1))
        end
    end
  end

  # Callback subtrees already went through the file's source-aware pass.
  # A caller with a standalone Sourceror tree can supply its source here.
  defp prepare(subtree, %{source: source} = context)
       when is_binary(source) and not is_map_key(context, :resolution),
       do: OperandPositions.stamp(subtree, source, :subtree)

  defp prepare(subtree, context), do: Resolve.expression(subtree, context)

  # The specs that produce in collect: node-level producers (`mutate/1`/`mutate/2` exporters)
  # **and** selector hosts (`host/2` — a host-only mutator has no `mutate` but its targets are
  # read back as rebuilds, see the moduledoc), with the structural callbacks masked (so a
  # structural mutator that also exports a no-op `mutate/1` cannot leak return/condition/pattern
  # candidates into collect mode). Structural-only families (ReturnValue, IfCondition, the
  # pattern families) fall out of the filter up front.
  defp node_level_specs(mutators) do
    specs = Enum.map(mutators, &Spec.coerce/1)
    producers = Dispatch.implementing_any(specs, :mutate, [1, 2])
    hosts = Dispatch.hosts(specs)

    specs
    |> Enum.filter(&(&1 in producers or &1 in hosts))
    |> Enum.map(&Spec.disable_callbacks(&1, @structural_callbacks))
  end

  # --- collect: post-order walk, stripping delivery meta ----------------------

  # Walk the annotated subtree post-order (children before the node's own candidates, mirroring
  # emission's post-order id assignment), returning `{stripped_tree, [{target, mutation}]}`.
  # A target inside a capture can also carry the arity of the function to rebuild.
  # Otherwise it is the reversed index path to the node being replaced
  # (`0` = a 3-tuple's form / a pair's left, `i` = a 3-tuple's argument `i-1` / a list element /
  # a pair's right at `1`); `replace_at/3` follows the same convention.
  defp walk({_form, _meta, _args} = node, rev_path, acc) do
    {candidates, node} = Meta.take_candidates(node, :in_place)
    {hosted, node} = Meta.take_candidates(node, :hosted)
    {form, meta, args} = Meta.Lifecycle.consume_delivery(node)

    {form, acc} = walk(form, [0 | rev_path], acc)

    {args, acc} = walk_args(form, args, rev_path, acc)

    stripped = {form, meta, args}

    own =
      candidates
      |> Enum.filter(&match?(%Candidate.InPlace{}, &1))
      |> Eligibility.gate(stripped)
      |> Enum.map(&mutation(&1, rev_path, &1.mutated))

    lowered = Enum.flat_map(hosted, &lower_hosted(&1, stripped, rev_path))

    {stripped, acc ++ lowered ++ own}
  end

  defp walk({left, right}, rev_path, acc) do
    {left, acc} = walk(left, [0 | rev_path], acc)
    {right, acc} = walk(right, [1 | rev_path], acc)
    {{left, right}, acc}
  end

  defp walk(list, rev_path, acc) when is_list(list), do: walk_each(list, 0, rev_path, acc)

  defp walk(other, _rev_path, acc), do: {other, acc}

  # Paths inside a capture start at its body. Build the function around the
  # lowered call here, since a host's source edit can omit delivery wrappers.
  # No selector remains in the rebuilt body to preserve the original arity.
  defp walk_args(:&, [body], rev_path, acc) do
    {body, edits} = walk(body, [], [])

    edits =
      Enum.map(edits, fn
        {{:capture, arity, path}, mutation} ->
          rebuilt = replace_at(body, Enum.reverse(path), mutation.node)
          {rev_path, %{mutation | node: CaptureForm.function(rebuilt, arity)}}

        {path, mutation} ->
          {path ++ [1 | rev_path], mutation}
      end)

    {[body], acc ++ edits}
  end

  defp walk_args(_form, args, rev_path, acc) when is_list(args),
    do: walk_each(args, 1, rev_path, acc)

  defp walk_args(_form, args, _rev_path, acc), do: {args, acc}

  defp walk_each(children, first_index, rev_path, acc) do
    {children, {acc, _index}} =
      Enum.map_reduce(children, {acc, first_index}, fn child, {acc, index} ->
        {child, acc} = walk(child, [index | rev_path], acc)
        {child, {acc, index + 1}}
      end)

    {children, acc}
  end

  # --- hosted lowering: one whole-call rebuild per hosted mutant ---------------

  # Each edit rebuilds the hosting call with the emit-side composition
  # (`Mutare.Transform.HostedEmit.weave_target/4`). A woven selector's
  # active branch evaluates `wrap(mutated)` at the position `splice` fills — so splicing
  # `wrap(mutated)` directly *is* the value the weave takes when that mutant is selected, the
  # selector degenerated to its chosen branch. Attribution mirrors `HostedEmit`'s Site
  # recording: the result's `spec` is already the recording family (a relayed mutant's producer,
  # else the host); `note` rides verbatim, and `variant` is resolved now against the hosted
  # logical `{original, mutated}` pair, so classification never observes a delivery wrapper.
  # The way emit combines several hosts' selectors on one target (`target_key`, `extend/4`) has
  # no analog here: each lowered mutant is an independent single-point rebuild, not a combined
  # build.
  defp lower_hosted(%Candidate.Hosted{} = cand, call_node, rev_path) do
    for candidate <- cand.mutants do
      lowered = cand.splice.(call_node, cand.wrap.(candidate.mutated))
      mutation(candidate, rev_path, lowered)
    end
  end

  # Preserve the source mutation before rebuilding its carrier. Explicit attribution
  # wins; otherwise this node is the logical origin. The report range and selection
  # position can differ for pipes, and both must survive every relay.
  defp mutation(%Candidate.InPlace{} = candidate, rev_path, node) do
    {scope, report} = CaptureForm.patch(candidate)

    target =
      case scope do
        {:capture, arity} -> {:capture, arity, rev_path}
        :local -> rev_path
      end

    mutation =
      Mutation.new(node,
        producer: candidate.mutator,
        note: report.note,
        variant: resolved_variant(candidate),
        attribution: Report.attribution(report)
      )

    {target, mutation}
  end

  # --- rebuild: substitute one node by index path ------------------------------

  defp replace_at(_node, [], replacement), do: replacement

  defp replace_at({form, meta, args}, [0 | rest], replacement),
    do: {replace_at(form, rest, replacement), meta, args}

  defp replace_at({form, meta, args}, [index | rest], replacement) when is_list(args),
    do: {form, meta, List.update_at(args, index - 1, &replace_at(&1, rest, replacement))}

  defp replace_at({left, _} = pair, [0 | rest], replacement),
    do: Syntax.replace_key(pair, replace_at(left, rest, replacement))

  defp replace_at({_, right} = pair, [1 | rest], replacement),
    do: Syntax.replace_value(pair, replace_at(right, rest, replacement))

  defp replace_at(list, [index | rest], replacement) when is_list(list),
    do: List.update_at(list, index, &replace_at(&1, rest, replacement))

  # The mutant's variant label(s), resolved *now* at the node level — the same
  # `Dispatch.variant/3` call `Mutare.Site` makes (production-time tag first, else the family's
  # `variant/2` derivation over the `{original, mutated}` node pair). Resolving here matters:
  # once the host wraps the rebuild under its pin, the fragment-level pair no longer has the
  # shape an operator family's `variant/2` derives from, so a Site-time derivation would come up
  # empty or call a custom derivation with a shape it does not handle. The resolved list rides
  # the host's `%Mutation{}` as a carried tag, which Site-side `Dispatch.variant/3` takes
  # verbatim. `[]` is carried for an opted-in family whose node-level mutation has no label;
  # `nil` is kept only for families with no variant vocabulary.
  defp resolved_variant(candidate) do
    labels =
      Dispatch.variant(
        candidate.mutator,
        candidate.report.classification,
        candidate.report.variant
      )

    if labels == [] and not Dispatch.opted_in?(candidate.mutator.module),
      do: nil,
      else: labels
  end
end
