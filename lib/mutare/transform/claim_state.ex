defmodule Mutare.Transform.ClaimState do
  @moduledoc false

  # The **id/site accumulation** half of a transform pass's threading context — the part that
  # grows as ids are claimed:
  #
  #   * `next_id` — the running mutant id, advanced on **every** claim (even a poison-skipped
  #     one), so ids stay stable across the rebuilds poison recovery relies on.
  #   * `group` — numbers lifted clause groups, for collision-free private function names.
  #   * `sites` — the recorded `Mutare.Site`s (reversed; the caller flips them once), the input
  #     to the report. The lazily-built manifest reads the rendered source instead.
  #     Retained only by the `:render` sink.
  #   * `pending` — sites inside a capture, waiting for the emitted body's arity.
  #   * `count` — a running mutant tally, the `:count` sink's cheap stand-in for `length(sites)`.
  #   * `emitted` — the artifacts actually delivered into the tree.
  #   * `selection` / `selected_ids` — under a narrowed selection (`--line`, `--since`), the
  #     file's `Mutare.Selection` and the local ids whose site it selects
  #     (`collect_selected_id/5`).
  #
  # (The count pass's diagnostic facts — which `:skip_lifting`/route/mark entries the source
  # reached, and its degraded `use`s — are not claim state; they live on `Mutare.Transform.Ctx`'s
  # `matches` and `degraded_uses`.)
  #
  # The `sink` selects what each claim *retains* — the one knob that splits a render from the
  # schema's render-free count pass:
  #
  #   * `:render` — build a `Mutare.Site` per claim and accumulate it in `sites`; a poison-skipped
  #     id records a poisoned site but emits no artifact. This is the full transform. The
  #     `{render_code?, summary?}` flags threaded to `site_fn` decide which diff text the site
  #     carries — the `Sourceror` `*_code` (deferred for a `mix mutare` scan) and/or the cheap
  #     `Macro` live `summary` (off under `--quiet`); see `Mutare.Transform.Config`. Either way a
  #     `Site` is built and retained. Ignored sites keep their reason and emit no artifact.
  #     Statically unselected ids also emit no artifact;
  #     their diagnostic sites stay unpoisoned and carry no rendered diff text.
  #     The `{site_fn, position_fn}` pair a caller passes covers both needs: `site_fn` builds the
  #     recorded `Site`, `position_fn` answers *where* it would be recorded without building one.
  #   * `:count` — count and emit every artifact. Retain no sites or diff text.
  #     `position_fn` alone decides which local ids meet a line filter. A kept
  #     run's `fragments` indexes the source edits. Only `--rerun` with directives
  #     needs a temporary site for the full ignore decision, including variants.
  #
  # `claim/6` is the one place the two sinks diverge; everything upstream is sink-agnostic.
  # For a namespaced schema render, next_id, Sites, skips, and selection remain
  # in report space; only artifact_fn receives id - id_origin + 1. Every delivery
  # path therefore emits local integers without changing its placement mechanics.

  alias Mutare.Rerun.Fragments
  alias Mutare.Site
  alias Mutare.Transform.{Config, Resolve}
  alias Mutare.Transform.Analyze.CaptureForm

  @type sink :: :render | :count

  @type t :: %__MODULE__{
          sink: sink(),
          next_id: pos_integer(),
          group: non_neg_integer(),
          sites: [Site.t()],
          pending: [{non_neg_integer(), (non_neg_integer() -> Site.t())}],
          count: non_neg_integer(),
          emitted: non_neg_integer(),
          selection: Mutare.Selection.t() | nil,
          fragments: Fragments.t() | nil,
          selected_ids: [pos_integer()]
        }

  defstruct sink: :render,
            next_id: 1,
            group: 0,
            sites: [],
            pending: [],
            count: 0,
            # Artifacts actually delivered into the tree. Zero means the emitted program is the
            # parsed original — nothing to render, and `Mutare.Transform` hands back the source
            # bytes instead. Distinct from `count`, which tallies every *reserved* id.
            emitted: 0,
            selection: nil,
            fragments: nil,
            selected_ids: []

  @doc """
  Claim the next id for `item`, returning `{artifacts, claim}`.

  Both sinks advance `next_id` for every candidate:

    * `:count` — bump the tally and emit every artifact regardless of `skip_ids`,
      `emit_ids` and directives. A rerun collects ignore decisions for selection.
    * `:render` — build a `Site` via `site_fn` and accumulate it; a `skip_ids` id records a
      poisoned site but emits no artifact. An id outside `emit_ids` also emits no
      artifact, but its site remains unpoisoned for directive diagnostics. Match ignores on
      the constructed Site and retain its reason, withholding the artifact when ignored.

  `block_macro` is the enclosing unknown block macro's `{name, nid}` tag (`Mutare.Transform.Scope`),
  or `nil`; a rendered `Site` records it under `Site.block_macro`.
  """
  @spec claim(
          t(),
          Config.t(),
          {atom(), non_neg_integer()} | nil,
          item,
          {(pos_integer(), item, String.t(), {boolean(), boolean()} -> Site.t()),
           (item -> {pos_integer(), pos_integer() | nil} | nil)},
          (pos_integer(), item -> artifact)
        ) :: {[artifact], t()}
        when item: term(), artifact: term()
  def claim(
        %__MODULE__{sink: :count} = claim,
        config,
        _block_macro,
        item,
        {site_fn, position_fn},
        artifact_fn
      ) do
    id = claim.next_id
    claim = collect_selected_id(claim, config, id, item, position_fn)
    claim = record_edit(claim, config, id, item, site_fn)

    {[artifact_fn.(local_id(config, id), item)],
     %{claim | next_id: id + 1, count: claim.count + 1, emitted: claim.emitted + 1}}
  end

  def claim(
        %__MODULE__{sink: :render} = claim,
        %Config{} = config,
        block_macro,
        item,
        {site_fn, _position_fn},
        artifact_fn
      ) do
    id = claim.next_id
    selected? = is_nil(config.emit_ids) or MapSet.member?(config.emit_ids, id)

    flags =
      if selected?, do: {config.render_site_code, config.summarize_sites}, else: {false, false}

    build = fn candidate, flags ->
      id
      |> site_fn.(candidate, config.file, flags)
      |> runtime_identity(config)
      |> Map.put(:block_macro, block_macro)
      |> apply_ignore(config.ignore_directives)
      |> poison(config.skip_ids)
    end

    {site, claim} = record_site(%{claim | next_id: id + 1}, item, flags, build)

    if delivered?(config, site),
      do: {[artifact_fn.(local_id(config, id), item)], %{claim | emitted: claim.emitted + 1}},
      else: {[], claim}
  end

  # A capture's arity depends on which branches we emit. Decide that from the
  # narrow site, then render the patch once on leaving the capture. Carry the
  # resolved variant so the producer's callback runs only once.
  defp record_site(claim, %{report: %{capture: {capture, _}}} = item, flags, build) do
    site = build.(item, {false, false})

    finish = fn arity ->
      {_target, report} = CaptureForm.patch(item, arity)
      build.(%{item | report: %{report | variant: site.variant}}, flags)
    end

    {site, %{claim | pending: [{Resolve.nid(capture), finish} | claim.pending]}}
  end

  defp record_site(claim, item, flags, build) do
    site = build.(item, flags)
    {site, %{claim | sites: [site | claim.sites]}}
  end

  @doc "Finish the sites inside this capture before claiming any on the capture itself."
  @spec finish_capture(t(), Macro.t()) :: t()
  def finish_capture(%{pending: []} = claim, _capture), do: claim

  def finish_capture(claim, {:&, _, [body]} = capture) do
    nid = Resolve.nid(capture)
    {pending, rest} = Enum.split_while(claim.pending, &(elem(&1, 0) == nid))
    arity = CaptureForm.arity(body)
    sites = for {_, finish} <- pending, do: finish.(arity)
    %{claim | pending: rest, sites: sites ++ claim.sites}
  end

  defp record_edit(%{fragments: nil} = claim, _, _, _, _), do: claim

  defp record_edit(claim, config, id, item, site_fn) do
    fragments = Fragments.claim(claim.fragments, id, item.report)

    fragments =
      if is_map(fragments.previous) and
           not Mutare.Ignore.Directives.empty?(config.ignore_directives) do
        site = site_fn.(id, item, config.file, {false, false})

        if apply_ignore(site, config.ignore_directives).ignored,
          do: %{fragments | ignored: MapSet.put(fragments.ignored, id)},
          else: fragments
      else
        fragments
      end

    %{claim | fragments: fragments}
  end

  @doc """
  Whether a `:render` claim delivers `site`'s artifact: the site is statically selected
  (`emit_ids`), not poison-skipped, and not ignored.

  The one statement of that rule — `claim/6` decides by it, and
  `Mutare.Transform.Invariants` reads it to know which mutants the metamutant must contain.
  """
  @spec delivered?(Config.t(), Site.t()) :: boolean()
  def delivered?(%Config{emit_ids: emit_ids}, %Site{} = site) do
    (is_nil(emit_ids) or MapSet.member?(emit_ids, site.id)) and not site.poisoned and
      not site.ignored
  end

  defp local_id(%Config{runtime_namespace: nil}, id), do: id
  defp local_id(%Config{id_origin: origin}, id), do: id - origin + 1

  defp runtime_identity(site, %Config{runtime_namespace: nil}), do: site

  defp runtime_identity(site, %Config{} = config),
    do: %{site | runtime_id: {config.runtime_namespace, local_id(config, site.id)}}

  # Match the final report location and producing family's labels, including hosted/custom
  # attribution. Apply even to unselected and poisoned sites so diagnostics and reasons survive.
  defp apply_ignore(site, directives) do
    case Mutare.Ignore.directive_for(directives, site.line, site.mutator, site.variant) do
      nil -> site
      %{reason: reason} -> %{site | ignored: true, ignore_reason: reason}
    end
  end

  @doc """
  How many mutants have been claimed — `length(sites)` for the `:render` sink, the running
  `count` tally for the `:count` sink. Either equals `next_id - start_id`.
  """
  @spec total(t()) :: non_neg_integer()
  def total(%__MODULE__{sink: :count, count: count}), do: count
  def total(%__MODULE__{sites: sites}), do: length(sites)

  # Selection reads the location the render pass will record — including a custom
  # mutator's attribution override — through `position_fn` (`Mutare.Transform.Candidate.Delivery`'s
  # `position/1`), without building a `Site`. Building one here
  # would run the producing mutator's `variant/2` callback for a mere location test. Only local ids
  # are retained. An unrestricted count keeps the tally-only path and reads no location at all.
  defp collect_selected_id(%{selection: nil} = claim, _config, _id, _item, _position_fn),
    do: claim

  defp collect_selected_id(claim, config, id, item, position_fn) do
    case position_fn.(item) do
      {line, column} ->
        if Mutare.Selection.selects?(claim.selection, config.file, line, column),
          do: %{claim | selected_ids: [id | claim.selected_ids]},
          else: claim

      nil ->
        claim
    end
  end

  # A poison-skipped id records its site, flagged, and delivers nothing.
  defp poison(%Site{id: id} = site, skip_ids),
    do: if(id in skip_ids, do: %{site | poisoned: true}, else: site)
end
