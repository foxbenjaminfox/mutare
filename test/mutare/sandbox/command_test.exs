defmodule Mutare.Sandbox.CommandTest do
  use ExUnit.Case, async: true

  # A single app's default layout: the decoder's test paths, keyed by the app's directory.
  @test_paths %{"." => ["test"]}

  alias Mutare.Sandbox.Command
  alias Mutare.Sandbox.Command.Exit

  @tag :tmp_dir
  test "timed_test/4 rejects legacy run options in place of the test paths before launching Mix",
       %{tmp_dir: sandbox} do
    for opts <- [[], [cap: 1000], [max_heap_mb: 128, partition: [{"MIX_TEST_PARTITION", "1"}]]] do
      assert %FunctionClauseError{module: Command, function: :timed_test} =
               assert_raise(FunctionClauseError, fn ->
                 Command.timed_test(sandbox, :suite, 1, opts)
               end)
    end
  end

  test "timeout exit code constant" do
    assert Exit.timeout() == 124
  end

  test "failure exit is distinct from the codes a harness failure can produce" do
    assert Exit.failure() == 101
    # 0 = success, 1 = mix/compile failure, 2 = ExUnit default, 124 = timeout.
    refute Exit.failure() in [0, 1, 2, Exit.timeout()]
  end

  describe "Exit.success?/1 is the single home for \"0 means success\"" do
    test "0 is the only success code" do
      assert Exit.success?(0)
    end

    test "every other exit code is not success" do
      for status <- [1, 2, 3, Exit.failure(), Exit.timeout(), 137, 255] do
        refute Exit.success?(status), "exit #{status} must not read as success"
      end
    end

    test "agrees with decode/1 on the pass code" do
      # The two readings of exit 0 must never drift apart.
      assert Exit.success?(0) == (Exit.decode(0) == :passed)
    end
  end

  describe "Exit.decode/1 decodes the exit-code contract" do
    test "0 is a pass (the mutation survived)" do
      assert Exit.decode(0) == :passed
    end

    test "the forced failure exit is a clean test failure (a kill)" do
      assert Exit.decode(Exit.failure()) == :failed
    end

    test "the watcher's exit code is a timeout" do
      assert Exit.decode(Exit.timeout()) == :timeout
    end

    test "an OS SIGKILL (128 + 9, the OOM killer's signature) is :sigkilled" do
      # A harness error by verdict, but decoded distinctly so the runner never
      # retries it — a likely-OOM mutant re-detonates on a back-to-back re-run.
      assert Exit.decode(Exit.sigkill()) == :sigkilled
      assert Exit.sigkill() == 137
    end

    test "every other exit code is a harness error, never a kill" do
      # 1 = compile error / missing dep / broken helper; 2 = ExUnit default were
      # --exit-status ever dropped; 139 = 128 + SIGSEGV. None is a kill.
      for status <- [1, 2, 3, 127, 139, 255] do
        assert Exit.decode(status) == :harness_error,
               "exit #{status} must not be miscounted as a kill"
      end
    end
  end

  describe "outcome/6 refines a harness error with the failure witness" do
    @crash """
    ** (EXIT from #PID<0.99.0>) exited in: GenServer.stop(#PID<0.175.0>, :normal, :infinity)
        ** (EXIT) an exception was raised:
            ** (ArgumentError) argument error
                (ex_unit 1.19.6) lib/ex_unit/cli_formatter.ex:134: ExUnit.CLIFormatter.handle_cast/2
    """

    test "a witnessed failure in a run that exited off the contract is a kill" do
      assert Command.outcome(1, @crash, :test_failed, @test_paths) == :failed_then_crashed
      assert Command.outcome(1, @crash, :none, @test_paths) == :harness_error
    end

    test "a witnessed failure outranks every output refinement" do
      # A test failed: that is the verdict, whatever the output says happened afterwards.
      for output <- [
            "** (Mix) Could not start application shop: exited in: " <>
              "Shop.Application.start(:normal, [])\n",
            "== Compilation error in file test/a_test.exs ==\n",
            "Slogan: Runtime terminating during boot ({badarg,[{io,put_chars,[standard_error,"
          ] do
        assert Command.outcome(1, output, :test_failed, @test_paths) == :failed_then_crashed
      end
    end

    test "the witness never changes a decoded code" do
      # Exit 0 with a witness cannot happen under `mix test`, and the other codes already
      # carry their verdict; a SIGKILL stays unretried rather than rerun as a kill.
      for {status, decoded} <- [
            {0, :passed},
            {Exit.failure(), :failed},
            {Exit.timeout(), :timeout},
            {Exit.sigkill(), :sigkilled}
          ] do
        assert Command.outcome(status, @crash, :test_failed, @test_paths) == decoded
      end
    end
  end

  describe "a clean exit" do
    test "is a pass unless a witness that started saw no test run" do
      assert Command.outcome(0, "", :test_ran, @test_paths) == :passed
      assert Command.outcome(0, "", :no_test, @test_paths) == :no_test_ran
      # A pass that did not load every selected file stands for none of them; a kill stands.
      assert Command.outcome(0, "", :test_ran, @test_paths, nil, false) == :selection_unrun
      assert Command.outcome(0, "", :no_test, @test_paths, nil, false) == :no_test_ran

      assert Command.outcome(Exit.failure(), "", :test_failed, @test_paths, nil, false) ==
               :failed

      # No witness file: the formatter never started, which is no evidence either way.
      assert Command.outcome(0, "", :none, @test_paths) == :passed
    end
  end

  describe "RunDir.with_dir/1" do
    alias Mutare.Sandbox.Command.RunDir

    test "hands each run a distinct directory only its user can use, removed after it" do
      {first, second} =
        RunDir.with_dir(fn first ->
          File.write!(Path.join(first, "left behind"), "")
          assert %File.Stat{type: :directory, mode: mode} = File.lstat!(first)
          assert Bitwise.band(mode, 0o777) == 0o700
          {first, RunDir.with_dir(& &1)}
        end)

      refute first == second
      refute File.exists?(first)
      refute File.exists?(second)
    end

    test "is removed when the run raises" do
      test = self()

      assert_raise RuntimeError, fn ->
        RunDir.with_dir(fn dir ->
          send(test, {:dir, dir})
          raise "boom"
        end)
      end

      assert_received {:dir, dir}
      refute File.exists?(dir)
    end
  end

  describe "ran_selection?/3" do
    alias Mutare.Sandbox.Command.FailureWitness

    @describetag :tmp_dir

    # A census in which each of `modules` ran each of `names`.
    defp census(modules, names) do
      %{
        modules: MapSet.new(modules),
        tests: for(mod <- modules, name <- names, into: MapSet.new(), do: {mod, name})
      }
    end

    defp write_census(dir, suites, modules, tests) do
      File.write!(Path.join(dir, "witnessed_suites"), Enum.map(suites, &[&1, "\n"]))

      File.write!(
        Path.join(dir, "modules_started"),
        Enum.map(modules, &[Base.encode64(&1), "\n"])
      )

      File.write!(
        Path.join(dir, "tests_ran"),
        Enum.map(tests, fn {mod, name} ->
          [Base.encode64(mod), "\t", Base.encode64(name), "\n"]
        end)
      )
    end

    test "reads the census the witness formatter keeps", %{tmp_dir: tmp_dir} do
      assert FailureWitness.census(tmp_dir) == :unknown

      tests = [{"Elixir.ATest", "test x\ny"}]
      write_census(tmp_dir, ["+", "+"], ["Elixir.ATest", "Elixir.BTest"], tests)

      assert FailureWitness.census(tmp_dir) == %{
               modules: MapSet.new(["Elixir.ATest", "Elixir.BTest"]),
               tests: MapSet.new(tests)
             }
    end

    test "a suite the witness did not see leaves no census", %{tmp_dir: tmp_dir} do
      # An umbrella app whose alias replaced the formatters: what the other apps ran is not
      # what the run ran.
      write_census(tmp_dir, ["+", "-"], ["Elixir.ATest"], [])
      assert FailureWitness.census(tmp_dir) == :unknown

      # No suite finished at all.
      write_census(tmp_dir, [], [], [])
      assert FailureWitness.census(tmp_dir) == :unknown
    end

    test "a cleared directory holds no census, and no marker", %{tmp_dir: tmp_dir} do
      for name <- ["modules_started", "tests_ran", "failure_witness", "witnessed_suites"],
          do: File.write!(Path.join(tmp_dir, name), "")

      assert FailureWitness.clear(tmp_dir) == :ok
      assert FailureWitness.census(tmp_dir) == :unknown
      assert FailureWitness.take(tmp_dir) == :none
      assert File.ls!(tmp_dir) == []
    end

    @modules %{
      "test/a_test.exs" => MapSet.new(["Elixir.ATest"]),
      "test/b_test.exs" => MapSet.new(["Elixir.BTest", "Elixir.BOtherTest"])
    }

    test "asks that every test module of every selected file started" do
      ran_a = census(["Elixir.ATest"], ["test x"])

      assert Command.ran_selection?({:files, ["test/a_test.exs"]}, @modules, ran_a)

      refute Command.ran_selection?(
               {:files, ["test/a_test.exs", "test/b_test.exs"]},
               @modules,
               ran_a
             )

      refute Command.ran_selection?({:files, ["test/a_test.exs"]}, @modules, census([], []))

      # Both of `b`'s modules, not one of them.
      one_of_b = census(["Elixir.BTest"], [])
      refute Command.ran_selection?({:files, ["test/b_test.exs"]}, @modules, one_of_b)

      both_of_b = census(["Elixir.BTest", "Elixir.BOtherTest"], [])
      assert Command.ran_selection?({:files, ["test/b_test.exs"]}, @modules, both_of_b)
    end

    test "a caller with no probe asks for no file's modules" do
      assert Command.ran_selection?({:files, ["test/a_test.exs"]}, nil, census([], []))

      # Its named tests are still asked for.
      selection = {:tests, ["test/a_test.exs"], ["test x"]}
      refute Command.ran_selection?(selection, nil, census(["Elixir.ATest"], []))
      assert Command.ran_selection?(selection, nil, census(["Elixir.ATest"], ["test x"]))
    end

    test "a selected file the probe's modules lack raises: it is not a file of no modules" do
      for modules <- [@modules, %{}] do
        assert_raise KeyError, fn ->
          Command.ran_selection?({:files, ["test/c_test.exs"]}, modules, census([], []))
        end
      end

      # Without a census nothing is asked, of any file.
      assert Command.ran_selection?({:files, ["test/c_test.exs"]}, @modules, :unknown)
    end

    test "Mix decides what a whole run is, and without a census nothing can be told" do
      assert Command.ran_selection?(:suite, @modules, census([], []))
      assert Command.ran_selection?({:app, ["apps/a"]}, @modules, census([], []))
      assert Command.ran_selection?({:files, ["test/b_test.exs"]}, @modules, :unknown)

      selection = {:tests, ["test/a_test.exs"], ["test x", "test y"]}
      assert Command.ran_selection?(selection, @modules, :unknown)
    end

    test "asks that a test of every selected name ran" do
      selection = {:tests, ["test/a_test.exs"], ["test x", "test y"]}

      refute Command.ran_selection?(selection, @modules, census(["Elixir.ATest"], ["test x"]))

      all = census(["Elixir.ATest"], ["test x", "test y", "test z"])
      assert Command.ran_selection?(selection, @modules, all)
    end

    test "a covering test is the test of its own module" do
      [a, b] = ["test/a_test.exs", "test/b_test.exs"]

      selection =
        Mutare.TestSelection.covering_tests([
          {a, [{"Elixir.ATest", "test shared"}]},
          {b, [{"Elixir.BTest", "test shared"}]}
        ])

      started = MapSet.new(["Elixir.ATest", "Elixir.BTest", "Elixir.BOtherTest"])

      both = %{
        modules: started,
        tests: MapSet.new([{"Elixir.ATest", "test shared"}, {"Elixir.BTest", "test shared"}])
      }

      assert Command.ran_selection?(selection, @modules, both)

      # `BTest`'s test was renamed: `ATest`'s of that name does not stand for it, nor does
      # the one in another module of the same file.
      renamed = %{
        modules: started,
        tests: MapSet.new([{"Elixir.ATest", "test shared"}, {"Elixir.BOtherTest", "test shared"}])
      }

      refute Command.ran_selection?(selection, @modules, renamed)
    end
  end

  describe "FailureWitness.take/1" do
    alias Mutare.Sandbox.Command.FailureWitness

    @tag :tmp_dir
    test "reports and removes a witness file, and reports :none when there is none", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "failure_witness")
      assert FailureWitness.take(tmp_dir) == :none

      File.write!(path, "failed")
      assert FailureWitness.take(tmp_dir) == :test_failed
      refute File.exists?(path)

      File.write!(path, "ran")
      assert FailureWitness.take(tmp_dir) == :test_ran
      refute File.exists?(path)

      File.write!(path, "none")
      assert FailureWitness.take(tmp_dir) == :no_test
      refute File.exists?(path)
    end

    @tag :tmp_dir
    test "interrupted markers are absent evidence and leave the exit classification intact", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "failure_witness")

      for marker <- ["", "f", "faile", "r", "ra", "n", "non", "unknown"] do
        File.write!(path, marker)
        assert FailureWitness.take(tmp_dir) == :none
        refute File.exists?(path)

        for {status, outcome} <- [{1, :harness_error}, {124, :timeout}, {137, :sigkilled}] do
          assert Command.outcome(status, "", :none, @test_paths) == outcome
        end
      end
    end
  end

  describe "outcome/6 refines a harness error with the run's output" do
    # The discriminators these decode against are unit-tested in
    # `Mutare.Sandbox.Command.Output`; here we pin the *decoder* — that each
    # refinement maps to the right outcome and never overrides a real verdict.
    @test_compile_error """
    == Compilation error in file test/plug/router_test.exs ==
    ** (ArgumentError) errors were found at the given arguments:
        (plug) lib/plug/router/utils.ex:338: Plug.Router.Utils.build_path_clause/3
        test/plug/router_test.exs:26: (module)
    """

    test "a per-mutant test-suite compile failure (exit 1) is a kill, not infra" do
      # The mutation broke code that runs at the test modules' compile time, so the
      # suite can't build with it — detected. The lib compiled once at baseline, so
      # this fresh compile error can only be a re-evaluated test script.
      assert Command.outcome(1, @test_compile_error, :none, @test_paths) == :suite_compile_error
    end

    test "a real harness error (missing dep, exit 1) stays a harness error" do
      missing_dep = "Unchecked dependencies for environment test:\n* mime (Hex package)"
      assert Command.outcome(1, missing_dep, :none, @test_paths) == :harness_error
    end

    test "a lib-file compile error is not a suite compile error (fail safe)" do
      # A compile error in a lib source is unexpected (the lib compiled at
      # baseline) — treat it as infra, never silently as a kill.
      lib_error = "== Compilation error in file lib/plug/router/utils.ex ==\n** (CompileError)"
      assert Command.outcome(1, lib_error, :none, @test_paths) == :harness_error
    end

    test "output never overrides a real verdict (pass/fail/timeout win)" do
      # The refinement only applies to the otherwise-`:harness_error` case.
      assert Command.outcome(0, @test_compile_error, :test_ran, @test_paths) == :passed
      assert Command.outcome(Exit.failure(), @test_compile_error, :none, @test_paths) == :failed
      assert Command.outcome(Exit.timeout(), @test_compile_error, :none, @test_paths) == :timeout
    end

    # The BEAM prints this to stderr (merged into the captured output) and aborts
    # the node when the atom table fills — a mutation minting unbounded atoms.
    @atom_crash """
    no more index entries in atom_tab (max=1048576)

    Crash dump is being written to: erl_crash.dump...done
    """

    test "an atom-table exhaustion is a kill (resource-divergence), not infra" do
      # The VM crashed before the timeout watcher could self-halt, so it lands on a
      # generic harness exit code — exit 1, or a signal code if the abort raised one.
      assert Command.outcome(1, @atom_crash, :none, @test_paths) == :atom_exhausted
      assert Command.outcome(134, @atom_crash, :none, @test_paths) == :atom_exhausted
    end

    test "the atom banner never overrides a real verdict (pass/fail/timeout win)" do
      assert Command.outcome(0, @atom_crash, :test_ran, @test_paths) == :passed
      assert Command.outcome(Exit.failure(), @atom_crash, :none, @test_paths) == :failed
      assert Command.outcome(Exit.timeout(), @atom_crash, :none, @test_paths) == :timeout
    end

    # The emulator's self-erasing boot crash: a supervised child fails to start under
    # contention, the node tears down mid-boot, and the CLI exit-reporter's attempt to
    # print the cause recurses on a torn-down `:standard_error`, replacing the original
    # reason. The truncated slogan that reaches us still carries both markers.
    @boot_crash """
    Slogan: Runtime terminating during boot ({badarg,[{io,put_chars,[standard_error,
      [<<"** (EXIT from #PID<0.99.0>) an exception was raised:
            ** (ArgumentError) errors were found at the given arguments:
          * 1st argument: the device does not exist
                (stdlib) io.erl:98: :io.put_chars(:standard_error, [...])">>]]}]})
    """

    test "a self-erasing boot crash is a (named) harness error, not a kill" do
      # The node died before any verdict, so it lands on a generic harness exit code
      # (exit 1, or a signal code if the abort raised one). The refinement *names* the
      # cause (`:boot_failure`) so the runner can retry/message it — but it stays out
      # of the score, never charged as a kill.
      assert Command.outcome(1, @boot_crash, :none, @test_paths) == :boot_failure
      assert Command.outcome(158, @boot_crash, :none, @test_paths) == :boot_failure
    end

    # Mix stopping the run because the target's application would not start with the
    # mutation active. The suite never ran, but the mutation was detected: the
    # baseline boots the same sandbox green.
    @app_start_crash """
    ** (Mix) Could not start application shop: exited in: Shop.Application.start(:normal, [])
        ** (EXIT) an exception was raised:
            ** (RuntimeError) pool_size must be positive
    """

    test "an application that will not start with the mutation active is a kill" do
      assert Command.outcome(1, @app_start_crash, :none, @test_paths) == :app_start_failure
    end

    @config_crash """
    ** (ArithmeticError) bad argument in arithmetic expression
        (shop 0.1.0) lib/settings.ex:5: Settings.setting/0
        /tmp/sandbox/config/runtime.exs:2: (file)
        (stdlib 5.2.3.6) erl_eval.erl:750: :erl_eval.do_apply/7
        (stdlib 5.2.3.6) erl_eval.erl:1026: :erl_eval.expr_list/7
        (stdlib 5.2.3.6) erl_eval.erl:292: :erl_eval.expr/6
        (stdlib 5.2.3.6) erl_eval.erl:282: :erl_eval.expr/6
    """

    test "a runtime configuration exception receives the startup kill and retry policy" do
      assert Command.outcome(1, @config_crash, :none, @test_paths) == :app_start_failure
      assert Command.outcome(1, @config_crash <> @boot_crash, :none, @test_paths) == :boot_failure
    end

    test "project evaluation evidence receives the startup policy without overriding exit verdicts" do
      marker = Mutare.Sandbox.ProjectEvaluation.failure_marker()

      for header <- ["** (RuntimeError) rejected", "** (exit) :rejected", "** (throw) :rejected"] do
        output = marker <> "\n" <> header <> "\n"
        assert Command.outcome(1, output, :none, @test_paths) == :app_start_failure

        assert Command.outcome(1, String.replace(output, "\n", "\r\n"), :none, @test_paths) ==
                 :app_start_failure

        assert Command.outcome(1, output <> @boot_crash, :none, @test_paths) == :boot_failure
        assert Command.outcome(0, output, :test_ran, @test_paths) == :passed
        assert Command.outcome(Exit.failure(), output, :none, @test_paths) == :failed
        assert Command.outcome(Exit.timeout(), output, :none, @test_paths) == :timeout
        assert Command.outcome(Exit.sigkill(), output, :none, @test_paths) == :sigkilled

        assert Command.outcome(1, header, :none, @test_paths) == :harness_error

        assert Command.outcome(1, header <> " mentions " <> marker, :none, @test_paths) ==
                 :harness_error

        assert Command.outcome(
                 1,
                 header <> "\n" <> marker <> " mentioned in a message\n",
                 :none,
                 ["test"]
               ) ==
                 :harness_error
      end

      assert Command.outcome(1, marker <> "\n", :none, @test_paths) == :harness_error

      assert Command.outcome(1, "** (File.Error) could not read mix.exs", :none, @test_paths) ==
               :harness_error
    end

    test "configuration output never overrides an exit-code verdict or SIGKILL" do
      marked_crash =
        Mutare.Sandbox.RuntimeConfig.failure_marker() <>
          "\n** (ArithmeticError) bad argument in arithmetic expression\n"

      for output <- [@config_crash, marked_crash] do
        assert Command.outcome(1, output, :none, @test_paths) == :app_start_failure
        assert Command.outcome(1, output <> @boot_crash, :none, @test_paths) == :boot_failure
        assert Command.outcome(0, output, :test_ran, @test_paths) == :passed
        assert Command.outcome(Exit.failure(), output, :none, @test_paths) == :failed
        assert Command.outcome(Exit.timeout(), output, :none, @test_paths) == :timeout
        assert Command.outcome(Exit.sigkill(), output, :none, @test_paths) == :sigkilled
      end
    end

    test "an exception without evidence of configuration evaluation stays infrastructure" do
      assert Command.outcome(1, "** (RuntimeError) pool_size must be small", :none, @test_paths) ==
               :harness_error

      assert Command.outcome(
               1,
               """
               ** (File.Error) could not read file "config/runtime.exs": permission denied
                   (elixir 1.19.5) lib/file.ex:385: File.read!/1
                   (elixir 1.19.5) lib/config/reader.ex:102: Config.Reader.read!/2
               """,
               :none,
               @test_paths
             ) == :harness_error
    end

    test "a sandbox with no built .app stays a harness error under the same banner" do
      # `harness_test`'s case: nothing was detected, the sandbox is broken. The banner
      # is identical up to the reason, so only naming the `start/2` callback separates
      # them — see `Output.app_start_failure?/1`.
      missing_app =
        "** (Mix) Could not start application shop: could not find application " <>
          "file: shop.app\n"

      assert Command.outcome(1, missing_app, :none, @test_paths) == :harness_error
    end

    test "the self-erasing boot crash outranks the could-not-start banner" do
      # A node dead mid-boot with its diagnostic erased is unambiguously infra,
      # whatever Mix printed on the way down — so the harness-error refinement wins
      # and `Mutare.Runner.MutantRun` retries instead of charging a kill.
      assert Command.outcome(1, @app_start_crash <> @boot_crash, :none, @test_paths) ==
               :boot_failure
    end

    test "the could-not-start banner never overrides a real verdict" do
      assert Command.outcome(0, @app_start_crash, :test_ran, @test_paths) == :passed
      assert Command.outcome(Exit.failure(), @app_start_crash, :none, @test_paths) == :failed
      assert Command.outcome(Exit.timeout(), @app_start_crash, :none, @test_paths) == :timeout
    end

    test "the boot banner never overrides a real verdict (pass/fail/timeout win)" do
      assert Command.outcome(0, @boot_crash, :test_ran, @test_paths) == :passed
      assert Command.outcome(Exit.failure(), @boot_crash, :none, @test_paths) == :failed
      assert Command.outcome(Exit.timeout(), @boot_crash, :none, @test_paths) == :timeout
    end

    test "a detected kill is never masked by a co-occurring boot banner" do
      # Contrived (a node dead at boot never filled the atom table), but precedence
      # is fail-safe toward the kill — the verdict wins over the cause label.
      assert Command.outcome(1, @atom_crash <> @boot_crash, :none, @test_paths) == :atom_exhausted
    end

    test "a SIGKILL bypasses the output refinements (truncated output is unreliable)" do
      # A SIGKILLed run's output stops wherever the kill landed, so banner-matching
      # against it would be guesswork — and none of the markers' causes exits via
      # SIGKILL anyway (a compile error exits 1; atom exhaustion aborts the VM itself).
      assert Command.outcome(Exit.sigkill(), "", :none, @test_paths) == :sigkilled

      assert Command.outcome(Exit.sigkill(), @test_compile_error, :none, @test_paths) ==
               :sigkilled

      assert Command.outcome(Exit.sigkill(), @atom_crash, :none, @test_paths) == :sigkilled
      assert Command.outcome(Exit.sigkill(), @boot_crash, :none, @test_paths) == :sigkilled
    end
  end

  describe "test_argv/1 builds the kill-detection mix test argv" do
    # A flag and its value are passed as two adjacent argv elements.
    defp flag_value(argv, flag) do
      case Enum.find_index(argv, &(&1 == flag)) do
        nil -> nil
        i -> Enum.at(argv, i + 1)
      end
    end

    test "forces the failure exit status so a kill is distinct from a harness error" do
      assert flag_value(Command.test_argv(:suite), "--exit-status") ==
               Integer.to_string(Exit.failure())
    end

    test "forces --max-failures 1, since one failure is enough to declare a kill" do
      assert flag_value(Command.test_argv(:suite), "--max-failures") == "1"
    end

    test "skips mix startup checks that are pure overhead under the one-compile invariant" do
      argv = Command.test_argv(:suite)
      # Sources never change between per-mutant runs, so the compile-staleness scan and the
      # deps/archives checks are redundant work paid N times — see `@boot_skip_flags`.
      assert "--no-compile" in argv
      assert "--no-deps-check" in argv
      assert "--no-archives-check" in argv
    end

    test "serializes selected files after the flags" do
      argv =
        Command.test_argv(Mutare.TestSelection.files(["test/foo_test.exs", "test/bar_test.exs"]))

      # The forced flags come first; the selected files follow in deterministic order.
      assert List.starts_with?(argv, ["test", "--exit-status", "101", "--max-failures", "1"])
      assert Enum.take(argv, -2) == ["test/bar_test.exs", "test/foo_test.exs"]
    end

    test "spells a path that begins with - from ./, so it is not read as an option" do
      argv = Command.test_argv(Mutare.TestSelection.files(["--trace/core_test.exs"]))
      assert List.last(argv) == "./--trace/core_test.exs"

      argv = Command.test_argv(Mutare.TestSelection.app(["-x/test"]))
      assert List.last(argv) == "./-x/test"
    end

    test "ends no option parsing, so options a test alias appends after the paths still apply" do
      for selection <- [
            Mutare.TestSelection.files(["test/a_test.exs"]),
            Mutare.TestSelection.app(["apps/core/test"]),
            Mutare.TestSelection.tests(["test/a_test.exs"], ["test a"])
          ] do
        refute "--" in Command.test_argv(selection)
      end
    end

    test "a whole-suite run carries the forced + boot-skip flags, no selection" do
      assert Command.test_argv(:suite) ==
               ["test", "--exit-status", "101", "--max-failures", "1"] ++
                 ["--no-compile", "--no-deps-check", "--no-archives-check"]
    end

    test "serializes app scopes as test directories" do
      selection = Mutare.TestSelection.app(["apps/core/test", "apps/web/test"])

      assert Command.test_argv(selection) ==
               Command.test_argv(:suite) ++ ["apps/core/test", "apps/web/test"]
    end

    test "puts a named selection's files on the command line, and none of its names" do
      # The names travel in a file (`Mutare.Sandbox.Command.TestNames`): two arguments per
      # name would cost the `elixir` launcher time quadratic in their number.
      selection =
        Mutare.TestSelection.tests(
          ["test/b_test.exs", "test/a_test.exs"],
          ["test beta: with spaces", "test alpha --only"]
        )

      assert Command.test_argv(selection) ==
               Command.test_argv(:suite) ++ ["test/a_test.exs", "test/b_test.exs"]
    end

    test "no coverage and empty selections cannot become whole-suite commands" do
      for selection <- [
            :no_coverage,
            {:files, []},
            {:app, []},
            {:tests, [], ["test a"]},
            {:tests, ["test/a_test.exs"], []}
          ] do
        assert_raise FunctionClauseError, fn -> Command.test_argv(selection) end
      end
    end
  end
end
