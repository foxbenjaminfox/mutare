defmodule Mutare.Run do
  @moduledoc """
  The completed result of a mutation-testing run.

  `Mutare.run/2` and `Mutare.Runner.run/2` return `{:ok, %__MODULE__{}}` once the sandbox has compiled, the baseline has passed, and the per-mutant phase has produced results. Error tuples are returned before a `Mutare.Run` exists.

  ## Fields

    * `:schema` — the `Mutare.Schema` that was compiled and run. It may differ from the initially-built schema when compile-poison recovery marked mutants as poisoned.
    * `:results` — the per-mutant `Mutare.Result` values that were evaluated and reported, in source order.
    * `:sandbox` — the sandbox path where the run was materialised. It remains on disk after the run in the default kept mode (`:keep_sandbox`, on) and whenever the caller supplied `:sandbox`; for a throwaway run (`keep_sandbox: false`, no `:sandbox`) the path is informational only — the directory is removed before the run is returned.
    * `:baseline_ms` — the wall-clock duration, in milliseconds, of the green baseline test run used to derive per-mutant timeout caps.
    * `:stopped` — why the per-mutant phase ended (`t:stopped/0`): `:complete`, or the early-stop condition that ended it.
    * `:recovery` — a `t:recovery/0` summary when the one compile needed compile-poison recovery (some mutation would not compile, so it was dropped and the metamutant rebuilt), or `nil` when it compiled clean on the first attempt. It records how many rebuild rounds it took, which mutant ids were dropped, and any unknown block macros that were escalated (skipped wholesale). The Mix task turns the escalations into a copy-pasteable `:call_routes` suggestion so a second run needn't rediscover the same poison — see `Mutare.Poison.Hint`.
    * `:broken_partitions` — under `:partition_env`, each partition other than `1` whose environment failed the run's tests with no mutant active (`Mutare.Run.BrokenPartition`), in partition order; `[]` otherwise. Only partition `1` is checked before the mutants run, so after them each other partition's fastest kill has its tests rerun there with no mutant active; when they fail on every `:kill_runs` attempt, the same tests are run on partition `1`, and the partition is listed only if they pass there. A partition listed here likely failed every run on it for reasons unrelated to the mutants, and each of those failures is still recorded as a kill, so the score may be inflated. The verdicts are left as recorded because some of those kills may be real.
    * `:uncertain_kills` — the report IDs of kills left in doubt by stage or partition checks or still awaiting timeout confirmation when the budget expired. Their results stand in this run. They cannot justify skipping the mutant on a rerun.
  """

  alias Mutare.{Result, Schema}
  alias Mutare.Run.BrokenPartition

  @typedoc """
  One unknown block macro escalated during compile-poison recovery — skipped wholesale
  because its `do` body could not host the injected selector. `:macro` is the macro
  name, `:file`/`:line` locate the invocation (`:line` is the block's first mutant line,
  or `nil`), and `:count` is how many mutants in it were dropped.
  """
  @type escalation :: %{
          macro: atom(),
          file: String.t(),
          line: pos_integer() | nil,
          count: non_neg_integer()
        }

  @typedoc """
  One inline DSL macro skipped by the macro-expansion fallback — a mutation wouldn't compile
  inside a macro that rewrites its argument at compile time (an `Ecto.Query.from/2`-style
  macro), so every mutant in its calls was dropped. `:module` is the macro's module string
  (from the `expanding macro:` frame the compiler emitted, e.g. `"Ecto.Query"`) and `:macro`
  the macro name — together the durable `{Module, :fun, :raw}` route to pin.
  """
  @type macro_skip :: %{module: String.t(), macro: atom()}

  @typedoc """
  One clean region dropped during compile-poison recovery: a function's uninstrumented copy
  would not compile, so the function keeps its instrumented code alone. No mutant is lost;
  the function merely answers every selector when the active mutant is elsewhere. `:first`
  and `:last` are the file-local ids the region spans, which is how the region is identified.
  """
  @type clean_region :: %{file: String.t(), first: pos_integer(), last: pos_integer()}

  @typedoc """
  A compile-poison recovery summary: the number of rebuild `:rounds`, the set of `:dropped`
  mutant ids, the `:clean_regions` dropped, the `:escalated` unknown block macros, and the
  `:macro_skipped` inline DSL macros the macro-expansion fallback dropped wholesale.
  """
  @type recovery :: %{
          rounds: pos_integer(),
          dropped: MapSet.t(pos_integer()),
          clean_regions: [clean_region()],
          escalated: [escalation()],
          macro_skipped: [macro_skip()]
        }

  @typedoc """
  Why the per-mutant phase ended.

    * `:complete` — every mutant was evaluated and every provisional timeout confirmed.
    * `:max_survivors` — the survivor cap was reached. `:results` is the source-order prefix up to the Nth survivor, so the stop is deterministic. Timeouts confirmed afterwards may add survivors, so the count can exceed N.
    * `:time_budget` — the wall-clock budget elapsed. `:results` is usually a source-order prefix, as far as the run got. If every mutant launched before the budget elapsed, the full set is present with one or more timeout results left unconfirmed (`:uncertain_kills` names them).

  The condition that fired first is the one recorded: a survivor stop whose timeouts the budget then left unconfirmed is `:max_survivors`.
  """
  @type stopped :: :complete | :max_survivors | :time_budget

  @enforce_keys [:schema, :results, :sandbox, :baseline_ms, :stopped]

  @type t :: %__MODULE__{
          schema: Schema.t(),
          results: [Result.t()],
          sandbox: Path.t(),
          baseline_ms: non_neg_integer(),
          stopped: stopped(),
          recovery: recovery() | nil,
          broken_partitions: [BrokenPartition.t()],
          uncertain_kills: MapSet.t(pos_integer())
        }

  defstruct @enforce_keys ++ [recovery: nil, broken_partitions: [], uncertain_kills: MapSet.new()]
end
