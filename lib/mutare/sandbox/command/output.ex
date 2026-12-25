defmodule Mutare.Sandbox.Command.Output do
  @moduledoc """
  Read shapes out of a `mix` run's captured output.

  A mutant's exit code is the *primary* signal (`Mutare.Sandbox.Command` decodes
  it), but four jobs need to look *past* the code at the human-readable output:

    * **Refining a verdict.** Exit `1` is ambiguous — a genuine harness failure or
      a mutation that broke the test suite's own compilation — and a BEAM abort can
      land on any code. `suite_compile_error?/3`, `atom_exhausted?/1`,
      `app_start_failure?/1`, `config_failure?/1`, `project_failure?/1`, and `boot_failure?/1` are the pure
      discriminators `Mutare.Sandbox.Command.outcome/6` uses to split those cases (see that
      module's moduledoc for *why* each is the verdict it is).
    * **Locating a failure.** `Mutare.Poison` maps a failed metamutant compile back
      to mutant ids (`source_location_regex/0` + `diagnostic_severity/1`, and the
      `expanding macro:` frames of `macro_expansion_stacks/1` — which `Mutare.Poison.Hint`
      also reads, for the macro to advise skipping), and `Mutare.Runner.Baseline` names
      the tests in a flaky run (`test_location_regex/0`).
    * **Diagnosing dependencies.** `dependency_issue/1` distinguishes Mix's
      dependency-check failures from compile-poisoning so the runner can stop
      recovery immediately and the Mix task can recommend the correct command in
      the original project rather than the disposable sandbox.
    * **Summarising a failure.** A `:harness_error` has no verdict to explain it, so
      `Mutare.Report.HarnessDiagnostic` shows the one output line most likely to:
      `salient_line/1` skips mix's routine chatter and prefers a line that heads a
      failure.

  ## Why these live together

  Every pattern here recognises a shape in `mix`'s human-readable output, so they
  all break together if mix ever changes its format. They are read for *different*
  jobs by *different* modules — `compile_error_banner/0` to tell a kill from infra,
  `source_location_regex/0` to map a compile error to a mutant id, `test_location_regex/0`
  to name flaky tests — and the consumers are deliberately **not** merged (they parse
  for different ends). But sourcing every pattern from one module gives a
  mix-output-format change a single home.

  Everything here is pure, so each discriminator is unit-testable without spawning
  `mix`.
  """

  # === Mix output vocabulary ==================================================
  #
  # Patterns recognising shapes in mix's human-readable output. Co-located because
  # they all break together if mix ever changes its format, though each is read for
  # a different job by a different module (see the moduledoc).

  @compile_error_banner ~r/== Compilation error in file ([^\r\n]+) ==/
  @app_heading ~r/^==> ([^\r\n]+)\r?$/m
  @source_location ~r{([\w/.\-]+\.exs?):(\d+)}
  @test_location ~r{([\w/.\-]+_test\.exs):(\d+)}
  @unchecked_dependencies ~r/^Unchecked dependencies for environment [^:]+:/m
  @diverged_dependencies ~r/^Dependencies have diverged:/m

  # A BEAM *abort* banner — not mix output, but read for the same job (refining a
  # verdict from captured output), so co-located here. The emulator prints this to
  # stderr and halts the whole node the instant the global atom table fills; a
  # mutation that mints unbounded atoms (an unterminated search building a fresh
  # `:"#{x}_#{i}"` per step) is what gets it there. `stderr` is merged into the
  # captured output (`stderr_to_stdout: true`), so the banner reaches `outcome/6`.
  # The wording (`no more index entries in atom_tab`) is stable across OTP releases.
  @atom_table_exhausted ~r/no more index entries in atom_tab/

  # A BEAM *boot crash* whose diagnostic was self-erased. When a supervised child
  # (a Repo/Postgrex/Redix connection under worker contention) fails to start, the
  # node tears down mid-boot; the CLI exit-reporter then tries to print the dying
  # task's error to `:standard_error`, but that IO device is already gone, so the
  # emulator terminates with `{badarg,[{io,put_chars,[standard_error,…]}]}` —
  # *replacing* the original reason. Both halves are read, since the secondary
  # failure — the reporter *recursing on* the torn-down device — is what makes the
  # signature precise (a boot crash that left a real, recoverable error would not
  # have recursed on `standard_error`):
  #   * `terminating during boot` — the emulator's boot-time abort slogan.
  #   * `put_chars … standard_error` — the CLI reporter recursing on the torn-down
  #     `:standard_error` device (`{io,put_chars,[standard_error,…]}`, or the Elixir
  #     form `:io.put_chars(:standard_error, …)`). Requiring the `put_chars`
  #     neighbour, not a bare `standard_error` mention, keeps the marker to the
  #     self-erasing recursion: a deterministic boot break that printed a real error
  #     elsewhere, or any output that merely names the device, no longer matches
  #     (it degrades to a plain `:harness_error` — the safe direction).
  # Both appear in the truncated slogan binary and the captured banner alike. The
  # cause is unrecoverable from output (that's the whole point), so the runner says
  # so plainly and treats it as known-transient. Wording stable across OTP.
  @boot_during_startup ~r/terminating during boot/i
  @torn_down_standard_error ~r/put_chars.{0,8}standard_error/

  # The target's own `start/2` callback ran and failed. `mix test` runs `app.start`
  # *before* it loads `test_helper.exs`, and the sandbox selects the mutant in the
  # `mix.exs` prefix — earlier still — so a mutation reachable from
  # `Application.start/2` (or from a child spec it builds) detonates here, before any
  # test runs. The baseline boots the *same* sandbox green, so the mutation is what
  # broke the boot: a detection, exactly like a mutation that breaks the suite's own
  # compilation.
  #
  # Mix's banner alone is **not** that signature, and reading it as one charged a
  # broken sandbox as a kill (`harness_test`: a lib that won't compile leaves no
  # `.app`, and Mix says `could not find application file: …` under the same banner).
  # So the marker is the banner *plus* the callback: `Application.format_error/1`
  # names `<Mod>.start(<args>)` on the banner line for exactly the three reasons that
  # mean the callback was entered and did not return a supervisor — it exited
  # (`exited in: Mod.start(…)`), `returned an error:`, or `returned a bad value:`.
  # Every other reason it can render — a missing/unloadable app file, a bad name, a
  # bad restart type — never mentions `start(`, and stays a plain `:harness_error`.
  #
  # Distinct again from `@boot_during_startup` above, which is the node dying so
  # early that no Mix error survives at all — that one stays infra too, and outranks
  # this marker in `Mutare.Sandbox.Command.outcome/6`.
  @app_start_failure ~r/^\*\* \(Mix\) Could not start application [^\s:]+: .*\.start\(/m

  # Config evaluates user code before Application.start/2, including runtime.exs.
  # Its exceptions have no Mix banner. The evaluator frame identifies arbitrary
  # config paths, but Elixir's default stack depth can truncate it when a called
  # library raises. Both frames can disappear in deep calls, so the sandbox's
  # runtime-config wrapper emits explicit evidence before re-raising instead.
  # Require a (file) stack frame, not a path mentioned in an error message: an
  # unreadable config file fails in Config.Reader before evaluation is entered.
  @config_eval_frame ~r{^[\t ]+\(elixir [^\r\n)]+\) lib/config\.ex:\d+: Config\.__eval__!/3[\t ]*\r?$}m
  @runtime_config_frame ~r{^[\t ]+(?:[^\r\n]*/)?runtime\.exs:\d+: \(file\)[\t ]*\r?$}m
  @config_failure_marker Regex.compile!(
                           "^" <>
                             Regex.escape(Mutare.Sandbox.RuntimeConfig.failure_marker()) <>
                             "\\r?$",
                           "m"
                         )
  @project_failure_marker Regex.compile!(
                            "^" <>
                              Regex.escape(Mutare.Sandbox.ProjectEvaluation.failure_marker()) <>
                              "\\r?$",
                            "m"
                          )

  @typedoc "The remediation class of a Mix dependency-check failure."
  @type dependency_issue :: :fetch | :compile | :diverged | :unavailable | :invalid

  @doc """
  Classify a dependency-check failure in captured Mix output.

  Returns `nil` for output unrelated to dependencies. The categories deliberately
  follow Mix's own recommendations:

    * `:fetch` — the lock/source state requires `mix deps.get`;
    * `:compile` — sources exist but require `mix deps.compile`;
    * `:diverged` — dependency declarations conflict;
    * `:unavailable` — a non-fetchable dependency (normally a local/path dep) is
      missing from the sandbox's view of the filesystem;
    * `:invalid` — another status under Mix's unchecked-dependencies banner.

  The broad banner proves this is dependency validation, while the narrower
  recommendation phrases choose remediation. This keeps an arbitrary compiler
  error that merely mentions `mix deps.get` from being reclassified.
  """
  @spec dependency_issue(String.t()) :: dependency_issue() | nil
  def dependency_issue(output) when is_binary(output) do
    cond do
      Regex.match?(@diverged_dependencies, output) ->
        :diverged

      not Regex.match?(@unchecked_dependencies, output) ->
        nil

      String.contains?(output, "mix deps.get") ->
        :fetch

      String.contains?(output, "mix deps.compile") ->
        :compile

      String.contains?(output, "dependency is not available") ->
        :unavailable

      true ->
        :invalid
    end
  end

  # Compiler-diagnostic *headers*. Elixir prints each warning/error as a block headed
  # by one of these markers, the rest of the block (gutter, carets, `└─ file:line:col:`
  # footer) following until the next header. A raised compile exception (`** (…Error)`)
  # is the header of a hard failure. Read by `diagnostic_severity/1`.
  @error_marker ~r/^\s*error:/
  @exception_marker ~r/^\s*\*\* \(\w*Error\)/
  @warning_marker ~r/^\s*warning:/

  @doc """
  Regex for Mix's `== Compilation error in file <path> ==` banner.

  The regex captures `<path>` and is used by `suite_compile_error?/3`.
  """
  @spec compile_error_banner() :: Regex.t()
  def compile_error_banner, do: @compile_error_banner

  @doc """
  Regex for a `<file>:<line>` source reference in Mix output.

  It matches `.ex` and `.exs` paths such as `lib/foo.ex:5` or
  `test/foo_test.exs:42`, capturing the file and line. `Mutare.Poison` uses it
  to map compile errors back to mutant ids.
  """
  @spec source_location_regex() :: Regex.t()
  def source_location_regex, do: @source_location

  @doc """
  Regex for a `<test_file>:<line>` reference in Mix output.

  This narrows `source_location_regex/0` to `_test.exs` files. The baseline
  runner uses it to name tests involved in a flaky run.
  """
  @spec test_location_regex() :: Regex.t()
  def test_location_regex, do: @test_location

  @doc """
  Returns the diagnostic block started by a compiler-output line.

  The result is `:error` for an `error:` header or raised `** (…Error)`,
  `:warning` for a `warning:` header, and `nil` for any other line. Body,
  footer, and chatter lines inherit the previous header's severity in the caller.

  `Mutare.Poison` uses this to scan only non-warning lines for mutant locations.
  A failed metamutant compile can include warnings caused by mutations, and those
  warnings carry the same `file:line` footer shape as real errors. Separating the
  diagnostic blocks keeps warning locations from being treated as poison.
  """
  @spec diagnostic_severity(String.t()) :: :error | :warning | nil
  def diagnostic_severity(line) when is_binary(line) do
    cond do
      Regex.match?(@error_marker, line) -> :error
      Regex.match?(@exception_marker, line) -> :error
      Regex.match?(@warning_marker, line) -> :warning
      true -> nil
    end
  end

  # An `expanding macro: Mod.fun/arity` stacktrace frame — the signature of an exception
  # raised *during macro expansion* (a `FunctionClauseError` from a literal-only clause, a
  # `CompileError`/`ArgumentError` a macro raises itself). `\S+` captures the whole qualified
  # name (`Size.megabytes`, `MyApp.DSL.field`, an operator's `Kernel.|>`); the trailing
  # `/\d+` is the arity. Unanchored: Elixir prefixes the frame with its app tag
  # (`(elixir 1.16.0) expanding macro: Kernel.if/2`).
  @expanding_macro ~r{expanding macro:\s+(\S+)/(\d+)}

  # The header line of an exception/stacktrace (`** (FunctionClauseError) …`), possibly
  # indented. Each one starts a fresh expansion stack. Deliberately wider than
  # `@exception_marker`: *any* raised term (`** (exit)`, a dotted `** (Mix.Error)`) heads its
  # own stacktrace, whether or not it is a compiler diagnostic for `diagnostic_severity/1`.
  @exception_header ~r/^\s*\*\* \(/m

  @typedoc """
  One `expanding macro:` stacktrace frame: the macro's qualified name and arity as the
  compiler printed them, and the source location of the frame that follows it — the
  macro's **call site** — or `nil` when no location frame followed.
  """
  @type macro_frame :: %{
          name: String.t(),
          arity: non_neg_integer(),
          call_site: {String.t(), pos_integer()} | nil
        }

  @doc """
  The `expanding macro:` frames in `output`, one list per stacktrace, **innermost first**.

  The compiler prints a macro-expansion stack innermost-first: the macro whose expansion
  raised leads, its enclosing macros follow, and each frame is followed by the source
  location that invoked it. Each `** (…)` exception header starts a new stack (the lines
  before the first header form one too); a stack with no frame is dropped. A location line
  *before* a stack's first frame — the raising macro's own implementation frames — belongs
  to no frame and is ignored.

  The one reader of this shape: `Mutare.Poison.Hint` takes each stack's innermost frame as
  the macro to advise skipping, and `Mutare.Poison` takes that frame's call site as the file
  to look for its mutants in — so a change to how Elixir prints expansion frames is a single
  fix here.

  ## Examples

      iex> output =
      ...>   "** (FunctionClauseError) no function clause matching in Size.megabytes/1\\n" <>
      ...>     "    expanding macro: Size.megabytes/1\\n" <>
      ...>     "    lib/usage.ex:4: Usage.limit/0\\n" <>
      ...>     "    (elixir 1.16.0) expanding macro: Kernel.if/2\\n" <>
      ...>     "    lib/usage.ex:4: Usage.limit/0\\n"
      iex> Mutare.Sandbox.Command.Output.macro_expansion_stacks(output)
      [
        [
          %{name: "Size.megabytes", arity: 1, call_site: {"lib/usage.ex", 4}},
          %{name: "Kernel.if", arity: 2, call_site: {"lib/usage.ex", 4}}
        ]
      ]
      iex> Mutare.Sandbox.Command.Output.macro_expansion_stacks("** (CompileError) undefined function foo/0\\n")
      []
  """
  @spec macro_expansion_stacks(String.t()) :: [[macro_frame()]]
  def macro_expansion_stacks(output) when is_binary(output) do
    {stacks, open} =
      output
      |> String.split("\n")
      |> Enum.reduce({[], []}, fn line, {stacks, frames} ->
        if Regex.match?(@exception_header, line),
          do: {close_stack(stacks, frames), []},
          else: {stacks, read_frame_line(line, frames)}
      end)

    stacks |> close_stack(open) |> Enum.reverse()
  end

  # Stacks and the frames within one accumulate newest-first; a stack closes (on the next
  # header, or at the end) in frame order, and a frameless one is dropped.
  defp close_stack(stacks, []), do: stacks
  defp close_stack(stacks, frames), do: [Enum.reverse(frames) | stacks]

  # A marker line opens a frame with no call site yet; any other line can only be the call
  # site of the frame just opened.
  defp read_frame_line(line, frames) do
    case Regex.run(@expanding_macro, line) do
      [_match, name, arity] ->
        [%{name: name, arity: String.to_integer(arity), call_site: nil} | frames]

      nil ->
        attach_call_site(line, frames)
    end
  end

  # The first location line after a frame names its call site. A later location line (until
  # the next marker), or one before the stack's first frame, attaches to nothing.
  defp attach_call_site(line, [%{call_site: nil} = frame | rest]) do
    case Regex.run(@source_location, line) do
      [_match, file, num] -> [%{frame | call_site: {file, String.to_integer(num)}} | rest]
      nil -> [frame | rest]
    end
  end

  defp attach_call_site(_line, frames), do: frames

  @doc """
  Returns whether `output` reports a Mix compilation error in a test script.

  This identifies a mutation that broke test-suite compilation. It matches the
  `compile_error_banner/0` only when the captured path is a `.exs` file in one of
  `test_paths`, each app's test directories relative to the project root, keyed by the
  app's directory (`Mutare.Project.TestLayout`'s `paths`). Mix's preceding `==> app`
  heading identifies the base for a relative path. Without a heading, every app must agree.
  Absolute paths are matched relative to `sandbox` when supplied. Lib-file errors, scripts
  outside the test paths, and output without the banner return `false`.
  """
  @spec suite_compile_error?(String.t(), %{String.t() => [String.t()]}, Path.t() | nil) ::
          boolean()
  def suite_compile_error?(output, test_paths, sandbox \\ nil) when is_binary(output) do
    case Regex.run(compile_error_banner(), output, return: :index) do
      [{start, _}, location] ->
        file = :binary.part(output, location)

        String.ends_with?(file, ".exs") and
          test_script?(file, test_paths, sandbox, binary_part(output, 0, start))

      nil ->
        false
    end
  end

  defp test_script?(file, test_paths, sandbox, preceding) do
    case Path.type(file) do
      :absolute when is_binary(sandbox) ->
        path = Path.relative_to(Path.expand(file), Path.expand(sandbox))
        Enum.any?(test_paths, fn {_dir, dirs} -> under_test_path?(path, dirs) end)

      :relative ->
        relative_test_script?(file, test_paths, preceding)

      _ ->
        false
    end
  end

  defp relative_test_script?(file, %{"." => dirs}, _preceding), do: under_test_path?(file, dirs)

  # The heading is the app's `:app` name, and that is its directory under `apps/`: Mix
  # refuses to load an umbrella child whose directory is not its name (`Mix.Dep.Loader`).
  defp relative_test_script?(file, test_paths, preceding) do
    case Regex.scan(@app_heading, preceding, capture: :all_but_first) |> List.last() do
      [app] ->
        dir = "apps/" <> app
        under_test_path?(Path.join(dir, file), Map.get(test_paths, dir, []))

      nil ->
        map_size(test_paths) > 0 and
          Enum.all?(test_paths, fn {dir, dirs} -> under_test_path?(Path.join(dir, file), dirs) end)
    end
  end

  defp under_test_path?(path, dirs) do
    case Mutare.RelativePath.fold(path) do
      nil -> false
      relative -> Enum.any?(dirs, &Mutare.RelativePath.within?(relative, &1))
    end
  end

  @doc """
  Returns whether `output` shows the BEAM aborting because the atom table filled.

  This is the signature of a mutation that mints unbounded atoms. The runner
  treats that as a kill, like a timeout, because the suite cannot complete with
  the mutation active.

  This predicate only refines an otherwise-`:harness_error` exit in
  `Mutare.Sandbox.Command.outcome/6`; normal pass, fail, and timeout verdicts
  take precedence.
  """
  @spec atom_exhausted?(String.t()) :: boolean()
  def atom_exhausted?(output) when is_binary(output) do
    Regex.match?(@atom_table_exhausted, output)
  end

  @doc """
  Returns whether `output` shows the target's `Application.start/2` running and failing.

  This is the signature of a mutation reachable from application startup: `mix test`
  starts the app before it loads `test_helper.exs`, and the sandbox has already
  selected the mutant by then, so such a mutation aborts the boot instead of failing
  a test. The baseline boots the same sandbox green, so the runner treats a
  *persistent* one as a kill — see `Mutare.Sandbox.Command.outcome/6` and
  `Mutare.Runner.MutantRun`, which first spends the boot-contention retry budget so a
  transient startup collision is never charged as a detection.

  It matches Mix's `Could not start application` banner **only** when the reason names
  the `start/2` callback — the app exited in it, or it returned an error or a bad
  value. A banner that reports a missing application file, an unloadable app or a bad
  name is a broken sandbox, not a detection, and returns `false`.

  This predicate only refines an otherwise-`:harness_error` exit, and `boot_failure?/1`
  takes precedence over it: a node that died mid-boot with its diagnostic erased is
  unambiguously infra, whatever Mix managed to print.
  """
  @spec app_start_failure?(String.t()) :: boolean()
  def app_start_failure?(output) when is_binary(output) do
    Regex.match?(@app_start_failure, output)
  end

  @doc """
  Returns whether `output` reports an error, exit, or throw while evaluating configuration.

  Selection precedes configuration, so a mutation called from `runtime.exs` can
  raise before `Application.start/2`. The sandbox's runtime-config wrapper marks
  escaping errors, exits, and throws explicitly, surviving arbitrarily deep library calls.
  Config's evaluator frame or a `runtime.exs` script frame also identifies that
  boundary when present. Arbitrary exceptions and
  missing config files remain infrastructure failures. The baseline configured
  the same sandbox successfully; `Mutare.Sandbox.Command.outcome/6` treats this
  as `:app_start_failure`, subject to the same boot-contention retries and
  `boot_failure?/1` precedence as a failing application callback.
  """
  @spec config_failure?(String.t()) :: boolean()
  def config_failure?(output) when is_binary(output) do
    Regex.match?(@exception_header, output) and
      (Regex.match?(@config_failure_marker, output) or
         Regex.match?(@config_eval_frame, output) or Regex.match?(@runtime_config_frame, output))
  end

  @doc """
  Returns whether an error, exit, or throw escaped project evaluation.

  The sandbox's `mix.exs` wrapper emits explicit evidence before re-raising,
  retaining attribution when a deep library call loses every project stack frame.
  An exception alone, or a message merely mentioning `mix.exs`, is insufficient.
  `Mutare.Sandbox.Command.outcome/6` applies the same startup-kill policy as for
  configuration, including boot-contention retries and `boot_failure?/1` precedence.
  """
  @spec project_failure?(String.t()) :: boolean()
  def project_failure?(output) when is_binary(output) do
    Regex.match?(@exception_header, output) and Regex.match?(@project_failure_marker, output)
  end

  @doc """
  Returns whether `output` matches the known boot-failure harness error.

  The signature is the emulator's `terminating during boot` message paired with a
  secondary `:standard_error` failure. The original diagnostic is usually gone by
  then, and the common cause is resource or connection contention while concurrent
  workers start.

  The runner still records this as `:harness_error`, but it can show a more useful
  message and use the dedicated boot-failure retry budget. This predicate only
  refines an otherwise-`:harness_error` exit; normal pass, fail, and timeout
  verdicts take precedence.
  """
  @spec boot_failure?(String.t()) :: boolean()
  def boot_failure?(output) when is_binary(output) do
    Regex.match?(@boot_during_startup, output) and
      Regex.match?(@torn_down_standard_error, output)
  end

  # Chatter a `mix test` run prints on its way to anything interesting: compile
  # progress, ExUnit's seed/tag banner and `Finished in` footer, rows of progress
  # dots. Never the line that explains a failure. Read by `salient_line/1`, which
  # matches them against trimmed lines.
  @routine_prefixes [
    "Compiling ",
    "Generated ",
    "Running ExUnit with seed:",
    "Excluding tags:",
    "Including tags:",
    "Finished in "
  ]
  @progress_dots ~r/^\.+$/

  # Line starts that head a failure: a raised exception or exit (`** (RuntimeError)`,
  # `** (Mix)`, `** (EXIT from …)`) and a failed application start. `salient_line/1`
  # also counts the `error:` header, the dependency-check banners, and the boot-abort
  # slogan as failure heads, through their patterns above.
  @failure_prefixes ["** (", "Could not start application"]

  @doc """
  Returns the captured-output line most likely to explain a failed run, or `nil`.

  Blank lines and routine chatter (compile progress, ExUnit's seed/tag banner,
  progress dots, the `Finished in` footer) are skipped. Of what remains, the first
  line that heads a failure wins — a raised `** (…)`, an `error:` header, a
  dependency-check banner, a failed application start, a boot abort — else the
  first remaining line. Lines come back trimmed.

  `Mutare.Report.HarnessDiagnostic` uses it to summarise a `:harness_error` in one
  line; no verdict depends on it.
  """
  @spec salient_line(String.t()) :: String.t() | nil
  def salient_line(output) when is_binary(output) do
    lines =
      output
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or routine_line?(&1)))

    Enum.find(lines, &failure_head?/1) || List.first(lines)
  end

  defp routine_line?(line) do
    String.starts_with?(line, @routine_prefixes) or Regex.match?(@progress_dots, line)
  end

  defp failure_head?(line) do
    String.starts_with?(line, @failure_prefixes) or
      Regex.match?(@error_marker, line) or
      Regex.match?(@unchecked_dependencies, line) or
      Regex.match?(@diverged_dependencies, line) or
      Regex.match?(@boot_during_startup, line)
  end

  @doc """
  Return the last `lines` lines of captured Mix output.

  Used by baseline, coverage-probe, and Mix-task errors to show enough context
  without printing an entire suite run.
  """
  @spec output_tail(String.t(), pos_integer()) :: String.t()
  def output_tail(output, lines \\ 20) when is_binary(output) do
    output |> String.split("\n") |> Enum.take(-lines) |> Enum.join("\n")
  end
end
