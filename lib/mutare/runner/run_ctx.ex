defmodule Mutare.Runner.RunCtx do
  @moduledoc false
  # The per-mutant phase's invariants, assembled once by `Mutare.Runner` after the baseline and
  # coverage probe, and threaded whole to the streaming pass (`Mutare.Runner.Stream`) and every
  # mutant's run (`Mutare.Runner.MutantRun`). Everything those two need beyond the site itself
  # lives here, so each takes `(ctx, site)` / `(ctx, results)` rather than a positional list —
  # and configuration is read from `options` (`harness_retries`, `kill_runs`, `max_heap_mb`,
  # `workers`, `max_survivors`, `confirm_timeouts`), never copied into a second field that could
  # drift.
  #
  #   * `options` — the run's validated `Mutare.Options`.
  #   * `sandbox` — the compiled sandbox every `mix test` runs in.
  #   * `project_root` — the directory the sandbox is a copy of, handed to every run
  #     (`Mutare.Sandbox.Command.Invocation.project_root_env/0`).
  #   * `project_file` — the root's Mix project file (`Mutare.Project`'s `project_file`),
  #     handed to every run as `MIX_EXS`.
  #   * `test_paths` — each app's test directories (`Mutare.Project.TestLayout`'s `paths`),
  #     which tell a broken test script from a broken anything else
  #     (`Mutare.Sandbox.Command.outcome/6`).
  #   * `selection` — the coverage probe's test selection (`Mutare.Runner.CoverageProbe.run/4`).
  #   * `cap` — the run's wall-clock cap in ms, scaled from the whole suite's time.
  #   * `caps` — each selection's own cap, at most `cap` (`Mutare.Runner.Caps`), or `nil`:
  #     every run then has `cap`.
  #   * `scopes` — the umbrella narrowing map (`Mutare.Project.app_test_scopes/5`), `%{}` otherwise.
  #   * `partitions` — the per-worker partition pool (`Mutare.Runner.Partitions`), `:disabled`
  #     when `:partition_env` is unset.
  #   * `deadline` — the monotonic instant the `:time_budget` expires, or `nil` (`Stream.deadline/1`).
  #   * `stage_checks` — whether each staged selection's first stage passes alone with no
  #     mutant under the cap, as far as the run has asked (`Mutare.Runner.StageCheck`).
  #   * `test_modules` — the test modules the probe saw run in each test file (`Mutare.Coverage`),
  #     which a run of a file is checked to have started (`Mutare.Sandbox.Command.ran_selection?/3`).
  #   * `hydrate` — the deferred-diff hydrator (`Mutare.Runner.Hydrate`), or `nil` for the eager
  #     path; it fills a displayed survivor's diff code in just before it reaches the reporter.
  #   * `on_start` / `reporter` / `on_phase` — the live-progress hooks, already resolved to a
  #     no-op when unset (`Mutare.Run.Context.hook/2`).

  alias Mutare.Options

  @type t :: %__MODULE__{
          options: Options.t(),
          sandbox: Path.t(),
          project_root: Path.t(),
          project_file: Path.t() | nil,
          test_paths: %{String.t() => [String.t()]},
          selection: Mutare.Runner.CoverageProbe.selection(),
          cap: pos_integer(),
          caps: Mutare.Runner.Caps.t() | nil,
          scopes: %{optional(atom()) => [String.t()]},
          partitions: term(),
          deadline: integer() | nil,
          stage_checks: Mutare.Runner.StageCheck.t(),
          test_modules: Mutare.Sandbox.Command.test_modules(),
          hydrate: Mutare.Runner.Hydrate.t() | nil,
          on_start: (term() -> any()),
          reporter: (term() -> any()),
          on_phase: (term() -> any())
        }

  @enforce_keys [
    :options,
    :sandbox,
    :project_root,
    :project_file,
    :test_paths,
    :selection,
    :cap,
    :scopes,
    :partitions,
    :deadline,
    :stage_checks,
    :test_modules,
    :on_start,
    :reporter,
    :on_phase
  ]
  defstruct @enforce_keys ++ [hydrate: nil, caps: nil]
end
