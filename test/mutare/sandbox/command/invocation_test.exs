defmodule Mutare.Sandbox.Command.InvocationTest do
  # Not async: the inert-watcher check touches the process-global timeout env var.
  use ExUnit.Case, async: false

  alias Mutare.Sandbox
  alias Mutare.Sandbox.Command.{Exit, Invocation}

  setup do
    on_exit(fn ->
      System.delete_env(Invocation.timeout_env())
      System.delete_env(Invocation.compile_timeout_env())
    end)
  end

  test "the sandbox environment constants" do
    assert Invocation.mix_env() == "test"
    assert Invocation.timeout_env() == "MUTARE_TIMEOUT"
    assert Invocation.compile_timeout_env() == "MUTARE_COMPILE_TIMEOUT"
    assert Invocation.owner_watch_env() == "MUTARE_OWNER_WATCH"
    assert Invocation.project_root_env() == "MUTARE_PROJECT_ROOT"
  end

  describe "environment/2 (the one env builder every sandbox mix goes through)" do
    defp keys(env), do: Enum.map(env, fn {k, _} -> k end)

    test "the base env is always present, selector vars included" do
      env = Invocation.environment(Mutare.Selector.baseline())
      assert {"MIX_ENV", "test"} in env
      assert {Mutare.Coverage.Recorder.env_var(), nil} in env
      assert {Mutare.Coverage.Recorder.dump_path_env(), nil} in env
      assert {Mutare.Coverage.Recorder.root_env(), nil} in env
      # Unarmed caps clear too: the watchers arm from the `mix.exs` prefix on every
      # invocation, so an inherited value must never leak into one that didn't ask.
      assert {Invocation.timeout_env(), nil} in env
      assert {Invocation.compile_timeout_env(), nil} in env
      # So does an absent project root: Mutare's own suite runs under Mutare, and the
      # outer run's root must not reach a fixture's sandbox as if it were the fixture's.
      assert {Invocation.project_root_env(), nil} in env
      # And an absent project file: Mix reads MIX_EXS wherever it starts, so an inherited
      # one would choose the sandbox's project.
      assert {"MIX_EXS", nil} in env
      # And an absent witness: an outer run's path must not collect a fixture run's failures.
      assert {Mutare.Sandbox.Command.FailureWitness.env(), nil} in env
      assert {Invocation.owner_watch_env(), "1"} in env
      assert Mutare.Selector.env_var() in keys(env)
      assert Mutare.Selector.namespace_env() in keys(env)
      assert Mutare.Selector.override_env() in keys(env)
      assert Mutare.Coverage.Recorder.fixture_override_env() in keys(env)
    end

    test "an unarmed option emits nothing, an armed one emits exactly its entries" do
      base = Invocation.environment(0)
      extra = fn opts -> Invocation.environment(0, opts) -- base end

      assert extra.(cap: nil) == []
      assert extra.(cap: 1500) == [{Invocation.timeout_env(), "1500"}]
      assert extra.(compile_cap: 90_000) == [{Invocation.compile_timeout_env(), "90000"}]
      assert extra.(compile: false) == []
      assert extra.(compile: true) == Mutare.Sandbox.CompilerOptions.compiler_env()

      assert extra.(coverage: {"/s/cov.dump", "/s"}) == [
               {Mutare.Coverage.Recorder.env_var(), "1"},
               {Mutare.Coverage.Recorder.dump_path_env(), "/s/cov.dump"},
               {Mutare.Coverage.Recorder.root_env(), "/s"}
             ]

      assert extra.(failure_witness: "/tmp/w") ==
               [{Mutare.Sandbox.Command.FailureWitness.env(), "/tmp/w"}]

      assert extra.(max_heap_mb: 64) == Invocation.emulator_flags_env(max_heap_mb: 64)
      assert extra.(schedulers: 4) == Invocation.emulator_flags_env(schedulers: 4)
      assert extra.(schedulers: :all) == []
      assert extra.(project_root: "/src/app") == [{Invocation.project_root_env(), "/src/app"}]
      assert extra.(project_root: ".") == [{Invocation.project_root_env(), File.cwd!()}]
      assert extra.(project_file: "mix.ci.exs") == [{"MIX_EXS", "mix.ci.exs"}]
      assert extra.(partition: [{"MIX_TEST_PARTITION", "3"}]) == [{"MIX_TEST_PARTITION", "3"}]
    end

    test "the partition entry is appended last, so it never lands under a reserved key" do
      env =
        Invocation.environment({"lib/a.ex", 2},
          cap: 1,
          compile: true,
          coverage: {"d", "r"},
          max_heap_mb: 1,
          partition: [{"MIX_TEST_PARTITION", "2"}]
        )

      assert List.last(env) == {"MIX_TEST_PARTITION", "2"}
      assert keys(env) == Enum.uniq(keys(env))
    end
  end

  describe "reserved_env_names/0 is derived from the builder" do
    # The regression this design closes: `ERL_COMPILER_OPTIONS` was once set by the
    # compile invocation but missing from a hand-maintained reserved list, so a
    # `:partition_env` naming it passed validation and produced a duplicate key.
    # Now every key any run kind can emit is reserved by construction.
    test "every key any run kind's environment emits is reserved" do
      names = Invocation.reserved_env_names()

      run_kinds = [
        [compile: true, compile_cap: 1],
        [max_heap_mb: 1],
        [coverage: {"d", "r"}, cap: 1, max_heap_mb: 1],
        [cap: 1, max_heap_mb: 1],
        [failure_witness: "w", test_names: "n"],
        []
      ]

      for opts <- run_kinds, id <- [Mutare.Selector.baseline(), {"lib/a.ex", 1}] do
        for {key, _} <- Invocation.environment(id, opts) do
          assert key in names, "#{key} (emitted for #{inspect(opts)}) is not reserved"
        end
      end
    end

    test "names the known set, without duplicates, and never the partition entry" do
      names = Invocation.reserved_env_names()
      assert "MIX_ENV" in names
      assert Invocation.timeout_env() in names
      assert Invocation.compile_timeout_env() in names
      assert Invocation.owner_watch_env() in names
      assert "ELIXIR_ERL_OPTIONS" in names
      assert "ERL_COMPILER_OPTIONS" in names
      assert Invocation.project_root_env() in names
      assert "MIX_EXS" in names
      # Never set or cleared: every sandbox mix inherits the caller's.
      refute "MIX_TARGET" in names
      assert Mutare.Sandbox.Command.FailureWitness.env() in names
      assert Mutare.Sandbox.Command.TestNames.env() in names
      assert names == Enum.uniq(names)
      refute "MIX_TEST_PARTITION" in names
    end
  end

  describe "emulator_flags_env/1 (the :max_heap_mb heap cap and the :schedulers trim)" do
    setup do
      original = System.get_env("ELIXIR_ERL_OPTIONS")

      on_exit(fn ->
        case original do
          nil -> System.delete_env("ELIXIR_ERL_OPTIONS")
          value -> System.put_env("ELIXIR_ERL_OPTIONS", value)
        end
      end)

      %{original: original}
    end

    test "nothing armed sets nothing, so an inherited value reaches the run untouched" do
      System.put_env("ELIXIR_ERL_OPTIONS", "+S 2")
      assert Invocation.emulator_flags_env([]) == []
      assert Invocation.emulator_flags_env(max_heap_mb: nil, schedulers: nil) == []
      assert Invocation.emulator_flags_env(schedulers: :all) == []
    end

    test "an MB value becomes a +hmax flag in words" do
      System.delete_env("ELIXIR_ERL_OPTIONS")
      words = div(1024 * 1_048_576, :erlang.system_info(:wordsize))

      assert Invocation.emulator_flags_env(max_heap_mb: 1024) ==
               [{"ELIXIR_ERL_OPTIONS", "+hmax #{words}"}]
    end

    test "a scheduler count becomes a +S flag with every scheduler online" do
      System.delete_env("ELIXIR_ERL_OPTIONS")
      assert Invocation.emulator_flags_env(schedulers: 4) == [{"ELIXIR_ERL_OPTIONS", "+S 4:4"}]
    end

    test "both flags share the one entry — a second would be a duplicate key" do
      System.delete_env("ELIXIR_ERL_OPTIONS")

      assert [{"ELIXIR_ERL_OPTIONS", merged}] =
               Invocation.emulator_flags_env(max_heap_mb: 1, schedulers: 3)

      assert merged =~ ~r/^\+hmax \d+ \+S 3:3$/
    end

    test "the emitted +S is what a child BEAM runs with, over an inherited one" do
      # Later emulator flags win: the trim is appended after the inherited `+S`.
      System.put_env("ELIXIR_ERL_OPTIONS", "+S 1:1")

      {out, 0} =
        System.cmd("elixir", ["-e", "IO.write(System.schedulers_online())"],
          env: Invocation.emulator_flags_env(schedulers: 2)
        )

      assert out == "2"
    end

    test "a pre-existing ELIXIR_ERL_OPTIONS is preserved, the cap appended after it" do
      # Later emulator flags win, so appending keeps the user's flags *and*
      # applies the cap on top — never silently clobbers their environment.
      System.put_env("ELIXIR_ERL_OPTIONS", "+S 2")
      assert [{"ELIXIR_ERL_OPTIONS", merged}] = Invocation.emulator_flags_env(max_heap_mb: 1)
      assert merged =~ ~r/^\+S 2 \+hmax \d+$/
    end
  end

  test "watcher AST carries the timeout env var and exit code" do
    rendered = Macro.to_string(Invocation.watcher_ast())

    assert rendered =~ ~s|System.get_env("#{Invocation.timeout_env()}")|
    # The watcher signals the timeout via the exit code the Command contract decodes.
    assert rendered =~ "System.halt(#{Exit.timeout()})"
  end

  test "watcher AST is inert when no cap is set" do
    System.delete_env(Invocation.timeout_env())
    # nil branch returns :ok and spawns nothing — safe to evaluate in-process.
    assert {:ok, _binding} = Code.eval_quoted(Invocation.watcher_ast())
  end

  test "sandbox renders the canonical watcher AST" do
    assert Sandbox.bootstrap() =~ Macro.to_string(Invocation.watcher_ast())
  end

  test "compile-watcher AST carries its own env var and the timeout exit code" do
    rendered = Macro.to_string(Invocation.compile_watcher_ast())

    # A dedicated variable, not `timeout_env/0`: this watcher lives in the config
    # prefix, evaluated on *every* sandbox boot, so it must arm only when the
    # runner's compile invocation sets it — never from a mutant run's test cap.
    assert rendered =~ ~s|System.get_env("#{Invocation.compile_timeout_env()}")|
    refute rendered =~ ~s|"#{Invocation.timeout_env()}"|
    assert rendered =~ "System.halt(#{Exit.timeout()})"
  end

  test "compile-watcher AST is inert when no cap is set" do
    System.delete_env(Invocation.compile_timeout_env())
    # nil branch returns :ok and spawns nothing — safe to evaluate in-process
    # (the boot path of every uncapped sandbox run).
    assert {:ok, _binding} = Code.eval_quoted(Invocation.compile_watcher_ast())
  end

  test "owner-watch AST carries the gate env var and exit code" do
    rendered = Macro.to_string(Invocation.owner_watch_ast())

    assert rendered =~ ~s|System.get_env("#{Invocation.owner_watch_env()}")|
    # The watcher signals owner death via the code the Command contract reserves.
    assert rendered =~ "System.halt(#{Exit.owner_lost()})"
  end

  test "owner-watch AST is inert when the gate is not set" do
    # Only `Invocation.mix/4` arms the gate: a manual `mix test` in a kept sandbox
    # (or CI with stdin at /dev/null, which would otherwise EOF instantly) must be
    # unaffected. The nil branch returns :ok and spawns nothing — safe to evaluate
    # in-process.
    System.delete_env(Invocation.owner_watch_env())
    assert {:ok, _binding} = Code.eval_quoted(Invocation.owner_watch_ast())
  end

  test "sandbox renders the canonical owner-watch AST" do
    assert Sandbox.bootstrap() =~ Macro.to_string(Invocation.owner_watch_ast())
  end

  if match?({:win32, _}, :os.type()) do
    @tag skip: "POSIX-only harness (a #!/bin/sh shim); mix/4 itself is OS-neutral"
  end

  test "mix/4 arms the owner-death gate on every sandbox run" do
    # Shadow `mix` with a shim that dumps its environment: `System.cmd/3` resolves
    # the executable from the *current* PATH, so prepending the shim dir observes
    # exactly the env `mix/4` assembles — no real mix run needed. Safe to mutate
    # PATH here: this module is `async: false`, and sync tests run serially.
    base = Mutare.Test.Project.tmp_dir(:gate)
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    dump = Path.join(base, "env.dump")
    shim = Path.join(base, "mix")
    File.write!(shim, "#!/bin/sh\nenv > \"#{dump}\"\n")
    File.chmod!(shim, 0o755)

    original_path = System.fetch_env!("PATH")
    System.put_env("PATH", base <> ":" <> original_path)
    on_exit(fn -> System.put_env("PATH", original_path) end)

    assert {_output, 0} = Invocation.mix(base, ["compile"], 0)

    env = File.read!(dump)
    # The gate is part of the base env — set on *every* run (compile, baseline,
    # probe, mutant), not just capped ones.
    assert env =~ "#{Invocation.owner_watch_env()}=1"
    assert env =~ "MIX_ENV=test"
  end
end
