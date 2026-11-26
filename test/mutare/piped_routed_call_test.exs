defmodule Mutare.PipedRoutedCallTest do
  @moduledoc """
  `left |> stage(args)` is sugar for `stage(left, args)`, and a routed call is shown without the
  sugar: at every seam an adapter reads a `Mutare.CallRouting.Call` from, a piped call and its
  directly written twin are the same call, whose argument 0 can be read, routed by shape,
  rewritten, and hosted. The Site still speaks the user's spelling. Observed through
  `Mutare.Test.PipedCallProbe`.
  """
  # The probe reports by message to the process running the transform, which is the test's own.
  use ExUnit.Case, async: true
  import Mutare.Test

  alias Mutare.AST
  alias Mutare.CallRouting.Call
  alias Mutare.Test.PipedCallProbe

  @seams [:route_arguments, :host, :mutate]

  defp source(body) do
    """
    defmodule PipedCallFixture do
      import Mutare.Test.PipedCallDSL

      def run(x, n) do
        #{body}
      end
    end
    """
  end

  defp transform(body, mutators \\ []) do
    Mutare.Transform.transform_string_with_sites(source(body),
      file: "piped_call.ex",
      mutators: mutators ++ [PipedCallProbe]
    )
  end

  # A parsed node carries Sourceror's comment keys, which Elixir ≥ 1.21's `Macro.to_string/1`
  # reads (an empty `:leading_comments` breaks a binary operator's line), so strip them first.
  # Public for the fixture modules below.
  def node_source(node), do: node |> AST.strip_comments() |> Macro.to_string()

  # Every `Call` the probe reported during the transform, by seam, as its rendered arguments.
  defp reported do
    Stream.repeatedly(fn ->
      receive do
        {:piped_call_probe, seam, %Call{} = call} -> {seam, call}
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.group_by(&elem(&1, 0), fn {_seam, call} ->
      Enum.map(call.arguments, &node_source/1)
    end)
  end

  test "a piped call and its directly written twin are shown as the same call, at every seam" do
    transform("stage(build(n + 1), x > 1)")
    direct = reported()

    transform("build(n + 1) |> stage(x > 1)")
    piped = reported()

    for seam <- @seams do
      assert direct[seam] == [["build(n + 1)", "x > 1"]], "at #{seam}"
      assert piped[seam] == direct[seam], "at #{seam}"
    end
  end

  test "a classifier sees written arguments; expression arguments reach hosts and mutators resolved" do
    transform("n |> stage(x > 1) |> stage(x > 2) |> stage(x > 3)")

    calls = reported()

    assert Enum.sort(calls.route_arguments) ==
             Enum.sort([
               ["n", "x > 1"],
               ["n |> stage(x > 1)", "x > 2"],
               ["n |> stage(x > 1) |> stage(x > 2)", "x > 3"]
             ])

    for seam <- [:host, :mutate] do
      assert Enum.sort(calls[seam]) ==
               [
                 ["n", "x > 1"],
                 ["stage(n, x > 1)", "x > 2"],
                 ["stage(stage(n, x > 1), x > 2)", "x > 3"]
               ],
             "at #{seam}"
    end
  end

  test "a classifier sees an argument's alias as written before its treatment is known" do
    defmodule ResolvedArgumentRouter do
      @behaviour Mutare.CallRouting
      def call_routes, do: [{Mutare.Test.PipedCallDSL, :stage, 2, :routing}]

      def route_arguments(%Call{arguments: [source, _condition]} = call) do
        send(self(), {:source_written, Mutare.PipedRoutedCallTest.node_source(source)})
        Mutare.CallRouting.ArgumentRoutes.new(call, [:expression, :expression])
      end
    end

    Mutare.Transform.transform_string_with_sites(
      source("alias Enum, as: E\n    stage(E.map(n, & &1), x > 1)"),
      file: "piped_call.ex",
      mutators: [],
      extensions: [ResolvedArgumentRouter]
    )

    assert_received {:source_written, "E.map(n, & &1)"}
  end

  test "a classifier reads a module name in an argument through the call site's aliases" do
    defmodule ModuleNameRouter do
      @behaviour Mutare.CallRouting
      def call_routes, do: [{Mutare.Test.PipedCallDSL, :stage, 2, :routing}]

      def route_arguments(%Call{arguments: [source, _condition]} = call) do
        send(
          self(),
          {:module_name, Mutare.PipedRoutedCallTest.node_source(source),
           Call.resolved_module(call, source)}
        )

        Mutare.CallRouting.ArgumentRoutes.new(call, [:raw, :expression])
      end
    end

    for {aliases, written, expected} <- [
          {"alias MyApp.Post", "Post", {:ok, MyApp.Post}},
          {"alias MyApp.{Post, User}", "User", {:ok, MyApp.User}},
          {"alias MyApp.Post, as: P", "P", {:ok, MyApp.Post}},
          {"alias MyApp.Post", "Post.Comment", {:ok, MyApp.Post.Comment}},
          # `Elixir.` ignores aliases, as the compiler does.
          {"alias MyApp.Post", "Elixir.Post", {:ok, Post}},
          {"", "Post", {:ok, Post}},
          {"", "n", :error}
        ] do
      Mutare.Transform.transform_string_with_sites(
        source("#{aliases}\n    stage(#{written}, x > 1)"),
        file: "piped_call.ex",
        mutators: [],
        extensions: [ModuleNameRouter]
      )

      assert_received {:module_name, ^written, ^expected}
    end
  end

  test "a module name reads through the aliases of its own scope only" do
    defmodule ScopedModuleNameRouter do
      @behaviour Mutare.CallRouting
      def call_routes, do: [{Mutare.Test.PipedCallDSL, :stage, 2, :routing}]

      def route_arguments(%Call{arguments: [source, _condition]} = call) do
        send(self(), {:scoped_module_name, Call.resolved_module(call, source)})
        Mutare.CallRouting.ArgumentRoutes.new(call, [:raw, :expression])
      end
    end

    source = """
    defmodule ScopedFixture do
      import Mutare.Test.PipedCallDSL

      def aliased(x) do
        alias MyApp.Post
        stage(Post, x > 1)
      end

      def unaliased(x), do: stage(Post, x > 1)
    end
    """

    Mutare.Transform.transform_string_with_sites(source,
      file: "scoped.ex",
      mutators: [],
      extensions: [ScopedModuleNameRouter]
    )

    assert_received {:scoped_module_name, {:ok, MyApp.Post}}
    assert_received {:scoped_module_name, {:ok, Post}}
  end

  test "a module name written through `__MODULE__` reads the module the call is written in" do
    defmodule EnclosingModuleRouter do
      @behaviour Mutare.CallRouting
      def call_routes, do: [{Mutare.Test.PipedCallDSL, :stage, 2, :routing}]

      def route_arguments(%Call{arguments: [source, {:__block__, _, [label]}]} = call) do
        send(
          self(),
          {:enclosing, label, Mutare.PipedRoutedCallTest.node_source(source),
           Call.resolved_module(call, source)}
        )

        Mutare.CallRouting.ArgumentRoutes.new(call, [:raw, :raw])
      end
    end

    # A computed `defmodule` head is not guessed at; the expected values are the compiler's.
    source = """
    defmodule Outer do
      import Mutare.Test.PipedCallDSL
      alias Elsewhere.Post

      def outer, do: stage(__MODULE__, :outer)
      def beneath, do: stage(__MODULE__.Post.Comment, :beneath)

      alias __MODULE__.Comment
      def aliased_beneath, do: stage(Comment, :aliased_beneath)

      defmodule Inner do
        import Mutare.Test.PipedCallDSL
        def inner, do: stage(__MODULE__, :inner)

        defimpl String.Chars do
          import Mutare.Test.PipedCallDSL
          def to_string(_), do: stage(__MODULE__, :inferred_impl)
        end
      end

      defmodule __MODULE__.Named do
        import Mutare.Test.PipedCallDSL
        def named, do: stage(__MODULE__, :named)
        def named_beneath, do: stage(__MODULE__.Post, :named_beneath)

        defimpl String.Chars do
          import Mutare.Test.PipedCallDSL
          def to_string(_), do: stage(__MODULE__, :named_impl)
        end
      end

      defmodule Module.concat(__MODULE__, Computed) do
        import Mutare.Test.PipedCallDSL
        def computed, do: stage(__MODULE__, :computed)
        def computed_beneath, do: stage(__MODULE__.Post, :computed_beneath)

        defimpl String.Chars do
          import Mutare.Test.PipedCallDSL
          def to_string(_), do: stage(__MODULE__, :computed_impl)
        end
      end

      def after_nested, do: stage(__MODULE__, :after_nested)
    end

    defimpl String.Chars, for: Outer do
      import Mutare.Test.PipedCallDSL
      def to_string(_), do: stage(__MODULE__, :impl)
    end

    defmodule :erlang_named do
      import Mutare.Test.PipedCallDSL
      def sub, do: stage(__MODULE__.Sub, :erlang_named)
    end
    """

    Mutare.Transform.transform_string_with_sites(source,
      file: "enclosing.ex",
      mutators: [],
      extensions: [EnclosingModuleRouter]
    )

    assert_received {:enclosing, :outer, "__MODULE__", {:ok, Outer}}
    assert_received {:enclosing, :beneath, "__MODULE__.Post.Comment", {:ok, Outer.Post.Comment}}
    assert_received {:enclosing, :aliased_beneath, "Comment", {:ok, Outer.Comment}}
    assert_received {:enclosing, :inner, "__MODULE__", {:ok, Outer.Inner}}
    assert_received {:enclosing, :named, "__MODULE__", {:ok, Outer.Named}}
    assert_received {:enclosing, :named_beneath, "__MODULE__.Post", {:ok, Outer.Named.Post}}
    assert_received {:enclosing, :named_impl, "__MODULE__", {:ok, String.Chars.Outer.Named}}
    assert_received {:enclosing, :computed, "__MODULE__", :error}
    assert_received {:enclosing, :computed_beneath, "__MODULE__.Post", :error}
    assert_received {:enclosing, :after_nested, "__MODULE__", {:ok, Outer}}
    assert_received {:enclosing, :impl, "__MODULE__", {:ok, String.Chars.Outer}}
    assert_received {:enclosing, :inferred_impl, "__MODULE__", {:ok, String.Chars.Outer.Inner}}
    assert_received {:enclosing, :computed_impl, "__MODULE__", :error}

    assert_received {:enclosing, :erlang_named, "__MODULE__.Sub",
                     {:ok, :"Elixir.erlang_named.Sub"}}
  end

  test "`__MODULE__` outside any module names nothing, and drops out of a longer name" do
    defmodule TopLevelRouter do
      @behaviour Mutare.CallRouting
      def call_routes, do: [{Mutare.Test.PipedCallDSL, :stage, 2, :routing}]

      def route_arguments(%Call{arguments: [source, {:__block__, _, [label]}]} = call) do
        send(self(), {:top_level, label, Call.resolved_module(call, source)})
        Mutare.CallRouting.ArgumentRoutes.new(call, [:raw, :raw])
      end
    end

    Mutare.Transform.transform_string_with_sites(
      """
      import Mutare.Test.PipedCallDSL
      stage(__MODULE__, :top)
      stage(__MODULE__.Top, :top_beneath)
      """,
      file: "script.exs",
      mutators: [],
      extensions: [TopLevelRouter]
    )

    # The compiler reads `__MODULE__.Top` at the top level as `Top`.
    assert_received {:top_level, :top, :error}
    assert_received {:top_level, :top_beneath, {:ok, Top}}
  end

  test "a call written on `__MODULE__`, or imported through it, is routed" do
    defmodule ModuleReceiverRouter do
      @behaviour Mutare.CallRouting
      def call_routes, do: [{Mutare.Test.PipedCallDSL, :stage, 2, :routing}]

      def route_arguments(%Call{arguments: [source, {:__block__, _, [label]}]} = call) do
        send(self(), {:receiver, label, Call.resolved_module(call, source)})
        Mutare.CallRouting.ArgumentRoutes.new(call, [:raw, :raw])
      end
    end

    Mutare.Transform.transform_string_with_sites(
      """
      defmodule Mutare.Test.PipedCallDSL do
        def go, do: __MODULE__.stage(__MODULE__, :itself)
      end

      defmodule Mutare.Test do
        def go, do: __MODULE__.PipedCallDSL.stage(__MODULE__, :beneath)

        import __MODULE__.PipedCallDSL
        def imported, do: stage(__MODULE__, :imported)
      end
      """,
      file: "receiver.ex",
      mutators: [],
      extensions: [ModuleReceiverRouter]
    )

    assert_received {:receiver, :itself, {:ok, Mutare.Test.PipedCallDSL}}
    assert_received {:receiver, :beneath, {:ok, Mutare.Test}}
    assert_received {:receiver, :imported, {:ok, Mutare.Test}}
  end

  test "a routed call nested in an argument reads the same however it was spelled" do
    defmodule NestedReader do
      @behaviour Mutare.Mutator
      def name, do: :nested_reader

      def mutate(node, _context) do
        with %Call{name: :stage, arguments: [upstream, _condition]} <-
               Mutare.Calls.resolved_routed_call(node),
             %Call{name: :stage, arguments: arguments} <-
               Mutare.Calls.resolved_routed_call(upstream) do
          send(
            self(),
            {:nested, Enum.map(arguments, &Mutare.PipedRoutedCallTest.node_source/1)}
          )
        end

        :skip
      end
    end

    transform("n |> stage(x > 1) |> stage(x > 2)", [NestedReader])
    assert_received {:nested, ["n", "x > 1"]}

    transform("stage(stage(n, x > 1), x > 2)", [NestedReader])
    assert_received {:nested, ["n", "x > 1"]}
  end

  describe "routing a piped source by its shape" do
    test "a computed source stays an expression, so the upstream code keeps its mutants" do
      %{sites: sites} = transform("build(n + 1) |> stage(x > 1)", [:arithmetic])

      assert [%{mutator: :arithmetic, original_code: "n + 1"} | _] = sites
    end

    test "a schema alias is held back from the families that would swap it" do
      assert %{sites: []} = transform("stage(MyApp.Post, x > 1)", [:alias])
      assert %{sites: []} = transform("MyApp.Post |> stage(x > 1)", [:alias])

      # The treatment is per call, read off the shape: over a computed value the same stage
      # leaves the position an expression, and an alias inside it is an ordinary value again.
      assert %{sites: [%{mutator: :alias, original_code: "MyApp.Post"}]} =
               transform("scope(MyApp.Post) |> stage(x > 1)", [:alias])
    end

    test "a binding declaration is left as written" do
      assert %{sites: [%{mutator: :piped_call_probe}]} =
               transform("(p in MyApp.Post) |> stage(x > 1)", [:alias])
    end
  end

  describe "a mutant that rewrites a piped call's argument 0" do
    @body "(p in n) |> stage(x > 1)"

    test "is reported over the whole pipe, in the user's spelling" do
      %{sites: [site]} = transform(@body)

      assert site.original_code == "(p in n) |> stage(x > 1)"
      assert site.mutated_code == "(p in Enum.reverse(n)) |> stage(x > 1)"
    end
  end

  test "a whole-call mutant that leaves argument 0 alone is reported at the stage" do
    source = """
    defmodule PipedCallFixture do
      import Mutare.Test.PipeSyntaxDSL

      def run(n) do
        (x in n)
        |> raw(x + 1)
      end
    end
    """

    %{sites: [site]} =
      Mutare.Transform.transform_string_with_sites(source,
        file: "piped_call.ex",
        mutators: [Mutare.Test.PipeSyntaxMutator]
      )

    assert {site.line, site.original_code, site.mutated_code} == {6, "raw(x + 1)", "raw(0)"}
  end

  # Swaps `Enum.take/2` for `Enum.drop/2`, and labels the mutant by the arity `variant/2` was
  # shown: a stage-attributed site *reports* `Enum.take(2)`, a call one argument short, and the
  # mutator must never be handed that.
  defmodule TakeDropMutator do
    @behaviour Mutare.Mutator

    @impl true
    def name, do: :take_drop

    @impl true
    def variants, do: ["arity_1", "arity_2"]

    @impl true
    def mutate(node) do
      case Mutare.Calls.resolved_call_to(node, Enum, :take) do
        {:ok, :take, [_enum, _count] = args, rebuild} -> [rebuild.(:drop, args)]
        _other -> :skip
      end
    end

    @impl true
    def variant({_head, _meta, args}, _mutated), do: "arity_#{length(args)}"
  end

  test "variant/2 classifies the call the mutator was offered, not the written stage" do
    labels = fn body ->
      source = "defmodule TakeFixture do\n  def run(xs), do: #{body}\nend\n"

      %{sites: [site]} =
        Mutare.Transform.transform_string_with_sites(source, mutators: [TakeDropMutator])

      {site.original_code, site.mutated_code, site.variant}
    end

    assert labels.("Enum.take(xs, 2)") == {"Enum.take(xs, 2)", "Enum.drop(xs, 2)", ["arity_2"]}
    assert labels.("xs |> Enum.take(2)") == {"Enum.take(2)", "Enum.drop(2)", ["arity_2"]}
  end

  test "a piped call resolves as the call it is, at the root of an offered node and beneath it" do
    # The operands of a node a mutator is offered are resolved code too: a mutator asking
    # whether an operand is a call to `Enum.count/1` gets one answer for both spellings.
    defmodule OperandReader do
      @behaviour Mutare.Mutator
      def name, do: :operand_reader

      def mutate({:+, _meta, operands}) do
        resolved =
          for operand <- operands do
            {module, fun, arguments, _rebuild} = Mutare.Calls.resolved_call(operand)
            {module, fun, length(arguments)}
          end

        send(self(), {:operands, resolved})
        []
      end

      def mutate(_node), do: []
    end

    Mutare.Transform.transform_string_with_sites(
      """
      defmodule OperandFixture do
        def run(xs, ys), do: (xs |> Enum.count()) + Enum.count(ys)
      end
      """,
      file: "operand.ex",
      mutators: [OperandReader]
    )

    assert_received {:operands, [{[:Enum], :count, 1}, {[:Enum], :count, 1}]}

    assert {[:Enum], :take, [_xs, _count], _rebuild} =
             "xs |> Enum.take(2)"
             |> Sourceror.parse_string!()
             |> Mutare.Transform.Resolve.annotate()
             |> Mutare.Transform.Calls.resolved_call()
  end

  test "a replacement of the whole expression covers the whole pipe" do
    source = """
    defmodule PipedCallFixture do
      import Mutare.Test.PipeSyntaxDSL

      def run(n) do
        (x in n)
        |> raw(x + 1)
      end
    end
    """

    %{sites: sites} =
      Mutare.Transform.transform_string_with_sites(source,
        file: "piped_call.ex",
        mutators: [:return_value]
      )

    assert [_ | _] = sites

    for site <- sites do
      assert {site.line, site.original_code} == {5, "(x in n)\n|> raw(x + 1)"}
    end
  end

  test "argument 0 of a piped call can be routed :hosted" do
    defmodule HostedSource do
      @behaviour Mutare.Mutator
      @behaviour Mutare.CallRouting
      @behaviour Mutare.Mutator.MacroHost

      def name, do: :hosted_source
      def call_routes, do: [{Mutare.Test.PipedCallDSL, :stage, 2, [:hosted, :raw]}]
      def hosted_macros, do: [{Mutare.Test.PipedCallDSL, :stage, 2}]

      def host(%Call{arguments: [source, _condition]}, _context) do
        send(self(), {:hosted_source, Mutare.PipedRoutedCallTest.node_source(source)})
        []
      end
    end

    Mutare.Transform.transform_string_with_sites(source("n |> stage(x > 1)"),
      file: "piped_call.ex",
      mutators: [HostedSource]
    )

    assert_received {:hosted_source, "n"}
  end

  # `Resolve` rewrites these pipes like any other; what the compiler — and so any macro handed
  # the region — is given is the source `Render` spells back, which is the pipe.
  describe "code Mutare does not analyze keeps the pipe it was written with" do
    # `_ = 41` gives the function a mutant of its own, so it is re-rendered whatever the region
    # under test contributes — an unmutated file is returned as source, which would prove nothing.
    defp rendered(body, opts) do
      result =
        Mutare.Transform.transform_string_with_sites(
          source("_ = 41\n    " <> body),
          [file: "piped_call.ex", mutators: [PipedCallProbe, :integer]] ++ opts
        )

      assert Enum.any?(result.sites, &(&1.original_code == "41"))
      result.metamutant
    end

    test "inside a :raw argument" do
      emitted =
        rendered("keep(n |> stage(x > 1), 5)",
          call_routes: [{:*, :keep, 2, [:raw, :expression]}]
        )

      assert emitted =~ "n |> stage(x > 1)"
      refute emitted =~ "stage(n, x > 1)"
    end

    test "inside a :skip'ped call" do
      emitted = rendered("keep(n |> stage(x > 1), 5)", call_routes: [{:*, :keep, 2, :skip}])

      assert emitted =~ "keep(n |> stage(x > 1), 5)"
    end

    test "inside a quote" do
      emitted = rendered("quote(do: n |> stage(x > 1))", [])

      assert emitted =~ "n |> stage(x > 1)"
      refute emitted =~ "stage(n, x > 1)"
    end

    test "and where it is analyzed, the metamutant spells the direct call as the pipe again" do
      emitted = rendered("keep(n |> stage(x > 1), 5)", [])

      assert emitted =~ ~r/n\s*\|> stage\(/
      refute emitted =~ "stage(n,"
    end
  end
end

defmodule Mutare.PipedRoutedCallRunTest do
  # Runs compiled metamutants under a selected mutant.
  use ExUnit.Case, async: true
  import Mutare.Test

  @source """
  defmodule PipedCallFixture do
    import Mutare.Test.PipedCallDSL

    def run(x, n) do
      (p in n) |> stage(x > 1)
    end
  end
  """

  test "a mutant that rewrites a piped call's argument 0 is delivered as syntax" do
    {[module], [site]} = compile_metamutant(@source, [Mutare.Test.PipedCallProbe])

    assert module.run(2, [1, 2]) == [1, 2]
    assert with_active_mutant(site.id, fn -> module.run(2, [1, 2]) end) == [2, 1]
  end
end
