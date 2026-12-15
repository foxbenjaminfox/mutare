defmodule Mutare.Run.Context do
  @moduledoc """
  The **runtime wiring** for a mutation run: the validated `Mutare.Options`
  (configuration) bundled with the things that are *not* configuration — the
  resolved `Mutare.Project` (copy-root + mutate-scope, derived from the target
  path and `--app`/`--workspace`) and the four optional live-progress hooks
  (`reporter`, `on_phase`, `on_start`, `on_scan`).

  `on_phase` receives both the phase-transition atoms (`:compiling`, then
  `:coverage_probe` and `:baseline` in the order `Mutare.Runner` runs them — either may
  come first, and the baseline may not run at all — then `{:running, total}`) and structured **detail** events fired
  alongside them — `{:compiled, ms}`, `{:baseline_done, ms}`, `{:coverage_done,
  summary}` (the test selection, whole-suite runs counted apart — see `Mutare.Runner`),
  `{:run_config, cfg}` (from `Mutare.Runner`), and `{:seed_app_build,
  summary}` and `{:inference_override_declined, info}` (what `Mutare.Sandbox` reports
  back from materialising, relayed by the runner during `:compiling`: what the app-build
  `_build` seed did and each `mix.exs` whose inference override did not land) — carrying
  the behind-the-scenes detail `--verbose` renders. A custom hook should ignore unrecognised events (the in-tree consumer,
  `Mutare.Report.Live`, has a catch-all).

  Splitting these off `Mutare.Options` keeps that struct pure configuration. The
  pipeline (`Mutare.Schema`, `Mutare.Sandbox`, `Mutare.Runner`) threads a
  `Run.Context`, reading config from `context.options` and wiring from the
  context's own fields.

  ## Wrap-at-boundary

  `new/1` is the normalization boundary, mirroring `Mutare.Options.new/1`: it
  accepts an existing `Run.Context`, a bare `Mutare.Options` (no wiring), or a
  keyword list. Structs with unresolved defaults go through `Options.new/1`.
  For a keyword list it **splits** the wiring keys
  (`:project` + the hooks) from the configuration keys, validating the former here
  and routing the latter through `Mutare.Options.new/1`. So an existing
  keyword-list call site — `Schema.build(root, project: p, mutators: m)` — keeps
  working unchanged: the wiring rides into the context, the rest into options.

  `new/2` is the convenience the Mix task uses to attach wiring to an already
  resolved `Options` (`Run.Context.new(options, project: project)`).
  """

  alias Mutare.{Options, Project}

  @type hook :: (term() -> any()) | nil

  @type t :: %__MODULE__{
          options: Options.t(),
          project: Project.t() | nil,
          reporter: hook(),
          on_phase: hook(),
          on_start: hook(),
          on_scan: hook(),
          defer_site_code: boolean(),
          summarize_sites: boolean(),
          progress: Mutare.Rerun.t() | nil
        }

  # The Mix task attaches `:progress` directly. It belongs to a kept sandbox and
  # is deliberately unavailable as a keyword option.
  # The remaining wiring fields are the hooks, `:project`, and the
  # run-mode `:defer_site_code` and `:summarize_sites` flags. `defstruct` and `@context_keys` both
  # derive from this list, so a newly-added wiring field can't leave `@context_keys` stale: it is split out of the
  # keyword input automatically rather than silently mis-routed into `Options.new/1` (where it would
  # fail as an unknown option).
  #
  # `defer_site_code`: whether the scan should **defer** rendering each site's before/after diff text,
  # re-deriving it later only for the sites a reporter actually shows (`Mutare.Runner.Hydrate`). A
  # run-mode decision, not user config: the Mix task sets it `true` only when it knows the active
  # reporters need code for survivors alone (no `--verbose`, no `:json`/`:html`), so the build skips
  # the per-mutant `Sourceror` render that dominates it. `false` (the default) keeps the eager
  # behaviour — what every library caller and a custom `:reporter` hook (which may read any result's
  # code) safely gets. Read by `Mutare.Schema` (scan) and `Mutare.Runner` (hydration).
  #
  # `summarize_sites`: whether the scan should build each site's cheap `Macro`-rendered live
  # `summary` one-liner (`Mutare.Site`'s "Live summary"). The in-flight activity line is its sole
  # consumer, so the Mix task sets it `true` only when that line will actually render it — an
  # **animating** (ANSI/tty) reporter that is also **deferring** `*_code` (`defer_site_code`).
  # `false` (the default) for `--quiet`, a piped/CI run (no animation — `{:start, …}` is dropped),
  # an eager render (`--verbose`/JSON/HTML already carry `*_code`), the info commands, and library
  # callers. Read by `Mutare.Schema`.
  @wiring_fields [
    project: nil,
    reporter: nil,
    on_phase: nil,
    on_start: nil,
    on_scan: nil,
    defer_site_code: false,
    summarize_sites: false
  ]

  defstruct [options: %Options{}, progress: nil] ++ @wiring_fields

  # The wiring keys, split out of a keyword list before the rest goes to `Options.new/1`. Anything
  # not here is a configuration key (or an unknown key `Options` rejects).
  @context_keys Keyword.keys(@wiring_fields)

  @doc """
  Normalize an input into a `Run.Context`.

  Accepts an existing `Run.Context`, a `Mutare.Options` (wrapped with no wiring),
  or a keyword list (wiring keys split out and validated, the rest validated
  through `Mutare.Options.new/1`). Resolves options when `:paths` is still unset.

      iex> ctx = Mutare.Run.Context.new(mutators: [:arithmetic], on_scan: fn _ -> :ok end)
      iex> {Enum.map(ctx.options.mutators, & &1.name), is_function(ctx.on_scan, 1)}
      {[:arithmetic], true}

      iex> ctx = Mutare.Run.Context.new(workers: 2)
      iex> Mutare.Run.Context.new(ctx) == ctx
      true
  """
  @spec new(t() | Options.t() | keyword()) :: t()
  def new(%__MODULE__{options: %Options{paths: nil} = options} = context),
    do: %{context | options: Options.new(options)}

  def new(%__MODULE__{} = context), do: context
  def new(%Options{} = options), do: new(%__MODULE__{options: options})

  def new(opts) when is_list(opts) do
    {wiring, config} = Keyword.split(opts, @context_keys)
    build(Options.new(config), wiring)
  end

  @doc """
  Build a `Run.Context` from already-resolved `options` (an `Options` or a keyword
  list) plus a keyword list of wiring (`:project` and/or the hooks).
  """
  @spec new(Options.t() | keyword(), keyword()) :: t()
  def new(%Options{} = options, wiring) when is_list(wiring), do: new(build(options, wiring))

  def new(opts, wiring) when is_list(opts) and is_list(wiring),
    do: build(Options.new(opts), wiring)

  defp build(%Options{} = options, wiring) do
    %__MODULE__{
      options: options,
      project: validate_project!(wiring[:project]),
      reporter: validate_callback!(:reporter, wiring[:reporter]),
      on_phase: validate_callback!(:on_phase, wiring[:on_phase]),
      on_start: validate_callback!(:on_start, wiring[:on_start]),
      on_scan: validate_callback!(:on_scan, wiring[:on_scan]),
      defer_site_code: wiring[:defer_site_code] == true,
      summarize_sites: wiring[:summarize_sites] == true
    }
  end

  @doc """
  The 1-arity hook bound to `field` (`:reporter`/`:on_phase`/`:on_start`/`:on_scan`),
  or a no-op when unset — so `Mutare.Runner` and `Mutare.Schema` invoke it
  unconditionally without each re-stating the `|| fn _ -> :ok end` default. The
  single home for that default.
  """
  @spec hook(t(), atom()) :: (term() -> any())
  def hook(%__MODULE__{} = context, field) do
    Map.get(context, field) || fn _ -> :ok end
  end

  @doc """
  The context with `listener` also called on each event of the hook bound to `field`, after
  the hook already there (if any) — how the Mix task's partial report and event log listen
  beside the live reporter.

      iex> ctx = Mutare.Run.Context.new(reporter: &send(self(), {:first, &1}))
      iex> ctx = Mutare.Run.Context.listen(ctx, :reporter, &send(self(), {:then, &1}))
      iex> ctx.reporter.(:result)
      iex> Process.info(self(), :messages)
      {:messages, [first: :result, then: :result]}
  """
  @spec listen(t(), :reporter | :on_phase | :on_start | :on_scan, (term() -> any())) :: t()
  def listen(%__MODULE__{} = context, field, listener)
      when field in [:reporter, :on_phase, :on_start, :on_scan] and is_function(listener, 1) do
    Map.update!(context, field, fn
      nil ->
        listener

      hook ->
        fn event ->
          hook.(event)
          listener.(event)
        end
    end)
  end

  @doc """
  Ensure the context carries a `Mutare.Project`, resolving one from `root` if it is
  unset. The entry points (`Mutare.Runner.run/2`, the Mix task) resolve the project
  from the target path + scope flags; when no project is supplied,
  `Mutare.Project.resolve/1` detects a single project, umbrella root, or umbrella
  child at `root`.
  """
  @spec ensure_project(t(), Path.t()) :: t()
  def ensure_project(%__MODULE__{project: nil} = context, root),
    do: %{context | project: Project.resolve(root)}

  def ensure_project(%__MODULE__{} = context, _root), do: context

  # --- wiring validators (the config validators live in `Mutare.Options.Registry`) ---

  defp validate_callback!(_field, nil), do: nil
  defp validate_callback!(_field, fun) when is_function(fun, 1), do: fun

  defp validate_callback!(field, fun) do
    raise ArgumentError, "#{inspect(field)} must be a 1-arity function, got: #{inspect(fun)}"
  end

  # Derived state, not raw user config: the entry points resolve a `Mutare.Project` from the target
  # path + scope flags and set it here. `nil` is treated as a single-app project downstream.
  defp validate_project!(nil), do: nil
  defp validate_project!(%Project{} = project), do: project

  defp validate_project!(other) do
    raise ArgumentError, ":project must be a Mutare.Project or nil, got: #{inspect(other)}"
  end
end
