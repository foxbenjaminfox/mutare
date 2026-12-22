defmodule Mutare.Options.Parallelism do
  @moduledoc false
  # How the per-mutant phase divides the machine: `:workers` concurrent `mix test` BEAMs, each
  # trimmed to `:schedulers` scheduler threads, so that `workers × schedulers ≈ budget` and the
  # runs do not oversubscribe the CPU. The two options depend on each other, so neither can be
  # defaulted by its own validator; `Mutare.Options` resolves the pair here, once, after both
  # are validated. Why this shape, and what it replaced: NOTES "Parallel workers". A pair
  # defaulted whole is provisional: `wider/5` says when the runner should try another, from
  # what the probe timed (NOTES "The default division is tried against a wider one").
  #
  # The budget is `System.schedulers_online/0` — what *this* BEAM was allotted, which already
  # honours a container's CPU quota and a `+S` the user passed to Mutare itself. So an inherited
  # `+S` shrinks what is divided rather than being overridden or parsed.

  @typedoc "A worker BEAM's scheduler count; `:all` passes no `+S`, leaving it every scheduler."
  @type schedulers :: pos_integer() | :all

  # With nothing to go on, workers stay a small constant: each is a whole BEAM (memory measured
  # at ~1 GB on a large target), boots against the same singletons as its siblings, and — under
  # `:partition_env` — needs a database of its own.
  @max_default_workers 4

  @doc """
  Resolve the pair from what the user gave (`nil` = not given) and the scheduler `budget`.

  Whatever was given is returned untouched; a missing side is derived from the other so the
  product stays within the budget (floored — a spare core is kinder than an oversubscribed
  one), and never below one. Workers derived from a given `schedulers` keep the default's
  clamp: a lone `--schedulers 2` asks for a trim, not for as many BEAMs as the machine can
  fit — the memory, boot and database costs that clamp the default do not go away because
  the trim was named. Both at once is the way to ask for more. Resolving an already-resolved
  pair returns it unchanged.

      iex> Mutare.Options.Parallelism.resolve(nil, nil, 16)
      {4, 4}
      iex> Mutare.Options.Parallelism.resolve(8, nil, 16)
      {8, 2}
      iex> Mutare.Options.Parallelism.resolve(nil, 2, 16)
      {4, 2}
      iex> Mutare.Options.Parallelism.resolve(nil, 2, 64)
      {4, 2}
      iex> Mutare.Options.Parallelism.resolve(nil, :all, 16)
      {4, :all}
  """
  @spec resolve(pos_integer() | nil, schedulers() | nil, pos_integer()) ::
          {pos_integer(), schedulers()}
  def resolve(nil, nil, budget) do
    workers = default_workers(budget)
    {workers, share(budget, workers)}
  end

  def resolve(nil, :all, budget), do: {default_workers(budget), :all}

  def resolve(nil, schedulers, budget),
    do: {min(share(budget, schedulers), @max_default_workers), schedulers}

  def resolve(workers, nil, budget), do: {workers, share(budget, workers)}
  def resolve(workers, schedulers, _budget), do: {workers, schedulers}

  @doc """
  How many times over `runs` concurrent BEAMs of `schedulers` threads each ask for a
  `machine` of that many cores. Above 1 only for `:all` (every run takes the whole machine)
  or for counts the user chose whose product exceeds it — more workers than cores included.

      iex> Mutare.Options.Parallelism.oversubscription(4, 4, 16)
      1.0
      iex> Mutare.Options.Parallelism.oversubscription(4, :all, 16)
      4.0
  """
  @spec oversubscription(non_neg_integer(), schedulers(), pos_integer()) :: float()
  def oversubscription(runs, :all, _machine), do: runs * 1.0
  def oversubscription(runs, schedulers, machine), do: runs * schedulers / machine

  # A wider division has to promise this much more throughput to be tried, and to show it
  # to be kept: below it the gain is within what one timing of a suite can be wrong by.
  @margin 1.25

  @typedoc "What the probe measured of one whole-suite run: its time outside the tests, and in them."
  @type measured :: %{fixed_ms: non_neg_integer(), run_ms: non_neg_integer()}

  @doc """
  The division worth trying in place of the default one, or `nil`.

  The default halves the budget between workers and schedulers because a suite's tests may
  use the schedulers. Where a run is mostly what no scheduler speeds up (the boot, test
  files compiling, tests that run one at a time), the schedulers idle, and as many workers
  as the clamp allows, each trimmed further, get through more runs.

  `workers` × `schedulers` is the default division, under which `measured` was taken;
  `runs` is how many mutant runs there are. The prediction charges the tests in full for
  every scheduler they lose, so it errs against the change. `nil` unless the wider division
  is predicted to get through `#{@margin}` times the runs, and to save, on what every run
  pays outside its tests, more than trying it costs. The trial is the coverage probe once more,
  with no mutant, under the returned `schedulers`; `cap_ms` is the time past which it has
  not shown the gain.

      iex> Mutare.Options.Parallelism.wider(2, 2, 4, %{fixed_ms: 500, run_ms: 50}, 100)
      %{workers: 4, schedulers: 1, cap_ms: 880}
      iex> Mutare.Options.Parallelism.wider(2, 2, 4, %{fixed_ms: 500, run_ms: 5_000}, 100)
      nil
      iex> Mutare.Options.Parallelism.wider(2, 2, 4, %{fixed_ms: 500, run_ms: 50}, 3)
      nil
      iex> Mutare.Options.Parallelism.wider(4, 4, 16, %{fixed_ms: 500, run_ms: 50}, 100)
      nil
  """
  @spec wider(pos_integer(), pos_integer(), pos_integer(), measured(), non_neg_integer()) ::
          %{workers: pos_integer(), schedulers: pos_integer(), cap_ms: pos_integer()} | nil
  def wider(workers, schedulers, budget, %{fixed_ms: fixed, run_ms: run}, runs)
      when is_integer(schedulers) do
    wide = min(budget, @max_default_workers)
    trim = share(budget, wide)
    now = fixed + run
    then_ = fixed + run * schedulers / trim

    with true <- wide > workers and now > 0,
         gain = wide / then_ / (workers / now),
         true <- gain >= @margin,
         true <- runs * fixed / workers * (1 - 1 / gain) > then_ do
      %{workers: wide, schedulers: trim, cap_ms: max(trunc(now * wide / (workers * @margin)), 1)}
    else
      false -> nil
    end
  end

  defp default_workers(budget), do: budget |> div(2) |> min(@max_default_workers) |> max(1)

  defp share(budget, parts), do: budget |> div(parts) |> max(1)
end
