defmodule Mutare.SandboxTest do
  use ExUnit.Case, async: true

  alias Mutare.{Project, Sandbox, Schema}
  alias Mutare.Project.TestLayout
  alias Mutare.Run.Context
  alias Mutare.Test.Umbrella

  setup do
    base =
      Mutare.Test.Project.tmp_dir(:sandbox_test)

    project = Path.join(base, "project")
    marker = Path.join(project, "keep.txt")

    File.mkdir_p!(project)
    File.write!(marker, "keep")

    on_exit(fn -> File.rm_rf!(base) end)

    %{base: base, marker: marker, project: project, schema: %Schema{}}
  end

  test "rejects the project root before deleting anything", context do
    assert_unsafe(context.project, context.project, context.schema, "is the project root")
    assert File.read!(context.marker) == "keep"
  end

  test "rejects a sandbox inside the project before deleting anything", context do
    sandbox = Path.join(context.project, "sandbox")
    sandbox_marker = Path.join(sandbox, "keep.txt")
    File.mkdir_p!(sandbox)
    File.write!(sandbox_marker, "keep")

    assert_unsafe(context.project, sandbox, context.schema, "is inside the project root")
    assert File.read!(sandbox_marker) == "keep"
  end

  test "rejects a sandbox that contains the project before deleting anything", context do
    assert_unsafe(context.project, context.base, context.schema, "contains the project root")
    assert File.read!(context.marker) == "keep"
  end

  test "resolves symlinked parents when checking for a nested sandbox", context do
    project_alias = Path.join(context.base, "project_alias")
    :ok = File.ln_s(context.project, project_alias)

    sandbox = Path.join(project_alias, "sandbox")

    assert_unsafe(context.project, sandbox, context.schema, "is inside the project root")
    assert File.read!(context.marker) == "keep"
  end

  test "checks where a final symlink will be replaced after deletion", context do
    outside = Path.join(context.base, "outside")
    sandbox = Path.join(context.project, "sandbox_link")
    File.mkdir_p!(outside)
    :ok = File.ln_s(outside, sandbox)

    assert_unsafe(context.project, sandbox, context.schema, "is inside the project root")
    assert File.read_link!(sandbox) == outside
  end

  test "allows a sibling sandbox", context do
    sandbox = Path.join(context.base, "sandbox")

    assert {^sandbox, _} = prepare(context.project, context.schema, sandbox: sandbox)
    assert File.read!(Path.join(sandbox, "keep.txt")) == "keep"
  end

  @marker ".mutare_sandbox"
  @lock ".mutare_sandbox.lock"

  test "creates the sandbox and leaves an ownership marker when it is absent", context do
    sandbox = Path.join(context.base, "sandbox")
    refute File.exists?(sandbox)

    assert {^sandbox, _} = prepare(context.project, context.schema, sandbox: sandbox)
    assert File.read!(Path.join(sandbox, "keep.txt")) == "keep"
    assert File.regular?(Path.join(sandbox, @marker))
  end

  test "acquires and releases an internal lock for an explicit sandbox", context do
    sandbox = Path.join(context.base, "sandbox")

    lock = Sandbox.acquire_lock(context.project, sandbox: sandbox)
    lock_dir = Path.join(sandbox, @lock)

    assert File.dir?(lock_dir)
    assert File.read!(Path.join(lock_dir, "owner")) =~ "pid=#{System.pid()}"

    assert :ok = Sandbox.release_lock(lock)
    refute File.exists?(lock_dir)
  end

  test "refuses a reusable sandbox while its internal lock owner is live", context do
    sandbox = Path.join(context.base, "sandbox")
    lock = Sandbox.acquire_lock(context.project, sandbox: sandbox)

    try do
      assert_raise ArgumentError, ~r/already in use by Mutare process #{System.pid()}/, fn ->
        Sandbox.acquire_lock(context.project, sandbox: sandbox)
      end
    after
      Sandbox.release_lock(lock)
    end
  end

  test "reclaims an internal lock whose recorded pid is gone", context do
    sandbox = Path.join(context.base, "sandbox")
    lock_dir = Path.join(sandbox, @lock)
    File.mkdir_p!(lock_dir)

    File.write!(
      Path.join(lock_dir, "owner"),
      "host=\npid=99999999\nstart_time=\ntoken=dead\n"
    )

    lock = Sandbox.acquire_lock(context.project, sandbox: sandbox)

    try do
      assert File.read!(Path.join(lock_dir, "owner")) =~ "pid=#{System.pid()}"
    after
      Sandbox.release_lock(lock)
    end
  end

  test "does not create a lock inside a non-empty unowned sandbox path", context do
    sandbox = Path.join(context.base, "sandbox")
    bystander = Path.join(sandbox, "important.txt")
    File.mkdir_p!(sandbox)
    File.write!(bystander, "precious")

    assert_refused_lock(context.project, sandbox)
    assert File.read!(bystander) == "precious"
    refute File.exists?(Path.join(sandbox, @lock))
  end

  test "preserves the active internal lock when resetting an owned explicit sandbox", context do
    sandbox = Path.join(context.base, "sandbox")
    fresh = [sandbox: sandbox, keep_sandbox: false]
    assert {^sandbox, _} = prepare(context.project, context.schema, fresh)
    stale = Path.join(sandbox, "stale.txt")
    File.write!(stale, "stale")

    lock = Sandbox.acquire_lock(context.project, sandbox: sandbox)
    lock_dir = Path.join(sandbox, @lock)

    try do
      assert {^sandbox, _} = prepare(context.project, context.schema, fresh)
      assert File.dir?(lock_dir)
      refute File.exists?(stale)
      assert File.read!(Path.join(sandbox, "keep.txt")) == "keep"
    after
      Sandbox.release_lock(lock)
    end
  end

  test "auto-generates a fresh sandbox path salted with the OS pid", context do
    # No explicit `:sandbox` in fresh mode → a throwaway temp dir. `System.unique_integer/1`
    # repeats across BEAM instances, so the OS pid is what keeps two concurrent
    # `mix mutare` runs from colliding on the same path (and wiping each other).
    {sandbox, _} = prepare(context.project, context.schema, keep_sandbox: false)
    on_exit(fn -> File.rm_rf!(sandbox) end)

    assert Path.basename(sandbox) =~ ~r/^mutare_sandbox_#{System.pid()}_\d+$/
    assert File.read!(Path.join(sandbox, "keep.txt")) == "keep"
    assert File.regular?(Path.join(sandbox, @marker))
  end

  test "rematerialize/2 rewrites only changed metamutants and reuses the path", context do
    schema = %Schema{metamutants: %{"lib/a.ex" => "defmodule A do\n  def x, do: 1\nend\n"}}
    sandbox = Path.join(context.base, "sandbox")
    assert {^sandbox, _} = prepare(context.project, schema, sandbox: sandbox)

    path = Path.join(sandbox, "lib/a.ex")
    # Backdate the metamutant so a no-op rewrite is detectable: `put_if_changed`
    # leaves an unchanged file untouched, so its mtime must survive.
    backdated = 946_684_800
    File.touch!(path, backdated)

    # Same schema → not rewritten (mtime preserved), and the path is returned.
    assert Sandbox.rematerialize(sandbox, schema) == sandbox
    assert File.stat!(path, time: :posix).mtime == backdated

    # Changed metamutant → rewritten in place.
    changed = %Schema{metamutants: %{"lib/a.ex" => "defmodule A do\n  def x, do: 2\nend\n"}}
    assert Sandbox.rematerialize(sandbox, changed) == sandbox
    assert File.read!(path) =~ "do: 2"
    refute File.stat!(path, time: :posix).mtime == backdated
  end

  test "adopts an existing empty directory", context do
    sandbox = Path.join(context.base, "sandbox")
    File.mkdir_p!(sandbox)

    assert {^sandbox, _} = prepare(context.project, context.schema, sandbox: sandbox)
    assert File.read!(Path.join(sandbox, "keep.txt")) == "keep"
    assert File.regular?(Path.join(sandbox, @marker))
  end

  test "fresh mode reuses a marked sandbox, clearing its stale contents", context do
    sandbox = Path.join(context.base, "sandbox")
    fresh = [sandbox: sandbox, keep_sandbox: false]

    # First run marks and populates it.
    assert {^sandbox, _} = prepare(context.project, context.schema, fresh)
    stale = Path.join(sandbox, "stale.txt")
    File.write!(stale, "stale")

    # Second fresh run on the same (now owned) path wipes the stale file and rebuilds.
    assert {^sandbox, _} = prepare(context.project, context.schema, fresh)
    refute File.exists?(stale)
    assert File.read!(Path.join(sandbox, "keep.txt")) == "keep"
    assert File.regular?(Path.join(sandbox, @marker))
  end

  test "refuses a non-empty directory it does not own, untouched", context do
    sandbox = Path.join(context.base, "sandbox")
    bystander = Path.join(sandbox, "important.txt")
    File.mkdir_p!(sandbox)
    File.write!(bystander, "precious")

    assert_refused(context.project, sandbox, context.schema)
    assert File.read!(bystander) == "precious"
    refute File.exists?(Path.join(sandbox, @marker))
  end

  test "refuses a directory whose marker has foreign contents", context do
    sandbox = Path.join(context.base, "sandbox")
    File.mkdir_p!(sandbox)
    File.write!(Path.join(sandbox, @marker), "not really ours")
    File.write!(Path.join(sandbox, "important.txt"), "precious")

    assert_refused(context.project, sandbox, context.schema)
    assert File.read!(Path.join(sandbox, "important.txt")) == "precious"
  end

  test "refuses a regular file at the sandbox path, untouched", context do
    sandbox = Path.join(context.base, "sandbox")
    File.write!(sandbox, "i am a file")

    assert_refused(context.project, sandbox, context.schema)
    assert File.read!(sandbox) == "i am a file"
  end

  test "injects the bootstrap into every umbrella app's helper, not a root one" do
    %{umbrella: umbrella, sandbox: sandbox} =
      Umbrella.build(:bootstrap_demo, %{
        core: %{files: %{"lib/core.ex" => "defmodule Core do\n  def f, do: 1\nend\n"}},
        web: %{deps: [:core], files: %{"lib/web.ex" => "defmodule Web do\n  def g, do: 2\nend\n"}}
      })

    project = Project.resolve(umbrella)
    schema = Schema.build(umbrella, project: project)

    assert {^sandbox, _} = prepare(umbrella, schema, sandbox: sandbox, project: project)

    for app <- ["core", "web"] do
      helper = File.read!(Path.join(sandbox, "apps/#{app}/test/test_helper.exs"))
      assert helper =~ "injected by Mutare: select the active mutant"
      assert helper =~ "injected by Mutare: coverage setup"
      # The app's own helper content is preserved.
      assert helper =~ "ExUnit.start()"
    end

    # An umbrella has no root suite, so no root helper should be created.
    refute File.exists?(Path.join(sandbox, "test/test_helper.exs"))
  end

  test "wraps each umbrella app's helper in the test paths read for it" do
    %{umbrella: umbrella, sandbox: sandbox} =
      Umbrella.build(:per_app_test_paths, %{
        core: %{files: %{"spec/test_helper.exs" => "UserHelper.core()\n"}},
        web: %{files: %{}}
      })

    layout = %TestLayout{
      test_alias: %Mutare.Project.TestAlias{},
      paths: %{"apps/core" => ["apps/core/spec"], "apps/web" => ["apps/web/test"]}
    }

    prepare(umbrella, %Schema{},
      sandbox: sandbox,
      project: Project.resolve(umbrella),
      layout: layout
    )

    core = File.read!(Path.join(sandbox, "apps/core/spec/test_helper.exs"))
    assert core =~ "UserHelper.core()"
    assert core =~ "injected by Mutare: coverage dump"
    assert File.read!(Path.join(sandbox, "apps/web/test/test_helper.exs")) =~ "coverage dump"
    # core's `test/` is not a test path of it, so its helper is copied as written.
    assert File.read!(Path.join(sandbox, "apps/core/test/test_helper.exs")) == "ExUnit.start()\n"
  end

  describe "the project's `test` alias" do
    test "is replaced in each project file that holds one, and reported as it was read",
         context do
      File.write!(Path.join(context.project, "mix.exs"), """
      defmodule AliasFixture.MixProject do
        use Mix.Project
        def project, do: [app: :alias_fixture, version: "0.1.0", aliases: [test: ["a", "test"]]]
      end
      """)

      test_alias = %Mutare.Project.TestAlias{projects: %{"." => {["a"], "test"}}}
      layout = %TestLayout{paths: %{"." => ["test"]}, test_alias: test_alias}
      sandbox = Path.join(context.base, "alias_sandbox_#{uniq()}")

      assert {^sandbox, %{test_alias: ^test_alias}} =
               Sandbox.prepare(context.project, context.schema, layout, sandbox: sandbox)

      assert File.read!(Path.join(sandbox, "mix.exs")) =~
               ~s|Module.put_attribute(__MODULE__, :mutare_sandbox_test_alias, ["test"])|
    end

    test "stays in every project file when one of them cannot be rewritten" do
      # core's mix.exs defines no module of its own, so nothing there can be hooked. web's
      # could be, but its setup would then run nowhere while core's alias still ran its own.
      %{umbrella: umbrella, sandbox: sandbox} =
        Umbrella.build(:alias_all_or_nothing, %{core: %{files: %{}}, web: %{files: %{}}})

      File.write!(
        Path.join(umbrella, "apps/core/mix.exs"),
        ~s|Code.require_file("project.exs", __DIR__)\n|
      )

      project = Project.resolve(umbrella)

      test_alias = %Mutare.Project.TestAlias{
        projects: %{"apps/core" => {[], "test"}, "apps/web" => {["a"], "test"}}
      }

      layout = %{Umbrella.layout(umbrella, project) | test_alias: test_alias}

      assert {^sandbox, %{test_alias: {:opaque, {:unwrapped, "apps/core/mix.exs", reason}}}} =
               Sandbox.prepare(umbrella, %Schema{}, layout, sandbox: sandbox, project: project)

      assert reason == "it defines no module of its own to hook"
      refute File.read!(Path.join(sandbox, "apps/web/mix.exs")) =~ "Module.put_attribute"

      # A file with no alias to replace may decline without costing the others theirs.
      web_only = %Mutare.Project.TestAlias{projects: %{"apps/web" => {["a"], "test"}}}
      layout = %{layout | test_alias: web_only}

      assert {^sandbox, %{test_alias: ^web_only}} =
               Sandbox.prepare(umbrella, %Schema{}, layout, sandbox: sandbox, project: project)

      assert File.read!(Path.join(sandbox, "apps/web/mix.exs")) =~ "Module.put_attribute"
    end
  end

  test "calls a coverage-attribution extension after the user's helper, only when one is enabled",
       context do
    File.mkdir_p!(Path.join(context.project, "test"))
    File.write!(Path.join(context.project, "test/test_helper.exs"), "UserHelper.start()\n")
    attributing = Path.join(context.base, "attributing")
    plain = Path.join(context.base, "plain")

    prepare(context.project, context.schema,
      sandbox: attributing,
      extensions: [
        {Mutare.Test.AttributionExtension, [header: "x-test"]},
        Mutare.Test.GettextLikeExtension
      ]
    )

    prepare(context.project, context.schema,
      sandbox: plain,
      extensions: [Mutare.Test.GettextLikeExtension]
    )

    helper = File.read!(Path.join(attributing, "test/test_helper.exs"))
    # The call is inside the string the helper evaluates after the user's part, so quoted.
    call =
      ~S[:ok = Elixir.Mutare.Test.AttributionExtension.attach_attribution(header: \"x-test\")]

    [{user, _}] = :binary.matches(helper, "UserHelper.start()")
    [{attach, _}] = :binary.matches(helper, call)
    [{dump, _}] = :binary.matches(helper, "injected by Mutare: coverage dump")
    assert user < attach and attach < dump
    # Only the extension that exports `attach_attribution/1` is called.
    refute helper =~ "GettextLikeExtension"

    refute File.read!(Path.join(plain, "test/test_helper.exs")) =~ "coverage attribution"
  end

  test "wraps the helper of every configured test path in a single app", context do
    for {dir, call} <- [{"spec", "UserHelper.spec()"}, {"integration/test", "UserHelper.it()"}] do
      File.mkdir_p!(Path.join(context.project, dir))
      File.write!(Path.join([context.project, dir, "test_helper.exs"]), call <> "\n")
    end

    sandbox = Path.join(context.base, "sandbox")

    prepare(context.project, context.schema,
      sandbox: sandbox,
      test_paths: ["spec", "integration/test"]
    )

    for {dir, call} <- [{"spec", "UserHelper.spec()"}, {"integration/test", "UserHelper.it()"}] do
      helper = File.read!(Path.join([sandbox, dir, "test_helper.exs"]))
      [{user, _}] = :binary.matches(helper, call)
      [{dump, _}] = :binary.matches(helper, "injected by Mutare: coverage dump")
      assert user < dump
    end

    refute File.exists?(Path.join(sandbox, "test/test_helper.exs"))
  end

  test "wraps a symlinked test path's helper where the link leads, keeping the link", context do
    File.mkdir_p!(Path.join(context.project, "spec"))
    File.write!(Path.join(context.project, "spec/test_helper.exs"), "UserHelper.spec()\n")
    File.write!(Path.join(context.project, "spec/a_test.exs"), "")
    :ok = File.ln_s("spec", Path.join(context.project, "test"))
    sandbox = Path.join(context.base, "sandbox")

    prepare(context.project, context.schema, sandbox: sandbox, test_paths: ["test"])

    assert File.read_link!(Path.join(sandbox, "test")) == "spec"
    helper = File.read!(Path.join(sandbox, "spec/test_helper.exs"))
    assert helper =~ "UserHelper.spec()"
    assert helper =~ "injected by Mutare: coverage dump"
    assert File.exists?(Path.join(sandbox, "test/a_test.exs"))
  end

  test "refuses a test path that leads out of the project, before claiming the sandbox",
       context do
    outside = Path.join(context.base, "outside")
    File.mkdir_p!(outside)
    sandbox = Path.join(context.base, "sandbox")

    assert_raise ArgumentError, ~r/relative paths inside the project/, fn ->
      prepare(context.project, context.schema,
        sandbox: sandbox,
        test_paths: ["../outside"]
      )
    end

    :ok = File.ln_s(outside, Path.join(context.project, "test"))

    for test_paths <- [["test"], ["test/unit"]] do
      assert_raise Mutare.Project.TestPathsError,
                   ~r/leads outside the project through a symlink/,
                   fn ->
                     prepare(context.project, context.schema,
                       sandbox: sandbox,
                       test_paths: test_paths
                     )
                   end
    end

    refute File.exists?(sandbox)
    assert File.ls!(outside) == []
  end

  test "refuses a test path the sandbox does not copy, or one that names a file", context do
    sandbox = Path.join(context.base, "sandbox")

    cache = Path.join(context.project, "cache")
    File.mkdir_p!(Path.join(cache, "spec"))
    File.write!(Path.join(cache, "CACHEDIR.TAG"), "Signature: 8a477f597d28d172789f06886806bc55")
    File.ln_s!("cache/spec", Path.join(context.project, "linked_spec"))

    for {test_paths, why} <- [
          {["cache/spec"], "is not copied into the sandbox"},
          {["linked_spec"], "is not copied into the sandbox"},
          {["_build/test"], "is not copied into the sandbox"},
          {["keep.txt"], "is not a directory"},
          {["keep.txt/unit"], "is not a directory"}
        ] do
      assert_raise Mutare.Project.TestPathsError, ~r/#{why}/, fn ->
        prepare(context.project, context.schema, sandbox: sandbox, test_paths: test_paths)
      end
    end

    refute File.exists?(sandbox)
    assert File.read!(context.marker) == "keep"
  end

  test "steps the generated support app aside from a real app at its name" do
    %{umbrella: umbrella, sandbox: sandbox} =
      Umbrella.build(:support_name_taken, %{
        core: %{files: %{"lib/core.ex" => "defmodule Core do\n  def f, do: 1\nend\n"}},
        mutare_support: %{
          files: %{"lib/support.ex" => "defmodule Support do\n  def h, do: 3\nend\n"}
        }
      })

    project = Project.resolve(umbrella)
    schema = Schema.build(umbrella, project: project)

    assert {^sandbox, _} = prepare(umbrella, schema, sandbox: sandbox, project: project)

    # The real app is mutated and bootstrapped like any other…
    assert Map.has_key?(schema.metamutants, "apps/mutare_support/lib/support.ex")

    assert File.read!(Path.join(sandbox, "apps/mutare_support/test/test_helper.exs")) =~
             "injected by Mutare: select the active mutant"

    refute File.exists?(Path.join(sandbox, "apps/mutare_support/lib/mutare_cov.ex"))

    # …and the generated coverage app lands at the next free name.
    assert File.regular?(Path.join(sandbox, "apps/mutare_support_1/mix.exs"))
    assert File.regular?(Path.join(sandbox, "apps/mutare_support_1/lib/mutare_cov.ex"))
  end

  @selector_comment "select the active mutant from the environment"
  @owner_watch_comment "halt when the spawning Mutare process dies"

  # The fresh path gets modes and symlinks free from `File.cp_r!`; kept mode has to
  # mirror them by hand (see the `keep_sandbox` tests). Pin the free half so a future
  # rewrite of `copy_project/2` can't quietly regress one side of that parity.
  test "the fresh copy preserves permission bits and symlinks", context do
    script = Path.join(context.project, "bin/run.sh")
    File.mkdir_p!(Path.dirname(script))
    File.write!(script, "#!/bin/sh\necho hi\n")
    File.chmod!(script, 0o755)
    :ok = File.ln_s("keep.txt", Path.join(context.project, "linked.txt"))

    sandbox = Path.join(context.base, "sandbox")
    prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: false)

    assert mode(Path.join(sandbox, "bin/run.sh")) == 0o755
    assert File.read_link!(Path.join(sandbox, "linked.txt")) == "keep.txt"
  end

  describe "config injection (owner-death watcher)" do
    test "prefixes an existing config, preserving the target's own content", context do
      config = Path.join(context.project, "config/config.exs")
      File.mkdir_p!(Path.dirname(config))
      File.write!(config, "import Config\n\nconfig :demo, key: :value\n")

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox)

      injected = File.read!(Path.join(sandbox, "config/config.exs"))
      # Watcher first — armed before any target config code that might raise.
      assert String.starts_with?(injected, "# ---- injected by Mutare: #{@owner_watch_comment}")
      assert injected =~ "config :demo, key: :value"

      # The compile's wall-clock cap rides the same early hook, armed only by
      # the runner's compile invocation. Inference lives in project/0 instead.
      assert injected =~
               Macro.to_string(Mutare.Sandbox.Command.Invocation.compile_watcher_ast())
    end

    test "replaces a copied config symlink before injecting", context do
      original = "import Config\n\nconfig :shared, key: :value\n"
      outside = Path.join(context.base, "shared_config.exs")
      File.write!(outside, original)

      config = Path.join(context.project, "config/config.exs")
      File.mkdir_p!(Path.dirname(config))
      :ok = File.ln_s(outside, config)

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: false)

      sandbox_config = Path.join(sandbox, "config/config.exs")
      assert %File.Stat{type: :regular} = File.lstat!(sandbox_config)
      assert File.read!(outside) == original

      injected = File.read!(sandbox_config)
      assert String.starts_with?(injected, "# ---- injected by Mutare: #{@owner_watch_comment}")
      assert injected =~ "config :shared, key: :value"
    end

    test "recreates a symlinked config directory before injecting", context do
      original = "import Config\n\nconfig :shared, dir: true\n"
      outside_dir = Path.join(context.base, "shared_config_dir")
      File.mkdir_p!(outside_dir)
      File.write!(Path.join(outside_dir, "config.exs"), original)

      :ok = File.ln_s(outside_dir, Path.join(context.project, "config"))

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: false)

      sandbox_config_dir = Path.join(sandbox, "config")
      sandbox_config = Path.join(sandbox_config_dir, "config.exs")

      assert %File.Stat{type: :directory} = File.lstat!(sandbox_config_dir)
      assert %File.Stat{type: :regular} = File.lstat!(sandbox_config)
      assert File.read!(Path.join(outside_dir, "config.exs")) == original

      injected = File.read!(sandbox_config)
      assert String.starts_with?(injected, "# ---- injected by Mutare: #{@owner_watch_comment}")
      assert injected =~ "config :shared, dir: true"
    end

    test "generates a config when the target ships none", context do
      refute File.exists?(Path.join(context.project, "config"))

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox)

      injected = File.read!(Path.join(sandbox, "config/config.exs"))
      # Mix loads the default `config_path` whenever the file exists, so the
      # generated file is picked up without touching the target's `mix.exs`.
      assert injected =~ "import Config"
      assert injected =~ @owner_watch_comment
    end

    test "injects exactly once across repeated kept runs", context do
      config = Path.join(context.project, "config/config.exs")
      File.mkdir_p!(Path.dirname(config))
      File.write!(config, "import Config\n")

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      injected = File.read!(Path.join(sandbox, "config/config.exs"))
      occurrences = injected |> String.split(@owner_watch_comment) |> length()
      assert occurrences == 2, "expected one injected block, got #{occurrences - 1}"
    end

    test "a custom config_path target still gets the default placement, untouched elsewhere",
         context do
      # Deliberately unresolved (see `config_files/1`): divining a custom
      # `config_path` would mean parsing or evaluating the target's `mix.exs`.
      # The injected default-path file is dead weight mix never loads; the
      # target's real config is not modified. The project prefix still supplies
      # the owner-death watcher before compile and runtime startup.
      File.write!(Path.join(context.project, "mix.exs"), """
      defmodule Demo.MixProject do
        use Mix.Project
        def project, do: [app: :demo, version: "0.1.0", config_path: "conf/main.exs"]
      end
      """)

      custom = Path.join(context.project, "conf/main.exs")
      File.mkdir_p!(Path.dirname(custom))
      File.write!(custom, "import Config\n\nconfig :demo, key: :value\n")

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox)

      assert File.read!(Path.join(sandbox, "config/config.exs")) =~ @owner_watch_comment
      # The real (custom-path) config is copied verbatim, never prefixed.
      assert File.read!(Path.join(sandbox, "conf/main.exs")) ==
               "import Config\n\nconfig :demo, key: :value\n"
    end
  end

  describe "keep_sandbox: true" do
    test "mirrors an empty directory, keeps it across syncs, and prunes it once it is gone",
         context do
      # A shallow git checkout under `deps/` keeps `refs/heads` and `refs/tags` empty
      # (packed-refs holds the refs) — and git does not recognise a repository without
      # them, so Mix reports a lock mismatch for every git dependency if they vanish.
      heads = "deps/icons/.git/refs/heads"
      File.mkdir_p!(Path.join(context.project, heads))
      sandbox = Path.join(context.base, "sandbox")

      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.dir?(Path.join(sandbox, heads))

      # A second sync prunes nothing it manages — the empty directory included.
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.dir?(Path.join(sandbox, heads))

      # Gone from the source, it is pruned like any other entry.
      File.rm_rf!(Path.join(context.project, "deps"))
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      refute File.exists?(Path.join(sandbox, "deps"))
    end

    test "preserves a previous build between runs, but a fresh run wipes it", context do
      sandbox = Path.join(context.base, "sandbox")

      assert {^sandbox, _} =
               prepare(context.project, context.schema,
                 sandbox: sandbox,
                 keep_sandbox: true
               )

      # Seed a compiled artifact the way `mix compile` would, under an excluded dir.
      cached = Path.join(sandbox, "_build/test/keep")
      File.mkdir_p!(Path.dirname(cached))
      File.write!(cached, "cached")

      # A second kept run reuses the directory in place — the build survives.
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.read!(cached) == "cached"

      # A fresh (`keep_sandbox: false`) run on the same owned path wipes everything.
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: false)
      refute File.exists?(cached)
    end

    test "leaves unchanged files untouched but rewrites changed ones", context do
      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      kept = Path.join(sandbox, "keep.txt")
      past = 1_700_000_000
      File.touch!(kept, past)

      # Re-materialising with identical content must not rewrite the file (so its
      # mtime is unchanged and mix would skip recompiling it).
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.stat!(kept, time: :posix).mtime == past

      # Changing the source content does rewrite it.
      File.write!(context.marker, "changed")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.read!(kept) == "changed"
      assert File.stat!(kept, time: :posix).mtime != past
    end

    test "prunes files removed from the source since the last run", context do
      sandbox = Path.join(context.base, "sandbox")
      gone = Path.join(context.project, "gone.txt")
      File.write!(gone, "x")

      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.exists?(Path.join(sandbox, "gone.txt"))

      File.rm!(gone)
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      refute File.exists?(Path.join(sandbox, "gone.txt"))
    end

    test "injects the bootstrap exactly once across repeated runs", context do
      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      helper = File.read!(Path.join(sandbox, "test/test_helper.exs"))
      occurrences = helper |> String.split(@selector_comment) |> length()
      assert occurrences == 2, "expected one bootstrap block, got #{occurrences - 1}"
    end

    test "reuses the coverage helper at a stable path (no accumulation)", context do
      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      assert File.regular?(Path.join(sandbox, "lib/__mutare__/coverage_helper.ex"))
      refute File.exists?(Path.join(sandbox, "lib/__mutare__/coverage_helper_1.ex"))
    end

    test "with no :sandbox, derives a stable per-project temp dir", context do
      {first, _} = prepare(context.project, context.schema, keep_sandbox: true)
      on_exit(fn -> File.rm_rf!(first) end)
      {second, _} = prepare(context.project, context.schema, keep_sandbox: true)

      assert first == second
      assert String.starts_with?(first, System.tmp_dir!())
    end

    test "mirrors source permission bits, and re-syncs a changed mode in place", context do
      script = Path.join(context.project, "bin/run.sh")
      File.mkdir_p!(Path.dirname(script))
      File.write!(script, "#!/bin/sh\necho hi\n")
      File.chmod!(script, 0o755)

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      copied = Path.join(sandbox, "bin/run.sh")
      assert mode(copied) == 0o755
      assert mode(Path.join(sandbox, "keep.txt")) == mode(context.marker)

      # A mode-only change is picked up without rewriting content: chmod leaves mtime
      # alone, so mix still skips the recompile.
      past = 1_700_000_000
      File.touch!(copied, past)
      File.chmod!(script, 0o644)
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      assert mode(copied) == 0o644
      assert File.stat!(copied, time: :posix).mtime == past
    end

    test "recreates source symlinks as symlinks, never following them", context do
      outside = Path.join(context.base, "outside.txt")
      File.write!(outside, "outside")
      File.write!(Path.join(context.project, "plain.txt"), "plain")
      :ok = File.ln_s("plain.txt", Path.join(context.project, "linked.txt"))
      :ok = File.ln_s(outside, Path.join(context.project, "escape.txt"))

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      linked = Path.join(sandbox, "linked.txt")
      escape = Path.join(sandbox, "escape.txt")

      # The raw target is mirrored verbatim: a relative link stays relative (resolving
      # inside the sandbox), an absolute one still points out of the tree — and is
      # copied, not chased, so nothing outside is touched.
      assert File.read_link!(linked) == "plain.txt"
      assert File.read!(linked) == "plain"
      assert File.read_link!(escape) == outside
      assert File.read!(outside) == "outside"

      # Re-syncing is idempotent; a retargeted source link is re-pointed, not stacked.
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.read_link!(linked) == "plain.txt"

      File.rm!(Path.join(context.project, "linked.txt"))
      :ok = File.ln_s("keep.txt", Path.join(context.project, "linked.txt"))
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      assert File.read_link!(linked) == "keep.txt"
      assert File.read!(linked) == "keep"
    end

    test "prunes a symlink removed from the source since the last run", context do
      :ok = File.ln_s("keep.txt", Path.join(context.project, "alias.txt"))

      sandbox = Path.join(context.base, "sandbox")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.read_link!(Path.join(sandbox, "alias.txt")) == "keep.txt"

      File.rm!(Path.join(context.project, "alias.txt"))
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

      # `File.exists?/1` follows links, so check the link itself is gone.
      assert File.lstat(Path.join(sandbox, "alias.txt")) == {:error, :enoent}
    end

    test "replaces a mirrored symlink where a generated file must land", context do
      original = "import Config\n\nconfig :shared, key: :value\n"
      outside = Path.join(context.base, "shared_config.exs")
      File.write!(outside, original)

      config = Path.join(context.project, "config/config.exs")
      File.mkdir_p!(Path.dirname(config))
      :ok = File.ln_s(outside, config)

      sandbox = Path.join(context.base, "sandbox")
      sandbox_config = Path.join(sandbox, "config/config.exs")

      # Twice: the generated overlay must win over the mirrored link on every sync,
      # never be written *through* it.
      for _ <- 1..2 do
        prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

        assert %File.Stat{type: :regular} = File.lstat!(sandbox_config)
        assert File.read!(outside) == original

        injected = File.read!(sandbox_config)
        assert String.starts_with?(injected, "# ---- injected by Mutare: #{@owner_watch_comment}")
        assert injected =~ "config :shared, key: :value"
      end
    end

    test "replaces a mirrored symlinked directory a generated file must land in", context do
      outside_dir = Path.join(context.base, "shared_config_dir")
      File.mkdir_p!(outside_dir)
      File.write!(Path.join(outside_dir, "config.exs"), "import Config\n\nconfig :shared, d: 1\n")

      :ok = File.ln_s(outside_dir, Path.join(context.project, "config"))

      sandbox = Path.join(context.base, "sandbox")
      sandbox_config_dir = Path.join(sandbox, "config")

      for _ <- 1..2 do
        prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

        assert %File.Stat{type: :directory} = File.lstat!(sandbox_config_dir)
        assert File.read!(Path.join(outside_dir, "config.exs")) =~ "config :shared, d: 1"
        assert File.read!(Path.join(sandbox_config_dir, "config.exs")) =~ @owner_watch_comment
      end
    end

    test "materializes umbrella helpers and support app without accumulating" do
      %{umbrella: umbrella, sandbox: sandbox} =
        Umbrella.build(:kept_bootstrap_demo, %{
          core: %{files: %{"lib/core.ex" => "defmodule Core do\n  def f, do: 1\nend\n"}},
          web: %{files: %{"lib/web.ex" => "defmodule Web do\n  def g, do: 2\nend\n"}}
        })

      project = Project.resolve(umbrella)
      schema = Schema.build(umbrella, project: project)

      assert {^sandbox, _} =
               prepare(umbrella, schema,
                 sandbox: sandbox,
                 project: project,
                 keep_sandbox: true
               )

      assert {^sandbox, _} =
               prepare(umbrella, schema,
                 sandbox: sandbox,
                 project: project,
                 keep_sandbox: true
               )

      for app <- ["core", "web"] do
        helper = File.read!(Path.join(sandbox, "apps/#{app}/test/test_helper.exs"))
        assert helper =~ "injected by Mutare: select the active mutant"
        assert helper =~ "injected by Mutare: coverage setup"
        assert helper =~ "ExUnit.start()"
      end

      refute File.exists?(Path.join(sandbox, "test/test_helper.exs"))
      assert File.regular?(Path.join(sandbox, "apps/mutare_support/mix.exs"))
      assert File.regular?(Path.join(sandbox, "apps/mutare_support/lib/mutare_cov.ex"))
      refute File.exists?(Path.join(sandbox, "apps/mutare_support_1"))
    end
  end

  describe "dependency build seeding" do
    test "seeds a dependency's compiled build into the sandbox", context do
      seed_dep(context.project, "dep_a")
      sandbox = Path.join(context.base, "sandbox")

      assert {^sandbox, _} = prepare(context.project, context.schema, sandbox: sandbox)

      assert File.read!(Path.join(sandbox, "_build/test/lib/dep_a/ebin/dep_a.app")) ==
               "{application, dep_a, []}."
    end

    test "seeds only deps/ entries, never the app's own build", context do
      # A real dependency (under deps/) and an app build dir that is *not* a dep
      # (e.g. the project's own app, or an umbrella app under apps/).
      seed_dep(context.project, "dep_a")
      app_ebin = Path.join([context.project, "_build/test/lib/app_self/ebin"])
      File.mkdir_p!(app_ebin)
      File.write!(Path.join(app_ebin, "app_self.app"), "{application, app_self, []}.")

      sandbox = Path.join(context.base, "sandbox")
      assert {^sandbox, _} = prepare(context.project, context.schema, sandbox: sandbox)

      # The dep is seeded; the app's own build is left out so mix must (re)compile
      # the metamutant rather than risk serving a stale original beam.
      assert File.exists?(Path.join(sandbox, "_build/test/lib/dep_a/ebin/dep_a.app"))
      refute File.exists?(Path.join(sandbox, "_build/test/lib/app_self"))
    end

    test "skips a dependency with no compiled artifacts (dev-only / uncompiled)", context do
      # Listed under deps/ but never built in the test env — nothing to seed, no crash.
      File.mkdir_p!(Path.join([context.project, "deps", "dev_only"]))
      sandbox = Path.join(context.base, "sandbox")

      assert {^sandbox, _} = prepare(context.project, context.schema, sandbox: sandbox)
      refute File.exists?(Path.join(sandbox, "_build/test/lib/dev_only"))
    end

    test "a dependency-free project (no deps/) seeds nothing and still prepares", context do
      sandbox = Path.join(context.base, "sandbox")

      assert {^sandbox, _} = prepare(context.project, context.schema, sandbox: sandbox)
      assert File.ls(Path.join(sandbox, "_build/test/lib")) in [{:ok, []}, {:error, :enoent}]
    end

    test "keep_sandbox: does not clobber a dep build already in the sandbox", context do
      seed_dep(context.project, "dep_a")
      sandbox = Path.join(context.base, "sandbox")

      # First kept run seeds the dep (the sandbox starts with no `_build`).
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      seeded = Path.join(sandbox, "_build/test/lib/dep_a/ebin/dep_a.app")
      assert File.exists?(seeded)

      # Simulate the sandbox having recompiled the dep itself (newer artifact).
      File.write!(seeded, "{application, dep_a, [recompiled]}.")

      # A second kept run must leave the preserved build alone (idempotent seed).
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert File.read!(seeded) == "{application, dep_a, [recompiled]}."
    end

    # `deps.get` marks a refetched dep's build stale by deleting its `compile.elixir_scm` —
    # in the original's `_build` only. A kept sandbox's build of it would otherwise be
    # trusted by Mix against the new sources.
    test "keep_sandbox: replaces only the dep builds whose mix.lock entry moved", context do
      seed_dep(context.project, "moved")
      seed_dep(context.project, "steady")
      write_lock(context.project, moved: "0.4.3", steady: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      kept_run(context, sandbox)

      # The sandbox's own builds, distinguishable from the original's; `path_dep` is in no
      # lock, as a path dependency is not.
      for dep <- ~w(moved steady path_dep), do: write_sandbox_app(sandbox, dep, "sandbox")

      write_lock(context.project, moved: "0.5.1", steady: "1.0.0")
      write_app_file(context.project, "moved", "0.5.1")
      kept_run(context, sandbox)

      assert sandbox_app(sandbox, "moved") == app_file("moved", "0.5.1")
      assert sandbox_app(sandbox, "steady") == app_file("steady", "sandbox")
      assert sandbox_app(sandbox, "path_dep") == app_file("path_dep", "sandbox")
    end

    test "keep_sandbox: drops a relocked dep build the original has none of", context do
      File.mkdir_p!(Path.join([context.project, "deps", "unbuilt"]))
      write_lock(context.project, unbuilt: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      kept_run(context, sandbox)

      # Mix compiled it inside the sandbox, from the sources of the lock then in force.
      write_sandbox_app(sandbox, "unbuilt", "1.0.0")
      write_lock(context.project, unbuilt: "1.1.0")
      kept_run(context, sandbox)

      refute File.exists?(Path.join(sandbox, "_build/test/lib/unbuilt"))
    end

    test "keep_sandbox: a dep leaving mix.lock drops only its own build", context do
      seed_dep(context.project, "dep_a")
      write_lock(context.project, dep_a: "1.0.0", gone: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      kept_run(context, sandbox)
      for dep <- ~w(dep_a gone), do: write_sandbox_app(sandbox, dep, "sandbox")

      write_lock(context.project, dep_a: "1.0.0")
      kept_run(context, sandbox)

      assert sandbox_app(sandbox, "dep_a") == app_file("dep_a", "sandbox")
      refute File.exists?(Path.join(sandbox, "_build/test/lib/gone"))
    end

    # After a `git pull` moves `mix.lock` but before `deps.get`, the original's build is
    # still the old lock's and still marked current. The run that copies it fails Mix's
    # dependency check, so nothing may vouch for the copy: once `deps.get` has run in the
    # original, the next run must replace it rather than keep it.
    test "keep_sandbox: a dep build seeded by a run whose compile failed is not kept",
         context do
      seed_dep(context.project, "moved")
      write_lock(context.project, moved: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      kept_run(context, sandbox)

      write_app_file(context.project, "moved", "1.0.0")
      write_lock(context.project, moved: "1.1.0")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert sandbox_app(sandbox, "moved") == app_file("moved", "1.0.0")

      write_app_file(context.project, "moved", "1.1.0")
      kept_run(context, sandbox)
      assert sandbox_app(sandbox, "moved") == app_file("moved", "1.1.0")
    end

    # A record entry outlives its build's absence (`only: :dev`, or a dep the original had
    # not built yet), so it must not vouch for a build seeded in later: that build answers to
    # whatever lock the original was last compiled under.
    test "keep_sandbox: a record entry with no build does not vouch for a later seed",
         context do
      seed_dep(context.project, "dep_a")
      File.mkdir_p!(Path.join([context.project, "deps", "later"]))
      write_lock(context.project, dep_a: "1.0.0", later: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      kept_run(context, sandbox)
      refute File.exists?(Path.join(sandbox, "_build/test/lib/later"))

      # The original builds it under a lock it has since moved past, and the run that copies
      # it fails Mix's dependency check.
      seed_dep(context.project, "later")
      write_app_file(context.project, "later", "stale")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert sandbox_app(sandbox, "later") == app_file("later", "stale")

      write_app_file(context.project, "later", "fresh")
      kept_run(context, sandbox)
      assert sandbox_app(sandbox, "later") == app_file("later", "fresh")
    end

    test "keep_sandbox: replaces a lock-record symlink without changing its target", context do
      sandbox = Path.join(context.base, "sandbox")
      options = Mutare.Options.new(sandbox: sandbox, keep_sandbox: true)
      prepare(context.project, context.schema, options)
      record = Path.join(sandbox, "_build/test/.mutare_mix.lock")
      external = Path.join(context.base, "external.lock")
      contents = "%{external: :untouched}"
      File.write!(external, contents)

      for write <- [
            fn -> prepare(context.project, context.schema, options) end,
            fn -> Sandbox.compiled(sandbox, options) end
          ] do
        File.rm!(record)
        File.ln_s!(external, record)

        write.()

        assert File.read!(external) == contents
        assert File.lstat!(record).type == :regular
        assert File.read!(record) == "%{}"
      end
    end

    for parent <- ["_build", "_build/test", "_build/test/lib"],
        lock_state <- [:missing_record, :changed_lock, :unreadable_lock] do
      @linked_build_parent parent
      @build_lock_state lock_state
      test "keep_sandbox: preserves external builds through linked #{parent} with #{lock_state}",
           context do
        seed_dep(context.project, "dep_a")
        write_lock(context.project, dep_a: "1.0.0")
        sandbox = Path.join(context.base, "sandbox")
        kept_run(context, sandbox)
        write_sandbox_app(sandbox, "dep_a", "external")

        record = Path.join(sandbox, "_build/test/.mutare_mix.lock")

        case @build_lock_state do
          :missing_record ->
            File.rm!(record)

          :changed_lock ->
            write_lock(context.project, dep_a: "2.0.0")

          :unreadable_lock ->
            File.write!(Path.join(context.project, "mix.lock"), "<<<<<<< HEAD\n")
        end

        parent = Path.join(sandbox, @linked_build_parent)
        external = Path.join(context.base, "external-build")
        File.rename!(parent, external)
        File.ln_s!(external, parent)

        external_app =
          Path.join(
            external,
            Path.relative_to("_build/test/lib/dep_a/ebin/dep_a.app", @linked_build_parent)
          )

        external_record =
          if @linked_build_parent != "_build/test/lib" do
            Path.join(
              external,
              Path.relative_to("_build/test/.mutare_mix.lock", @linked_build_parent)
            )
          end

        record_before = if external_record, do: File.read(external_record)

        prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)

        assert File.read!(external_app) == app_file("dep_a", "external")
        if external_record, do: assert(File.read(external_record) == record_before)
        assert File.lstat!(parent).type == :directory
        assert sandbox_app(sandbox, "dep_a") == "{application, dep_a, []}."
      end
    end

    test "a sandbox that is not kept records no lock", context do
      seed_dep(context.project, "dep_a")
      write_lock(context.project, dep_a: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      options = Mutare.Options.new(sandbox: sandbox, keep_sandbox: false)

      prepare(context.project, context.schema, options)
      Sandbox.compiled(sandbox, options)

      assert sandbox_app(sandbox, "dep_a") == "{application, dep_a, []}."
      refute File.exists?(Path.join(sandbox, "_build/test/.mutare_mix.lock"))
    end

    test "keep_sandbox: a dep build no lock record vouches for is reseeded", context do
      seed_dep(context.project, "dep_a")
      write_lock(context.project, dep_a: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      kept_run(context, sandbox)

      # A sandbox kept by a Mutare that wrote no record (or a cache restored without one).
      write_sandbox_app(sandbox, "dep_a", "sandbox")
      File.rm!(Path.join(sandbox, "_build/test/.mutare_mix.lock"))
      kept_run(context, sandbox)

      assert sandbox_app(sandbox, "dep_a") == "{application, dep_a, []}."
    end

    test "keep_sandbox: an unreadable mix.lock vouches for no dep build", context do
      seed_dep(context.project, "dep_a")
      write_lock(context.project, dep_a: "1.0.0")
      sandbox = Path.join(context.base, "sandbox")
      kept_run(context, sandbox)
      write_sandbox_app(sandbox, "dep_a", "sandbox")

      # The sandbox's compile cannot pass Mix's dependency check, so it records nothing.
      File.write!(Path.join(context.project, "mix.lock"), "<<<<<<< HEAD\n")
      prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
      assert sandbox_app(sandbox, "dep_a") == "{application, dep_a, []}."

      # Nothing recorded, so the next run cannot vouch for the build either.
      write_lock(context.project, dep_a: "1.0.0")
      write_sandbox_app(sandbox, "dep_a", "sandbox")
      kept_run(context, sandbox)
      assert sandbox_app(sandbox, "dep_a") == "{application, dep_a, []}."
    end
  end

  describe "app build seeding" do
    test "captured zero-site source replaces a later edit and invalidates its seeded beam",
         context do
      project = context.project
      put_app_beam(project, "myapp", "lib/foo.ex", "SnapshotFoo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "SnapshotBar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])
      schema = Schema.build(project, mutators: [:arithmetic])
      assert schema.sites == []
      assert schema.metamutants == %{}
      original = schema.sources["lib/foo.ex"]
      File.write!(abs(project, "lib/foo.ex"), String.replace(original, "do: 1", "do: 2"))
      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :seeded, reused: 1, recompiled: 1} =
               capture_seed(project, schema, sandbox: sandbox)

      assert File.read!(abs(sandbox, "lib/foo.ex")) == original
      app_build = Path.join(sandbox, "_build/test/lib/myapp")
      refute Enum.any?(beams(app_build), &(&1 =~ "SnapshotFoo"))
      assert Enum.any?(beams(app_build), &(&1 =~ "SnapshotBar"))
    end

    test "both sandbox modes materialize captured zero-site files", context do
      project = context.project
      File.mkdir_p!(abs(project, "lib"))
      File.write!(abs(project, "lib/empty.ex"), "defmodule Empty do\nend\n")
      File.write!(abs(project, "lib/kept.ex"), "defmodule Kept do\nend\n")
      schema = Schema.build(project, mutators: [:arithmetic])
      File.rm!(abs(project, "lib/empty.ex"))
      File.write!(abs(project, "lib/kept.ex"), "defmodule Kept do\n  def f, do: 1\nend\n")

      for keep? <- [false, true] do
        sandbox = Path.join(context.base, "sandbox_#{keep?}")
        prepare(project, schema, sandbox: sandbox, keep_sandbox: keep?)
        assert File.read!(abs(sandbox, "lib/empty.ex")) == "defmodule Empty do\nend\n"
        assert File.read!(abs(sandbox, "lib/kept.ex")) == "defmodule Kept do\nend\n"
      end
    end

    test "keeps beams for metamutant entries identical to their original source", context do
      project = context.project
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])
      sources = Map.new(["lib/foo.ex", "lib/bar.ex"], &{&1, File.read!(abs(project, &1))})

      schema = %Schema{
        sources: sources,
        metamutants: Map.update!(sources, "lib/foo.ex", &String.replace(&1, "do: 1", "do: 2"))
      }

      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :seeded, reused: 1, recompiled: 1} =
               capture_seed(project, schema, sandbox: sandbox)

      app_build = Path.join(sandbox, "_build/test/lib/myapp")
      assert beams(app_build) |> Enum.any?(&(&1 =~ "Bar"))
      refute beams(app_build) |> Enum.any?(&(&1 =~ "Foo"))
    end

    test "a selection that changes nothing seeds every beam and recompiles none", context do
      project = context.project
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])
      sources = Map.new(["lib/foo.ex", "lib/bar.ex"], &{&1, File.read!(abs(project, &1))})

      # A focused run whose selection reached no candidate in either file: every entry is
      # byte-identical to its original, so nothing needs recompiling — the *best* case for
      # seeding, not a reason to fall back to a cold compile.
      schema = %Schema{sources: sources, metamutants: sources}
      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :seeded, reused: 2, recompiled: 0} =
               capture_seed(project, schema, sandbox: sandbox)

      app_build = Path.join(sandbox, "_build/test/lib/myapp")
      assert length(beams(app_build)) == 2
    end

    test "seeds the build and deletes only the metamutant's beam", context do
      project = context.project
      # The mutated app: a real beam for the metamutant file and one for an untouched file.
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      # The manifest carries a *bare* absolute project root (the real staleness gate) plus
      # an absolute sub-path, mirroring how mix records them.
      put_app_manifest(project, "myapp", [Path.expand(project), abs(project, "lib/bar.ex")])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      # No scoping flag: the gate is outcome-based (1 of 2 modules mutated → worth it).
      prepare(project, schema, sandbox: sandbox)

      app_build = Path.join(sandbox, "_build/test/lib/myapp")
      # The app build is seeded, the metamutant's beam removed (so mix must recompile it
      # from the metamutant), the untouched file's beam kept (reused, not recompiled).
      assert File.dir?(app_build)
      assert beams(app_build) |> Enum.any?(&(&1 =~ "Bar"))
      refute beams(app_build) |> Enum.any?(&(&1 =~ "Foo"))

      # The manifest is relocated: both the bare root and root-prefixed paths now name the
      # sandbox, not the original project — without which mix would recompile everything.
      term =
        Path.join(app_build, ".mix/compile.elixir") |> File.read!() |> :erlang.binary_to_term()

      assert inspect(term) =~ Path.expand(sandbox)
      refute inspect(term) =~ Path.expand(project)
    end

    test "seeds despite a struct in the manifest (a captured compile_env value)", context do
      project = context.project
      # A module's `Application.compile_env/2` value is recorded in the Elixir manifest, so
      # a config regex (or Range/MapSet) lands in the term. The relocation walk must skip
      # such structs, not crash on `Map.new/2` and fall back to a cold compile.
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")

      regex = ~r/^[\w:, '"_\-.\p{Hebrew}]+$/u

      put_app_manifest(project, "myapp", [
        Path.expand(project),
        abs(project, "lib/bar.ex"),
        regex,
        1..10,
        MapSet.new([1, 2])
      ])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      prepare(project, schema, sandbox: sandbox)

      app_build = Path.join(sandbox, "_build/test/lib/myapp")
      # The seed survived (not torn down to a cold compile): build present, metamutant beam
      # deleted, untouched beam kept.
      assert File.dir?(app_build)
      assert beams(app_build) |> Enum.any?(&(&1 =~ "Bar"))
      refute beams(app_build) |> Enum.any?(&(&1 =~ "Foo"))

      term =
        Path.join(app_build, ".mix/compile.elixir") |> File.read!() |> :erlang.binary_to_term()

      # The path is relocated; the structs round-trip untouched.
      assert inspect(term) =~ Path.expand(sandbox)
      refute inspect(term) =~ Path.expand(project)
      assert {:manifest, [_, _, ^regex, 1..10//1, mapset]} = term
      assert mapset == MapSet.new([1, 2])
    end

    test "seeds a `--only`/`paths:`-narrowed run (not just `--line`/`--since`)", context do
      project = context.project

      # `--only` narrows discovery via `:paths` (no `:lines`/`:within_lines` set), so a
      # flag-based gate would miss it — the outcome-based gate sees 1 of 3 modules mutated.
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_beam(project, "myapp", "lib/baz.ex", "Baz#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      prepare(project, schema, sandbox: sandbox, paths: ["lib/foo.ex"])

      app_build = Path.join(sandbox, "_build/test/lib/myapp")
      assert File.dir?(app_build)
      refute beams(app_build) |> Enum.any?(&(&1 =~ "Foo"))
      assert beams(app_build) |> Enum.any?(&(&1 =~ "Bar"))
      assert beams(app_build) |> Enum.any?(&(&1 =~ "Baz"))
    end

    test "does not seed when --no-seed-app-build (seed_app_build: false)", context do
      project = context.project
      # Same setup as the happy path (the gate would otherwise seed), but opted out.
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      prepare(project, schema, sandbox: sandbox, seed_app_build: false)

      refute File.exists?(Path.join(sandbox, "_build/test/lib/myapp"))
    end

    test "skips seeding when most of the app would be recompiled anyway", context do
      project = context.project
      # Both modules mutated (2 of 2): seeding then deleting both beams is a cold compile
      # plus the copy + scan overhead, so the gate declines and leaves the build unseeded.
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{
        metamutants: %{
          "lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n",
          "lib/bar.ex" => "defmodule Bar do\n  def x, do: 2\nend\n"
        }
      }

      sandbox = Path.join(context.base, "sandbox")
      prepare(project, schema, sandbox: sandbox)

      refute File.exists?(Path.join(sandbox, "_build/test/lib/myapp"))
    end

    test "tears the seed down when a metamutant's beam can't be found (fail-safe)", context do
      project = context.project
      # Enough untouched modules to clear the worth-it gate, but *no* beam for the
      # metamutant file: we cannot guarantee it would recompile, so the whole seed must be
      # abandoned (a cold compile) rather than risk serving a stale original beam.
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_beam(project, "myapp", "lib/baz.ex", "Baz#{uniq()}")
      put_app_beam(project, "myapp", "lib/qux.ex", "Qux#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      prepare(project, schema, sandbox: sandbox)

      refute File.exists?(Path.join(sandbox, "_build/test/lib/myapp"))
    end

    test "keep_sandbox: does not clobber an app build already in the sandbox", context do
      project = context.project
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")
      opts = [sandbox: sandbox, keep_sandbox: true]

      # First kept run seeds the app build (deleting the metamutant beam).
      prepare(project, schema, opts)
      app_build = Path.join(sandbox, "_build/test/lib/myapp")
      assert File.dir?(app_build)

      # Mark the preserved build (as the in-sandbox compile would have) and re-run: an
      # already-present app build is left untouched, like the dep seed.
      witness = Path.join(app_build, "ebin/recompiled.txt")
      File.write!(witness, "kept")
      prepare(project, schema, opts)
      assert File.read!(witness) == "kept"
    end

    test "reports the seeded outcome (reused/recompiled counts)", context do
      project = context.project
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      # 2 app beams, one mutated: the metamutant beam recompiles, the untouched one is reused.
      assert %{outcome: :seeded, reused: 1, recompiled: 1} =
               capture_seed(project, schema, sandbox: sandbox)
    end

    test "realigns the inference cache entry only for an app whose mix.exs was wrapped",
         context do
      project = context.project

      # An umbrella child Mutare listed, and a seeded sibling it did not — the shape a `path:`
      # dependency outside `deps/` takes in `_build`. Only the child's `mix.exs` is wrapped, so
      # only its manifest may be told inference is off; telling the sibling would invent a
      # cache-key mismatch and cold-compile it for nothing.
      put_app_beam(project, "child", "apps/child/lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "child", "apps/child/lib/bar.ex", "Bar#{uniq()}")
      put_app_beam(project, "sibling", "vendor/sibling/lib/sib.ex", "Sib#{uniq()}")
      for app <- ~w(child sibling), do: put_elixir_manifest(project, app)
      put_mix_exs(project, "apps/child", "Child.MixProject")

      umbrella = %Mutare.Project{
        umbrella?: true,
        apps: [%{app: :child, dir: "apps/child"}],
        mutate_scope: [%{app: :child, dir: "apps/child"}]
      }

      schema = %Schema{
        metamutants: %{
          "apps/child/lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"
        }
      }

      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :seeded} =
               capture_seed(project, schema, sandbox: sandbox, project: umbrella)

      # The wrap landed, so the sandbox copy really will compile with inference off.
      assert File.read!(Path.join(sandbox, "apps/child/mix.exs")) =~ "@before_compile"

      assert elixir_cache_key(sandbox, "child") == {[infer_signatures: false], ["lib"], false}
      assert elixir_cache_key(sandbox, "sibling") == {[], ["lib"], false}
    end

    test "leaves the inference cache entry alone when a listed app's mix.exs declined the wrap",
         context do
      project = context.project

      # Both children are listed, so both are *offered* the inference wrapper. `late`'s
      # mix.exs builds its project in an externally required file, leaving the rewrite nothing
      # to hook — it will compile with inference on. Stamping its manifest anyway would both
      # leave that pathology in place and mismatch the cache key, discarding the seed we just
      # reported as reused. Only the app the wrap actually reached may be realigned.
      put_app_beam(project, "early", "apps/early/lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "early", "apps/early/lib/bar.ex", "Bar#{uniq()}")
      put_app_beam(project, "late", "apps/late/lib/baz.ex", "Baz#{uniq()}")
      put_app_beam(project, "late", "apps/late/lib/qux.ex", "Qux#{uniq()}")
      for app <- ~w(early late), do: put_elixir_manifest(project, app)

      put_mix_exs(project, "apps/early", "Early.MixProject")
      File.mkdir_p!(Path.join(project, "apps/late"))

      File.write!(
        Path.join(project, "apps/late/mix.exs"),
        ~s|Code.require_file("build/project.exs", __DIR__)\n|
      )

      apps = [%{app: :early, dir: "apps/early"}, %{app: :late, dir: "apps/late"}]
      umbrella = %Mutare.Project{umbrella?: true, apps: apps, mutate_scope: apps}

      schema = %Schema{
        metamutants: %{
          "apps/early/lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n",
          "apps/late/lib/baz.ex" => "defmodule Baz do\n  def x, do: 2\nend\n"
        }
      }

      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :seeded} =
               capture_seed(project, schema, sandbox: sandbox, project: umbrella)

      # Both were rewritten; only `early` came back carrying a hook.
      assert File.read!(Path.join(sandbox, "apps/early/mix.exs")) =~ "@before_compile"
      refute File.read!(Path.join(sandbox, "apps/late/mix.exs")) =~ "@before_compile"

      assert elixir_cache_key(sandbox, "early") == {[infer_signatures: false], ["lib"], false}
      assert elixir_cache_key(sandbox, "late") == {[], ["lib"], false}
    end

    test "reports each mix.exs whose inference wrap declined, with the reason", context do
      project = context.project

      # A declined wrap leaves its project compiling with inference on, which can stretch the
      # one compile from seconds to hours, so the runner (for `--verbose`) must be told which
      # and why, in path order. The root is an unparseable template;
      # `late` builds its project in a required file; `early` wraps and must not be mentioned.
      root_source = "defmodule <%= @module %>.MixProject, do: :ok\n"
      File.write!(Path.join(project, "mix.exs"), root_source)
      put_mix_exs(project, "apps/early", "Early.MixProject")
      File.mkdir_p!(Path.join(project, "apps/late"))

      File.write!(
        Path.join(project, "apps/late/mix.exs"),
        ~s|Code.require_file("build/project.exs", __DIR__)\n|
      )

      apps = [%{app: :early, dir: "apps/early"}, %{app: :late, dir: "apps/late"}]
      umbrella = %Mutare.Project{umbrella?: true, apps: apps, mutate_scope: apps}
      sandbox = Path.join(context.base, "sandbox")

      {_sandbox, %{declined: declined}} =
        prepare(project, %Schema{metamutants: %{}}, sandbox: sandbox, project: umbrella)

      assert [
               {"apps/late/mix.exs", "it defines no module of its own to hook"},
               {"mix.exs", "it does not parse" <> _}
             ] = declined

      rewritten = File.read!(Path.join(sandbox, "mix.exs"))
      assert rewritten =~ "try do\n" <> root_source <> "\ncatch\n"
      assert rewritten =~ "MUTARE_COVERAGE"
    end

    test "reports :skipped when --no-seed-app-build opts out", context do
      project = context.project
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :skipped} =
               capture_seed(project, schema, sandbox: sandbox, seed_app_build: false)
    end

    test "reports :skipped when most of the app would recompile anyway", context do
      project = context.project
      put_app_beam(project, "myapp", "lib/foo.ex", "Foo#{uniq()}")
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      # Both modules mutated (2 of 2) → past the worth-it fraction → cold compile.
      schema = %Schema{
        metamutants: %{
          "lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n",
          "lib/bar.ex" => "defmodule Bar do\n  def x, do: 2\nend\n"
        }
      }

      sandbox = Path.join(context.base, "sandbox")
      assert %{outcome: :skipped} = capture_seed(project, schema, sandbox: sandbox)
    end

    test "seeds a majority-but-not-all run (3 of 4) — the raised fraction gate", context do
      project = context.project
      # 3 of 4 modules mutated (f = 0.75): the measured overhead (~0.1 ms/beam) is negligible
      # against reusing the 4th, so the gate (0.9) seeds — where the old 0.5 gate cold-compiled.
      for m <- ~w(a b c d), do: put_app_beam(project, "myapp", "lib/#{m}.ex", "M#{m}#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{
        metamutants:
          Map.new(~w(a b c), &{"lib/#{&1}.ex", "defmodule M#{&1} do\n  def x, do: 2\nend\n"})
      }

      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :seeded, reused: 1, recompiled: 3} =
               capture_seed(project, schema, sandbox: sandbox)
    end

    test "reports the :fallback outcome when a metamutant beam can't be matched", context do
      project = context.project
      # Enough untouched modules to clear the gate, but no beam for the metamutant file: the
      # seed is torn down (a cold compile) and the otherwise-silent fallback is surfaced.
      put_app_beam(project, "myapp", "lib/bar.ex", "Bar#{uniq()}")
      put_app_beam(project, "myapp", "lib/baz.ex", "Baz#{uniq()}")
      put_app_manifest(project, "myapp", [Path.expand(project)])

      schema = %Schema{metamutants: %{"lib/foo.ex" => "defmodule Foo do\n  def x, do: 2\nend\n"}}
      sandbox = Path.join(context.base, "sandbox")

      assert %{outcome: :fallback, reason: reason} =
               capture_seed(project, schema, sandbox: sandbox)

      assert reason =~ "could not be matched"
      # Fallback means torn down: the run proceeds as a cold compile, no seeded build left.
      refute File.exists?(Path.join(sandbox, "_build/test/lib/myapp"))
    end

    test "umbrella: one app's partial miss cold-compiles only that app, not its siblings" do
      %{umbrella: umbrella, sandbox: sandbox} =
        Umbrella.build(:seed_partial_demo, %{
          core: %{files: %{"lib/core.ex" => "defmodule Core do\n  def f, do: 1\nend\n"}},
          web: %{
            deps: [:core],
            files: %{"lib/web.ex" => "defmodule Web do\n  def g, do: 2\nend\n"}
          }
        })

      project = Project.resolve(umbrella)

      # Each app: one beam for a real file plus a spare (to clear the worth-it gate).
      put_app_beam(umbrella, "core", "apps/core/lib/core.ex", "Core#{uniq()}")
      put_app_beam(umbrella, "core", "apps/core/lib/core_util.ex", "CoreUtil#{uniq()}")
      put_app_beam(umbrella, "web", "apps/web/lib/web.ex", "Web#{uniq()}")
      put_app_beam(umbrella, "web", "apps/web/lib/web_util.ex", "WebUtil#{uniq()}")
      put_app_manifest(umbrella, "core", [Path.expand(umbrella)])
      put_app_manifest(umbrella, "web", [Path.expand(umbrella)])

      # core's metamutant matches its beam (clean); web's metamutant has no beam (a miss).
      schema = %Schema{
        metamutants: %{
          "apps/core/lib/core.ex" => "defmodule Core do\n  def f, do: 2\nend\n",
          "apps/web/lib/web_missing.ex" => "defmodule WebMissing do\n  def h, do: 9\nend\n"
        }
      }

      summary = capture_seed(umbrella, schema, sandbox: sandbox, project: project)

      # Per-app: core kept (1 reused, 1 recompiled), web torn down — not the whole umbrella.
      assert %{outcome: :partial, reused: 1, recompiled: 1, fell_back: 1} = summary

      core_build = Path.join(sandbox, "_build/test/lib/core")
      assert File.dir?(core_build)
      refute beams(core_build) |> Enum.any?(&(&1 =~ "Core."))
      assert beams(core_build) |> Enum.any?(&(&1 =~ "CoreUtil"))

      # web is the only app that cold-compiles.
      refute File.exists?(Path.join(sandbox, "_build/test/lib/web"))
    end

    test "umbrella: all apps seeding cleanly report an aggregate :seeded summary" do
      %{umbrella: umbrella, sandbox: sandbox} =
        Umbrella.build(:seed_clean_demo, %{
          core: %{files: %{"lib/core.ex" => "defmodule Core do\n  def f, do: 1\nend\n"}},
          web: %{
            deps: [:core],
            files: %{"lib/web.ex" => "defmodule Web do\n  def g, do: 2\nend\n"}
          }
        })

      project = Project.resolve(umbrella)

      put_app_beam(umbrella, "core", "apps/core/lib/core.ex", "Core#{uniq()}")
      put_app_beam(umbrella, "core", "apps/core/lib/core_util.ex", "CoreUtil#{uniq()}")
      put_app_beam(umbrella, "web", "apps/web/lib/web.ex", "Web#{uniq()}")
      put_app_beam(umbrella, "web", "apps/web/lib/web_util.ex", "WebUtil#{uniq()}")
      put_app_manifest(umbrella, "core", [Path.expand(umbrella)])
      put_app_manifest(umbrella, "web", [Path.expand(umbrella)])

      # One metamutant per app, each matching its beam.
      schema = %Schema{
        metamutants: %{
          "apps/core/lib/core.ex" => "defmodule Core do\n  def f, do: 2\nend\n",
          "apps/web/lib/web.ex" => "defmodule Web do\n  def g, do: 3\nend\n"
        }
      }

      # 2 reused (the two *_util spares), 2 recompiled (core.ex + web.ex), both apps kept.
      assert %{outcome: :seeded, reused: 2, recompiled: 2} =
               capture_seed(umbrella, schema, sandbox: sandbox, project: project)

      assert File.dir?(Path.join(sandbox, "_build/test/lib/core"))
      assert File.dir?(Path.join(sandbox, "_build/test/lib/web"))
    end
  end

  # Run `Sandbox.prepare/4` and return the app-build seed's summary it reports (what the runner
  # relays as the `{:seed_app_build, summary}` detail event `--verbose` renders).
  defp capture_seed(project, schema, opts) do
    {_sandbox, %{seed: summary}} = prepare(project, schema, opts)
    summary
  end

  # `Sandbox.prepare/4` with the `:layout` a test gives, or else one read without Mix: these
  # fixtures have no `mix.exs` for `Mutare.Project.MixEval` to read, and the read is tested
  # on its own. A single app's tests are where `:test_paths` says, `test/` by default; an
  # umbrella's are each app's `test/` (`Umbrella.layout/2`).
  defp prepare(root, schema, opts) do
    {layout, opts} = if is_list(opts), do: Keyword.pop(opts, :layout), else: {nil, opts}
    Sandbox.prepare(root, schema, layout || default_layout(root, Context.new(opts)), opts)
  end

  defp default_layout(root, %Context{project: %Project{umbrella?: true} = project}),
    do: Umbrella.layout(root, project)

  defp default_layout(_root, %Context{options: options}),
    do: TestLayout.read(%Project{}, options.test_paths || ["test"])

  defp uniq, do: System.unique_integer([:positive])

  defp abs(project, rel), do: Path.join(Path.expand(project), rel)

  defp beams(app_build),
    do: Path.wildcard(Path.join(app_build, "ebin/*.beam")) |> Enum.map(&Path.basename/1)

  # Lay down a *real* compiled beam for `module` (so `:beam_lib` can read its embedded
  # source path) under the app's `_build/test/lib/<app>/ebin`, sourced from `rel`.
  defp put_app_beam(project, app, rel, module) do
    source = Path.join(project, rel)
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "defmodule #{module} do\n  def x, do: 1\nend\n")

    [{mod, bin}] = Code.compile_file(source)
    :code.purge(mod)
    :code.delete(mod)

    ebin = Path.join([project, "_build/test/lib", app, "ebin"])
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "Elixir.#{module}.beam"), bin)
  end

  # A stand-in compile manifest carrying absolute source `paths` (the only thing the
  # relocation rewrites); a plain term, since the rewrite is structure-agnostic.
  # A manifest in the real Elixir 1.18/1.19 layout, so `CompilerOptions.seed_manifest/1`
  # recognises it: element 5 is the compiler cache key whose options list carries inference.
  defp put_elixir_manifest(project, app) do
    mix_dir = Path.join([project, "_build/test/lib", app, ".mix"])
    File.mkdir_p!(mix_dir)

    manifest =
      {29, %{}, %{}, %{}, [], {[], ["lib"], false}, Path.expand(project), %{}, 0, 0, {%{}, %{}}}

    File.write!(Path.join(mix_dir, "compile.elixir"), :erlang.term_to_binary(manifest))
  end

  # A wrappable `mix.exs`: `CompilerOptions.project_source/1` finds a module to hook, so the
  # sandbox copy really does compile with inference off.
  defp put_mix_exs(project, dir, module) do
    File.mkdir_p!(Path.join(project, dir))

    File.write!(Path.join([project, dir, "mix.exs"]), """
    defmodule #{module} do
      use Mix.Project
      def project, do: [app: :#{Path.basename(dir)}, version: "0.1.0"]
    end
    """)
  end

  defp elixir_cache_key(root, app) do
    [root, "_build/test/lib", app, ".mix/compile.elixir"]
    |> Path.join()
    |> File.read!()
    |> :erlang.binary_to_term()
    |> elem(5)
  end

  defp put_app_manifest(project, app, paths) do
    mix_dir = Path.join([project, "_build/test/lib", app, ".mix"])
    File.mkdir_p!(mix_dir)
    File.write!(Path.join(mix_dir, "compile.elixir"), :erlang.term_to_binary({:manifest, paths}))
  end

  # Lay down a fake dependency: a `deps/<name>` source dir and its compiled
  # artifact under the project's `_build/test/lib/<name>`, the way mix would.
  defp seed_dep(project, name) do
    File.mkdir_p!(Path.join([project, "deps", name]))
    ebin = Path.join([project, "_build/test/lib", name, "ebin"])
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "#{name}.app"), "{application, #{name}, []}.")
  end

  # A kept-sandbox run whose compile Mix accepted: `prepare/4`, then what the runner does
  # once `mix compile` succeeds.
  defp kept_run(context, sandbox) do
    prepare(context.project, context.schema, sandbox: sandbox, keep_sandbox: true)
    Sandbox.compiled(sandbox, Mutare.Options.new(sandbox: sandbox, keep_sandbox: true))
  end

  # A `mix.lock` locking each dep at a Hex version (the entry's shape is all that matters).
  defp write_lock(project, versions) do
    entries =
      Enum.map_join(versions, "", fn {dep, vsn} ->
        ~s(  "#{dep}": {:hex, :#{dep}, "#{vsn}", "checksum-#{vsn}", [:mix], [], "hexpm", "outer"},\n)
      end)

    File.write!(Path.join(project, "mix.lock"), "%{\n" <> entries <> "}\n")
  end

  defp app_file(dep, tag), do: "{application, #{dep}, [{vsn, \"#{tag}\"}]}."

  defp write_app_file(project, dep, tag),
    do:
      File.write!(
        Path.join([project, "_build/test/lib", dep, "ebin", "#{dep}.app"]),
        app_file(dep, tag)
      )

  defp write_sandbox_app(sandbox, dep, tag) do
    ebin = Path.join([sandbox, "_build/test/lib", dep, "ebin"])
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "#{dep}.app"), app_file(dep, tag))
  end

  defp sandbox_app(sandbox, dep),
    do: File.read!(Path.join([sandbox, "_build/test/lib", dep, "ebin", "#{dep}.app"]))

  # A path's permission bits, with the file-type bits masked off.
  defp mode(path), do: Bitwise.band(File.lstat!(path).mode, 0o7777)

  defp assert_refused(root, sandbox, schema) do
    error =
      assert_raise ArgumentError, fn ->
        prepare(root, schema, sandbox: sandbox)
      end

    assert Exception.message(error) =~ "refusing to use sandbox"
  end

  defp assert_refused_lock(root, sandbox) do
    error =
      assert_raise ArgumentError, fn ->
        Sandbox.acquire_lock(root, sandbox: sandbox)
      end

    assert Exception.message(error) =~ "refusing to use sandbox"
  end

  defp assert_unsafe(root, sandbox, schema, relation) do
    error =
      assert_raise ArgumentError, fn ->
        prepare(root, schema, sandbox: sandbox)
      end

    assert Exception.message(error) =~ "unsafe sandbox path"
    assert Exception.message(error) =~ relation
  end
end
