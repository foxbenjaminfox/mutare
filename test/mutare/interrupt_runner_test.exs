defmodule Mutare.InterruptRunnerTest do
  @moduledoc """
  A `mix mutare` run killed by SIGTERM keeps its reports.

  Drives a real `mix mutare` OS process (a signal cannot be sent to a task running inside
  the test VM without stopping the test VM): it waits for the first JSON checkpoint, which
  shows the checkpoint path works, then sends SIGTERM and checks what the run left behind.
  POSIX-only mechanics (`kill`).
  """
  # Subprocess-bound: runs beside the in-process tests, one module at a time within its
  # group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_2

  alias Mutare.Test.Project

  @moduletag :runner
  @moduletag timeout: 300_000

  if match?({:win32, _}, :os.type()) do
    @moduletag skip: "POSIX-only harness (kill(1))"
  end

  test "a SIGTERM writes the JSON report with the untested mutants Pending, and no SARIF" do
    %{base: base, project: project, sandbox: sandbox} =
      Project.build(:interrupted, %{
        "lib/calc.ex" => """
        defmodule Calc do
          def add(a, b), do: a + b
          def sub(a, b), do: a - b
          def big?(x), do: x > 10
          def small?(x), do: x < 3
        end
        """,
        # Each mutant's run takes at least a second, so mutants are still untested when
        # the signal lands.
        "test/calc_test.exs" => """
        defmodule CalcTest do
          use ExUnit.Case

          test "calc" do
            Process.sleep(1_000)
            assert Calc.add(2, 3) == 5
            assert Calc.sub(5, 3) == 2
            assert Calc.big?(11)
            assert Calc.small?(2)
          end
        end
        """
      })

    json = Path.join(base, "report.json")
    sarif = Path.join(base, "report.sarif")
    events = Path.join(base, "events.jsonl")

    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: File.cwd!(),
        env: [{~c"MIX_ENV", ~c"test"}],
        args: [
          "mutare",
          project,
          "--sandbox",
          sandbox,
          "--workers",
          "1",
          "--report",
          "json:" <> json,
          "--report",
          "sarif:" <> sarif,
          "--events",
          events
        ]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    output = await_file(port, json, "")

    assert %{"Pending" => pending} = statuses(json)
    assert pending > 0

    {_, 0} = System.cmd("kill", ["-TERM", to_string(os_pid)])
    {output, status} = await_exit(port, output)

    assert status == 143, output
    assert output =~ ~r/stopped on SIGTERM; evaluated \d+ of \d+ mutants/
    assert output =~ "The SARIF report was not written"
    # Written on the signal, not only left over from the checkpoint.
    assert output =~ "wrote json report to #{json}"

    final = statuses(json)
    assert final["Pending"] > 0
    assert map_size(Map.delete(final, "Pending")) > 0

    refute File.exists?(sarif)
    assert Enum.filter(File.ls!(base), &String.ends_with?(&1, ".tmp")) == []

    # The event log ends with the SIGTERM's `finish`, over the mutant lines before it.
    lines = events |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    evaluated = Enum.count(lines, &(&1["event"] == "mutant"))
    assert evaluated > 0

    assert %{"event" => "finish", "stopped" => "sigterm", "evaluated" => ^evaluated} =
             List.last(lines)
  end

  test "only completed reports advance progress, including when a gate fails" do
    source = """
    defmodule Calc do
      def add(a, b), do: a + b
      def sub(a, b), do: a - b
    end
    """

    %{base: base, project: project, sandbox: sandbox} =
      Project.build(:final_reports, %{
        "lib/calc.ex" => source,
        "test/calc_test.exs" => """
        defmodule CalcTest do
          use ExUnit.Case
          test "calc" do
            assert Calc.add(1, 2) == 3
            assert is_integer(Calc.sub(1, 2))
          end
        end
        """
      })

    events = Path.join(base, "events.jsonl")
    history = Path.join(sandbox, "_build/.mutare_progress.json")

    args = [
      project,
      "--sandbox",
      sandbox,
      "--mutators",
      "arithmetic",
      "--quiet",
      "--events",
      events
    ]

    opts = [env: [{"MIX_ENV", "test"}], stderr_to_stdout: true]

    # Mix only announces the final write, never a checkpoint. Stop there,
    # before the next reporter, without racing the task on a file poll.
    script = ~S"""
    defmodule InterruptShell do
      defdelegate error(text), to: Mix.Shell.IO
      def info("wrote json report" <> _) do
        [_, "--sandbox", sandbox | _] = System.argv()
        true = File.dir?(Path.join(sandbox, Mutare.Sandbox.Lock.name()))

        {_, 0} = System.cmd("kill", ["-TERM", System.pid()])
        Process.sleep(10_000)
        raise "SIGTERM failed to halt the run"
      end
      def info(text), do: Mix.Shell.IO.info(text)
    end

    Mix.shell(InterruptShell)
    Mix.Tasks.Mutare.run(System.argv())
    """

    interrupt = fn flags ->
      reports = ["--report", "json:#{base}/report.json", "--report", "sarif:#{base}/report.sarif"]
      run = ["run", "--no-compile", "-e", script, "--"] ++ args ++ reports ++ flags
      {output, status} = System.cmd("mix", run, opts)
      assert status == 143, output
      refute File.exists?(Path.join(base, "report.sarif"))

      finish =
        events |> File.read!() |> String.split("\n", trim: true) |> List.last() |> JSON.decode!()

      assert %{"event" => "finish", "stopped" => "sigterm"} = finish
      finish["evaluated"]
    end

    assert interrupt.([]) == 2
    refute File.exists?(history)

    # The CI gate judges a completed run. Its kill should count next time.
    {output, status} = System.cmd("mix", ["mutare" | args] ++ ["--min-score", "100"], opts)
    assert status != 0
    assert output =~ "CI gate failed"
    previous = File.read!(history)

    # A completed empty rerun would retire both observations.
    file = Path.join(project, "lib/calc.ex")
    File.write!(file, "# mutare:ignore-file\n" <> source)
    assert interrupt.(["--rerun"]) == 0
    assert File.read!(history) == previous

    File.write!(file, source)
    {preview, 0} = System.cmd("mix", ["mutare" | args] ++ ["--dry-run", "--rerun"], opts)
    assert preview =~ "1 mutant across 1 file"
  end

  # Collect the run's output until the checkpoint at `path` exists.
  defp await_file(port, path, output) do
    if File.exists?(path) do
      output
    else
      receive do
        {^port, {:data, data}} ->
          await_file(port, path, output <> data)

        {^port, {:exit_status, status}} ->
          flunk("exited #{status} before a checkpoint:\n#{output}")
      after
        100 -> await_file(port, path, output)
      end
    end
  end

  defp await_exit(port, output) do
    receive do
      {^port, {:data, data}} -> await_exit(port, output <> data)
      {^port, {:exit_status, status}} -> {output, status}
    after
      60_000 -> flunk("still running a minute after SIGTERM:\n#{output}")
    end
  end

  defp statuses(json) do
    %{"files" => files} = json |> File.read!() |> JSON.decode!()

    files
    |> Enum.flat_map(fn {_file, %{"mutants" => mutants}} -> mutants end)
    |> Enum.frequencies_by(& &1["status"])
  end
end
