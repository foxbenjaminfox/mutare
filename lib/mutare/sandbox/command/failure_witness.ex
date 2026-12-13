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
  failed — and on the first one writes `failed` to a marker in the directory `env/0` names,
  before handling another event. A test that passes writes `ran` there first, unless a
  failure has. The formatter creates the marker when it starts, holding `none`, unless an
  earlier suite of the same run (an umbrella's other app) already did — then it starts from
  what that suite wrote, so a failure there stays final across the run. Beside it, the
  formatter keeps a census (`census/1`): each test module the run started, and each test
  whose body ran. `Mutare.Sandbox.Command.timed_test/4` arms it with the
  run's private directory (`Mutare.Sandbox.Command.RunDir`) through the `:failure_witness` run
  option of `Mutare.Sandbox.Command.Invocation`, and reads it back with `take/1` and
  `census/1`.

  The bootstrap also registers an `ExUnit.after_suite/1` callback, which writes the same marks
  from the suite's own statistics. ExUnit calls it once the formatters have stopped, so in a
  suite the formatter witnessed it adds nothing to the marker. It is there for a run that has
  no such formatter: `mix test --formatter` replaces the list the helper configured, and a
  project's `test` alias may pass it. That run has no witness to a failure before a crash, but
  the callback, which no option displaces, still says whether a test ran.

  The callback also notes whether the formatter witnessed the suite it follows: an umbrella
  runs one suite per app, and an alias may displace the formatter in one of them only. The
  census then holds part of what the run ran, and is no census (`census/1`'s `:unknown`). A
  suite Mix matched no test file for runs with no formatter at all, by Mix's own doing.
  Nothing was displaced there, so it counts as witnessed: it ran nothing.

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

  @doc """
  Env var naming the run's private directory (`Mutare.Sandbox.Command.RunDir`), where the
  witness keeps its marker and its census.
  """
  @spec env() :: String.t()
  def env, do: @env

  # The files the witness keeps in the run's directory. Spelled once here, and read by the
  # snippet in the target's VM.
  @marker "failure_witness"
  @modules_census "modules_started"
  @tests_census "tests_ran"
  @suites "witnessed_suites"

  @typedoc """
  What a run ran, by its witness: the test `modules` it started, and the `tests` whose bodies
  ran, each by module and name (`t:Mutare.TestSelection.test_id/0`). `:unknown` when the
  witness did not see every suite of the run, or saw none.

  Modules and names are what the probe attributed coverage to (`Mutare.Coverage`'s
  `test_names` and `test_modules`), so the two are joined on them and on nothing else. A
  test file's path is spelled by whoever asks — ExUnit, the compiler, Mix's arguments, the
  sandbox through a symlink or not — and a census keyed by it has to reconcile the
  spellings (NOTES "What a run ran is its census, not its arguments").
  """
  @type census ::
          %{modules: MapSet.t(String.t()), tests: MapSet.t(Mutare.TestSelection.test_id())}
          | :unknown

  @doc "Read the marker the witness left in `run_dir`, and remove it."
  @spec take(Path.t()) :: t()
  def take(run_dir) do
    path = Path.join(run_dir, @marker)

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
  What the run in `run_dir` ran (`t:census/0`). To be read after a clean exit only, when the
  witness has written all it will.

  The formatter lists every test module whose run ExUnit announces. ExUnit announces each
  module before it filters its tests, so a module whose tests were all excluded is listed
  too — its file was loaded — and one in a file Mix never required is not. Mix decides what
  a list of paths runs: a `test` alias passing `--partitions` runs a slice of it, and the
  modules say which.

  A test is listed as run when it finishes passed or failed: its body ran. One excluded or
  skipped is not, nor one invalidated by its module's failed `setup_all`. A run's filters do
  not say which tests it ran: a name the coverage probe recorded may match no test now, while
  another name of the selection still does. Each test is written on a line of its own, its
  module and its name in Base64, since a name may hold a newline.
  """
  @spec census(Path.t()) :: census()
  def census(run_dir) do
    with {:ok, suites} <- File.read(Path.join(run_dir, @suites)),
         [_ | _] = marks <- lines(suites),
         true <- Enum.all?(marks, &(&1 == "+")),
         {:ok, modules} <- File.read(Path.join(run_dir, @modules_census)),
         {:ok, tests} <- File.read(Path.join(run_dir, @tests_census)) do
      %{
        modules: MapSet.new(lines(modules), &Base.decode64!/1),
        tests:
          MapSet.new(lines(tests), fn line ->
            [mod, name] = String.split(line, "\t")
            {Base.decode64!(mod), Base.decode64!(name)}
          end)
      }
    else
      _unwitnessed -> :unknown
    end
  end

  defp lines(data), do: String.split(data, "\n", trim: true)

  @doc """
  Remove the marker and the census from `run_dir`, so the next run there starts its own: a run
  made again after a red attempt must not take what that attempt ran for its own.
  """
  @spec clear(Path.t()) :: :ok
  def clear(run_dir) do
    for name <- [@marker, @modules_census, @tests_census, @suites],
        do: File.rm(Path.join(run_dir, name))

    :ok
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

              # The marker spans umbrella apps. The census only serves a clean exit,
              # so each formatter buffers its suite and appends it in one batch.
              @impl true
              def init(_opts) do
                :persistent_term.put({__MODULE__, :participated}, true)
                {:ok, %{marker: start(), modules: [], tests: []}}
              end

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
                # Mix runs a suite it matched no test file for with no formatter at all, so
                # that the after-suite callbacks still fire. Nothing was displaced there, and
                # nothing ran: the empty census is the whole of what the app ran. A suite
                # that counted a test had its formatters taken some other way.
                witnessed? =
                  :persistent_term.get({__MODULE__, :participated}, false) or
                    (total == 0 and Application.get_env(:ex_unit, :formatters) == [])

                mark = if witnessed?, do: "+\n", else: "-\n"
                _ = File.write(census(unquote(@suites)), mark, [:append])

                state = start()

                cond do
                  failures > 0 -> witness(state, :failed)
                  total - failures - excluded - skipped > 0 -> witness(state, :ran)
                  true -> :ok
                end

                :ok
              end

              defp start do
                path = Path.join(System.fetch_env!(unquote(env)), unquote(@marker))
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
              def handle_cast({:test_finished, %{state: {:failed, _}} = test}, state) do
                {:noreply, record_test(mark(state, :failed), test)}
              end

              def handle_cast({:test_finished, %{state: {:invalid, _}}}, state),
                do: {:noreply, mark(state, :failed)}

              def handle_cast({:test_finished, %{state: nil} = test}, state),
                do: {:noreply, record_test(mark(state, :ran), test)}

              def handle_cast({:module_finished, %{state: {:failed, _}, tests: tests}}, state) do
                if Enum.any?(tests, &is_nil(&1.state)),
                  do: {:noreply, mark(state, :failed)},
                  else: {:noreply, state}
              end

              def handle_cast({:module_started, %{name: mod}}, state),
                do: {:noreply, %{state | modules: [[encode(mod), "\n"] | state.modules]}}

              def handle_cast({:suite_finished, _times}, state) do
                _ = File.write(census(unquote(@modules_census)), state.modules, [:append])
                _ = File.write(census(unquote(@tests_census)), state.tests, [:append])
                {:noreply, %{state | modules: [], tests: []}}
              end

              def handle_cast(_event, state), do: {:noreply, state}

              defp record_test(state, %{module: mod, name: name}) do
                line = [encode(mod), "\t", encode(name), "\n"]
                %{state | tests: [line | state.tests]}
              end

              defp encode(atom), do: Base.encode64(Atom.to_string(atom))

              defp mark(state, mark), do: %{state | marker: witness(state.marker, mark)}

              defp census(name), do: Path.join(System.fetch_env!(unquote(env)), name)

              # Never `File.write!`: a formatter that raises ends the run at ExUnit's
              # teardown — the very failure this witness exists to see past.
              defp witness({_path, :failed} = state, _mark), do: state
              defp witness({_path, :ran} = state, :ran), do: state

              defp witness({path, _seen}, mark) do
                _ = File.write(path, Atom.to_string(mark))
                {path, mark}
              end
            end
          end

          # Each app evaluates its helper before ExUnit starts that suite's formatters.
          :persistent_term.put({unquote(formatter), :participated}, false)
          formatters = Keyword.get(ExUnit.configuration(), :formatters, [])

          ExUnit.configure(formatters: Enum.uniq(formatters ++ [unquote(formatter)]))
          ExUnit.after_suite(&unquote(formatter).after_suite/1)
      end
    end
  end
end
