defmodule Mutare.Runner.StageCheck do
  @moduledoc false
  # Whether a staged selection's first stage passes with no mutant active,
  # cached by selection, cap and partition for the run (NOTES "A first
  # stage's kill rests on the stage alone").
  #
  # A first stage is a part of the suite the probe ran green as a whole, and a part of a green
  # suite need not be green alone: a covering file's `setup_all` may need a module another test
  # file defines, or wait for a process another starts. A kill there may be the stage failing
  # or hanging, not the mutant being detected, so `Mutare.Runner.MutantRun` lets a first-stage
  # kill stand only once its stage has passed with no mutant, and otherwise leaves the verdict
  # to the broad stage. Mutants share first stages, so the answer is kept for the run. It is an
  # answer under the cap the stage ran under, and for the partition the stage ran on: the
  # probe ran the whole suite on partition 1, and a stage may pass alone there on what that
  # left in its database and fail alone on another. Two concurrent mutants may ask about one
  # stage at once; both checks run, and the second is only wasted work. Should they disagree,
  # a pass never erases a failure, and a stage wrongly held to fail alone costs its mutants
  # the broad stage, never a verdict.
  #
  # A stage known to fail alone decides nothing: its survivors go on to the broad stage, and
  # so do its kills. `failed?/2` lets a mutant skip it, which where the stage hangs alone
  # saves each of its mutants a whole cap.

  alias Mutare.TestSelection

  @typedoc "A run's answers, by stage."
  @opaque t :: :ets.table()

  @doc "An empty record of answers, owned by the calling process until `stop/1`."
  @spec new() :: t()
  def new, do: :ets.new(__MODULE__, [:set, :public, read_concurrency: true])

  @doc "Discard `checks`."
  @spec stop(t()) :: :ok
  def stop(checks) do
    :ets.delete(checks)
    :ok
  end

  @typedoc """
  What an answer holds for: a selection, the cap it ran under, and the partition slot it ran
  on (`nil` when partitioning is off).
  """
  @type stage :: {TestSelection.runnable(), pos_integer(), pos_integer() | nil}

  @doc "Whether `stage` is recorded as not passing with no mutant active."
  @spec failed?(t(), stage()) :: boolean()
  def failed?(checks, {_selection, _cap, _partition} = stage),
    do: :ets.lookup(checks, stage) == [{stage, false}]

  @doc """
  Whether `stage` passes with no mutant active: the recorded answer, else `check`'s, recorded.
  """
  @spec green?(t(), stage(), (-> boolean())) :: boolean()
  def green?(checks, {_selection, _cap, _partition} = stage, check) do
    case :ets.lookup(checks, stage) do
      [{^stage, green}] -> green
      [] -> remember(checks, stage, check.())
    end
  end

  defp remember(checks, stage, false) do
    :ets.insert(checks, {stage, false})
    false
  end

  defp remember(checks, stage, true) do
    :ets.insert_new(checks, {stage, true}) or :ets.lookup_element(checks, stage, 2)
  end

  @doc "Invocations that failed without a mutant, once all stage checks have finished."
  @spec failed(t()) :: MapSet.t(stage())
  def failed(checks) do
    for {{selection, cap, partition}, false} <- :ets.match_object(checks, {:_, false}),
        into: MapSet.new(),
        do: {TestSelection.invocation_key(selection), cap, partition}
  end
end
