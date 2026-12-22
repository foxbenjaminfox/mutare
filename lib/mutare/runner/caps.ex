defmodule Mutare.Runner.Caps do
  @moduledoc false
  # The wall-clock cap of each mutant run: the run's own (`Mutare.Runner`'s, scaled from
  # the whole suite's time), or, for a run that names test files, one scaled from what the
  # probe saw those files take (NOTES "A run's cap is its selection's").
  #
  # A mutant's run is a part of the suite, and the whole suite's time says little of a
  # part: under a cap scaled from it a mutant that hangs in a one-second selection of a
  # one-minute suite waits three minutes to be called a hang, and three more to be
  # confirmed one. So where the probe timed the test modules of every file a selection
  # names (`Mutare.Coverage`'s `times`), the cap is scaled, by the same factor and above the
  # same floor, from an estimate of that run alone:
  #
  #     (probe's wall time − the time ExUnit spent running tests) + Σ the files' module times
  #
  # The first term is everything a run does but run tests — boot, the application's start,
  # loading test files (all of them, there; a part of them, here), the dump — and the
  # second is the selected modules run one after another, each timed beside whatever the
  # suite ran at once with it. Both err long. A `:tests` selection is estimated as its
  # files run whole. Never above the run's cap: a part runs no longer than the whole.
  #
  # An estimate can still be short: a file's first test may pay for what another file's
  # paid for in the suite (a cache, a lazily started service), and a module defined by a
  # script its test file loads is timed under that script. So a selection's cap is believed
  # only as far as the selection fits it with no mutant active. A run that overruns a
  # selection's cap asks (`fits?/3`, once per invocation, `Mutare.Runner.MutantRun` makes the
  # run); a selection that does not fit is run under the run's cap from then on
  # (`loosen/2`), which is what every selection had before. A control that reaches no
  # verdict has not shown the selection to fit, and it is loose too. An estimate too short
  # therefore costs time, and no verdict.
  #
  # The answers live in an ETS table the runner owns, as `Mutare.Runner.StageCheck`'s do.
  # Two mutants may ask about one selection at once; both controls run, and where they
  # disagree the selection is loose, the direction that only costs time.

  alias Mutare.TestSelection

  @typedoc """
  What a selection's cap is scaled from: the time, in ms, of a run that runs no test
  (`fixed_ms`), each test file's time, the factor (`:timeout_multiplier`, times the
  contention) and the floor (`:min_timeout`).
  """
  @type estimate :: %{
          fixed_ms: non_neg_integer(),
          files: %{Path.t() => non_neg_integer()},
          factor: number(),
          floor: pos_integer()
        }

  @type t :: %__MODULE__{run: pos_integer(), estimate: estimate() | nil, fits: :ets.table()}
  @enforce_keys [:run, :estimate, :fits]
  defstruct @enforce_keys

  @doc """
  The caps of a run whose own cap is `run` ms. With no `estimate`, every selection gets
  `run`. Owned by the calling process until `stop/1`.
  """
  @spec new(pos_integer(), estimate() | nil) :: t()
  def new(run, estimate \\ nil) when is_integer(run) and run > 0 do
    %__MODULE__{
      run: run,
      estimate: estimate,
      fits: :ets.new(__MODULE__, [:set, :public, read_concurrency: true])
    }
  end

  @doc "Discard `caps`' answers."
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{fits: fits}) do
    :ets.delete(fits)
    :ok
  end

  @doc """
  What selections' caps are scaled from, given the probe's wall time and its times
  (`t:Mutare.Coverage.times/0`), or `nil` where the probe timed nothing. Pure.
  """
  @spec estimate(non_neg_integer(), Mutare.Coverage.times() | nil, number(), pos_integer()) ::
          estimate() | nil
  def estimate(_probe_ms, nil, _factor, _floor), do: nil

  def estimate(probe_ms, %{files: files, run_ms: run_ms}, factor, floor),
    do: %{fixed_ms: max(probe_ms - run_ms, 0), files: files, factor: factor, floor: floor}

  @doc """
  The cap `selection` runs under: its own (`selection_cap/2`), at most the run's, unless
  it has been found not to fit it; else the run's.
  """
  @spec cap(t(), TestSelection.runnable()) :: pos_integer()
  def cap(%__MODULE__{run: run} = caps, selection) do
    case selection_cap(caps.estimate, selection) do
      ms when is_integer(ms) and ms < run -> if loose?(caps, selection), do: run, else: ms
      _none_or_longer -> run
    end
  end

  @doc """
  Every cap `selection` may have run under in this run, whatever has been found of its fit
  since: its own, where it has one below the run's, and the run's.
  """
  @spec possible(t(), TestSelection.runnable()) :: nonempty_list(pos_integer())
  def possible(%__MODULE__{run: run} = caps, selection) do
    case selection_cap(caps.estimate, selection) do
      ms when is_integer(ms) and ms < run -> [ms, run]
      _none_or_longer -> [run]
    end
  end

  @doc """
  The cap scaled from `estimate` for `selection` alone, or `nil` where there is none: no
  estimate, a selection that names no file, or a file the probe did not time. Pure.
  """
  @spec selection_cap(estimate() | nil, TestSelection.runnable()) :: pos_integer() | nil
  def selection_cap(nil, _selection), do: nil

  def selection_cap(estimate, {:files, [_ | _] = files}), do: files_cap(estimate, files)

  def selection_cap(estimate, {:tests, [_ | _] = files, _names}), do: files_cap(estimate, files)
  def selection_cap(_estimate, _broad), do: nil

  defp files_cap(%{fixed_ms: fixed, files: times, factor: factor, floor: floor}, files) do
    Enum.reduce_while(files, fixed, fn file, ms ->
      case times do
        %{^file => file_ms} -> {:cont, ms + file_ms}
        _untimed -> {:halt, nil}
      end
    end)
    |> case do
      nil -> nil
      ms -> max(round(ms * factor), floor)
    end
  end

  @doc """
  Whether `selection` fits its own cap with no mutant active: the recorded answer, else
  `check`'s, recorded. A selection that does not is loose from then on.
  """
  @spec fits?(t(), TestSelection.runnable(), (-> boolean())) :: boolean()
  def fits?(%__MODULE__{fits: fits} = caps, selection, check) do
    key = TestSelection.invocation_key(selection)

    case :ets.lookup(fits, key) do
      [{^key, answer}] ->
        answer

      [] ->
        if check.() do
          :ets.insert_new(fits, {key, true}) or :ets.lookup_element(fits, key, 2)
        else
          loosen(caps, selection)
          false
        end
    end
  end

  @doc "Record that `selection` does not fit its own cap: it runs under the run's from now on."
  @spec loosen(t(), TestSelection.runnable()) :: :ok
  def loosen(%__MODULE__{fits: fits}, selection) do
    :ets.insert(fits, {TestSelection.invocation_key(selection), false})
    :ok
  end

  defp loose?(%__MODULE__{fits: fits}, selection) do
    key = TestSelection.invocation_key(selection)
    :ets.lookup(fits, key) == [{key, false}]
  end
end
