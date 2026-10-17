defmodule Mutare.UmbrellaTest do
  @moduledoc """
  End-to-end umbrella coverage: generate a two-app umbrella (web depends on core,
  with a cross-app test), run mutation testing against it with real `mix test`
  subprocesses, and prove the umbrella loop — copy the whole umbrella, mutate the
  scoped apps, classify, and report survivors with `apps/<app>/...` paths.
  """
  # Subprocess-bound: runs beside the in-process tests, one module at a time within its
  # group (`test_helper.exs` says why there are three).
  use ExUnit.Case, async: true, group: :subprocess_2

  import Mutare.Test.ExUnitSummary, only: [tests_run: 1]

  alias Mutare.Test.Umbrella

  # Pin to arithmetic swaps: the fixture's sites are `+` (core) and `*` (web), so
  # the counts stay small and deterministic across both apps.
  @probe [Mutare.Mutators.Arithmetic]

  # An app whose tests are in test/, once `test_paths_from_config!/1` makes its mix.exs read
  # that from the umbrella's config; read without config, as discovery reads it, it says spec/.
  @config_alpha %{
    project: [test_paths: ["spec"]],
    files: %{
      "lib/alpha.ex" => "defmodule Alpha do\n  def double(x), do: x * 2\nend\n",
      "test/alpha_test.exs" => """
      defmodule AlphaTest do
        use ExUnit.Case
        test "double", do: assert(Alpha.double(3) == 6)
      end
      """
    }
  }

  defp test_paths_from_config!(over) do
    alpha_mix = Path.join(over.umbrella, "apps/alpha/mix.exs")

    File.write!(
      alpha_mix,
      String.replace(
        File.read!(alpha_mix),
        ~s{[test_paths: ["spec"]]},
        ~s{[test_paths: Application.get_env(:alpha, :test_paths, ["spec"])]}
      )
    )

    File.write!(Path.join(over.umbrella, "config/config.exs"), """
    import Config
    config :alpha, test_paths: ["test"]
    """)
  end

  @moduletag :runner
  # Several `mix` subprocesses against a full umbrella (compile + baseline +
  # probe + one per mutant).
  @moduletag timeout: 240_000

  setup do
    Umbrella.build(:calc_umbrella, %{
      core: %{
        files: %{
          "lib/core.ex" => """
          defmodule Core do
            def add(a, b), do: a + b
          end
          """,
          "test/core_test.exs" => """
          defmodule CoreTest do
            use ExUnit.Case
            test "add", do: assert(Core.add(2, 3) == 5)
          end
          """
        }
      },
      web: %{
        deps: [:core],
        files: %{
          "lib/web.ex" => """
          defmodule Web do
            def total(a, b), do: Core.add(a, b) * 2
          end
          """,
          "test/web_test.exs" => """
          defmodule WebTest do
            use ExUnit.Case
            # Cross-app: exercises Core.add through Web.
            test "total", do: assert(Web.total(2, 3) == 10)
          end
          """
        }
      }
    })
  end

  test "discovers and mutates sources across umbrella apps", %{
    umbrella: umbrella,
    sandbox: sandbox
  } do
    assert {:ok, run} = Mutare.run(umbrella, sandbox: sandbox, mutators: @probe)

    files = run.results |> Enum.map(& &1.site.file) |> Enum.uniq()
    assert "apps/core/lib/core.ex" in files
    assert "apps/web/lib/web.ex" in files

    # Mutant locations are root-relative to the umbrella, under each app's lib/.
    assert Enum.all?(run.results, &String.starts_with?(&1.site.file, "apps/"))
  end

  test "the selector activates per app: every mutant is killed", %{
    umbrella: umbrella,
    sandbox: sandbox
  } do
    assert {:ok, run} = Mutare.run(umbrella, sandbox: sandbox, mutators: @probe)

    # The fixture's tests pin every site (core's `+`, web's `*`), so a working
    # per-app selector kills them all. A false survivor here means the bootstrap
    # did not activate in some app — the catastrophic umbrella failure mode.
    refute run.results == []

    assert Enum.all?(run.results, &(&1.status == :killed)),
           "unexpected non-kills: #{inspect(Enum.reject(run.results, &(&1.status == :killed)) |> Enum.map(&{&1.site.file, &1.status}))}"
  end

  test "the metamutant build is warning-clean and compiles once", %{
    umbrella: umbrella,
    sandbox: sandbox
  } do
    assert {:ok, run} = Mutare.run(umbrella, sandbox: sandbox, mutators: @probe)
    assert [_ | _] = run.results

    # The coverage helper (`:mutare_cov`) lives in a generated sibling app the
    # mutated apps declare no dep on, so the umbrella may compile a caller before
    # it — an xref "undefined function" warning that mix replays from its manifest
    # on every `mix test` *without* recompiling. `Transform`'s per-module
    # `@compile {:no_warn_undefined, …}` silences it. Per-mutant runs reuse the one
    # build, so a clean output proves both properties at once: no warning leaks,
    # and compile-once still holds (no per-mutant recompile).
    for result <- run.results do
      refute result.output =~ "is undefined",
             "undefined-function warning leaked for #{result.site.file}:\n#{result.output}"

      refute result.output =~ "Compiling",
             "per-mutant run recompiled (compile-once broken) for #{result.site.file}:\n#{result.output}"
    end
  end

  test "coverage records root-relative test files and selects per file", %{
    umbrella: umbrella,
    sandbox: sandbox
  } do
    assert {:ok, run} = Mutare.run(umbrella, sandbox: sandbox, mutators: @probe)

    # The probe's dump is keyed by *umbrella-root-relative* test files, not the
    # app-relative paths a per-app cwd would otherwise produce.
    assert {:ok, coverage} = Mutare.Coverage.read_dump(Path.join(sandbox, "mutare_cov.terms"))
    keys = Map.keys(coverage.by_file)
    assert "apps/core/test/core_test.exs" in keys
    assert "apps/web/test/web_test.exs" in keys

    # web's `*` lives only in Web.total, exercised only by web_test.exs — so that
    # mutant runs that one file (1 test), not the whole umbrella suite.
    web = Enum.find(run.results, &(&1.site.file == "apps/web/lib/web.ex"))
    assert web.status == :killed
    assert tests_run(web.output) == 1
  end

  test "a --formatter a test alias passes still leaves each file with its app", %{
    umbrella: umbrella,
    sandbox: sandbox
  } do
    # Mix reconfigures ExUnit after the helper, and a command-line formatter replaces every
    # formatter the helper added: what notes each file's app must not be one.
    root_mix = Path.join(umbrella, "mix.exs")

    File.write!(
      root_mix,
      String.replace(
        File.read!(root_mix),
        "deps: []",
        ~s{deps: [], aliases: [test: "test --formatter ExUnit.CLIFormatter"]}
      )
    )

    assert {:ok, run} = Mutare.run(umbrella, sandbox: sandbox, mutators: @probe)

    web = Enum.find(run.results, &(&1.site.file == "apps/web/lib/web.ex"))
    assert web.status == :killed
    assert web.selection != :suite
    assert tests_run(web.output) == 1
  end

  test "a broad (:full) run is narrowed to the owning app + its dependents" do
    # core <- web (web depends on core); solo is independent. A whole-suite-per
    # -mutant (:full) run of a core mutant must touch core + web (the possible
    # killers) but NOT solo — narrowing by the dependency graph, never below it.
    over =
      Mutare.Test.Umbrella.build(:scope_umbrella, %{
        core: %{
          files: %{
            "lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n",
            "test/core_test.exs" => """
            defmodule CoreTest do
              use ExUnit.Case
              test "double", do: assert(Core.double(3) == 6)
            end
            """
          }
        },
        web: %{
          deps: [:core],
          files: %{
            "lib/web.ex" => "defmodule Web do\n  def run(x), do: Core.double(x) + 1\nend\n",
            "test/web_test.exs" => """
            defmodule WebTest do
              use ExUnit.Case
              test "run", do: assert(Web.run(3) == 7)
            end
            """
          }
        },
        solo: %{
          files: %{
            "lib/solo.ex" => "defmodule Solo do\n  def f, do: :ok\nend\n",
            "test/solo_test.exs" => """
            defmodule SoloTest do
              use ExUnit.Case
              test "f", do: assert(Solo.f() == :ok)
            end
            """
          }
        }
      })

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full,
               project: Mutare.Project.resolve(over.umbrella, apps: ["core"])
             )

    core = Enum.find(run.results, &(&1.site.file == "apps/core/lib/core.ex"))
    assert core.status == :killed
    assert core.selection == :app
    # The umbrella prints `==> <app>` only for apps it actually runs. core's
    # dependent (web) ran; the independent solo was excluded by the narrowing.
    assert core.output =~ "==> web"
    refute core.output =~ "solo"
  end

  test "an app's own test_paths: are wrapped, recorded and narrowed to" do
    # core keeps its tests in spec/ (its `test/` holds only a helper Mix never loads), so
    # both the coverage probe and a broad run narrowed to core must reach spec/.
    over =
      Mutare.Test.Umbrella.build(:spec_umbrella, %{
        core: %{
          project: [test_paths: ["spec"]],
          files: %{
            "lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n",
            "spec/test_helper.exs" => "ExUnit.start()\n",
            "spec/core_test.exs" => """
            defmodule CoreTest do
              use ExUnit.Case
              test "double", do: assert(Core.double(3) == 6)
            end
            """
          }
        },
        solo: %{
          files: %{
            "lib/solo.ex" => "defmodule Solo do\n  def f, do: :ok\nend\n",
            "test/solo_test.exs" => """
            defmodule SoloTest do
              use ExUnit.Case
              test "f", do: assert(Solo.f() == :ok)
            end
            """
          }
        }
      })

    assert {:ok, run} = Mutare.run(over.umbrella, sandbox: over.sandbox, mutators: @probe)
    assert [core] = Enum.filter(run.results, &(&1.site.file == "apps/core/lib/core.ex"))
    assert core.status == :killed
    assert core.selection == :tests
    assert tests_run(core.output) == 1

    assert {:ok, coverage} =
             Mutare.Coverage.read_dump(Path.join(over.sandbox, "mutare_cov.terms"))

    assert "apps/core/spec/core_test.exs" in Map.keys(coverage.by_file)

    assert {:ok, full} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full,
               project: Mutare.Project.resolve(over.umbrella, apps: ["core"])
             )

    assert [core] = full.results
    assert core.status == :killed
    assert core.selection == :app
    refute core.output =~ "solo"
  end

  test "a mutant in core is killed only through a cross-app web test" do
    # core has no test of its own here; only WebTest (in a *different* app)
    # exercises Core.double through Web. The mutant must still be killed — proving
    # the selector is live when a sibling app's suite runs the mutated line.
    over =
      Mutare.Test.Umbrella.build(:cross_umbrella, %{
        core: %{
          files: %{"lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n"}
        },
        web: %{
          deps: [:core],
          files: %{
            "lib/web.ex" => "defmodule Web do\n  def run(x), do: Core.double(x)\nend\n",
            "test/web_test.exs" => """
            defmodule WebTest do
              use ExUnit.Case
              test "run", do: assert(Web.run(3) == 6)
            end
            """
          }
        }
      })

    assert {:ok, run} = Mutare.run(over.umbrella, sandbox: over.sandbox, mutators: @probe)

    assert [_ | _] = run.results
    assert Enum.all?(run.results, &(&1.status == :killed))
    assert Enum.all?(run.results, &(&1.site.file == "apps/core/lib/core.ex"))
  end

  test "a runtime: false sibling dep declared under suite configuration can still kill" do
    # web depends on core with `runtime: false`: Mix omits core from web's compiled
    # `.app` `applications`, yet Web.run calls Core.double and WebTest exercises it.
    # core has no tests of its own, so narrowing this broad (:full) run by the
    # *runtime* graph would run core's empty suite alone and report a false
    # survivor. The declared graph keeps web as a dependent: killed, through web.
    over =
      Mutare.Test.Umbrella.build(:runtime_false_umbrella, %{
        core: %{
          files: %{"lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n"}
        },
        web: %{
          deps: [{:core, runtime: false}],
          files: %{
            "lib/web.ex" => "defmodule Web do\n  def run(x), do: Core.double(x)\nend\n",
            "test/web_test.exs" => """
            defmodule WebTest do
              use ExUnit.Case
              test "run", do: assert(Web.run(3) == 6)
            end
            """
          }
        }
      })

    File.write!(Path.join(over.umbrella, "config/config.exs"), """
    import Config
    config :web, use_core: true
    """)

    web_mix = Path.join(over.umbrella, "apps/web/mix.exs")

    File.write!(
      web_mix,
      String.replace(
        File.read!(web_mix),
        "defp deps, do: [{:core, in_umbrella: true, runtime: false}]",
        """
        defp deps do
          if Application.get_env(:web, :use_core, false),
            do: [{:core, in_umbrella: true, runtime: false}],
            else: []
        end
        """
      )
    )

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full,
               project: Mutare.Project.resolve(over.umbrella, apps: ["core"])
             )

    assert [_ | _] = run.results
    assert Enum.all?(run.results, &(&1.site.file == "apps/core/lib/core.ex"))
    assert Enum.all?(run.results, &(&1.status == :killed))
    assert Enum.all?(run.results, &(&1.selection == :app))
    assert Enum.all?(run.results, &(&1.output =~ "==> web"))
  end

  test "a broad run falls back to the suite when the app's test directory is its root" do
    over =
      Umbrella.build(:root_test_paths, %{
        core: %{
          project: [test_paths: ["."]],
          files: %{
            "lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n",
            "test_helper.exs" => "ExUnit.start()\n",
            "core_test.exs" => """
            defmodule CoreTest do
              use ExUnit.Case
              test "double", do: assert(Core.double(3) == 6)
            end
            """
          }
        }
      })

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full
             )

    assert [core] = run.results
    assert core.selection == :suite
    assert core.status == :killed
    assert tests_run(core.output) == 1
  end

  test "a broad run keeps shared test directories and counts their compile errors as kills" do
    over =
      Umbrella.build(:shared_test_paths, %{
        core: %{
          project: [test_paths: ["../../integration spec"]],
          files: %{
            "lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n",
            "../../integration spec/test_helper.exs" => "ExUnit.start()\n",
            "../../integration spec/core_test.exs" => """
            defmodule CoreTest do
              use ExUnit.Case

              if Core.double(3) != 6, do: raise("invalid double at test compile time")

              test "double", do: assert(Core.double(3) == 6)
            end
            """
          }
        }
      })

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full
             )

    assert [core] = run.results
    assert core.selection == :suite
    assert core.status == :killed

    assert core.output =~
             "== Compilation error in file " <>
               Path.join(
                 Mutare.Sandbox.Paths.resolve(over.sandbox),
                 "integration spec/core_test.exs"
               ) <>
               " =="
  end

  test "a covering test in a shared test directory runs the whole suite, so it can kill" do
    # `mix test "integration spec/core_test.exs"` at the root hands the path to every app,
    # read from the app's own directory: it names nothing there, and the run passes.
    over =
      Umbrella.build(:shared_selected_tests, %{
        core: %{
          project: [test_paths: ["../../integration spec"]],
          files: %{
            "lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n",
            "../../integration spec/test_helper.exs" => "ExUnit.start()\n",
            "../../integration spec/core_test.exs" => """
            defmodule CoreTest do
              use ExUnit.Case
              test "double", do: assert(Core.double(3) == 6)
            end
            """
          }
        }
      })

    for mode <- [:tests, :coverage] do
      assert {:ok, run} =
               Mutare.run(over.umbrella,
                 sandbox: Path.join(over.base, "sandbox_#{mode}"),
                 mutators: @probe,
                 test_selection: mode
               )

      assert [core] = run.results
      assert {mode, core.selection, core.status} == {mode, :suite, :killed}
      assert tests_run(core.output) == 1
    end
  end

  test "an app whose test_paths: Mutare misreads runs the whole umbrella, unnarrowed" do
    # alpha's project/0 reads its test paths from the umbrella's config, which Mix loads
    # before it evaluates a child from the root, but discovery never loads: Mutare wraps
    # a helper in spec/ while `mix test` runs test/. beta depends on alpha, so alpha's
    # suite runs first, before any helper Mutare wrapped could start recording.
    over =
      Umbrella.build(:config_test_paths, %{
        alpha: @config_alpha,
        beta: %{
          deps: [:alpha],
          files: %{
            "lib/beta.ex" => "defmodule Beta do\n  def succ(x), do: x + 1\nend\n",
            "test/beta_test.exs" => """
            defmodule BetaTest do
              use ExUnit.Case
              test "succ", do: assert(Beta.succ(3) == 4)
            end
            """
          }
        }
      })

    test_paths_from_config!(over)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, run} =
                 Mutare.run(over.umbrella, sandbox: over.sandbox, mutators: @probe)

        # Without the check, alpha's mutant is filed :no_coverage; narrowed to the layout's
        # apps/alpha/spec, it survives.
        alpha = Enum.filter(run.results, &(&1.site.file == "apps/alpha/lib/alpha.ex"))
        assert [_ | _] = alpha
        assert Enum.all?(alpha, &(&1.selection == :suite and &1.status == :killed))
      end)

    assert log =~
             "apps/alpha/test/alpha_test.exs, apps/alpha/test/test_helper.exs before any " <>
               "test helper Mutare wrapped"
  end

  test "an umbrella whose mix.exs Mutare cannot evaluate runs with its test paths named" do
    # alpha's project/0 needs the umbrella's config, which `mix test` at the root has
    # loaded by the time it evaluates a child, and discovery never loads. So the read
    # fails, and the error names the way to run without it.
    over =
      Umbrella.build(:unevaluable_test_paths, %{
        alpha: @config_alpha,
        beta: %{
          deps: [:alpha],
          files: %{
            "lib/beta.ex" => "defmodule Beta do\n  def succ(x), do: x + 1\nend\n",
            "test/beta_test.exs" => """
            defmodule BetaTest do
              use ExUnit.Case
              test "succ", do: assert(Beta.succ(3) == 4)
            end
            """
          }
        }
      })

    test_paths_from_config!(over)
    alpha_mix = Path.join(over.umbrella, "apps/alpha/mix.exs")

    File.write!(
      alpha_mix,
      String.replace(
        File.read!(alpha_mix),
        ~s{Application.get_env(:alpha, :test_paths, ["spec"])},
        "Application.fetch_env!(:alpha, :test_paths)"
      )
    )

    error =
      assert_raise Mutare.Project.TestPathsError, fn ->
        Mutare.run(over.umbrella, sandbox: over.sandbox, mutators: @probe)
      end

    assert Exception.message(error) =~ "could not fetch application environment :test_paths"
    assert Exception.message(error) =~ ~s|test_paths: [my_app: ["test"]]|

    # Named in the option, alpha's test paths are not asked of Mix; beta, left out, gets
    # Mix's default. Both helpers are wrapped, so each mutant runs the tests covering it.
    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_paths: [alpha: ["test"]]
             )

    assert Enum.map(run.results, & &1.site.file) |> Enum.uniq() |> Enum.sort() ==
             ["apps/alpha/lib/alpha.ex", "apps/beta/lib/beta.ex"]

    assert Enum.all?(run.results, &(&1.selection == :tests and &1.status == :killed))
  end

  test "an app whose suite runs fewer test directories than Mutare read is not narrowed" do
    # alpha's mix.exs reads ["test", "spec"] without the config, and ["test"] with it, so
    # every file the probe saw run lies in the layout. Narrowed to both directories, a run
    # would also run spec/, which the suite never runs, and kill there.
    over =
      Umbrella.build(:extra_test_paths, %{
        alpha: %{
          project: [test_paths: ["test", "spec"]],
          files: %{
            "lib/alpha.ex" => "defmodule Alpha do\n  def double(x), do: x * 2\nend\n",
            "test/alpha_test.exs" => """
            defmodule AlphaTest do
              use ExUnit.Case
              test "double", do: assert(is_number(Alpha.double(3)))
            end
            """,
            "spec/test_helper.exs" => "ExUnit.start()\n",
            "spec/alpha_spec_test.exs" => """
            defmodule AlphaSpecTest do
              use ExUnit.Case
              test "double", do: assert(Alpha.double(3) == 6)
            end
            """
          }
        },
        beta: %{
          files: %{
            "lib/beta.ex" => "defmodule Beta do\n  def succ(x), do: x + 1\nend\n",
            "test/beta_test.exs" => """
            defmodule BetaTest do
              use ExUnit.Case
              test "succ", do: assert(Beta.succ(3) == 4)
            end
            """
          }
        }
      })

    alpha_mix = Path.join(over.umbrella, "apps/alpha/mix.exs")

    File.write!(
      alpha_mix,
      String.replace(
        File.read!(alpha_mix),
        ~s{[test_paths: ["test", "spec"]]},
        ~s{[test_paths: Application.get_env(:alpha, :test_paths, ["test", "spec"])]}
      )
    )

    File.write!(Path.join(over.umbrella, "config/config.exs"), """
    import Config
    config :alpha, test_paths: ["test"]
    """)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, run} =
                 Mutare.run(over.umbrella,
                   sandbox: over.sandbox,
                   mutators: @probe,
                   test_selection: :full
                 )

        alpha = Enum.filter(run.results, &(&1.site.file == "apps/alpha/lib/alpha.ex"))
        assert [_ | _] = alpha
        assert Enum.all?(alpha, &(&1.selection == :suite and &1.status == :survived))
      end)

    assert log =~
             "saw the suite of apps/alpha use the test directories apps/alpha/test, but " <>
               "Mutare read them as apps/alpha/test, apps/alpha/spec"
  end

  test "an app whose load filters see its test paths' own spelling is not narrowed" do
    # alpha's test path is absolute and its load filter accepts only absolute files. Narrowed,
    # Mix hands alpha `test` relative to it, the filter rejects every file, and nothing runs.
    # Only the config makes the path absolute, so discovery, which loads none, reads `test`.
    over =
      Umbrella.build(:respelled_test_paths, %{
        alpha: %{
          project: [test_paths: [:absolute_test_dir], test_load_filters: [:absolute_only]],
          files: %{
            "lib/alpha.ex" => "defmodule Alpha do\n  def double(x), do: x * 2\nend\n",
            "test/alpha_test.exs" => """
            defmodule AlphaTest do
              use ExUnit.Case
              test "double", do: assert(Alpha.double(3) == 6)
            end
            """
          }
        },
        beta: %{
          files: %{
            "lib/beta.ex" => "defmodule Beta do\n  def succ(x), do: x + 1\nend\n",
            "test/beta_test.exs" => """
            defmodule BetaTest do
              use ExUnit.Case
              test "succ", do: assert(Beta.succ(3) == 4)
            end
            """
          }
        }
      })

    alpha_mix = Path.join(over.umbrella, "apps/alpha/mix.exs")

    File.write!(
      alpha_mix,
      File.read!(alpha_mix)
      |> String.replace(":absolute_test_dir", ~s{Application.get_env(:alpha, :test_dir, "test")})
      |> String.replace(
        ":absolute_only",
        ~S(~r{\A/.*_test\.exs\z})
      )
    )

    File.write!(Path.join(over.umbrella, "config/config.exs"), """
    import Config
    config :alpha, test_dir: Path.expand("../apps/alpha/test", __DIR__)
    """)

    test_pid = self()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, run} =
                 Mutare.run(over.umbrella,
                   sandbox: over.sandbox,
                   mutators: @probe,
                   test_selection: :full,
                   on_phase: &send(test_pid, {:phase, &1})
                 )

        alpha = Enum.filter(run.results, &(&1.site.file == "apps/alpha/lib/alpha.ex"))
        assert [_ | _] = alpha
        assert Enum.all?(alpha, &(&1.selection == :suite and &1.status == :killed))

        # beta's runs hand alpha no path, so Mix runs nothing in alpha and they stay narrowed.
        beta = Enum.filter(run.results, &(&1.site.file == "apps/beta/lib/beta.ex"))
        assert [_ | _] = beta
        assert Enum.all?(beta, &(&1.selection == :app and &1.status == :killed))

        # The live display is told which mutants kept the whole suite.
        assert_received {:phase, {:coverage_done, %{app_scoped?: true, unscoped_ids: unscoped}}}
        assert unscoped == MapSet.new(alpha, & &1.site.id)
      end)

    # The run says what costs alpha its narrowing, and what would restore it.
    assert log =~ "whole-suite runs that take in apps/alpha run the whole umbrella"
    assert log =~ "Spell each entry relative to the app"
  end

  @tag skip: not Version.match?(System.version(), ">= 1.19.0-0")
  test "an app with a function load filter is not narrowed, and the run says what would be" do
    # The probe does not call core's filter a second time to learn which files Mix loads
    # from core's test directory, so it cannot tell what a narrowed run would load there.
    over =
      Umbrella.build(:function_load_filter, %{
        core: %{
          project: [test_load_filters: [:suffix_filter]],
          files: %{
            "lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n",
            "test/core_test.exs" => """
            defmodule CoreTest do
              use ExUnit.Case
              test "double", do: assert(Core.double(3) == 6)
            end
            """,
            "test/support/case.ex" => "defmodule Core.Case do\nend\n"
          }
        },
        web: %{
          deps: [:core],
          files: %{
            "lib/web.ex" => "defmodule Web do\n  def run(x), do: Core.double(x)\nend\n",
            "test/web_test.exs" => """
            defmodule WebTest do
              use ExUnit.Case
              test "run", do: assert(Web.run(3) == 6)
            end
            """
          }
        }
      })

    core_mix = Path.join(over.umbrella, "apps/core/mix.exs")

    File.write!(
      core_mix,
      String.replace(
        File.read!(core_mix),
        ":suffix_filter",
        ~s{&String.ends_with?(&1, "_test.exs")}
      )
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, run} =
                 Mutare.run(over.umbrella,
                   sandbox: over.sandbox,
                   mutators: @probe,
                   test_selection: :full,
                   project: Mutare.Project.resolve(over.umbrella, apps: ["core"])
                 )

        assert [_ | _] = run.results
        assert Enum.all?(run.results, &(&1.selection == :suite and &1.status == :killed))
      end)

    assert log =~ "whole-suite runs that take in apps/core run the whole umbrella"
    assert log =~ "Write the filter as a regex or a file name"
  end

  test "an app whose test paths a narrowed run would deal out otherwise is not narrowed" do
    # `--partitions` deals an app's files out in sorted order. alpha's suite sorts its
    # absolute test/ before spec/; a narrowed run, handed both relative to alpha, sorts spec/
    # first. Partition 1 then runs spec/, whose test never calls Alpha, and the mutant
    # test/ kills would survive.
    over =
      Umbrella.build(:partitioned_test_paths, %{
        alpha: %{
          project: [test_paths: ["spec", :absolute_test_dir]],
          files: %{
            "lib/alpha.ex" => "defmodule Alpha do\n  def double(x), do: x * 2\nend\n",
            "test/alpha_test.exs" => """
            defmodule AlphaTest do
              use ExUnit.Case
              test "double", do: assert(Alpha.double(3) == 6)
            end
            """,
            "spec/test_helper.exs" => "ExUnit.start()\n",
            "spec/other_test.exs" => """
            defmodule AlphaOtherTest do
              use ExUnit.Case
              test "nothing of Alpha", do: assert(1 + 1 == 2)
            end
            """
          }
        },
        beta: %{
          files: %{
            "lib/beta.ex" => "defmodule Beta do\n  def succ(x), do: x + 1\nend\n",
            "test/beta_test.exs" => """
            defmodule BetaTest do
              use ExUnit.Case
              test "succ", do: assert(Beta.succ(3) == 4)
            end
            """
          }
        }
      })

    alpha_mix = Path.join(over.umbrella, "apps/alpha/mix.exs")

    File.write!(
      alpha_mix,
      String.replace(
        File.read!(alpha_mix),
        ":absolute_test_dir",
        ~s{Path.expand("test", __DIR__)}
      )
    )

    root_mix = Path.join(over.umbrella, "mix.exs")

    File.write!(
      root_mix,
      String.replace(
        File.read!(root_mix),
        "deps: []",
        ~s{deps: [], aliases: [test: "test --partitions 2"]}
      )
    )

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full,
               partition_env: "MIX_TEST_PARTITION",
               workers: 1
             )

    alpha = Enum.filter(run.results, &(&1.site.file == "apps/alpha/lib/alpha.ex"))
    assert [_ | _] = alpha
    assert Enum.all?(alpha, &(&1.selection == :suite and &1.status == :killed))
  end

  test "an app whose suite a test alias restricts to part of its test paths is not narrowed" do
    # The root alias runs alpha's spec/unit only, so other_test, which kills, never runs in
    # the suite. A narrowed run appends apps/alpha/spec to the alias's arguments, and Mix
    # runs the whole directory: the mutant spec/unit lets survive is killed.
    over =
      Umbrella.build(:alias_restricted_test_paths, %{
        alpha: %{
          project: [test_paths: ["spec"]],
          files: %{
            "lib/alpha.ex" => "defmodule Alpha do\n  def double(x), do: x * 2\nend\n",
            "spec/test_helper.exs" => "ExUnit.start()\n",
            "spec/unit/alpha_test.exs" => """
            defmodule AlphaUnitTest do
              use ExUnit.Case
              test "double", do: assert(is_number(Alpha.double(3)))
            end
            """,
            "spec/other/alpha_test.exs" => """
            defmodule AlphaOtherTest do
              use ExUnit.Case
              test "double", do: assert(Alpha.double(3) == 6)
            end
            """
          }
        },
        beta: %{
          files: %{
            "lib/beta.ex" => "defmodule Beta do\n  def succ(x), do: x + 1\nend\n",
            "test/beta_test.exs" => """
            defmodule BetaTest do
              use ExUnit.Case
              test "succ", do: assert(Beta.succ(3) == 4)
            end
            """
          }
        }
      })

    root_mix = Path.join(over.umbrella, "mix.exs")

    File.write!(
      root_mix,
      String.replace(
        File.read!(root_mix),
        "deps: []",
        ~s{deps: [], aliases: [test: "test apps/alpha/spec/unit apps/beta/test"]}
      )
    )

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full
             )

    alpha = Enum.filter(run.results, &(&1.site.file == "apps/alpha/lib/alpha.ex"))
    assert [_ | _] = alpha
    assert Enum.all?(alpha, &(&1.selection == :suite and &1.status == :survived))
  end

  test "an app whose unrecorded suite defines no test module still degrades to run-all" do
    # As above, alpha's suite runs before any helper Mutare wrapped, but its script checks
    # Alpha at load time and defines no ExUnit module, so no loaded test module shows it.
    # Its helper does: Mix requires an app's helpers before its scripts.
    over =
      Umbrella.build(:script_test_paths, %{
        alpha:
          Map.update!(@config_alpha, :files, fn files ->
            Map.put(files, "test/alpha_test.exs", """
            require ExUnit.Assertions
            ExUnit.Assertions.assert(Alpha.double(3) == 6)
            """)
          end),
        beta: %{
          deps: [:alpha],
          files: %{
            "lib/beta.ex" => "defmodule Beta do\n  def succ(x), do: x + 1\nend\n",
            "test/beta_test.exs" => """
            defmodule BetaTest do
              use ExUnit.Case
              test "succ", do: assert(Beta.succ(3) == 4)
            end
            """
          }
        }
      })

    test_paths_from_config!(over)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, run} =
                 Mutare.run(over.umbrella, sandbox: over.sandbox, mutators: @probe)

        # Trusting beta's dump, alpha's mutant is filed :no_coverage.
        alpha = Enum.filter(run.results, &(&1.site.file == "apps/alpha/lib/alpha.ex"))
        assert [_ | _] = alpha
        assert Enum.all?(alpha, &(&1.selection == :suite and &1.status != :no_coverage))
      end)

    assert log =~ "apps/alpha/test/test_helper.exs before any test helper Mutare wrapped"
  end

  test "a probe that leaves no dump does not narrow by the layout it could not confirm" do
    # alpha is the only app, so no helper Mutare wrapped runs at all: the probe leaves no
    # dump, and nothing shows that apps/alpha/spec is where alpha's tests are.
    over = Umbrella.build(:config_test_paths_only, %{alpha: @config_alpha})
    test_paths_from_config!(over)

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full
             )

    # Narrowed to apps/alpha/spec, the mutant survives.
    assert [_ | _] = run.results
    assert Enum.all?(run.results, &(&1.selection == :suite and &1.status == :killed))
  end

  test "a test file Mutare reads as one app's but another app runs is selected as the suite" do
    # Both apps read their test paths from the umbrella's config, which discovery never
    # loads: it reads alpha's as spec/ and beta's as test/, while `mix test` runs nothing in
    # alpha and alpha's spec/ in beta. The file covers alpha's mutant only under beta;
    # routed by its path to alpha, it passes.
    over =
      Umbrella.build(:ran_by_another, %{
        alpha: %{
          files: %{
            "lib/alpha.ex" => "defmodule Alpha do\n  def double(x), do: x * 2\nend\n",
            "spec/test_helper.exs" => "ExUnit.start()\n",
            "spec/shared_test.exs" => """
            defmodule SharedTest do
              use ExUnit.Case
              test "double" do
                if Mix.Project.config()[:app] == :beta, do: assert(Alpha.double(3) == 6)
              end
            end
            """
          }
        },
        beta: %{deps: [:alpha], files: %{"lib/beta.ex" => "defmodule Beta do\nend\n"}}
      })

    for {app, discovered} <- [alpha: "spec", beta: "test"] do
      mix_exs = Path.join(over.umbrella, "apps/#{app}/mix.exs")

      File.write!(
        mix_exs,
        String.replace(
          File.read!(mix_exs),
          "version: ",
          ~s{test_paths: Application.get_env(:#{app}, :test_paths, ["#{discovered}"]), version: }
        )
      )
    end

    File.write!(Path.join(over.umbrella, "config/config.exs"), """
    import Config
    config :alpha, test_paths: []
    config :beta, test_paths: ["../alpha/spec"]
    """)

    for mode <- [:tests, :coverage] do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, run} =
                   Mutare.run(over.umbrella,
                     sandbox: Path.join(over.base, "sandbox_#{mode}"),
                     mutators: @probe,
                     test_selection: mode
                   )

          assert [_ | _] = run.results

          for result <- run.results,
              do: assert({mode, result.selection, result.status} == {mode, :suite, :killed})
        end)

      assert log =~
               "apps/alpha/spec/shared_test.exs in the suite of apps/beta, " <>
                 "but Mutare read it as a test of apps/alpha"
    end
  end

  test "a sandbox under a symlinked directory still selects test files", %{
    base: base,
    umbrella: umbrella
  } do
    # Mix's cwd, and so every test source it compiles, is the physical path; macOS's temp
    # directory sits under the /var -> private/var link.
    link = Path.join(System.tmp_dir!(), "mutare_link_#{System.unique_integer([:positive])}")
    File.ln_s!(Mutare.Sandbox.Paths.resolve(Path.dirname(base)), link)
    on_exit(fn -> File.rm(link) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, run} =
                 Mutare.run(umbrella,
                   sandbox: Path.join([link, Path.basename(base), "sandbox"]),
                   mutators: @probe
                 )

        web = Enum.find(run.results, &(&1.site.file == "apps/web/lib/web.ex"))
        assert {web.selection, web.status} == {:tests, :killed}
      end)

    refute log =~ "coverage probe ran"
  end

  test "an application-only sibling is still a dependent whose tests can kill" do
    # web names core only through application/0, so it has no Mix dependency-tree
    # edge. Broad narrowing must still include web when mutating core.
    over =
      Mutare.Test.Umbrella.build(:application_only_umbrella, %{
        core: %{
          files: %{"lib/core.ex" => "defmodule Core do\n  def double(x), do: x * 2\nend\n"}
        },
        web: %{
          application: [extra_applications: [:core]],
          files: %{
            "lib/web.ex" => "defmodule Web do\n  def run(x), do: Core.double(x)\nend\n",
            "test/web_test.exs" => """
            defmodule WebTest do
              use ExUnit.Case
              test "run", do: assert(Web.run(3) == 6)
            end
            """
          }
        }
      })

    assert {:ok, run} =
             Mutare.run(over.umbrella,
               sandbox: over.sandbox,
               mutators: @probe,
               test_selection: :full,
               project: Mutare.Project.resolve(over.umbrella, apps: ["core"])
             )

    assert [_ | _] = run.results
    assert Enum.all?(run.results, &(&1.site.file == "apps/core/lib/core.ex"))
    assert Enum.all?(run.results, &(&1.status == :killed))
    assert Enum.all?(run.results, &(&1.output =~ "==> web"))
  end
end
