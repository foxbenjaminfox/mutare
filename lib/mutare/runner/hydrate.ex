defmodule Mutare.Runner.Hydrate do
  @moduledoc false

  # The read side of the scan's diff deferral. When a `mix mutare` run scans with
  # `context.defer_site_code` (the common case — reporters that show only survivors, no
  # `--verbose`/`:json`/`:html`), each `Mutare.Site` is built *without* its rendered
  # `original_code`/`mutated_code`: the per-mutant `Sourceror` render dominates the build, yet
  # only the handful of mutants a reporter actually shows ever need the diff text. This module
  # fills that text back in, on demand, for exactly those sites.
  #
  # A site needs code only when its result is *displayed*: a `leave_behind` status
  # (`:survived`/`:timeout`/`:atom_exhausted`/`:harness_error`) leaves a line in the live
  # reporter as it streams, and survivors flow on into the final/SARIF reports. Killed and
  # no-coverage mutants — the overwhelming majority — never display a diff, so their code is
  # never rendered. (`:json`/`:html`, which emit *every* mutant's replacement, force eager
  # rendering up front instead, so this module is bypassed for them.)
  #
  # Re-derivation is a per-file re-render (`Mutare.Transform.render_sites/2`) at the file's
  # original `:start_id` — read from its source snapshot, the origin the scan recorded *before*
  # the selection or `:max_mutants` narrowed `schema.sites` — **memoised once per file** (an
  # `Agent`): the pipeline is deterministic for one source, so the re-rendered ids and code
  # line up with the schema's exactly. Building sites without code never changed any
  # id/tree/count, so this re-render reproduces the eager result byte-for-byte. A miss renders
  # outside the agent (so concurrent workers don't serialise on it); a benign race just
  # re-renders a file twice to the identical map.
  #
  # The start must come from the schema, never from the visible sites: under `--line` the
  # smallest surviving id is not the file's first mutant, and a re-render started there pairs
  # every id with another site's code (NOTES "Defer the per-mutant diff render to report time").

  alias Mutare.{Result, Schema, Site, Transform}
  alias Mutare.Result.Status

  # This is copied to *every* task, even one that immediately finds the
  # stream capped. Keep the file index and render inputs behind the pid.
  @opaque t :: pid()

  @doc """
  A hydrator for `schema` when the run deferred site diffs, else `nil`.

  `nil` is the eager path — sites already carry their code, so `result/2` is a no-op and the
  caller needs no hydration. Starts a memo `Agent`; pair with `stop/1`.
  """
  @spec maybe_new(Schema.t(), Mutare.Run.Context.t()) :: t() | nil
  def maybe_new(_schema, %{defer_site_code: false}), do: nil

  def maybe_new(%Schema{} = schema, %{defer_site_code: true}) do
    options = schema.snapshot.context.options

    files =
      for %{rel: file, source: source, rendered: %{} = rendered} <- schema.snapshot.files,
          into: %{},
          do: {file, {:source, source, rendered.start_id, rendered.emit_ids, rendered.skip_ids}}

    {:ok, cache} = Agent.start_link(fn -> {options, files} end)
    cache
  end

  @doc "Stop the memo agent. A no-op for the eager (`nil`) path."
  @spec stop(t() | nil) :: :ok
  def stop(nil), do: :ok
  def stop(cache), do: Agent.stop(cache)

  @doc """
  Fill in `result`'s site diff code when the result will be displayed and the code was deferred.

  A no-op (returns `result` unchanged) for the eager path (`nil`), a non-displayed status, or a
  site already carrying code — so it is safe to call on every result.
  """
  @spec result(t() | nil, Result.t()) :: Result.t()
  def result(nil, result), do: result

  def result(cache, %Result{site: %Site{original_code: nil} = site} = result) do
    if displayed?(result.status),
      do: %{result | site: hydrate(cache, site)},
      else: result
  end

  # Already carries code (eager site, or a previously-hydrated one): nothing to do.
  def result(_cache, %Result{} = result), do: result

  # A status whose result leaves a line behind in the live reporter — the only ones that render a
  # diff as the run streams. Derived from the `Mutare.Result.Status` registry so a new
  # leave-behind status is covered without editing this module.
  defp displayed?(status), do: Status.fetch!(status).leave_behind != nil

  defp hydrate(cache, %Site{} = site) do
    case codes(cache, site.file, site.id) do
      {original_code, mutated_code} ->
        %{site | original_code: original_code, mutated_code: mutated_code}

      nil ->
        raise "deferred diff hydration missed mutant ##{site.id} (#{Site.location(site)}): " <>
                "the report-time transform did not reproduce the scan's mutant id"
    end
  end

  # On a hit only the requested pair crosses the process boundary. On a
  # miss the worker gets one source and its transform options, renders outside
  # the agent, and replaces the source with the deterministic lookup table.
  defp codes(cache, file, id) do
    case Agent.get(cache, &lookup(&1, file, id)) do
      {:render, source, opts} ->
        rendered =
          source
          |> Transform.render_sites(opts)
          |> Map.new(&{&1.id, {&1.original_code, &1.mutated_code}})

        Agent.update(cache, fn {options, files} ->
          {options, Map.put(files, file, {:rendered, rendered})}
        end)

        Map.get(rendered, id)

      pair ->
        pair
    end
  end

  defp lookup({options, files}, file, id) do
    case Map.fetch!(files, file) do
      {:source, source, start_id, emit_ids, skip_ids} ->
        opts = Schema.render_opts(options, file, start_id)
        {:render, source, [emit_ids: emit_ids, skip_ids: skip_ids] ++ opts}

      {:rendered, codes} ->
        Map.get(codes, id)
    end
  end
end
