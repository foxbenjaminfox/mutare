defmodule Mutare.Transform do
  @moduledoc """
  Source → metamutant transform, expressed as an explicit pipeline over a small
  intermediate representation.

  Rather than walk every node and then *subtract* the positions that must not be
  mutated (the old blacklist), the transform classifies each node's context
  *positively*, builds a plan, then renders it. The plan is three typed pieces:

    * `Mutare.Transform.ModulePlan` — a statement sequence (a module body)
      classified into items: a clause group to **lift**, a clause group to keep
      **in place**, or any other **statement**. This is "module planning",
      separated from emission.
    * `Mutare.Transform.FunctionPlan` — one liftable clause group: its signature,
      its clauses, a single shared *tagged* clause group, and the typed lifted
      candidates it admits (guard, head-pattern, and clause-drop mutations).
    * `Mutare.Transform.Candidate` — the typed, pre-id description of a single
      mutant. One struct per legal kind (see that module's moduledoc for the current
      set), so the redundant `context`/`kind`/`operation` triple (and its illegal
      combinations) is gone.

  The stages:

    1. **Resolve** — surface `use`-injected directives and behaviours, resolve
       calls and their argument routes, and normalize ordinary pipes to direct
       calls. `UnitReturns` then marks inert return tails and `Bindings` records
       the scope facts selectors need when they export bindings.
    2. **Analyze + classify** — `Mutare.Transform.Analyze` runs one context-threaded
       recursive descent: it *names the context* of each position as it descends and, for
       every node a mutator recognises *in a mutating context*, attaches a typed
       `Candidate.InPlace` to the node's own metadata (`meta[:mutare]`). Mutators
       run **once**, here. Routing is positional (the spec side of a `::` goes one
       way, the value side another), which is why it can't be a flat
       `Macro.traverse` accumulator. Three contexts are threaded — `:runtime`
       (mutate, → in-place; `:guard`/`:clause_drop`/head-pattern literals come from
       the lift path), `:pattern` (don't mutate in place, but keep descending so
       default-arg values and `size()` args are reached), and `:scaffold` (a known
       compile-time module-level statement: descend but never mutate its own
       expressions — they run once at compile time, so a selector there is inert —
       yet still reach any explicit `def` body, which flips back to `:runtime`);
       the rest (`:compile_time`, `:spec`, `:guard`,
       `:capture_arity`) are recognised and pruned, producing no candidate.
    3. **Plan** — a statement sequence is grouped into a `ModulePlan`; each
       liftable clause group becomes a `FunctionPlan` carrying its lifted
       candidates. No ids are assigned yet.
    4. **Assign** — emission walks the plan and the annotated tree bottom-up and
       hands each candidate the next mutant id. Ids are assigned in post-order DFS
       and the counter advances even for ignored, unselected, and `:skip_ids`
       mutants. Ignore directives are matched against each recorded site's line,
       family, and variant before deciding whether to emit its code.
    5. **Emit** — an in-place candidate becomes a tail-position selector `case`; a
       `FunctionPlan` becomes one private function (threading the active id as an
       extra arg) behind a dispatcher. Head-pattern mutants get their own guarded
       clauses; eligible guard-only mutants share a clause through `when` alternatives,
       and clause drops gate off the original. Ignored, unselected, and poisoned
       mutants retain their sites but emit no code.
       A function holding two or more selector sites also keeps its source beside
       the instrumented code, as a **clean region**: a lifted group gains a copy of
       its original clauses, a clause that stays in place a second `:do` body, and
       one decision on the already-read id sends a mutation elsewhere to the source.
       Baseline/probe and the region's full id interval retain the instrumented
       path. Any source may be copied: a copy that fails to compile is attributed
       to its region, which poison recovery then drops (`:skip_regions`). A copied
       call still enters its callee through that callee's own dispatcher.
    6. **Render** — annotations are stripped and the tree is rendered to source
       (with a Sourceror keyword-block workaround).

  Carrying the `Candidate.InPlace` in the node's *own* metadata is what lets
  emission find "this exact node" without a fragile `{line, column}` identity:
  metadata is intrinsic to the node and rides through any `Macro` rebuild, so
  duplicate subtrees can never collide.

  ## In-place selector (body expressions)

  An operator inside a body is wrapped in a tail-position `case` reading the
  active mutant id from `:persistent_term`:

      # source:   total >= threshold
      case :persistent_term.get(:mutare_active, 0) do
        17 -> total > threshold     # mutant 17:  >= → >
        _  -> total >= threshold    # baseline + every other mutant
      end

  Substituting a node with a value-equivalent `case` preserves its position, so
  tail calls stay tail calls (LCO). Nested sites work because the catch-all holds
  the *transformed* children, reachable whenever an outer mutant is inactive.

  A **pipe stage** is analyzed as the call it is sugar for (`left |> stage(args)` as
  `stage(left, args)` — `Resolve`, with spelling retained by `WrittenPipe`), so no selector
  ever lands on the right side of a pipe, where a `case` is illegal. Emission binds the piped value once, in a
  one-shot closure invoked on it (`SelectorDelivery`):
  `lhs |> (fn v -> case … (each branch pipes `v`) … end).()`. Each branch references a cheap
  variable — keeping a chain of mutated stages **linear** in the rendered source, where
  distributing `lhs` into every branch would copy the whole upstream chain per branch. The
  Site still records the stage as written, so the diff is unchanged.

  The closure evaluates the piped value ahead of the stage, as an ordinary call does its first
  argument — and a call is ordinary in every respect its route does not address
  (`Mutare.CallRouting`, "Ordinary calls"). So it is used when the stage's first position is a
  value (unrouted, `:expression` or `:interior`); one routed `:lazy_expression`, or as syntax,
  is never evaluated ahead of the call. A mutant that moves or drops the piped value goes in a
  selector around the closure instead, evaluating its own expression in its own order. No
  stage reaches emission as a pipe: the rewritten calls are direct calls in the emitted tree
  (their mutant branches hold the as-written arguments, the catch-all the emitted ones), and
  `Render` spells each as the pipe it was written as. Code left as written — a `:raw`
  argument, a `:skip`ped call — keeps its pipe untouched. Only `Kernel`'s `|>` is treated as a
  pipe at all; one a module displaced is a call to that module's operator.

  ## Function lifting + dispatcher (guards, dispatch)

  A `case` is illegal in a `when` guard, and guards drive dispatch *across*
  clauses, so guard mutations (and head-pattern / clause-drop mutations) cannot be
  done in place. Instead the whole clause group becomes **one** private function
  that takes the active mutant id as an extra first arg (`mutare_active`); the
  public `f/arity` becomes a dispatcher that reads the id and forwards. Each source
  clause is emitted **once** as an original gated `when mutare_active !== <id>` for
  every mutant that overrides/drops it. A head-pattern mutant adds a clause gated
  `when mutare_active === <id>`, placed before the original it replaces; eligible
  guard-only mutants share a clause through separately gated `when` alternatives.
  A clause-drop mutant adds no clause:

      def f(a) do
        mutare_active = :persistent_term.get(:mutare_active, 0)
        __mutare_f_1_g1(mutare_active, a)
      end
      defp __mutare_f_1_g1(mutare_active, a) when mutare_active === 5 and a > 1, do: ...  # mutant 5: guard >= → >
      defp __mutare_f_1_g1(mutare_active, a) when mutare_active !== 5 and a >= 1, do: ... # original (in-place applies here)

  Exactly one clause wins for any `(id, args)`: the mutant when its id is active and
  its head/guard match, else the original. This is **per-clause**: a mutant touching
  one clause no longer copies the other N−1, so a group with C clauses and M mutants
  emits at most C+M clauses before an optional clean copy, rather than C×M (see
  NOTES "lifting blowup"); guard sharing and clause drops reduce that further.
  In-place selectors live only in the *original* clauses (and non-lifted code); a mutant clause reuses the
  raw body — sound because exactly one mutant is ever active. The public `f/arity`
  is unchanged at the module boundary.

  Ranges are captured against the *original* AST, which is what the diff report
  patches against.

  ## Implementation modules

  `Mutare.Transform.{ModulePlan,FunctionPlan,Candidate}` define the intermediate representation —
  the plan structs and pure discovery (chunking clauses, finding guard/drop
  candidates). This module implements the top-level emission traversal and coordinates function
  lifting; focused delivery modules implement the smaller specialized paths, with shared
  selector mechanics factored through `SelectorEmit`.

  Focused helper modules keep the pure node-building and the smaller specialized
  delivery paths out of this file:

    * `Mutare.Transform.ClauseAST` — the shared `def`/`defp` clause shape and the
      primitives that navigate it (head/args/guards/`when`), used by both this
      module and `FunctionPlan`.
    * `Mutare.Transform.GuardBuild` — the dispatch guards (`<var> === <id>` gate,
      exclusion, `and`-into), shared by the lifted and `case` paths.
    * `Mutare.Transform.LiftedEmit` — the dispatcher + gated base clauses for a
      lifted group (the assembly half of `emit_function_plan/2`).
    * `Mutare.Transform.CleanRegion` — the one decision that sends a mutation
      elsewhere to a function's uninstrumented source, the policy for when that
      repays its code, and the reader that lets a failing copy be blamed on its region.
    * `Mutare.Transform.CaseClauseEmit` — the tuple-the-scrutinee delivery for
      per-clause `case` pattern/guard mutants.
    * `Mutare.Transform.FnClauseEmit` — per-clause anonymous-function delivery,
      capturing the selector and recording head/guard coverage at closure creation.
    * `Mutare.Transform.ReceiveClauseEmit` — per-clause receive delivery, preserving
      native mailbox order and one timeout evaluation; clause guards are shared with
      anonymous functions through `Mutare.Transform.ClauseVariants`.
    * `Mutare.Transform.ClauseGuardEmit` — guard-only delivery for the clauses that can
      host no extra clause (`with`/`for` `<-`, `with`/`try` `else`, `try` `catch`,
      `for … reduce:` `do`): the guard becomes a gated guard sequence in place.
    * `Mutare.Transform.RescueEmit` — shares protected bodies across rescue mutants
      when native handler dispatch can reuse an existing exception binding; other
      shapes retain whole-try selection.
    * `Mutare.Transform.BindingEscapeEmit` — the tuple-export delivery for binding
      escaping `=` matches and known macros.
    * `Mutare.Transform.HostedEmit` — the selector-host delivery for hosted DSL
      fragments.
    * `Mutare.Transform.ImportWitness` — the dead-code import witness spliced
      alongside a mutated bare imported call.
    * `Mutare.Transform.CoverageEmit` — scope-aware coverage gate emission and
      binding dependencies; delivery paths retain ownership of recording positions.
    * `Mutare.Transform.SelectorEmit` — the shared id/site claim, selector
      subject, catch-all coverage branch, and ordinary selector-case assembly.
    * `Mutare.Transform.Claimed` — a claimed id with its candidate and the import
      witness its branch owes, as every delivery receives it.
  """

  alias Mutare.{AST, Lifting}
  alias Mutare.Coverage.Recorder
  alias Mutare.Site

  alias Mutare.Rerun.Fragments

  alias Mutare.Transform.{
    Aliases,
    Analyze,
    Behaviours,
    BindingEscapeEmit,
    BindingScope,
    Bindings,
    Calls,
    Candidate,
    Candidate.Delivery,
    Candidate.Eligibility,
    CaseClauseEmit,
    Claimed,
    ClaimState,
    ClauseAST,
    CleanRegion,
    ConfigMatches,
    CountReport,
    Config,
    Ctx,
    FunctionPlan,
    FnClauseEmit,
    ReceiveClauseEmit,
    ClauseGuardEmit,
    HostedEmit,
    Inputs,
    Invariants,
    LiftedEmit,
    Meta,
    MetaKeys,
    ModulePlan,
    Names,
    Overlap,
    Parsed,
    SelectorDelivery,
    Render,
    RescueEmit,
    Result,
    Resolve,
    Scope,
    SelectorEmit,
    CoverageEmit,
    UnitReturns,
    Uses
  }

  @doc """
  Transform a source string into a stable public result DTO.

  Returns `%Mutare.Transform.Result{}` with the rendered metamutant source, public mutant
  descriptions, and `next_id`.

  `next_id` is the first mutant id left unassigned — what the next file in a
  schema should start from. It equals `:start_id` when nothing was mutated, so
  the caller never has to recover it from the last site.

  Options:

    * `:file` — path recorded on each site (default `"nofile"`)
    * `:mutators` — list of mutator entries (family atoms, modules, `{module, opts}`
      pairs, or `Mutare.Mutator.Spec`s); defaults to the full built-in set
    * `:call_routes` — list of call-route entries (`{module, name, arity, treatment}` /
      `{module, name, treatment}`, see `Mutare.CallRouting`) that route a call's arguments
      specially, or skip the call outright; merged with the built-ins and routing capabilities on
      enabled mutators/extensions. Defaults to `[]`.
    * `:argument_marks` — list of `{module, function, arity, positions, label}` declarations
      (the shape `c:Mutare.Mutator.argument_marks/1` returns) marking extra positions for the
      mutators that read `label`; merged with the enabled mutators' own declarations. Defaults to
      `[]`.
    * `:extensions` — list of non-mutating extension modules, each implementing
      `Mutare.CallRouting`, `Mutare.UseExpansion`, or both; entries may be bare modules or
      `{module, opts}` pairs. Static routes merge into the registry and `expand_use/3` overrides
      feed `use`-expansion (the
      extension's `opts` ride along to `expand_use/3`'s context). Defaults to `[]`.
    * `:start_id` — first mutant id to assign (default `1`)
    * `:runtime_namespace` — internal schema plumbing: when set to a nonempty
      file string, emit local ids from one under that namespace while Sites and
      `:skip_ids`/`:emit_ids` retain the `:start_id` report range. Omitted by the
      public standalone path, which keeps integer runtime selection.
    * `:expand_uses` — when `true` (the default), expand module-level `use` statements with
      static args and feed their injected `import`/`alias` directives into resolution (see
      `Mutare.Transform.Uses`); `false` freezes the pre-expansion behaviour (and, with it, any
      extension `use`-expansion overrides)
    * `:warnings` — when `true` (the default), print advisory warnings: suspect but
      non-fatal extension behaviour (currently: a `:routing` classifier returning
      `{:keyword, …}` for a non-keyword argument) and the lifting advisories (a
      `:skip_lifting` match, non-consecutive / metaprogrammed / delegated clause groups).
      Callers that re-run the pipeline over a source already scanned pass `false` so each
      warning is printed once — `Mutare.Schema`'s render phase (the count phase warned) and
      `render_sites/2` (report-time re-derivation).
    * `:verify_invariants` — when `true`, check the result before returning it and raise
      `Mutare.InvariantError` listing every violation: the rendered metamutant must parse; every
      mutant the result records as live must have a branch that runs when it alone is active, and
      a coverage record; the generated code must name no other id; no live mutant may render
      identically to its original; and emitting the source a second time must reproduce the
      first pass. Meant for developing mutators, hosts, and extensions; the checks add roughly a
      sixth to the transform's cost, since the second pass stops before the render. Defaults to
      `false` (`Mutare.Test`'s source helpers default it to `true`).
  """
  @spec transform_string(String.t(), keyword()) :: Result.t()
  def transform_string(source, opts \\ []) when is_binary(source) do
    %{metamutant: metamutant, sites: sites, next_id: next_id, dispatch_var: dispatch_var} =
      transform_string_with_sites(source, opts)

    Result.from_sites(metamutant, sites, next_id, dispatch_var)
  end

  @doc false
  # `transform_string/2` with the internal `Mutare.Site`s instead of the public DTOs — the
  # entry `Mutare.Schema` renders through. `:dispatch_var` is the per-file dispatch variable the
  # metamutant's generated code reads (`Mutare.Transform.Names` salts it away from the source's
  # own identifiers), handed out with the source so a reader of the metamutant
  # (`Mutare.Manifest.from_source/2`) is told the name rather than re-deriving it.
  @spec transform_string_with_sites(String.t(), keyword()) :: %{
          metamutant: String.t(),
          sites: [Site.t()],
          next_id: pos_integer(),
          dispatch_var: atom(),
          clean_decisions: [CleanRegion.Decision.t()]
        }
  def transform_string_with_sites(source, opts \\ []) when is_binary(source) do
    {rendered, config, emitted} = render(source, opts)

    # `:verify_invariants`: read the result back, and emit the program a second time to check
    # the pass is deterministic. The second pass stops before the render — the metamutant is a
    # pure function of the emitted tree, which `emitted` fingerprints — and repeats a pass whose
    # advisories the first already printed.
    if config.verify_invariants do
      reemit = fn -> source |> emit_pass(Keyword.put(opts, :warnings, false)) |> elem(1) end
      Invariants.check!(rendered, emitted, config, reemit)
    end

    rendered
  end

  # One pass, stopping before the render: the emitted tree, and the summary the determinism check
  # compares — the tree's fingerprint (only under `:verify_invariants`; hashing costs nothing to
  # skip), the recorded sites, the next id, and the dispatch variable.
  defp emit_pass(source, opts) do
    {transformed, ctx} = plan_and_emit(source, opts)

    summary = %{
      program: if(ctx.config.verify_invariants, do: :erlang.phash2(transformed)),
      sites: Enum.reverse(ctx.claim.sites),
      next_id: ctx.claim.next_id,
      dispatch_var: ctx.config.active_var
    }

    {{transformed, ctx}, summary}
  end

  # One full pass: plan, emit, and render the metamutant. Returns the result, the pass config,
  # and the emitted summary.
  defp render(source, opts) do
    {{transformed, ctx}, emitted} = emit_pass(source, opts)

    # Nothing delivered — every candidate was ignored, poisoned, or statically unselected — so the
    # emitted tree *is* the parsed original: no selector, no coverage record, nothing for the
    # helper-xref attribute to silence. Hand back the source bytes rather than round-tripping
    # them through the renderer, which would reformat the file and make `Mutare.Sandbox`'s
    # byte-aware writer, and `Seed.app_build`'s reuse check, see a change that isn't one.
    metamutant =
      if ctx.claim.emitted == 0,
        do: source,
        else:
          transformed |> silence_helper_xref(ctx.config.runtime_namespace) |> Render.to_source()

    {%{
       metamutant: metamutant,
       sites: emitted.sites,
       next_id: emitted.next_id,
       dispatch_var: emitted.dispatch_var,
       clean_decisions: Enum.reverse(ctx.clean_decisions)
     }, ctx.config, emitted}
  end

  @doc """
  Count the mutants a source would produce, **without rendering** the metamutant.

  The count is the number of ids claimed by `transform_string/2`:
  `next_id - start_id`, which is also the number of returned public mutants. It is computed
  by running the same analysis, planning, and emit pipeline as `transform_string/2`,
  but without rendering the final metamutant source.

  `Mutare.Schema` uses this for its two-phase build. First it counts each file, then
  assigns each file a stable `:start_id`, then renders files in parallel. The count
  does not depend on the caller's `:start_id` or `:skip_ids`; skipped ids still
  claim their position so the later render assigns the same span.

  Accepts the same options as `transform_string/2` and raises the same parser
  exceptions for invalid source.
  """
  @spec count_string(String.t(), keyword()) :: non_neg_integer()
  def count_string(source, opts \\ []) when is_binary(source),
    do: count_report(source, opts).mutants

  @doc false
  # `count_string/2` plus the count pass's side channels, as a `Mutare.Transform.CountReport`
  # (whose comment lists each fact and its reader): the `--line`-selected local ids, and every
  # fact `Mutare.Schema`'s end-of-build diagnostics read off a file — collected here, by the one
  # pass that parsed and annotated it, so no diagnostic re-parses a source.
  #
  # Given a `Parsed` (`parse/1`), nothing here parses the source, so a parser exception that
  # comes out of it was raised by the pipeline or a mutator.
  @spec count_report(String.t() | Parsed.t(), keyword()) :: CountReport.t()
  def count_report(source, opts \\ []) when is_binary(source) or is_struct(source, Parsed) do
    # The `:count` sink runs the same analyze → plan → emit pipeline without retaining
    # sites or rendering diffs. Its tally follows the same claims as a render.
    {_transformed, ctx} = plan_and_emit(source, Keyword.put(opts, :sink, :count))

    ids = if ctx.claim.selection, do: Enum.reverse(ctx.claim.selected_ids)
    first = ctx.claim.next_id - ctx.claim.count

    {ids, progress} =
      Fragments.select(ctx.claim.fragments, ids, first..(ctx.claim.next_id - 1)//1)

    %CountReport{
      mutants: ClaimState.total(ctx.claim),
      selected_ids: ids,
      progress: progress,
      matches: ctx.matches,
      directives: ctx.config.ignore_directives,
      degraded_uses: ctx.degraded_uses
    }
  end

  @doc """
  Rebuild a source's sites with `original_code` and `mutated_code` populated.

  This skips metamutant rendering. It exists for deferred
  diff rendering: a `mix mutare` scan can set `:render_site_code` to `false`,
  then `Mutare.Runner.Hydrate` can call this later for the few sites that need to
  be displayed.

  Call it with the same options used for the original scan, including the file's
  `:start_id`. Because the transform is deterministic for one source, the ids and
  rendered code match an eager `transform_string/2` run. This function always
  enables `:render_site_code`, regardless of the caller's option value.

  Accepts the same options as `transform_string/2` and raises the same parser
  exceptions for invalid source.
  """
  @spec render_sites(String.t(), keyword()) :: [Site.t()]
  def render_sites(source, opts \\ []) when is_binary(source) do
    # Report-time re-derivation of an already-scanned source: advisory warnings printed once
    # at scan time would repeat here, so they are always off.
    {_transformed, ctx} =
      plan_and_emit(
        source,
        opts |> Keyword.put(:render_site_code, true) |> Keyword.put(:warnings, false)
      )

    Enum.reverse(ctx.claim.sites)
  end

  # Hard-fail the two provably-wrong directive shapes. A broken `-start`/`-end` region pairing
  # (`Mutare.Ignore.validate_scopes!/2`) is checked first and unconditionally — it needs no
  # vocabulary. A qualified `[family:label]` filter whose family *is* in the active vocabulary but
  # whose label can't be resolved (`Mutare.Ignore.validate!/3`) — a *known* family's bad label — is
  # gated on a **qualified** entry actually being present, so the vocabulary (a pure function of
  # the run-constant mutator set) is built lazily only then. An unknown family or a bare `[family]`
  # stays a soft `ineffective` warning. Shared by the render path (`transform_string/2`) and the
  # count path (`count_string/2`), so a bad directive is caught regardless of whether the file is
  # rendered.
  defp validate_ignore_qualifiers!(directives, ctx) do
    Mutare.Ignore.validate_scopes!(directives, ctx.config.file)

    if Mutare.Ignore.any_qualified?(directives) do
      vocabulary = Mutare.Mutators.vocabulary(ctx.config.mutators)
      Mutare.Ignore.validate!(directives, vocabulary, ctx.config.file)
    end
  end

  # The shared analyze → plan → emit pipeline, stopping *before* `Render.to_source/1`.
  # Returns the id-assigned (but unrendered) metamutant tree, the final `ctx` (whose `claim`
  # carries `next_id` and the accumulated, still-reversed sites). `transform_string/2` renders it;
  # `count_string/2` reads only the claim tally. Rendering is the dominant per-file cost (see
  # NOTES "Scan is transform-bound"), so splitting it out is what makes the count phase cheap;
  # the `:count` sink (carried on `ctx.claim`) also skips rendering per-mutant site diffs.
  defp plan_and_emit(source, opts) when is_binary(source),
    do: plan_and_emit(parse!(source), opts)

  defp plan_and_emit(%Parsed{source: source, ast: ast}, opts) do
    inputs = Inputs.new(opts)

    Mutare.Transform.Diagnostics.with_warnings(inputs.config.warnings, fn ->
      do_plan_and_emit(source, ast, inputs)
    end)
  end

  @doc false
  # Parse a source apart from everything done with the tree. This is the only step that can
  # find the source not to be Elixir, so its caller can tell that from a failure of the
  # pipeline: `Mutare.Schema` counts through `count_report/2` on the `Parsed` it gets back,
  # and the `rescue` here encloses the parser alone.
  @spec parse(String.t()) :: {:ok, Parsed.t()} | {:error, Parsed.error()}
  def parse(source) when is_binary(source) do
    {:ok, parse!(source)}
  rescue
    error in [SyntaxError, TokenMissingError, MismatchedDelimiterError, UnicodeConversionError] ->
      {:error, error}
  end

  defp parse!(source), do: %Parsed{source: source, ast: Sourceror.parse_string!(source)}

  defp do_plan_and_emit(source, parsed, %Inputs{} = inputs) do
    # Pin the generated names this source provably never collides with before any
    # lifting assigns them: the private-function prefix, the dispatch variable, the
    # super-forwarding closure variable, and the hoisted pipe-stage closure variable
    # (see `Mutare.Transform.Names`).
    names = Names.generated_names(parsed)
    # Reuse the pristine parse for comment directives — the one directive walk per file: the
    # container also carries the unknown-verb comments and the expression end lines the scan's
    # diagnostics read, so `Mutare.Schema` never re-parses a source for them (they reach it via
    # `count_report/2`). Keep the comment walk off files that never claim the `mutare:`
    # namespace; matching is deferred until each Site has its final attribution and variant
    # labels.
    directives =
      if String.contains?(source, "mutare:"),
        do: Mutare.Ignore.directives_from_ast(parsed),
        else: %Mutare.Ignore.Directives{}

    config = source_config(inputs.config, names, directives)
    ctx = build_ctx(config, inputs)

    # Validate in both sinks, even for zero-site files (which Schema counts but never renders).
    validate_ignore_qualifiers!(directives, ctx)

    # A mutator's located warning (`Diagnostics.warn_at/3`) names this file and yields to its
    # directives.
    {transformed, %Ctx{claim: %ClaimState{pending: []}} = ctx} =
      Mutare.Transform.Diagnostics.in_source(config.file, directives, fn ->
        ConfigMatches.with_islands(ctx.claim.sink, inputs.call_routes, fn record ->
          annotated = annotate_tree(parsed, source, inputs, record)
          ctx = record_count_facts(ctx, annotated, inputs.call_routes)
          transform_node(annotated, ctx)
        end)
      end)

    # Resolution environments are capabilities for analysis, not part of the emitted program.
    # Release their registries and diagnostic sinks before fingerprinting or rendering.
    {Meta.Lifecycle.release_analysis(transformed), ctx}
  end

  # The count pass's side channel, read off the annotated tree it already has: which route keys
  # and mark-declaration keys this source's resolved calls hit (`Mutare.Transform.ConfigMatches`,
  # for the ineffective-configuration diagnostic) and which module-level `use`s the resolve
  # pre-pass could not expand (`Uses.degraded_uses/1`, for `mix mutare --check`). Read back by
  # `count_report/2`. Count-sink only — the render pass re-walks a source the count pass already
  # reported, and each diagnostic needs one full scan, not two.
  defp record_count_facts(%Ctx{claim: %ClaimState{sink: :count}} = ctx, annotated, macros) do
    matches = ConfigMatches.collect(annotated, macros)
    ctx = Ctx.update_matches(ctx, &ConfigMatches.union(&1, matches))
    %{ctx | degraded_uses: Uses.degraded_uses(annotated)}
  end

  defp record_count_facts(ctx, _annotated, _macros), do: ctx

  # Option normalization is complete. Add only the facts obtained from this source:
  # its directives and generated names that provably cannot collide with its identifiers.
  defp source_config(config, names, directives) do
    %{
      config
      | ignore_directives: directives,
        prefix: names.prefix,
        active_var: names.active_var,
        super_var: names.super_var,
        piped_var: names.piped_var,
        cond_var: names.cond_var,
        case_var: names.case_var
    }
  end

  # The per-source transform context: the config, a primed top-level (empty-behaviours) mutator
  # scope (`put_module_behaviours/3` refreshes the cache at each `defmodule` boundary), and the claim
  # accumulator. The `:render` sink (default) builds + retains a `Mutare.Site` per claim; `:count`
  # tallies and collects selection facts without rendering. `next_id` seeds the id span;
  # `group`/`sites`/`count` start at their struct defaults.
  defp build_ctx(config, %Inputs{} = inputs) do
    %Ctx{
      config: config,
      scope: %Scope{analysis_env: analysis_env(config, MapSet.new())},
      claim: %ClaimState{
        sink: inputs.sink,
        selection: inputs.selection,
        fragments: Fragments.new(inputs.progress),
        next_id: config.id_origin
      }
    }
  end

  # Prepare the parsed tree in dependency order: stamp the facts the planner reads off node
  # meta and normalize ordinary pipes to direct calls. The immutable `parsed` value remains
  # available for the comment-based ignore scan.
  #
  # First surface directives hidden behind `use` (`Mutare.Transform.Uses`): a module-level
  # `use MyAppWeb, :controller` / `use Ecto.Schema` is expanded in-process and the `import`/`alias`
  # it injects is stamped onto the `use` node, so `Resolve` resolves the calls (and DSL macros)
  # that depend on it; degrades to a no-op when a `use` can't be expanded. Then gather each
  # module's `@behaviour` set (direct + `use`-injected) onto the `defmodule` nodes
  # (`Mutare.Transform.Behaviours`) — after `Uses` (to see the injected behaviours), before
  # `Resolve` (which preserves the stamp), so a behaviour-aware mutator can gate on it. Finally
  # `Resolve` resolves `alias`es/`import`s in one lexical source-order pass (an `alias` can rebind
  # a later `import`'s module — the single fold gets it right), stamping each call with the module
  # it refers to (an aliased `S.upcase` seen as `String.upcase`, a bare imported `reject(xs, f)` as
  # `Enum.reject`) and each routed call with its argument routing, normalizing ordinary pipes
  # before interpreting their arguments. Next, `UnitReturns`
  # classifies each module's functions by return shape and stamps a unit-returning function's leaf
  # tails, so the analyzer treats them as non-positions (after `Resolve`, so the stamp survives).
  # Last, `Bindings` stamps the scope facts the selector export and delivery gate read.
  defp annotate_tree(parsed, source, %Inputs{config: config} = inputs, on_resolve) do
    expanded =
      if inputs.expand_uses,
        do: Uses.annotate(parsed, inputs.extensions),
        else: parsed

    with_behaviours = Behaviours.annotate(expanded)

    with_behaviours
    |> Resolve.annotate(inputs.call_routes,
      source: source,
      warnings: config.warnings,
      file: config.file,
      marks: inputs.marks,
      on_resolve: on_resolve
    )
    |> UnitReturns.annotate()
    |> Bindings.annotate()
  end

  # Prepend a `@compile {:no_warn_undefined, {helper, :hit, arity}}` attribute to every module
  # body, so the coverage call in each selector catch-all draws no xref
  # warning when the umbrella compiles a mutated app before the generated helper
  # app (`hit/2` for a namespaced file, `hit/1` otherwise;
  # see `Mutare.Coverage.Recorder.no_warn_attr_ast/1`). Both `defmodule` and
  # `defimpl` define modules with mutatable bodies; `defprotocol` has no bodies (so
  # no coverage call) and is left alone. A prewalk reaches nested modules too — an
  # ancestor without its own call gets a harmless no-op attribute.
  defp silence_helper_xref(ast, namespace) do
    attr = Recorder.no_warn_attr_ast(namespace)

    Macro.prewalk(ast, fn
      {form, meta, args} = node
      when form in [:defmodule, :defimpl] and is_list(args) and args != [] ->
        if Calls.kernel_module?(node) do
          {init, [do_keyword]} = Enum.split(args, -1)
          do_keyword = AST.update_do_block(do_keyword, &prepend_statement(&1, attr))
          {form, meta, init ++ [do_keyword]}
        else
          node
        end

      other ->
        other
    end)
  end

  defp prepend_statement({:__block__, meta, stmts}, attr), do: {:__block__, meta, [attr | stmts]}
  defp prepend_statement(single, attr), do: {:__block__, [], [attr, single]}

  # === module / statement structure =========================================

  # A module: transform the body of its do-block(s) under its own scope (`transform_module_body/4`).
  # The module's `@behaviour` set (stamped by `Mutare.Transform.Behaviours`) is bound on `ctx` for
  # the body and restored on the way out, so it folds onto the specs handed to analyze/plan
  # (`put_module_behaviours/3` refreshes the cached enriched list) while the body is walked.
  # Behaviours don't inherit, so a nested module that re-enters here overwrites and then restores
  # the outer set.
  defp transform_node({:defmodule, meta, [alias_node, do_keyword]} = node, ctx)
       when is_list(do_keyword) do
    if Calls.kernel_module?(node) do
      outer_module = ctx.scope.module

      # An unresolvable (dynamic) head threads the explicit sentinel, never `nil`: `nil`
      # means "file top level" downstream, and a literal module nested under a dynamic
      # parent resolved with the top-level rules would match an unrelated module's
      # `:skip_lifting` entry (see `Mutare.Transform.Aliases.unresolved_module/0`).
      module =
        Lifting.module_from_alias(alias_node, outer_module) || Aliases.unresolved_module()

      {do_keyword, ctx} = transform_module_body(do_keyword, module, meta, ctx)
      {{:defmodule, meta, [alias_node, do_keyword]}, ctx}
    else
      in_place(node, ctx)
    end
  end

  # A genuine `Kernel.defimpl` (stamped by `Resolve` with the impl module it opens — `P.T`, or the
  # unresolved sentinel for a list or dynamic `for:`, or one inferred with no static module around
  # it): the same module body as a `defmodule`, so its statements are planned + emitted the same
  # way — guards, head literals and clause
  # structure lift, and the dispatcher lands inside the impl module. Only the **last** argument
  # holds the `do` block, whatever the surface form (`defimpl P, for: T do … end` →
  # `[proto, opts, do-block]`; the inline `defimpl P, for: T, do: …` → `[proto, [for: …, do: …]]`;
  # `defimpl P do … end` → `[proto, do-block]`); the protocol alias and the `for:` type are
  # compile-time module references and pass through untouched (a selector there won't compile).
  # The behaviour set is what `Behaviours` stamped — the empty set, by its own decision not to
  # stamp a `defimpl` — so an impl's `:ok` tails are unit-returning like any non-callback's.
  #
  # A **displaced** `defimpl` (a DSL macro over Kernel's) carries no stamp and falls through to
  # the expression path (`Analyze`'s `defimpl` clause, in place) — its `do` block is DSL data, not
  # a module body. So does a `defimpl` nested inside a scaffold (`for type <- … do defimpl … end`),
  # which never reaches here: the scaffold statement is analyzed whole.
  defp transform_node({:defimpl, meta, args}, ctx) when is_list(args) and args != [] do
    case Keyword.fetch(meta, MetaKeys.impl_module_key()) do
      {:ok, module} ->
        {lead, [do_keyword]} = Enum.split(args, -1)
        {do_keyword, ctx} = transform_module_body(do_keyword, module, meta, ctx)
        {{:defimpl, meta, lead ++ [do_keyword]}, ctx}

      :error ->
        in_place({:defimpl, meta, args}, ctx)
    end
  end

  # A block: either a module body (contains clauses → plan + emit) or an
  # ordinary sequence (recurse so nested modules are still reached).
  defp transform_node({:__block__, meta, statements}, ctx) do
    if Enum.any?(statements, &ModulePlan.clause_signature/1) do
      {statements, ctx} = transform_statements(statements, ctx)
      {{:__block__, meta, statements}, ctx}
    else
      {statements, ctx} = Enum.map_reduce(statements, ctx, &transform_node/2)
      {{:__block__, meta, statements}, ctx}
    end
  end

  # Anything else is an expression: mutate operators in place.
  defp transform_node(node, ctx), do: in_place(node, ctx)

  defp transform_do_keyword(keyword, ctx),
    do: AST.update_do_block_reduce(keyword, ctx, &transform_body/2)

  # Transform a module's `do` block under its own scope: bind `module` (the `:skip_lifting` name)
  # and the `@behaviour` set `Behaviours` stamped on `meta`, transform the body, then restore only
  # the module-derived scope (behaviours don't inherit); the body's id/site claims and any
  # depth/binding changes stay as the body left them.
  defp transform_module_body(do_keyword, module, meta, ctx) do
    outer = ctx.scope.behaviours
    outer_env = ctx.scope.analysis_env
    outer_module = ctx.scope.module

    {do_keyword, ctx} =
      transform_do_keyword(
        do_keyword,
        put_module_behaviours(ctx, module, Behaviours.behaviours(meta))
      )

    restored =
      Ctx.update_scope(
        ctx,
        &%{&1 | behaviours: outer, analysis_env: outer_env, module: outer_module}
      )

    {do_keyword, restored}
  end

  defp transform_body({:__block__, meta, statements}, ctx) do
    {statements, ctx} = transform_statements(statements, ctx)
    {{:__block__, meta, statements}, ctx}
  end

  defp transform_body(single, ctx) do
    case transform_statements([single], ctx) do
      {[one], ctx} -> {one, ctx}
      {many, ctx} -> {{:__block__, [], many}, ctx}
    end
  end

  # Plan the statement sequence, then emit it (assigning ids). The split is the
  # whole point: `ModulePlan.build/4` decides *what* each statement is (a lifted
  # group, an in-place group, or another statement), id-free; emission does the
  # id-threading.
  defp transform_statements(statements, ctx) do
    plan =
      ModulePlan.build(statements, ctx.scope.analysis_env.mutators, ctx.config, ctx.scope.module)

    emit_module_plan(plan, record_skip_matches(ctx, plan.skip_lifting_matches))
  end

  # Accumulate the `:skip_lifting` entries this statement sequence matched onto the context's
  # `matches`, so `count_report/2` can hand them to `Mutare.Schema` — which unions them across
  # the count pass and surfaces the configured entries that matched *nothing* (the
  # ineffective-entry diagnostic, mirroring ineffective `# mutare:ignore` directives).
  defp record_skip_matches(ctx, matches) do
    if MapSet.size(matches) == 0 do
      ctx
    else
      Ctx.update_matches(ctx, &ConfigMatches.add_skip_lifting(&1, matches))
    end
  end

  # Enter a module scope: bind its module/name + `@behaviour` set and refresh the cached
  # analyze env (`ctx.scope.analysis_env`) the analyze/plan call sites read. `behaviours`
  # changes only here (and is restored on the way out), so the enrichment — one fold over
  # ~all mutators — happens once per module scope rather than once per clause/statement.
  defp put_module_behaviours(ctx, module, behaviours) do
    env = analysis_env(ctx.config, behaviours)

    Ctx.update_scope(
      ctx,
      &%{&1 | module: module, behaviours: behaviours, analysis_env: env}
    )
  end

  # The analyze pass's environment for one module scope (`Mutare.Transform.Analyze.Env`): the
  # specs with the `@behaviour` set folded onto each — so it carries the behaviours to every
  # leaf where a mutator runs (`Mutator.Dispatch.mutations/3`, the structural callbacks) and a
  # behaviour-aware mutator sees `context.behaviours` — plus the file's condition-hoist temp.
  # The base `config.mutators` stays untouched (the empty-behaviours config); this is the one
  # place per-module context meets the spec list. Outside any module `behaviours` is empty, so
  # the specs pass through carrying the empty set.
  defp analysis_env(%Config{} = config, behaviours) do
    %Analyze.Env{
      mutators: Enum.map(config.mutators, &%{&1 | behaviours: behaviours}),
      cond_var: config.cond_var
    }
  end

  # === emission: walk the plan, thread ids, render ===========================

  defp emit_module_plan(%ModulePlan{items: items}, ctx) do
    Enum.flat_map_reduce(items, ctx, fn
      {:lift, plan}, ctx ->
        emit_function_plan(plan, fragment(ctx, plan.clauses))

      {:in_place, clauses}, ctx ->
        emit_clauses(clauses, fragment(ctx, clauses), :in_place)

      {:statement, statement}, ctx ->
        {node, ctx} = transform_statement(statement, ctx)
        {[node], ctx}
    end)
  end

  # The two ways a def/defp clause's body gets its active-id read, named by the clause's
  # delivery (`emit_clauses/3` and down):
  #
  #   * `:in_place` — a non-lifted clause, transformed in place (body selectors only) and kept
  #     in position. The `:do` block's read is hoisted to a once-per-call prologue; the head's
  #     default values and the other body blocks keep the self-contained `:persistent_term`
  #     read (out of the prologue's scope).
  #   * `:lifted` — a source clause of a lifted group (an original the dispatcher forwards to).
  #     The dispatcher threads the active id as the base clause's first parameter, so the whole
  #     body reads it directly (no prologue, every body block covered); only the head's default
  #     values — extracted onto the dispatcher head, out of any binding's scope — keep the
  #     self-contained read.
  @typep delivery :: :in_place | :lifted

  # Emit each clause in turn, threading `ctx`.
  @spec emit_clauses([Macro.t()], Ctx.t(), delivery()) :: {[Macro.t()], Ctx.t()}
  defp emit_clauses(clauses, ctx, delivery) do
    Enum.flat_map_reduce(clauses, ctx, fn clause, ctx ->
      {clause, ctx} = emit_clause(clause, ctx, delivery)
      {[clause], ctx}
    end)
  end

  # Emit one def/defp clause with the active-id read hoisted out of its per-site selectors. The
  # head (default values) is emitted with the read *unbound* either way (those expressions run
  # in a generated head clause where no binding is in scope), the body with it bound where the
  # binding reaches (`emit_clause_body/4`). The one-shot `active_bound` toggles are scoped to
  # this clause and restored on the way out, so they never leak into the next module item.
  defp emit_clause(clause, ctx, delivery) do
    bound0 = ctx.scope.active_bound

    {emitted, ctx} =
      emit_annotated_clause(
        Analyze.annotate(clause, ctx.scope.analysis_env),
        clause,
        ctx,
        delivery
      )

    {emitted, Ctx.update_scope(ctx, &%{&1 | active_bound: bound0})}
  end

  # A normal body-bearing def/defp clause: emit the head with the read unbound, then the
  # body blocks (`emit_clause_body/4`). `source` is the same clause before analysis — the
  # uninstrumented code an in-place clean body is copied from.
  defp emit_annotated_clause({vis, meta, [head, body_kw]}, source, ctx, delivery)
       when vis in [:def, :defp] and is_list(body_kw) do
    {head, ctx} = emit(head, unbind_active(ctx))
    {body_kw, ctx} = emit_clause_body(body_kw, source, ctx, delivery)
    {{vis, meta, [head, body_kw]}, ctx}
  end

  # A bodiless header (`def f(a, b \\ 1)` with no `do`) or any unexpected shape: no body
  # to hoist into, so emit the whole node with the read unbound — identical to the
  # pre-hoist behaviour. (A header's only runtime sub-positions are its default values,
  # which keep the self-contained read regardless.)
  defp emit_annotated_clause(node, _source, ctx, _delivery), do: emit(node, unbind_active(ctx))

  # Mark the active-id read as unbound for the enclosed emit (a head's default values run in
  # a generated head clause where no binding is in scope, so they keep the self-contained read).
  defp unbind_active(ctx), do: Ctx.update_scope(ctx, &%{&1 | active_bound: false})

  # Mark it bound for the enclosed emit: a prologue binds it ahead of the `:do` block.
  defp bind_active(ctx), do: Ctx.update_scope(ctx, &%{&1 | active_bound: true})

  # Emit each body block's value with the active-id read bound where the binding reaches. Block
  # order (`:do` first) is preserved, so ids land exactly as a single whole-clause emit would
  # assign them. The `is_list` guard asserts the caller's contract (`emit_annotated_clause/4`
  # only reaches here for a list body_kw); there is no fallback because a body-bearing def/defp
  # clause always has a keyword body.
  #
  # A lifted clause's threaded parameter is in scope in every block, so every block reads the
  # bound var and no prologue is added.
  defp emit_clause_body(body_kw, _source, ctx, :lifted) when is_list(body_kw) do
    Enum.map_reduce(body_kw, ctx, fn {key, value}, ctx -> emit_block(key, value, ctx, true) end)
  end

  # An in-place clause's prologue binds the id in `:do` only, so its sibling blocks
  # (`rescue`/`catch`/`else`/`after`) keep the inline read and `:do` alone gets the prepended
  # prologue.
  defp emit_clause_body(body_kw, source, ctx, :in_place) when is_list(body_kw) do
    Enum.map_reduce(body_kw, ctx, fn {key, value}, ctx ->
      if AST.key_atom(key) == :do,
        do: emit_prologue_block(key, value, source, ctx),
        else: emit_block(key, value, ctx, false)
    end)
  end

  # A non-lifted clause's `:do` block: emit it beneath the prologue's binding, then prepend the
  # prologue `<var> = :persistent_term.get(...)` — but only if the emitted block reads the
  # binding (`BindingScope.referenced?/1`). Unread, the binding would draw an "unused variable"
  # warning, so an unmutated `:do` block is left untouched.
  #
  # The prologue's binding is also where a **clean body** can be chosen: a block is
  # emitted twice under one `Mutare.Transform.CleanRegion` decision, so a mutant elsewhere
  # runs the source's own body instead of answering every selector in this one. Only the
  # `:do` block is a region — its sibling blocks keep their self-contained selectors, which
  # stay reachable whichever body ran.
  defp emit_prologue_block(key, value, source, ctx) do
    {scoped, ctx} = BindingScope.emit(ctx, &emit(value, bind_active(&1)))

    if BindingScope.referenced?(scoped) do
      %Config{active_var: var, runtime_namespace: namespace} = ctx.config
      {range, ctx} = clean_region(ctx, :in_place, source, scoped)

      body =
        if range,
          do: CleanRegion.select(var, range, scoped.emitted, source_do_block(source)),
          else: scoped.emitted

      {{key, prepend_statement(body, LiftedEmit.active_read(var, namespace))}, ctx}
    else
      {{key, scoped.emitted}, ctx}
    end
  end

  defp source_do_block({_vis, _meta, [_head, body_kw]}) do
    {_key, body} = Enum.find(body_kw, fn {key, _body} -> AST.key_atom(key) == :do end)
    body
  end

  # The clean region a binding scope gets, as the runtime id interval its guard selects on, or
  # `nil` for none. It must repay its code, and poison recovery must not have dropped it
  # (`Config.skip_regions`, keyed by the region's interval). Nothing is asked of the source
  # itself — see `Mutare.Transform.CleanRegion`. Every outcome is recorded as a
  # `CleanRegion.Decision`; the count sink emits no clean code (it renders nothing) and
  # records nothing.
  @spec clean_region(Ctx.t(), :lifted | :in_place, Macro.t(), BindingScope.t()) ::
          {CleanRegion.range() | nil, Ctx.t()}
  defp clean_region(%Ctx{claim: %ClaimState{sink: :count}} = ctx, _delivery, _clause, _scoped),
    do: {nil, ctx}

  defp clean_region(%Ctx{config: %Config{clean_functions: false}} = ctx, _, _clause, _scoped),
    do: {nil, ctx}

  defp clean_region(ctx, delivery, clause, %BindingScope{references: sites} = scoped) do
    range = runtime_range(ctx.config, scoped.ids)

    verdict =
      cond do
        not CleanRegion.worthwhile?(sites, ctx.config.clean_threshold) -> :below_threshold
        MapSet.member?(ctx.config.skip_regions, range) -> :dropped
        true -> :clean
      end

    {name, call_meta, args} = ClauseAST.clause_head_call(clause)

    decision = %CleanRegion.Decision{
      function: {name, if(is_list(args), do: length(args), else: 0)},
      delivery: delivery,
      line: Keyword.get(call_meta, :line),
      variants: scoped.variants,
      sites: sites,
      range: range,
      verdict: verdict
    }

    ctx = %{ctx | clean_decisions: [decision | ctx.clean_decisions]}
    {if(verdict == :clean, do: range), ctx}
  end

  # A region's ids in runtime space: a namespaced build selects by file-local id.
  defp runtime_range(%Config{} = config, first..last//1) do
    offset = if config.runtime_namespace, do: config.id_origin - 1, else: 0
    {first - offset, last - offset}
  end

  # Any other block: bound iff the clause is lifted (its dispatcher parameter is in scope in
  # every block); a non-lifted clause's sibling blocks keep the inline read.
  defp emit_block(key, value, ctx, bound) do
    {value, ctx} = emit(value, Ctx.update_scope(ctx, &%{&1 | active_bound: bound}))
    {{key, value}, ctx}
  end

  # A non-clause-group module statement (an `{:other}` in the plan). Four routes:
  #
  #   * a nested `defmodule` recurses through the full planner
  #     (`transform_node`), so an inner module is lifted/mutated like a top-level one;
  #   * a parenthesized/semicolon `__block__` keeps its block shape and sends its
  #     children back through this module-statement pipeline, planned in place
  #     (`ModulePlan.parenthesized/2`): the clauses mutate their bodies where they
  #     stand, nested scopes still recurse, and compile-time-only children stay
  #     scaffolded instead of falling into the runtime expression walk;
  #   * an unknown module-level macro call with a block keeps the macro shell and
  #     non-block args compile-time, but analyzes block bodies as runtime because
  #     a DSL macro may unquote them into generated functions;
  #   * known compile-time module statements are **`:scaffold`**. A module body
  #     runs **once, at compile time, with mutant 0 active**, so a selector spliced
  #     into the statement's own expressions (an `if` condition, a `for` generator,
  #     a bare module-body calculation, an unquoted generated head pattern) could
  #     never activate at runtime — it would only add inert no-coverage mutants and
  #     waste poison-recovery rounds. The `:scaffold` descent does **not** mutate
  #     those, but still reaches any explicit `def`/`defp` and mutates its *body*
  #     (`:runtime`, via the def clause), while its head stays `:pattern`
  #     (unmutated; these functions are not lifted). Nesting (`for` in `if` in …)
  #     is handled for free — `:scaffold` propagates through the generic descent.
  defp transform_statement({form, _meta, _args} = node, ctx)
       when form in [:defmodule, :defimpl] do
    if Calls.kernel_module?(node),
      do: transform_node(node, ctx),
      else: transform_other_statement(node, fragment(ctx, node))
  end

  defp transform_statement({:__block__, meta, statements}, ctx) do
    {statements, ctx} =
      statements |> ModulePlan.parenthesized(ctx.config) |> emit_module_plan(ctx)

    {{:__block__, meta, statements}, ctx}
  end

  defp transform_statement(node, ctx), do: transform_other_statement(node, fragment(ctx, node))

  defp fragment(%{claim: %{fragments: nil}} = ctx, _source), do: ctx

  defp fragment(ctx, source) do
    Ctx.update_claim(ctx, fn claim ->
      %{claim | fragments: Fragments.start(claim.fragments, ctx.scope.module, source)}
    end)
  end

  defp transform_other_statement(node, ctx) do
    # Scaffold is the default. Only an *unknown* macro call carrying a `do` block
    # takes the DSL route — and a known scaffold form (`if`/`for`/`case`/… with a
    # `do … end`) *also* looks like a macro-with-block, so it must be excluded here
    # or it would wrongly route to `analyze_module_macro_block` instead of scaffolding.
    if Analyze.module_macro_block_statement?(node) and
         not Analyze.module_scaffold_statement?(node) do
      emit_block_macro(node, ctx)
    else
      node |> Analyze.scaffold(ctx.scope.analysis_env) |> emit(ctx)
    end
  end

  # An unknown module-level block macro (`custom_dsl do … end`): its `do` body is
  # analyzed as runtime on the guess a DSL unquotes it into a function, but the
  # injected selector `case` may be illegal in the DSL and poison the single build.
  # Tag every site the body produces with this invocation's identity so poison
  # recovery can skip the *whole* block at once (`Mutare.Runner.Compile.Recovery`'s escalation,
  # on the block's second strike) — the runtime-stable equivalent of a `:raw` route — rather than
  # dropping one mutant at a time and re-hitting the next selector. A *registered* macro is left
  # untagged (`tag` is `nil`), so the user's `:call_routes` choice is honoured and never auto-skipped.
  #
  # The tag is bound on the scope for the body's emit (`Scope.block_macro`) and stamped onto each
  # `Mutare.Site` as it is claimed (`ClaimState.claim/6`), then restored — so a site carries the
  # tag because it was *claimed inside* the block, not because of where it landed in the
  # accumulator.
  defp emit_block_macro(node, ctx) do
    outer = ctx.scope.block_macro
    tag = block_macro_tag(node)

    {emitted, ctx} =
      node
      |> Analyze.analyze_module_macro_block(ctx.scope.analysis_env)
      |> emit(Ctx.update_scope(ctx, &%{&1 | block_macro: tag}))

    {emitted, Ctx.update_scope(ctx, &%{&1 | block_macro: outer})}
  end

  # The per-invocation tag for an unknown block macro: `{name, nid}`, or `nil` for a
  # registered one. The bare name alone would group *every* `custom_dsl do … end` in the
  # file together, so a poison in one block would wrongly suppress a sibling block of the
  # *same* macro that expands differently (`guarded :guard do …` splices into a guard,
  # `guarded :body do …` into a body). The statement node's stable `nid` (the same
  # DFS-counter identity `Overlap` uses — injective, unlike a Sourceror range, and stable
  # across rebuilds) makes the tag per-invocation; the name rides along for readability.
  defp block_macro_tag(node) do
    case Analyze.unknown_block_macro_name(node) do
      nil -> nil
      name -> {name, Resolve.nid(node)}
    end
  end

  # A lifted clause group becomes ONE private function `<base>` plus a public
  # dispatcher. Each *source* clause is emitted once as a `<base>` clause that
  # takes the active mutant id as an extra first argument (`mutare_active`); each
  # lifted mutant adds a single extra `<base>` clause, gated `when mutare_active
  # === <id>`, placed *before* the source clause it overrides — so a mutant
  # touching one clause no longer duplicates the other N-1 (the C×M → C+M win; see
  # NOTES "lifting blowup"). One source clause's guard-only mutants go further and
  # share a single extra clause, one `when` alternative each, so its raw body is
  # emitted once rather than per mutant (`LiftedEmit`; `own_clause_unless_built_in/3`, below,
  # keeps a custom mutator's guard out of that). The original clauses are gated `when mutare_active !==
  # <id>` for every mutant that overrides or drops them, so exactly one wins for
  # any (id, args): the mutant when its id is active and its head/guard match, else
  # the original. Ids are assigned exactly as before — in-place **body** ids first
  # (`emit_clauses/3` over the source clauses), then the lifted candidates in
  # `candidates/1` order — so the scheme is invisible to ids, Sites, and coverage.
  defp emit_function_plan(%FunctionPlan{} = plan, ctx) do
    group = ctx.claim.group + 1
    ctx = Ctx.update_claim(ctx, &%{&1 | group: group})

    # Everything the group emits lies beneath the dispatcher's binding, so one binding scope
    # covers it: the body ids and the lifted ids are the clean region's interval, and the
    # body's reads plus the dispatch's gates are its sites.
    {scoped, ctx} = BindingScope.emit(ctx, &emit_function_group(plan, &1))
    {orig_clauses, claimed} = scoped.emitted

    if BindingScope.referenced?(scoped) do
      {records, ctx} =
        case claimed do
          [] ->
            {[], ctx}

          _ ->
            {record, ctx} = CoverageEmit.record(Enum.map(claimed, &elem(&1, 0)), ctx, :local)
            {[record], ctx}
        end

      # Include body/default ids as well as lifted ids. Holes from static selection or
      # poison may take the slower path, but must never hide an executable mutation.
      {active_range, ctx} = clean_region(ctx, :lifted, hd(plan.clauses), scoped)

      {LiftedEmit.assemble(plan, orig_clauses, claimed, group, ctx.config, records, active_range),
       ctx}
    else
      # All lifted variants were withheld, and no body reads the dispatcher's active-id
      # parameter. Keep the original function, including super/defaults.
      {orig_clauses, ctx}
    end
  end

  # The group's ids, claimed beneath its dispatcher: the source clauses with in-place body
  # selectors first, then the lifted candidates. The body reads the threaded `mutare_active`
  # parameter directly (the dispatcher binds it); head default values keep the self-contained
  # read (they ride onto the dispatcher).
  #
  # The lifted candidates follow in order, each claiming its id. Non-skipped ones yield
  # `{id, variant, witness}` (`t:FunctionPlan.variant/0`); a skipped (poisoned) id yields
  # nothing here (its site is still recorded), so it is neither emitted as a mutant clause nor
  # excluded from its original — i.e. it behaves as baseline. Each claimed one costs the
  # dispatch a gate or an exclusion that reads the parameter, recorded here so the scope's
  # count is what a clean region saves.
  defp emit_function_group(%FunctionPlan{} = plan, ctx) do
    {orig_clauses, ctx} = emit_clauses(plan.clauses, ctx, :lifted)

    {claimed, ctx} =
      SelectorEmit.claim_items(FunctionPlan.candidates(plan), ctx, Delivery.site_fns())

    claimed =
      Enum.map(claimed, fn %Claimed{id: id, candidate: candidate, witness: witness} ->
        variant =
          plan |> FunctionPlan.variant(candidate) |> own_clause_unless_built_in(plan, candidate)

        {id, variant, witness}
      end)

    {{orig_clauses, claimed}, SelectorEmit.reference_active(ctx, length(claimed))}
  end

  # `LiftedEmit` delivers the `:guard` variants of one source clause as `when` alternatives of
  # a single clause holding one copy of the raw body. A custom mutator's guard is kept out of
  # that by restating it as the whole `:clause` it stands for, which `LiftedEmit` gives a
  # clause of its own. (`LiftedEmit` itself separates members with unequal import witnesses.)
  #
  # Poison recovery attributes a compile error by line. Built-in
  # swaps reuse the source's operands and compile by construction; a custom replacement need
  # not, and a guard error can land on the clause head or carry no line at all. In a clause
  # of its own that still blames one mutant. In a shared clause it would fall to the
  # whole-clause region and drop every healthy sibling with it.
  defp own_clause_unless_built_in({:guard, index, guards} = variant, plan, candidate) do
    if Mutare.Mutators.built_in?(candidate.mutator.module),
      do: variant,
      else: {:clause, index, FunctionPlan.guard_clause(plan, index, guards)}
  end

  defp own_clause_unless_built_in(variant, _plan, _candidate), do: variant

  # === in-place transform: analyze (annotate) then assign/emit ===============

  # Apply the in-place selector transform to one subtree: annotate mutating body
  # nodes with their candidates, then emit selectors as ids are assigned.
  defp in_place(node, ctx) do
    ctx = fragment(ctx, node)

    node
    |> Analyze.annotate(ctx.scope.analysis_env)
    |> emit(ctx)
  end

  defp candidates_of(node), do: Meta.candidates(node, :in_place)

  # The per-clause `Candidate.CaseClause`s a `case` node carries (the tuple-the-scrutinee
  # path), kept under a dedicated meta key separate from the `:in_place` candidates because they
  # drive a different emit (rewriting the `case`, not wrapping the node in a selector).
  defp case_candidates_of(node), do: Meta.candidates(node, :case)

  # The `Candidate.Hosted`s a known-macro node carries (the selector-host path), under a
  # dedicated meta key — like the `:case` candidates, a different emit (weaving a host-supplied
  # selector into the node) than the node-wrapping `:in_place` selectors.
  defp hosted_candidates_of(node), do: Meta.candidates(node, :hosted)

  # --- assign + emit: ids in post-order, selectors built from candidates ------

  # Bottom-up walk: a node's children are wrapped before it is, so ids are
  # assigned in post-order DFS (children before parents) — and the catch-all of
  # an outer selector holds the already-wrapped children, keeping nested sites
  # reachable when the outer mutant is inactive.
  defp emit(node, ctx) do
    # Drop redundant leaf candidates a call-rewriting mutator already covers (ModeSwap's
    # mode atom / `shift` key vs AtomLiteral), *before* id assignment — so they leave no id
    # or site and ids stay contiguous (like `gate_candidates/2`). A no-op when nothing is
    # covering. Cross-node, so it can't ride the per-node postwalk below: the postwalk is
    # post-order (the leaf is visited before its enclosing call), too late to suppress it.
    node = Overlap.resolve(node)

    # A `Macro.traverse`, not a `postwalk`, so a nested **module** scope can be tracked on
    # the way *down* (`emit_descend/2`): a runtime `defmodule`/`defimpl`/`defprotocol` in a
    # function body hides the outer function's hoisted `active_var` binding from its inner
    # `def` bodies, so selectors emitted there must use the self-contained read. The post
    # step (`emit_node/2`) is the id-assigning walk — identical to the old postwalk callback.
    Macro.traverse(node, ctx, &emit_descend/2, &emit_node/2)
  end

  # The pre step, on the node as the source has it — its children not yet emitted. Two jobs:
  #
  #   * gate the node's candidates (`gate_candidates/2`), here rather than in the post step
  #     because the gate reads what the node binds and matches, and after the children are
  #     emitted those facts are a generated selector's (its export tuple binds a result
  #     temporary no source replacement keeps). Which candidates exist must follow from the
  #     source alone, so the ids they claim are the same whichever other mutants are
  #     ignored, poison-skipped or left out by `emit_ids`, and the count pass agrees with
  #     the render pass;
  #   * entering a nested module scope increments `module_depth` (so `SelectorEmit.subject/1`
  #     falls back to the inline read inside it); leaving is handled in the post step.
  defp emit_descend(node, ctx) do
    node =
      case candidates_of(node) do
        [] -> node
        candidates -> Meta.put_candidates(node, :in_place, gate_candidates(candidates, node))
      end

    if module_scope?(node),
      do: {node, Ctx.update_scope(ctx, &%{&1 | module_depth: &1.module_depth + 1})},
      else: {node, ctx}
  end

  # The post step: a module-scope node only restores the depth (it carries no candidates);
  # every other node runs the id-assigning emit.
  defp emit_node({:&, _, [body]} = capture, ctx) when not is_integer(body) do
    emit_one(capture, Ctx.update_claim(ctx, &ClaimState.finish_capture(&1, capture)))
  end

  defp emit_node(current, ctx) when ctx.scope.module_depth > 0 do
    if module_scope?(current),
      do: {current, Ctx.update_scope(ctx, &%{&1 | module_depth: &1.module_depth - 1})},
      else: emit_one(current, ctx)
  end

  defp emit_node(current, ctx), do: emit_one(current, ctx)

  # A node that begins a fresh **module** scope, where outer function locals (the hoisted
  # `active_var` binding) are not visible.
  defp module_scope?(node), do: Calls.kernel_module?(node)

  defp emit_one(current, ctx) do
    current = capture_expression(current)

    # A known-macro node carrying `Candidate.Hosted`s weaves a host-supplied selector into the
    # DSL fragment(s) (`HostedEmit.emit/5`), so it is checked first: it is the only path that
    # delivers a `:hosted` argument's mutations, and it also picks up any whole-node `:mutare`
    # mutations the same node carries.
    case hosted_candidates_of(current) do
      [] ->
        emit_one_unhosted(current, ctx)

      hosted ->
        HostedEmit.emit(current, hosted, candidates_of(current), ctx, &emit_hosted_inplace/3)
    end
  end

  # A capture whose argument a delivery left as a statement sequence. Four deliveries put a
  # construct's coverage record in a block ahead of it (`ClauseGuardEmit`, `FnClauseEmit`,
  # `ReceiveClauseEmit`, `RescueEmit`), and a capture's direct argument is the one expression
  # position that takes no block: `&with({:ok, v} when v > &2 <- &1, do: v)` would come out as
  # `&(<record>; with …)`, which does not compile. No delivery knows its parent, and the walk
  # reaches the capture after its argument, so the sequence is re-delivered here as one
  # expression, whichever delivery wrote it. (The `if` condition hoist's block is analysis's,
  # and is folded before emission: `Analyze.Conditions.fold_hoist_into_condition/1`.)
  defp capture_expression({:&, meta, [body]}), do: {:&, meta, [sequence_expression(body)]}
  defp capture_expression(node), do: node

  # `(a; b; c)` as `case a do _ -> case b do _ -> c end end`: each statement runs once, in
  # order, a later one sees what an earlier one bound, and the value is the last one's — in a
  # special form, which no import displaces. `Mutare.Manifest` reads a coverage record in a
  # `case` subject as it reads one anywhere. A single-statement wrapper
  # (`Render.block_wrap/1`) around a sequence is looked through; anything that is no sequence
  # is returned as it is.
  defp sequence_expression({:__block__, _meta, [{:__block__, _, [_, _ | _]} = sequence]}),
    do: sequence_expression(sequence)

  defp sequence_expression({:__block__, _meta, [_, _ | _] = statements}),
    do: nest_statements(statements)

  defp sequence_expression(other), do: other

  defp nest_statements([last]), do: last

  defp nest_statements([statement | rest]),
    do: {:case, [], [statement, [do: [{:->, [], [[{:_, [], nil}], nest_statements(rest)]}]]]}

  # Dispatch a node's metadata-attached candidates to the node-local path classified by
  # `Candidate.Delivery`. Lifted candidates come from `FunctionPlan`, and hosted candidates
  # are handled above from their separate metadata key; neither enters this dispatcher.
  defp emit_one_unhosted(current, ctx) do
    case node_delivery_route(current) do
      # A `case` carrying per-clause `CaseClause`s is rewritten by the tuple-the-scrutinee path
      # (its clauses can't each host a selector, and a `case` isn't a liftable function group).
      {:case_clause, candidates} ->
        CaseClauseEmit.emit(current, candidates, ctx)

      {:fn_clause, candidates} ->
        FnClauseEmit.emit(current, candidates, ctx)

      {:receive_clause, candidates} ->
        ReceiveClauseEmit.emit(current, candidates, ctx)

      # A `with`/`for`/`try` carrying guard-only `ClauseGuard`s for clauses that can host no
      # extra clause → each such guard becomes a gated guard sequence in place.
      {:clause_guard, candidates} ->
        ClauseGuardEmit.emit(current, candidates, ctx)

      # A `=`-match in statement position → a tuple-export selector (its bindings must escape,
      # so it can't be wrapped like an ordinary node).
      {:match_pattern, candidates} ->
        BindingEscapeEmit.match_site(current, candidates, ctx)

      # A binding-escaping known macro (`destructure([x, y], v)`) in a value-discarded position
      # → the same tuple-export selector, but each branch runs the *macro* (with the
      # original/mutated pattern) instead of a `case` match.
      {:macro_pattern, candidates} ->
        BindingEscapeEmit.macro_pattern_site(current, candidates, ctx)

      # Every other in-place kind shares the ordinary wrap-in-a-selector path.
      {:in_place, candidates} ->
        emit_site(current, candidates, ctx)

      # No deliverable candidates. Consume annotations left by candidates the gate dropped
      # (a no-op when there were none), so the node renders clean.
      :none ->
        {Meta.Lifecycle.consume_delivery(current), ctx}
    end
  end

  # A `case`'s per-clause candidates dominate and are never gated; otherwise the ordinary
  # candidates — already gated on the way down (`emit_descend/2`) — are classified. A
  # fn/receive keeps its clause and whole-node candidates together so later return/condition
  # appends retain their original id order.
  defp node_delivery_route(node) do
    case case_candidates_of(node) do
      [] -> node |> candidates_of() |> Delivery.classify_node_candidates()
      clause_candidates -> Delivery.classify_node_candidates(clause_candidates)
    end
  end

  # Apply mutator opt-outs, suppress duplicate return constants and withhold binding-dropping
  # mutants *before* id assignment, on the source node — shared with the collect walk via
  # `Candidate.Eligibility.gate/2` (see there for the policy).
  defp gate_candidates(candidates, node), do: Eligibility.gate(candidates, node)

  defp emit_site({:try, _, [blocks]} = node, candidates, ctx) when is_list(blocks) do
    case RescueEmit.emit(node, candidates, ctx) do
      :fallback -> emit_selector_site(node, candidates, ctx)
      result -> result
    end
  end

  defp emit_site(node, candidates, ctx), do: emit_selector_site(node, candidates, ctx)

  defp emit_selector_site(node, candidates, ctx) do
    # Every candidate claims its id and records its site; only the live ones — not ignored,
    # not poison-skipped, inside `emit_ids` — get a branch. Delivery is planned from those
    # alone: a withheld candidate is absent from the program, so it must not decide what the
    # program exports. A call written as a pipe binds its piped value once, so a chain of
    # mutated stages stays linear; a candidate that moves that operand goes in a selector
    # around the closure instead. `Mutare.Transform.SelectorDelivery` decides and places; every other
    # node is one selector.
    {claimed, ctx} = SelectorEmit.claim_items(candidates, ctx, Delivery.site_fns())

    delivery = SelectorDelivery.delivery(node, Enum.map(claimed, & &1.candidate))

    claimed =
      Enum.map(claimed, fn %Claimed{candidate: candidate} = claimed ->
        {layer, branch} = SelectorDelivery.branch(candidate, delivery, ctx)
        {layer, {candidate, Claimed.arrow(claimed, branch)}}
      end)

    SelectorDelivery.layers(
      delivery,
      Meta.Lifecycle.consume_delivery(node),
      claimed,
      ctx,
      fn default, live, ctx ->
        {candidates, clauses} = Enum.unzip(live)
        {case_node, ctx} = SelectorEmit.selector_case(default, clauses, ctx)
        {pin_if_needed(case_node, candidates), ctx}
      end
    )
  end

  # An `:interpolated` in-place candidate's selector must be **`^`-pinned**: the value sits
  # in a compile-time DSL position (an Ecto keyword-shorthand value) that accepts `^(case …)` but
  # rejects a bare `case`. The `:interpolated` route flags *every* in-place candidate on the node, so
  # a pinned value carries only pinned candidates and wrapping the whole built selector is sound.
  # No pinned candidate ⇒ the selector is returned untouched (every existing site is unaffected).
  defp pin_if_needed(case_node, candidates) do
    if Enum.any?(candidates, &match?(%Candidate.InPlace{pin?: true}, &1)),
      do: {:^, [], [case_node]},
      else: case_node
  end

  # Deliver any whole-node `:mutare` mutations the hosted macro *also* carries, now that the
  # hosted selectors are woven into `spliced`. The dispatch mirrors `emit_one_unhosted/2`'s
  # inner one: a **binding-escaping** known macro (`destructure`-like, routed `:binding_pattern`)
  # in a value-discarded position carries `Candidate.MacroPattern`s whose bindings must escape
  # through a tuple — they *can't* ride an ordinary node-wrapping selector (it would trap the
  # bindings in a branch, and emit a bare mutated-pattern AST as the branch body), so they take
  # the tuple-export path (`BindingEscapeEmit.macro_pattern_site/3`), whose baseline branch is the
  # spliced macro — the hosted mutations still fire there. Everything else (an ordinary whole-call
  # `InPlace`, or none — the common case) rides an ordinary selector wrapping the spliced result
  # (`emit_site/3`, a no-op for `[]`). A macro node is never a `=`, so `MatchPattern` (the
  # `BindingEscapeEmit.match_site/3` kind) can't occur here.
  defp emit_hosted_inplace(spliced, [%Candidate.MacroPattern{} | _] = candidates, ctx),
    do: BindingEscapeEmit.macro_pattern_site(spliced, candidates, ctx)

  defp emit_hosted_inplace(spliced, candidates, ctx),
    do: emit_site(spliced, candidates, ctx)
end
