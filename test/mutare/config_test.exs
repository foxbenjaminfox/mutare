defmodule Mutare.ConfigTest do
  use ExUnit.Case, async: true

  alias Mutare.Config
  doctest Mutare.Config

  describe "load/1" do
    setup do
      root = Mutare.Test.Project.tmp_dir(:cfg)
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root}
    end

    test "returns [] when there is no .mutare.exs", %{root: root} do
      assert Config.load(root) == []
    end

    test "evaluates the keyword list in .mutare.exs", %{root: root} do
      File.write!(Path.join(root, ".mutare.exs"), ~s([paths: ["lib"], min_score: 70]))
      assert Config.load(root) == [paths: ["lib"], min_score: 70]
    end
  end

  describe "cli_switches/0" do
    test "exposes only the combined report flag" do
      switches = Config.cli_switches()

      assert switches[:report] == [:string, :keep]
      refute Keyword.has_key?(switches, :format)
      refute Keyword.has_key?(switches, :output)
    end
  end

  describe "merge/2" do
    test "no file config and no flags resolves to empty (mutators key omitted)" do
      assert Config.merge([], []) == []
    end

    test "--only becomes :paths" do
      assert Config.merge([], only: "lib/billing")[:paths] == ["lib/billing"]
    end

    test "--only accepts a single file, not just a directory" do
      assert Config.merge([], only: "lib/billing/invoice.ex")[:paths] ==
               ["lib/billing/invoice.ex"]
    end

    test "repeated --only flags accumulate into :paths, preserving order" do
      assert Config.merge([], only: "lib/billing", only: "lib/web")[:paths] ==
               ["lib/billing", "lib/web"]
    end

    test "--only is unset when absent (file config / default stands)" do
      refute Keyword.has_key?(Config.merge([], []), :paths)
      # a single --only flag replaces (does not append to) the file's list
      assert Config.merge([paths: ["lib"]], only: "lib/only")[:paths] == ["lib/only"]
    end

    test "--only and --line replace the file's paths: and lines: together" do
      file = [paths: ["lib/a"], lines: [{"lib/b.ex", 3}]]

      only = Config.merge(file, only: "lib/c")
      assert {only[:paths], Keyword.has_key?(only, :lines)} == {["lib/c"], false}

      line = Config.merge(file, line: "lib/d.ex:4")
      assert {Keyword.has_key?(line, :paths), line[:lines]} == {false, [{"lib/d.ex", 4}]}

      both = Config.merge(file, only: "lib/c", line: "lib/d.ex:4")
      assert {both[:paths], both[:lines]} == {["lib/c"], [{"lib/d.ex", 4}]}

      neither = Config.merge(file, [])
      assert {neither[:paths], neither[:lines]} == {["lib/a"], [{"lib/b.ex", 3}]}

      # The replacement is recorded, so the scan may hold back its ineffective-config warnings.
      assert Enum.map([only, line, both], & &1[:selection_from_flags]) == [true, true, true]
      refute Keyword.has_key?(neither, :selection_from_flags)
    end

    test ".mutare.exs may not set :selection_from_flags" do
      assert_raise ArgumentError,
                   ~r/`selection_from_flags:` is set by `--only PATH or --line/,
                   fn ->
                     Config.merge([selection_from_flags: true], [])
                   end
    end

    test "--line FILE:LINE becomes :lines; repeatable; absent leaves it unset" do
      assert Config.merge([], line: "lib/billing/invoice.ex:42")[:lines] ==
               [{"lib/billing/invoice.ex", 42}]

      assert Config.merge([], line: "lib/a.ex:1", line: "lib/b.ex:9")[:lines] ==
               [{"lib/a.ex", 1}, {"lib/b.ex", 9}]

      refute Keyword.has_key?(Config.merge([], []), :lines)
    end

    test "--line splits on the last colon, so a path may contain one" do
      assert Config.merge([], line: "weird:name.ex:9")[:lines] == [{"weird:name.ex", 9}]
    end

    test "--line takes the report's FILE:LINE:COLUMN as a position on the line" do
      assert Config.merge([], line: "lib/billing/invoice.ex:42:7")[:lines] ==
               [{"lib/billing/invoice.ex", 42, 7}]

      assert Config.merge([], line: "weird:name.ex:9:3")[:lines] ==
               [{"weird:name.ex", 9, 3}]

      assert Config.merge([], line: "weird:7:9")[:lines] == [{"weird", 7, 9}]

      # A non-numeric segment before the last makes the last the line, not a column.
      assert Config.merge([], line: "weird:x:9")[:lines] == [{"weird:x", 9}]

      assert Config.merge([], line: "lib/a.ex:3", line: "lib/a.ex:4:5")[:lines] ==
               [{"lib/a.ex", 3}, {"lib/a.ex", 4, 5}]
    end

    test "--line rejects a missing or non-integer line number" do
      for bad <- [
            "lib/a.ex",
            "lib/a.ex:",
            "lib/a.ex:abc",
            "lib/a.ex:1.5",
            ":42",
            ":42:7",
            "lib/a.ex:0",
            "lib/a.ex:0:7",
            "lib/a.ex:7:0",
            "lib/a.ex:7:abc"
          ] do
        assert_raise ArgumentError, ~r/--line expects FILE:LINE/, fn ->
          Config.merge([], line: bad)
        end
      end
    end

    test "--skip-lifting Module.function/arity becomes :skip_lifting; repeatable" do
      assert Config.merge([], skip_lifting: "Mutare.Test.SkipLiftFixture.new/4")[:skip_lifting] ==
               [{Mutare.Test.SkipLiftFixture, "new", 4}]

      assert Config.merge([],
               skip_lifting: "Mutare.Test.SkipLiftFixture.new/4",
               skip_lifting: "Elixir.Mutare.Test.SkipLiftFixture.Inner.call?/1"
             )[:skip_lifting] ==
               [
                 {Mutare.Test.SkipLiftFixture, "new", 4},
                 {Mutare.Test.SkipLiftFixture.Inner, "call?", 1}
               ]

      refute Keyword.has_key?(Config.merge([], []), :skip_lifting)
    end

    test "--skip-lifting keeps a doubled Elixir prefix whole" do
      # `defmodule Elixir.Elixir.MyUse` defines `:"Elixir.Elixir.MyUse"` — `Module.concat/1`
      # folds exactly one canonical prefix, so the spec must not be pre-stripped (that would
      # double-fold to `MyUse`, a different module).
      assert Config.merge([], skip_lifting: "Elixir.Elixir.MyUse.f/1")[:skip_lifting] ==
               [{:"Elixir.Elixir.MyUse", "f", 1}]
    end

    test "--skip-call merges {Module, :fun, arity, :skip} routes into :call_routes by key; repeatable" do
      assert Config.merge([], skip_call: "Mixpanel.track/3")[:call_routes] ==
               [{Mixpanel, :track, 3, :skip}]

      # `Module.fun` skips every arity; `Module.*` a whole module.
      assert Config.merge([], skip_call: "Mixpanel.track", skip_call: "Sentry.*")[:call_routes] ==
               [{Mixpanel, :track, :any, :skip}, {Sentry, :*, :any, :skip}]

      # It extends the file's routes rather than replacing them — the one flag that does.
      assert Config.merge([call_routes: [{Ecto.Query, :from, :raw}]],
               skip_call: "Mixpanel.track/3"
             )[
               :call_routes
             ] == [{Ecto.Query, :from, :raw}, {Mixpanel, :track, 3, :skip}]

      # …by normalized key: a file entry for the same call is replaced (the flag wins, and the
      # registry's one-override-per-key rule is not tripped), a repeated skip is stated once, and
      # unrelated entries stay.
      assert Config.merge(
               [call_routes: [{Foo, :bar, 1, :raw}, {Other, :f, 2, :raw}]],
               skip_call: "Foo.bar/1",
               skip_call: "Foo.bar/1"
             )[:call_routes] == [{Other, :f, 2, :raw}, {Foo, :bar, 1, :skip}]

      # A file entry's name list loses only the names a flag took over; emptied, it goes.
      assert Config.merge(
               [call_routes: [{Logger, [:debug, :info], :raw}, {Foo, [:bar], 1, :raw}]],
               skip_call: "Logger.info",
               skip_call: "Foo.bar/1"
             )[:call_routes] == [
               {Logger, [:debug], :raw},
               {Logger, :info, :any, :skip},
               {Foo, :bar, 1, :skip}
             ]

      # Across a module list too: the modules that kept the same names share an entry.
      assert Config.merge(
               [call_routes: [{[Logger, MyLog, OtherLog], [:debug, :info], 1, :raw}]],
               skip_call: "Logger.info/1",
               skip_call: "OtherLog.info/1"
             )[:call_routes] == [
               {[Logger, OtherLog], [:debug], 1, :raw},
               {[MyLog], [:debug, :info], 1, :raw},
               {Logger, :info, 1, :skip},
               {OtherLog, :info, 1, :skip}
             ]

      # An entry the registry would reject is left in place, for Options.new/1 to report.
      assert Config.merge([call_routes: [{Kernel, :if, 2, :raw}]], skip_call: "Foo.bar/1")[
               :call_routes
             ] == [{Kernel, :if, 2, :raw}, {Foo, :bar, 1, :skip}]

      assert Config.merge([call_routes: [{Foo, [], 1, :raw}]], skip_call: "Foo.bar/1")[
               :call_routes
             ] == [{Foo, [], 1, :raw}, {Foo, :bar, 1, :skip}]

      refute Keyword.has_key?(Config.merge([], []), :call_routes)
    end

    test "--skip-call rejects malformed entries" do
      for bad <- [
            "track/3",
            "Mixpanel.track/x",
            "Mixpanel.track/-1",
            "mixpanel.track/3",
            "Mixpanel"
          ] do
        assert_raise ArgumentError, ~r/--skip-call expects Module.function\/arity/, fn ->
          Config.merge([], skip_call: bad)
        end
      end
    end

    test "--skip-lifting rejects malformed entries" do
      for bad <- [
            "Mutare.Test.SkipLiftFixture",
            "Mutare.Test.SkipLiftFixture.new",
            "Mutare.Test.SkipLiftFixture.new/not_an_arity",
            "Mutare.Test.SkipLiftFixture.new/-1",
            "not_a_module.new/4",
            "Mutare.Test.SkipLiftFixture.New/4"
          ] do
        assert_raise ArgumentError, ~r/--skip-lifting expects Module.function\/arity/, fn ->
          Config.merge([], skip_lifting: bad)
        end
      end
    end

    test "repeated --exclude flags accumulate into a list of globs, preserving order" do
      assert Config.merge([], exclude: "lib/generated/**", exclude: "lib/legacy")[:exclude] ==
               ["lib/generated/**", "lib/legacy"]
    end

    test "--exclude passes through; any flag wins over file; absent leaves it to default" do
      assert Config.merge([], exclude: "lib/a")[:exclude] == ["lib/a"]
      refute Keyword.has_key?(Config.merge([], []), :exclude)
      # a single --exclude flag replaces (does not append to) the file's list
      assert Config.merge([exclude: ["lib/file"]], exclude: "lib/flag")[:exclude] == ["lib/flag"]
    end

    test "--timeout-multiplier passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], timeout_multiplier: 5.0)[:timeout_multiplier] == 5.0
      refute Keyword.has_key?(Config.merge([], []), :timeout_multiplier)

      assert Config.merge([timeout_multiplier: 2.0], timeout_multiplier: 4.0)[:timeout_multiplier] ==
               4.0
    end

    test "--mutators translates a CSV to names, preserving order" do
      assert Config.merge([], mutators: "relational,arithmetic")[:mutators] ==
               [:relational, :arithmetic]
    end

    test "--mutators translates a custom module name to the real module atom" do
      # Regression: `String.to_atom/1` produced `:"Mutare.Test.AndOrMutator"`,
      # which is *not* the module `Mutare.Test.AndOrMutator` (≡ the `:"Elixir.…"`
      # atom), so the documented `--mutators MyApp.MyMutator` example failed to resolve.
      assert Config.merge([], mutators: "Mutare.Test.AndOrMutator")[:mutators] ==
               [Mutare.Test.AndOrMutator]
    end

    test "--mutators mixes built-in families and custom modules" do
      assert Config.merge([], mutators: "relational,Mutare.Test.AndOrMutator")[:mutators] ==
               [:relational, Mutare.Test.AndOrMutator]
    end

    test "--mutators folds a leading Elixir. on a module name" do
      assert Config.merge([], mutators: "Elixir.Mutare.Test.AndOrMutator")[:mutators] ==
               [Mutare.Test.AndOrMutator]
    end

    test "--mutators reports an unknown family with the descriptive resolver error" do
      # Config only translates names; Options resolves them through the catalog, so the
      # descriptive error surfaces there.
      assert_raise ArgumentError, ~r/unknown mutator "relationul"/, fn ->
        Config.merge([], mutators: "relationul") |> Mutare.Options.new()
      end
    end

    test "--min-score and --sandbox pass through" do
      merged = Config.merge([], min_score: 70.0, sandbox: "/tmp/sb")
      assert merged[:min_score] == 70.0
      assert merged[:sandbox] == "/tmp/sb"
    end

    test "non-score CI gates pass through; absent leaves them to defaults" do
      merged =
        Config.merge([],
          max_no_coverage: 0,
          fail_on_poisoned: true,
          fail_on_harness_error: true
        )

      assert merged[:max_no_coverage] == 0
      assert merged[:fail_on_poisoned] == true
      assert merged[:fail_on_harness_error] == true

      refute Keyword.has_key?(Config.merge([], []), :max_no_coverage)
      refute Keyword.has_key?(Config.merge([], []), :fail_on_poisoned)
      refute Keyword.has_key?(Config.merge([], []), :fail_on_harness_error)

      assert Config.merge([max_no_coverage: 2], max_no_coverage: 1)[:max_no_coverage] == 1
    end

    test "--full sets test_selection: :full; otherwise it's left to default" do
      assert Config.merge([], full: true)[:test_selection] == :full
      refute Keyword.has_key?(Config.merge([], []), :test_selection)
      # file config still flows through
      assert Config.merge([test_selection: :full], [])[:test_selection] == :full
    end

    test "--no-full restores the :tests default and overrides file config" do
      assert Config.merge([], full: false)[:test_selection] == :tests
      assert Config.merge([test_selection: :full], full: false)[:test_selection] == :tests
    end

    test "--per-file sets test_selection: :coverage; otherwise it's left to default" do
      assert Config.merge([], per_file: true)[:test_selection] == :coverage
      refute Keyword.has_key?(Config.merge([], []), :test_selection)
      # file config still flows through
      assert Config.merge([test_selection: :coverage], [])[:test_selection] == :coverage
    end

    test "--no-per-file restores the :tests default and overrides file config" do
      assert Config.merge([], per_file: false)[:test_selection] == :tests
      assert Config.merge([test_selection: :coverage], per_file: false)[:test_selection] == :tests
    end

    test "--full wins over --per-file when both are given" do
      assert Config.merge([], full: true, per_file: true)[:test_selection] == :full
    end

    test "--keep-sandbox passes through; otherwise it's left to default" do
      assert Config.merge([], keep_sandbox: true)[:keep_sandbox] == true
      refute Keyword.has_key?(Config.merge([], []), :keep_sandbox)
      # file config still flows through
      assert Config.merge([keep_sandbox: true], [])[:keep_sandbox] == true
    end

    test "--no-seed-app-build passes through as false; otherwise left to default" do
      # OptionParser turns `--no-seed-app-build` into `seed_app_build: false`.
      assert Config.merge([], seed_app_build: false)[:seed_app_build] == false
      refute Keyword.has_key?(Config.merge([], []), :seed_app_build)
      # `.mutare.exs` config still flows through
      assert Config.merge([seed_app_build: false], [])[:seed_app_build] == false
    end

    test "--strict-ignores passes through; otherwise it's left to default" do
      assert Config.merge([], strict_ignores: true)[:strict_ignores] == true
      refute Keyword.has_key?(Config.merge([], []), :strict_ignores)
      # file config still flows through
      assert Config.merge([strict_ignores: true], [])[:strict_ignores] == true
    end

    test "--verify-invariants passes through; otherwise it's left to default" do
      assert Config.merge([], verify_invariants: true)[:verify_invariants] == true
      refute Keyword.has_key?(Config.merge([], []), :verify_invariants)
      assert Config.merge([verify_invariants: true], [])[:verify_invariants] == true
    end

    test "--quiet passes through; otherwise it's left to default" do
      assert Config.merge([], quiet: true)[:quiet] == true
      refute Keyword.has_key?(Config.merge([], []), :quiet)
      # file config still flows through
      assert Config.merge([quiet: true], [])[:quiet] == true
    end

    test "--harness-retries and --max-harness-error-rate pass through; flags win over file" do
      merged = Config.merge([], harness_retries: 2, max_harness_error_rate: 0.3)
      assert merged[:harness_retries] == 2
      assert merged[:max_harness_error_rate] == 0.3

      # absent flags leave the keys to their defaults (omitted here)
      refute Keyword.has_key?(Config.merge([], []), :harness_retries)
      refute Keyword.has_key?(Config.merge([], []), :max_harness_error_rate)

      # CLI flag overrides file config
      assert Config.merge([harness_retries: 0], harness_retries: 5)[:harness_retries] == 5
    end

    test "--baseline-runs passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], baseline_runs: 2)[:baseline_runs] == 2
      refute Keyword.has_key?(Config.merge([], []), :baseline_runs)
      assert Config.merge([baseline_runs: 1], baseline_runs: 3)[:baseline_runs] == 3
    end

    test "--baseline-retries passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], baseline_retries: 2)[:baseline_retries] == 2
      refute Keyword.has_key?(Config.merge([], []), :baseline_retries)
      assert Config.merge([baseline_retries: 1], baseline_retries: 3)[:baseline_retries] == 3
    end

    test "--kill-runs passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], kill_runs: 2)[:kill_runs] == 2
      refute Keyword.has_key?(Config.merge([], []), :kill_runs)
      assert Config.merge([kill_runs: 1], kill_runs: 3)[:kill_runs] == 3
    end

    test "--max-mutants passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], max_mutants: 50)[:max_mutants] == 50
      refute Keyword.has_key?(Config.merge([], []), :max_mutants)
      assert Config.merge([max_mutants: 10], max_mutants: 25)[:max_mutants] == 25
    end

    test "--max-survivors passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], max_survivors: 5)[:max_survivors] == 5
      refute Keyword.has_key?(Config.merge([], []), :max_survivors)
      assert Config.merge([max_survivors: 3], max_survivors: 8)[:max_survivors] == 8
    end

    test "--time-budget passes through (as a string); flag wins over file; absent leaves default" do
      assert Config.merge([], time_budget: "10m")[:time_budget] == "10m"
      refute Keyword.has_key?(Config.merge([], []), :time_budget)
      assert Config.merge([time_budget: "5m"], time_budget: "10m")[:time_budget] == "10m"
    end

    test "--schedulers takes a count or `all`; flag wins over file; anything else is a usage error" do
      assert Config.merge([], schedulers: "4")[:schedulers] == 4
      assert Config.merge([schedulers: 2], schedulers: "all")[:schedulers] == :all
      refute Keyword.has_key?(Config.merge([], []), :schedulers)
      assert Config.merge([schedulers: :all], [])[:schedulers] == :all

      for bad <- ["four", "4x", ""] do
        assert_raise ArgumentError, ~r/--schedulers expects a positive integer or `all`/, fn ->
          Config.merge([], schedulers: bad)
        end
      end
    end

    test "--workers passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], workers: 4)[:workers] == 4
      refute Keyword.has_key?(Config.merge([], []), :workers)
      assert Config.merge([workers: 2], workers: 8)[:workers] == 8
    end

    test "--timeout passes through; flag wins over file; absent leaves it to default" do
      assert Config.merge([], timeout: 30_000)[:timeout] == 30_000
      refute Keyword.has_key?(Config.merge([], []), :timeout)
      assert Config.merge([timeout: 5_000], timeout: 60_000)[:timeout] == 60_000
    end

    test "--partition-db enables the MIX_TEST_PARTITION default" do
      assert Config.merge([], partition_db: true)[:partition_env] == "MIX_TEST_PARTITION"
    end

    test "--partition-env sets a custom var name and wins over --partition-db" do
      assert Config.merge([], partition_env: "MY_DB_SLOT")[:partition_env] == "MY_DB_SLOT"

      assert Config.merge([], partition_db: true, partition_env: "MY_DB_SLOT")[:partition_env] ==
               "MY_DB_SLOT"
    end

    test "no partition flag leaves it to the file config / default" do
      refute Keyword.has_key?(Config.merge([], []), :partition_env)
      assert Config.merge([partition_env: "FromFile"], [])[:partition_env] == "FromFile"
    end

    test "--no-partition-db disables partitioning and overrides file config" do
      assert Keyword.has_key?(Config.merge([], partition_db: false), :partition_env)
      assert Config.merge([], partition_db: false)[:partition_env] == nil
      assert Config.merge([partition_env: "FromFile"], partition_db: false)[:partition_env] == nil
    end

    test "file config mutator lists pass through unchanged" do
      assert Config.merge([mutators: [:relational]], [])[:mutators] == [:relational]
    end

    test "the :builtins token in a list passes through for Options to expand" do
      assert Config.merge([mutators: [:builtins]], [])[:mutators] == [:builtins]
    end

    test "--mutators builtins translates the group token for Options" do
      assert Config.merge([], mutators: "builtins")[:mutators] == [:builtins]
    end

    test "--mutators all is not a group token" do
      assert Config.merge([], mutators: "all")[:mutators] == ["all"]
    end

    test "CLI flags win over file config" do
      assert Config.merge([paths: ["lib"]], only: "lib/only")[:paths] == ["lib/only"]
      assert Config.merge([min_score: 50], min_score: 90.0)[:min_score] == 90.0
    end

    test "--report FORMAT:PATH writes a file reporter alongside the console report" do
      assert Config.merge([], report: "json:out.json")[:reporters] ==
               [{:human, nil}, {:json, "out.json"}]
    end

    test "--report FORMAT sends the machine format to stdout and drops the human report" do
      assert Config.merge([], report: "sarif")[:reporters] == [{:sarif, nil}]
    end

    test "repeated file --report flags accumulate and keep the human report" do
      merged =
        Config.merge([],
          report: "json:out.json",
          report: "sarif:out.sarif"
        )

      assert merged[:reporters] == [{:human, nil}, {:json, "out.json"}, {:sarif, "out.sarif"}]
    end

    test "a stdout --report among file reports drops the human report" do
      merged = Config.merge([], report: "json:out.json", report: "sarif")
      assert merged[:reporters] == [{:json, "out.json"}, {:sarif, nil}]
    end

    test "repeated stdout --report flags pass through for Options to reject" do
      # Two formats on stdout would concatenate into a stream that is neither. `Config`
      # stays a pure parser and lets the one validator in `Options.Registry` say so —
      # asserted end-to-end in `Mutare.OptionsTest`.
      assert Config.merge([], report: "json", report: "sarif")[:reporters] ==
               [{:json, nil}, {:sarif, nil}]

      assert_raise ArgumentError, ~r/stdout is claimed by json and sarif/, fn ->
        Mutare.Options.new(Config.merge([], report: "json", report: "sarif"))
      end
    end

    test "without --report, .mutare.exs reporters pass through for Options to normalize" do
      refute Keyword.has_key?(Config.merge([], []), :reporters)

      assert Config.merge([reporters: [:human, {:json, "r.json"}]], [])[:reporters] ==
               [:human, {:json, "r.json"}]
    end

    test "--report wins over .mutare.exs reporters" do
      merged = Config.merge([reporters: [:sarif]], report: "json:o.json")
      assert merged[:reporters] == [{:human, nil}, {:json, "o.json"}]
    end

    test "a non-list reporters value passes through untouched (for Options to reject)" do
      # A malformed reporters value (here a bare atom, not a list) is passed
      # through unchanged so Mutare.Options can reject it with a clear message —
      # not silently dropped/rewritten.
      assert Config.merge([reporters: :json], [])[:reporters] == :json
    end

    test "Options owns runtime normalization after Config translation" do
      options =
        [mutators: [:builtins], reporters: [:human, {:json, "r.json"}]]
        |> Config.merge([])
        |> Mutare.Options.new()

      assert Enum.map(options.mutators, & &1.name) == Mutare.Mutators.families()
      assert options.reporters == [{:human, nil}, {:json, "r.json"}]
    end
  end

  describe "merge/3 with --since" do
    setup do
      repo =
        Mutare.Test.Project.tmp_dir(:cfg_since)

      File.mkdir_p!(Path.join(repo, "lib"))
      on_exit(fn -> File.rm_rf!(repo) end)

      git!(repo, ["init", "-q"])

      File.write!(
        Path.join(repo, "lib/a.ex"),
        "defmodule A do\n  def f, do: 1\n  def g, do: 2\nend\n"
      )

      git!(repo, ["add", "."])

      git!(repo, [
        "-c",
        "user.email=test@example.com",
        "-c",
        "user.name=Test",
        "commit",
        "-q",
        "-m",
        "init"
      ])

      # Line 2 changes (uncommitted counts); line 3 does not.
      File.write!(
        Path.join(repo, "lib/a.ex"),
        "defmodule A do\n  def f, do: 9\n  def g, do: 2\nend\n"
      )

      %{repo: repo}
    end

    test "sets :within_lines to the lines changed since the ref", %{repo: repo} do
      assert Config.merge([], [since: "HEAD"], repo)[:within_lines] ==
               MapSet.new([{"lib/a.ex", 2}])
    end

    test "filters rather than selects: the selection it narrows is left as given", %{
      repo: repo
    } do
      config = Config.merge([], [since: "HEAD", line: "lib/a.ex:3", only: "lib/b"], repo)

      assert {config[:paths], config[:lines], config[:within_lines]} ==
               {["lib/b"], [{"lib/a.ex", 3}], MapSet.new([{"lib/a.ex", 2}])}

      file = [lines: [{"lib/a.ex", 3}]]
      assert Config.merge(file, [since: "HEAD"], repo)[:lines] == [{"lib/a.ex", 3}]
    end

    test ".mutare.exs may not set the :within_lines it computes" do
      assert_raise ArgumentError, ~r/`within_lines:` is set by `--since REF`/, fn ->
        Config.merge([within_lines: [{"lib/a.ex", 2}]], [])
      end
    end

    test "a ref git cannot resolve is a usage error", %{repo: repo} do
      assert_raise ArgumentError, ~r/`--since no-such-ref` failed:/, fn ->
        Config.merge([], [since: "no-such-ref"], repo)
      end
    end

    test "without --since the root is never consulted" do
      assert Config.merge([], [line: "lib/a.ex:3"], "/nonexistent")[:lines] ==
               [{"lib/a.ex", 3}]
    end
  end

  defp git!(repo, args) do
    {_out, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
    :ok
  end
end
