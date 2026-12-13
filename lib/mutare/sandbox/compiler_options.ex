defmodule Mutare.Sandbox.CompilerOptions do
  @moduledoc """
  The switches that tune the **one** metamutant compile for speed.

  Mutare compiles the metamutant exactly once before any mutant runs. Inference
  and verification feed diagnostics, so disabling them changes no runtime
  behavior. The SSA alias optimization does affect generated code; measurements
  found its compile cost bought no meaningful runtime benefit for the measured
  AST-rewriting suite, but binary-building loops do benefit. The default keeps the
  measured compilation saving; see NOTES "Rechecking SSA alias analysis" for the
  workload-dependent tradeoff. Three switches, one home (this module), three delivery routes:

    * `compiler_env/0` — the `ERL_COMPILER_OPTIONS` entry `Mutare.Runner`
      applies to the single `mix compile` (the SSA alias pass off).
    * `compile_args/1` — extra `mix compile` CLI switches for the same
      invocation (`--no-verification`, Elixir ≥ 1.19: skips the
      `Module.ParallelChecker` verify pass — undefined-remote warnings and
      cross-module type checking).
    * `project_source/1` — wraps project modules declared in the sandbox's `mix.exs` so their
      effective `elixirc_options` always disable type-signature *inference*.
      This survives Mix's project cache and applies on every sandbox boot,
      including umbrella children and projects with a custom config path. It
      reports whether the wrapper was applied and, when it was not, why. Some source
      forms cannot be wrapped; those projects compile with inference on.

  The same wrapper is where the sandbox replaces a project's `test` alias: handed the
  alias's steps, `project_source/2` leaves them in the module for the hook, which puts two
  aliases in the `aliases:` that `project/0` returns. `test` keeps only its `test` entry,
  so a sandbox `mix test` runs the `test` task with the alias's own arguments and none of
  its other tasks (`Mutare.Project.TestAlias`). The tasks before it go to a second alias
  (`setup_task/0`), which ends in the task of its own name: a recursive task that does
  nothing, defined by the bootstrap. That task stands where `test` stood, so running the
  alias takes Mix through the setup as `mix test` did, an umbrella's apps included, and
  stops short of the tests (`Mutare.Runner` does, before the baseline). A declined wrap leaves the alias as
  the project wrote it.

  `seed_manifest/1` reconciles the inference option in a transplanted Elixir
  compile manifest with that wrapper. Without it, Elixir 1.18/1.19 detects changed
  `elixirc_options` and discards every seeded app beam on the first compile. It
  must run only for an app `project_source/1` reported wrapping: applied to one
  compiling with inference on, it manufactures the very mismatch it exists to
  prevent, and the seed reports reuse for a build Mix discards.

  The last two exist because Elixir's type checker (≥ 1.18/1.19) is
  pathological on metamutant-shaped code: measured on phoenix_live_view
  (~23k sites), inference + verification take a 14 s compile past 80 *minutes*;
  with both off it is 14 s again. See NOTES "Type inference and verification
  off for the metamutant compile".

  A per-mutant `mix test` never recompiles the lib (sources unchanged), so the
  env and args carry nothing there. The project option remains the same on later
  baseline/probe boots, preventing inference configuration changes from making
  Mix recheck the metamutant.
  """

  @erl_compiler_options_env "ERL_COMPILER_OPTIONS"

  @doc """
  The name of the env var `compiler_env/0` sets (`#{@erl_compiler_options_env}`).
  Listed in `Mutare.Sandbox.Command.Invocation.reserved_env_names/0`, since the
  compile appends the partition entry after this one.
  """
  @spec env_var() :: String.t()
  def env_var, do: @erl_compiler_options_env

  # Disable only the SSA *alias-analysis* sub-pass (`beam_ssa_alias`, which proves
  # term uniqueness to enable destructive in-place updates) on the one metamutant
  # compile. It is the dominant cost when compiling the metamutant's tuple-heavy
  # generated selectors (~45% of `beam_ssa_opt` on a tuple-heavy module), yet
  # had no measurable runtime cost in the original AST-rewriting suite sample.
  # This does change generated code: binary-building loops can lose private_append
  # and become slower. Retain the default pending broader suite measurements; see
  # NOTES "Rechecking SSA alias analysis" and bench/alias_analysis.exs. (Contrast
  # `no_ssa_opt`, all SSA optimisation off: a bigger compile win but ~5% slower per
  # mutant run, paid N times — net-negative, like disabling protocol consolidation.)
  # Safe on every OTP: an unknown compiler option is silently ignored, so this is a
  # no-op before the pass existed (pre-OTP-25). See NOTES "Compiler options for the
  # one metamutant compile".
  @metamutant_compile_opt "no_ssa_opt_alias"

  @doc """
  Env entries that tune the **one** metamutant compile for speed: an
  `ERL_COMPILER_OPTIONS` disabling the SSA alias-analysis pass
  (`#{@metamutant_compile_opt}`).

  Read by `Mutare.Runner` for the single `mix compile`. Scoped there on purpose: a
  per-mutant `mix test` never recompiles the lib (sources unchanged), so it carries
  nothing. Merges with any `ERL_COMPILER_OPTIONS` already in the environment so a
  user's own compiler options survive — ours is prepended (`erl_compiler_options/1`).
  """
  @spec compiler_env() :: [{String.t(), String.t()}]
  def compiler_env do
    inherited = System.get_env(@erl_compiler_options_env)
    [{@erl_compiler_options_env, erl_compiler_options(inherited)}]
  end

  # `mix compile --no-verification` exists since Elixir 1.19 (the release that
  # split verification into its own pass). Passing an unknown switch makes `mix
  # compile` abort, which would sink the one build — so the flag is version-gated,
  # not probed. Pre-1.19 verification is also far cheaper (no cross-module type
  # checking), so nothing meaningful is forgone there.
  @no_verification_since "1.19.0"

  @doc """
  Extra `mix compile` CLI switches for the metamutant compile.

  `--no-verification` (Elixir ≥ #{@no_verification_since}) skips the
  `Module.ParallelChecker` verify pass — undefined-remote-function warnings and
  cross-module type checking. Warnings on a build artifact are noise, and the
  type checker is pathological on metamutant-shaped code (measured: ~12 minutes
  on phoenix_live_view *with inference already off*). Poison detection is
  unaffected: it reads hard compile **errors**, which are raised during
  compilation, not verification.

  `version` defaults to the running Elixir; it is a parameter so the gate is
  unit-testable.
  """
  @spec compile_args(String.t()) :: [String.t()]
  def compile_args(version \\ System.version()) do
    if Version.match?(version, ">= #{@no_verification_since}"),
      do: ["--no-verification"],
      else: []
  end

  # Loaded once per sandbox VM, even when an umbrella loads many mix.exs files.
  # The before-compile hook runs after the target's own hooks, so project/0 may
  # itself be macro-generated. Only a module registered as a Mix project *that
  # already defines* project/0 changes — `use Mix.Project` alone does not define
  # it, and `defoverridable` on a missing function would abort the sandbox mix.exs
  # rather than the target's own later failure. No Mutare dependency or
  # undocumented Mix.ProjectStack API is needed.
  @project_hook :mutare_sandbox_compiler_options
  @module_value_var :mutare_sandbox_module_value
  # Set in a project module whose `test` alias the hook replaces: to the replacement, and
  # to the alias that runs the setup the replacement leaves out.
  @test_alias_attr :mutare_sandbox_test_alias
  @test_setup_attr :mutare_sandbox_test_setup
  # The setup alias, and the task it ends in. A Mix task has to live under `Mix.Tasks`;
  # the name keeps clear of `Mix.Tasks.Mutare`, which a target that depends on Mutare
  # (Mutare itself, self-hosting) already has.
  @setup_task "mutare_sandbox.test_setup"
  @setup_task_module Mix.Tasks.MutareSandbox.TestSetup
  @project_bootstrap (quote do
                        unless Code.ensure_loaded?(unquote(@setup_task_module)) do
                          defmodule unquote(@setup_task_module) do
                            @moduledoc false
                            use Mix.Task

                            @recursive true

                            @impl true
                            def run(_args), do: :ok
                          end
                        end

                        unless Code.ensure_loaded?(unquote(@project_hook)) do
                          defmodule unquote(@project_hook) do
                            defmacro __before_compile__(env) do
                              if {Mix.Project, :__after_compile__} in Module.get_attribute(
                                   env.module,
                                   :after_compile
                                 ) and Module.defines?(env.module, {:project, 0}) do
                                test = Module.get_attribute(env.module, unquote(@test_alias_attr))

                                setup =
                                  Module.get_attribute(env.module, unquote(@test_setup_attr))

                                setup_alias = unquote(String.to_atom(@setup_task))

                                aliased =
                                  if test do
                                    quote do
                                      aliases =
                                        (project[:aliases] || [])
                                        |> Keyword.put(:test, unquote(test))
                                        |> Keyword.put(unquote(setup_alias), unquote(setup))

                                      Keyword.put(project, :aliases, aliases)
                                    end
                                  else
                                    quote(do: project)
                                  end

                                quote do
                                  defoverridable project: 0

                                  def project do
                                    project = super()

                                    project =
                                      if :infer_signatures in Code.available_compiler_options() do
                                        options =
                                          Keyword.put(
                                            project[:elixirc_options] || [],
                                            :infer_signatures,
                                            false
                                          )

                                        Keyword.put(project, :elixirc_options, options)
                                      else
                                        project
                                      end

                                    unquote(aliased)
                                  end
                                end
                              end
                            end
                          end
                        end
                      end)

  @bootstrap_source Macro.to_string(@project_bootstrap)
  @bootstrap_quoted Code.string_to_quoted!(@bootstrap_source)

  @doc """
  Override inference in the sandbox copy of a Mix project's effective options, and its
  `test` alias when `test_alias` gives the steps to put in its place.

  Returns `{:hooked, source}` when a hook was attached to a module defined in this file,
  and `{:declined, source, reason}` otherwise, `reason` briefly describing why no hook was attached.
  The caller needs both. `Mutare.Sandbox.Seed` may only realign the compile manifest of an
  app that really will compile with inference off, and the source alone does not establish that:
  a file that defines no module of its own still comes back *changed* (the bootstrap is
  prepended unconditionally), so `!=` is not a proxy for it. And a declined project compiles
  with inference on, which on metamutant-shaped code can stretch the one compile from
  seconds to hours, so the reason is included in sandbox diagnostics.

  A `before_compile` hook wraps `project/0`, preserving its computed configuration
  and every other compiler option. Only sandbox project files are rewritten;
  the target's original options remain untouched. Unsupported Elixir versions
  retain the original configuration. Quoted module definitions are left alone.

  The function returns `{:declined, source, reason}` with the original source byte-for-byte when:

    * the source does not parse;
    * the rewritten file does not parse, or Elixir reads it back as anything other than
      the bootstrap followed by the original with each module body hooked.
      The two are compared as parsed programs, ignoring only spellings that evaluate
      alike (metadata, block nesting, an empty block as `nil`, a charlist as a `~c`
      sigil), so a render that still parses but moved an expression, altered a literal,
      or lost a hook is caught instead of becoming the sandbox's entry point;
    * the rewrite raises, throws, or exits.

  Parsing and rendering are best-effort, so an unused umbrella child or a scaffolding
  template cannot abort sandbox preparation. Keeping the original merely leaves inference
  on, where a `mix.exs` rendered into a different program would break the sandbox or
  change what it builds.

  For a `mix.exs` defining no module of its own, the result is also `:declined`, but includes rewritten source (the
  bootstrap is inert there): a project module built entirely in an externally required
  file is outside this source rewrite, and its compiler options must currently disable
  inference themselves.

  `:hooked` reports the source rewrite, which is one step short of certainty: the hook
  itself checks at compile time that the module is a Mix project defining `project/0`, so
  a `mix.exs` holding only an unrelated helper module alongside a required-in project
  reports `:hooked` and is nonetheless declined. Nothing observable before the compile can
  close that gap, and the manifest is stamped before it.

  Merely setting `Code.put_compiler_option(:infer_signatures, false)` before
  compilation is insufficient: Elixir 1.20 Mix unconditionally derives inference
  from `elixirc_options`, defaulting to true. Updating the current project stack
  also fails when Mix pushes a cached umbrella project again. Wrapping the
  project's return value covers both cases without interpreting its build code.
  """
  @spec project_source(String.t(), Mutare.Project.TestAlias.steps() | nil) ::
          {:hooked, String.t()} | {:declined, String.t(), String.t()}
  def project_source(source, test_alias \\ nil), do: project_source(source, test_alias, &render/1)

  # The seam the declining paths are tested through: `render` stands in for Sourceror's
  # renderer, so a test can make the rewrite unfaithful, unparseable, or abort.
  @doc false
  @spec project_source(
          String.t(),
          Mutare.Project.TestAlias.steps() | nil,
          (Macro.t() -> String.t())
        ) ::
          {:hooked, String.t()} | {:declined, String.t(), String.t()}
  def project_source(source, test_alias, render) do
    with {:ok, ast} <- read(Sourceror.parse_string(source), "it does not parse"),
         {ast, {hooked?, _}} = wrap_project_modules(ast, {false, test_alias}),
         rendered = @bootstrap_source <> "\n\n" <> render.(ast) <> "\n",
         :ok <- same_program(rendered, source, test_alias) do
      if hooked?,
        do: {:hooked, rendered},
        else: {:declined, rendered, "it defines no module of its own to hook"}
    else
      {:error, reason} -> {:declined, source, reason}
    end
  rescue
    e -> {:declined, source, "the rewrite raised: " <> Exception.message(e)}
  catch
    kind, reason -> {:declined, source, "the rewrite aborted (#{kind} #{inspect(reason)})"}
  end

  defp render(ast), do: Sourceror.to_string(ast, Mutare.AST.render_opts())

  # Renders are not guaranteed to round-trip, and this file is the sandbox's entry point, so
  # parsing is not enough: a render that still parses but moved an expression, altered a
  # literal, or dropped a hook would ship a `mix.exs` that builds something else, or claim a
  # hook `Seed` then trusts. Accept it only if Elixir reads back the program we meant — the
  # bootstrap, then the original as Elixir reads it, hooked by the same walk.
  defp same_program(rendered, source, test_alias) do
    with {:ok, actual} <- read(quoted(rendered), "the rewritten file does not parse"),
         {:ok, original} <- read(quoted(source), "it does not parse") do
      {expected, _acc} = wrap_project_modules(original, {false, test_alias})

      if normalize(actual) == normalize({:__block__, [], [@bootstrap_quoted, expected]}),
        do: :ok,
        else: {:error, "rewriting it would change its meaning"}
    end
  end

  defp quoted(string), do: Code.string_to_quoted(string, emit_warnings: false)

  # Either parser's result, a syntax error reduced to one line. Sourceror and
  # `Code.string_to_quoted/2` report the same `{location, message, token}` triple, where the
  # raising variants would put a multi-line snippet into a progress note.
  defp read({:ok, ast}, _failure), do: {:ok, ast}

  defp read({:error, {location, message, token}}, failure),
    do: {:error, "#{failure} (line #{location[:line]}: #{syntax_error(message, token)})"}

  defp syntax_error({prefix, suffix}, token), do: prefix <> token <> suffix
  defp syntax_error(message, token), do: message <> token

  # Two readings of one program may differ in metadata and in how a few things are spelled, and
  # in nothing else that evaluation can see. A render may parenthesise a module body into a
  # block of its own, whose statements run exactly as they would inline, the last still giving
  # the value; it spells an empty body as the `nil` that body evaluates to; and it may spell a
  # single-quoted charlist as the `~c` sigil that expands to the same list at compile time
  # (seen in call arguments and statements, not inside a keyword value). So blocks splice into
  # their parent, a one-statement block is its statement (which also unwraps the hook's literal
  # encoding), an empty block is `nil`, and a `~c` sigil without interpolation or modifiers is
  # its charlist. An interpolated one stays a sigil, so a render that re-spells it declines.
  defp normalize(ast) do
    Macro.postwalk(ast, fn
      {:__block__, _meta, exprs} ->
        exprs |> Enum.flat_map(&statements/1) |> block()

      {:sigil_c, _meta, [{:<<>>, _, [chars]}, []]} when is_binary(chars) ->
        chars |> Macro.unescape_string() |> String.to_charlist()

      {form, _meta, args} ->
        {form, [], args}

      node ->
        node
    end)
  end

  # Children are already normalised, so any block left here holds two or more statements.
  defp statements({:__block__, _meta, exprs}), do: exprs
  defp statements(expr), do: [expr]

  defp block([]), do: nil
  defp block([expr]), do: expr
  defp block(exprs), do: {:__block__, [], exprs}

  # Walks the source, hooking every module defined in it, and reports whether it hooked any.
  # The flag rides along rather than being recovered from the result, because the rendered
  # string cannot distinguish "no module here" from "hook attached". The `test` alias to
  # put in each hooked module rides beside it, unchanged.

  # A quote is data that can leave the sandbox, including through a macro defined
  # in mix.exs. Never give its modules a dependency on our bootstrap. The bare form is
  # the only one to guard, and the asymmetry with `module_definition?/1` — which does
  # recognise a qualified `Kernel.defmodule` — is deliberate: `quote` is a special form
  # with no qualified spelling, so `Kernel.quote` names no macro. It is an undefined
  # remote call that evaluates its `do:` block eagerly, making a `defmodule` inside it a
  # real definition that must be hooked like any other.
  defp wrap_project_modules({:quote, _meta, _args} = node, acc), do: {node, acc}

  defp wrap_project_modules({form, meta, args}, acc) when is_list(args) do
    {form, acc} = wrap_project_modules(form, acc)
    {args, {_hooked?, test_alias} = acc} = wrap_project_modules(args, acc)
    node = {form, meta, args}

    case node do
      {form, meta, [name, [{do_key, body}]]} ->
        if module_definition?(form) and Mutare.AST.key_atom(do_key) == :do do
          hooked = hook_project_module(body, test_alias)
          {{form, meta, [name, [{do_key, hooked}]]}, {true, test_alias}}
        else
          {node, acc}
        end

      _ ->
        {node, acc}
    end
  end

  defp wrap_project_modules({left, right}, acc) do
    {left, acc} = wrap_project_modules(left, acc)
    {right, acc} = wrap_project_modules(right, acc)
    {{left, right}, acc}
  end

  defp wrap_project_modules(list, acc) when is_list(list),
    do: Enum.map_reduce(list, acc, &wrap_project_modules/2)

  defp wrap_project_modules(node, acc), do: {node, acc}

  defp module_definition?(:defmodule), do: true

  defp module_definition?({:., _, [{:__aliases__, _, parts}, :defmodule]}),
    do: parts in [[:Kernel], [:"Elixir", :Kernel]]

  defp module_definition?(_), do: false

  # The hook is registered *after* the body: before-compile hooks run in registration
  # order, and ours must run after the target's own, so a `project/0` those generate is
  # already defined when ours looks for it. Registering an attribute evaluates to `:ok`,
  # though, and `defmodule` returns its body's value as the fourth element of its
  # `{:module, _, _, value}` — so the body's value is kept in a variable and restated last,
  # for a mix.exs that pattern-matches on it. The variable is a plain name once rendered, so
  # its spelling is chosen to collide with nothing a mix.exs would write itself.
  #
  # The steps of a `test` alias to put in place are left in two attributes for the hook,
  # which reads them as it wraps `project/0`: the `test` entry, and the setup followed by
  # the task that ends it. A file may define other modules; the attributes are inert there.
  defp hook_project_module(body, test_alias) do
    hook = Mutare.AST.literal(@project_hook)
    value = Macro.var(@module_value_var, nil)

    quote do
      unquote(value) = unquote(body)
      unquote_splicing(test_alias_attributes(test_alias))
      @before_compile unquote(hook)
      unquote(value)
    end
  end

  defp test_alias_attributes(nil), do: []

  defp test_alias_attributes({setup, test}) do
    [
      put_attribute(@test_alias_attr, [test]),
      put_attribute(@test_setup_attr, setup ++ [@setup_task])
    ]
  end

  defp put_attribute(name, entries) do
    name = Mutare.AST.literal(name)
    entries = Enum.map(entries, &{:__block__, [], [&1]})
    # Spelled with no quote context, as the parser reads it back (`same_program/3`).
    module = {:__MODULE__, [], nil}
    quote(do: Module.put_attribute(unquote(module), unquote(name), unquote(entries)))
  end

  @doc """
  The task that runs the setup of every `test` alias `project_source/2` replaced: an
  alias in each such project, and elsewhere a task that does nothing.
  """
  @spec setup_task() :: String.t()
  def setup_task, do: @setup_task

  @doc """
  Align a freshly seeded Elixir manifest with the sandbox inference override.

  Only the inference entry of the compiler cache key changes. Existing beams
  remain valid with inference disabled; all other options, source paths and
  dependency/configuration records retain their ordinary invalidation behavior.
  This must only run when transplanting the target's build, never on a retained
  sandbox build or a dependency build.

  Mix's manifest is private: recognize the 1.18/1.19 layouts (versions 26–29),
  and leave unknown layouts alone, allowing Mix to cold-compile if necessary.
  Elixir 1.20 removes inference from this key and needs no adjustment here.
  """
  @spec seed_manifest(term()) :: term()
  def seed_manifest(manifest)
      when is_tuple(manifest) and tuple_size(manifest) in 9..11 and
             elem(manifest, 0) in 26..29 and is_map(elem(manifest, 1)) and
             is_map(elem(manifest, 2)) do
    if :infer_signatures in Code.available_compiler_options() do
      put_elem(manifest, 5, seed_cache_key(elem(manifest, 5)))
    else
      manifest
    end
  end

  def seed_manifest(manifest), do: manifest

  defp seed_cache_key({options, paths, optional?})
       when is_list(options) and is_list(paths) and is_boolean(optional?),
       do: {seed_options(options), paths, optional?}

  defp seed_cache_key({options, paths, cwd, optional?})
       when is_list(options) and is_list(paths) and is_binary(cwd) and is_boolean(optional?),
       do: {seed_options(options), paths, cwd, optional?}

  defp seed_cache_key(key), do: key

  # Same ordering as project_source/1, including when Mix merges an xref
  # :no_warn_undefined entry to the options before forming its cache key.
  defp seed_options(options),
    do: Keyword.put(options, :infer_signatures, false)

  @doc """
  Build the `ERL_COMPILER_OPTIONS` value for the metamutant compile: prepend
  `#{@metamutant_compile_opt}` to any `inherited` value (an Erlang term-list string,
  or `nil`/`""` for none), always returning a well-formed `[...]` list string. Pure,
  so the merge is unit-testable.
  """
  @spec erl_compiler_options(String.t() | nil) :: String.t()
  def erl_compiler_options(inherited) do
    case inherited && String.trim(inherited) do
      blank when blank in [nil, ""] ->
        "[#{@metamutant_compile_opt}]"

      trimmed ->
        # Strip the inherited list's outer brackets only (`binary_part`, not `trim` —
        # a nested `[…]` or a trailing `]` inside a term must survive) and splice our
        # option in front; a bare term gets wrapped into a list with it.
        inner =
          if bracketed_list?(trimmed) do
            trimmed |> binary_part(1, byte_size(trimmed) - 2) |> String.trim()
          else
            trimmed
          end

        if inner == "",
          do: "[#{@metamutant_compile_opt}]",
          else: "[#{@metamutant_compile_opt}, #{inner}]"
    end
  end

  defp bracketed_list?(str),
    do: String.starts_with?(str, "[") and String.ends_with?(str, "]")
end
