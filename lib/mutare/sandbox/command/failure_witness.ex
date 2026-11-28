defmodule Mutare.Sandbox.Command.FailureWitness do
  @moduledoc """
  Record, from inside a mutant's `mix test`, that one of its tests failed — evidence the
  exit code can lose — or that one ran.

  `--exit-status` (`Mutare.Sandbox.Command.Exit.failure/0`) is Mix's verdict on a
  suite that ran to its end. A run that crashes *after* a test failed never reaches that
  verdict: ExUnit stops its formatters after reading its statistics, and a formatter that
  crashed on the failure — ExUnit's own CLI formatter raises printing an assertion message
  that is not valid UTF-8 — takes the run down with it, so `mix test` exits `1`. The
  failure report would have been printed by the formatter that died, so the output holds
  none either. Without a witness such a run is a harness error, though the mutation was
  detected.

  So the test bootstrap adds one more formatter (`install_ast/0`, rendered by
  `Mutare.Sandbox` after the user's helper, so after its `ExUnit.start/1`). It counts a
  failure exactly where `ExUnit.RunnerStats` does — a finished test in state `:failed` or
  `:invalid`, or a test that passed in a module whose `setup_all` or `on_exit` then
  failed — and on the first one writes `failed` to the file `env/0` names, before handling
  another event. A test that passes writes `ran` there first, unless a failure has. The
  formatter creates the file when it starts, holding `none`, unless an earlier suite of the
  same run (an umbrella's other app) already did — then it starts from what that suite
  wrote, so a failure there stays final across the run.
  `Mutare.Sandbox.Command.timed_test/4` chooses that path per run (`fresh_path/0`), arms it
  through the `:failure_witness` run option of `Mutare.Sandbox.Command.Invocation`, and reads
  it back with `take/1`.

  The bootstrap also registers an `ExUnit.after_suite/1` callback, which writes the same marks
  from the suite's own statistics. ExUnit calls it once the formatters have stopped, so it adds
  nothing to what the formatter wrote. It is there for a run that has no such formatter:
  `mix test --formatter` replaces the list the helper configured, and a project's `test` alias
  may pass it. That run has no witness to a failure before a crash, but the callback, which no
  option displaces, still says whether a test ran.

  ## What the evidence proves

  Formatters receive events as casts, so the witness races whatever ends the run abnormally:
  the VM can halt before the file is written. A `failed` file proves a test failed; a
  missing or incomplete one proves nothing about a run that crashed. A halt during a
  write can leave an empty or partial marker, which `take/1` treats as absent evidence.
  `Mutare.Sandbox.Command.outcome/3` therefore reads a failure only to refine the
  harness-error bucket into a kill.

  A run that exits `0` did not end abnormally: ExUnit stops each formatter, synchronously,
  after it has handled every event of the suite, and then calls the after-suite callback,
  before `mix test` returns. So after exit `0` the file is complete, and one still holding
  `none` proves that no test ran — every selected test was excluded, or none matched. Such a
  run reached no verdict (`:no_test_ran`): a mutant survives only tests that ran. A missing
  file proves nothing even then: no suite ran at all (a run with no test bootstrap).

  The snippet appends to the formatters the user's helper configured, and is inert unless
  `env/0` is set, so a manual `mix test` in a kept sandbox is unaffected.
  """

  @env "MUTARE_FAILURE_WITNESS"
  # The formatter module the snippet defines in the target's test VM — an Erlang-style
  # atom, so it cannot collide with a target's own module.
  @formatter :mutare_failure_witness

  @typedoc """
  What a run's witness file says: `:test_failed` when a test failed, `:test_ran` when one
  passed and none failed, `:no_test` when a suite started and no test finished in it, and
  `:none` when there is no complete marker — no evidence either way (see the moduledoc).
  """
  @type t :: :test_failed | :test_ran | :no_test | :none

  @doc "Env var naming the absolute path the witness creates when a test fails."
  @spec env() :: String.t()
  def env, do: @env

  @doc """
  A path no other run uses, outside the sandbox (so neither mode's materialisation ever
  sees it). Unique across concurrent Mutare processes by the OS pid, within one by the
  integer.
  """
  @spec fresh_path() :: Path.t()
  def fresh_path do
    Path.join(
      System.tmp_dir!(),
      "mutare_failure_witness_#{System.pid()}_#{System.unique_integer([:positive])}"
    )
  end

  @doc "Read the witness at `path` and remove it."
  @spec take(Path.t()) :: t()
  def take(path) do
    witness =
      case File.read(path) do
        {:ok, "failed"} -> :test_failed
        {:ok, "ran"} -> :test_ran
        {:ok, "none"} -> :no_test
        {:ok, _incomplete} -> :none
        {:error, :enoent} -> :none
      end

    File.rm(path)
    witness
  end

  @doc """
  The dependency-free snippet that defines the witness formatter (once per VM: an umbrella
  evaluates every app's helper in one), appends it to ExUnit's formatters, and registers its
  after-suite callback.
  """
  @spec install_ast() :: Macro.t()
  def install_ast do
    env = @env
    formatter = @formatter

    quote do
      case System.get_env(unquote(env)) do
        nil ->
          :ok

        "" ->
          :ok

        _armed ->
          unless Code.ensure_loaded?(unquote(formatter)) do
            defmodule unquote(formatter) do
              @moduledoc false
              use GenServer

              # The state is the path and what it holds so far: `:none`, `:ran` or
              # `:failed`. A failure is final; a pass is written once.
              # The file says the formatter started; an earlier suite of the run (an
              # umbrella's other app) may have written to it already, so never overwrite
              # it, and start from what it holds — a later suite's pass must not replace
              # an earlier suite's failure.
              @impl true
              def init(_opts), do: {:ok, start()}

              # What the suite's statistics say, for a run whose formatters were replaced
              # after the helper (`mix test --formatter`): ExUnit calls this once they have
              # stopped, whatever they were. In a run this formatter witnessed, the file
              # already says as much. An umbrella's later helper registers it again, and
              # each call then repeats the last.
              def after_suite(%{
                    total: total,
                    failures: failures,
                    excluded: excluded,
                    skipped: skipped
                  }) do
                state = start()

                cond do
                  failures > 0 -> witness(state, :failed)
                  total - failures - excluded - skipped > 0 -> witness(state, :ran)
                  true -> :ok
                end

                :ok
              end

              defp start do
                path = System.fetch_env!(unquote(env))
                _ = File.write(path, "none", [:exclusive])

                seen =
                  case File.read(path) do
                    {:ok, "failed"} -> :failed
                    {:ok, "ran"} -> :ran
                    _none -> :none
                  end

                {path, seen}
              end

              # `ExUnit.RunnerStats`' failure count, read off the same two events.
              @impl true
              def handle_cast({:test_finished, %{state: {tag, _}}}, state)
                  when tag in [:failed, :invalid],
                  do: witness(state, :failed)

              def handle_cast({:test_finished, %{state: nil}}, state),
                do: witness(state, :ran)

              def handle_cast({:module_finished, %{state: {:failed, _}, tests: tests}}, state) do
                if Enum.any?(tests, &is_nil(&1.state)),
                  do: witness(state, :failed),
                  else: {:noreply, state}
              end

              def handle_cast(_event, state), do: {:noreply, state}

              # Never `File.write!`: a formatter that raises ends the run at ExUnit's
              # teardown — the very failure this witness exists to see past.
              defp witness({_path, :failed} = state, _mark), do: {:noreply, state}
              defp witness({_path, :ran} = state, :ran), do: {:noreply, state}

              defp witness({path, _seen}, mark) do
                _ = File.write(path, Atom.to_string(mark))
                {:noreply, {path, mark}}
              end
            end
          end

          formatters = Keyword.get(ExUnit.configuration(), :formatters, [])

          ExUnit.configure(formatters: Enum.uniq(formatters ++ [unquote(formatter)]))
          ExUnit.after_suite(&unquote(formatter).after_suite/1)
      end
    end
  end
end
