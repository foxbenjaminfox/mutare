defmodule Mutare.CallRouting.RegistryTest do
  use ExUnit.Case, async: true

  alias Mutare.CallRouting.ContractError
  alias Mutare.CallRouting.Spec
  alias Mutare.CallRouting.Registry, as: Macros
  alias Mutare.CallRouting.Registry.Entry
  alias Mutare.Mutator
  alias Mutare.Test.GeneratedRoutes

  describe "Macro.Spec.normalize_module/1" do
    test "an Elixir-module alias becomes its path as atoms (without the Elixir. prefix)" do
      assert Spec.normalize_module(Ecto.Query) == [:Ecto, :Query]
      assert Spec.normalize_module(Kernel) == [:Kernel]
      assert Spec.normalize_module(String) == [:String]
    end

    test "an Erlang-module atom is kept verbatim" do
      assert Spec.normalize_module(:binary) == :binary
      assert Spec.normalize_module(:string) == :string
    end

    test "a malformed module reference raises, an atom path among them" do
      assert_raise ArgumentError, fn -> Spec.normalize_module("Ecto.Query") end
      # The key form is not an input spelling: a list in the module slot is a module list.
      assert_raise ArgumentError, fn -> Spec.normalize_module([:Ecto, :Query]) end
    end
  end

  describe "Macro.Spec.new/4 and routing/2" do
    test "a uniform-atom args repeats for the arity" do
      spec = Spec.new(Ecto.Query, :from, :any, :raw)
      assert spec == %Spec{module: [:Ecto, :Query], name: :from, arity: :any, args: :raw}
      assert Spec.routing(spec, 2) == [:raw, :raw]
      assert Spec.routing(spec, 0) == []
    end

    test "a per-position list pads later positions with :expression" do
      spec = Spec.new(Kernel, :match?, 2, [:pattern])
      assert Spec.routing(spec, 2) == [:pattern, :expression]
      assert Spec.routing(spec, 3) == [:pattern, :expression, :expression]
    end

    test "validates name, arity, and treatments" do
      assert_raise ArgumentError, fn -> Spec.new(Kernel, "match?", 2, :pattern) end
      assert_raise ArgumentError, fn -> Spec.new(Kernel, :match?, -1, :pattern) end
      assert_raise ArgumentError, fn -> Spec.new(Kernel, :match?, 2, :bogus) end
      assert_raise ArgumentError, fn -> Spec.new(Kernel, :match?, 2, [:pattern, :bogus]) end
    end

    test "static routes accept pinned and recursive keyword treatments" do
      assert %Spec{args: [:expression, {:keyword, [:interpolated, :raw]}]} =
               Spec.new(Foo, :set, 2, [:expression, {:keyword, [:interpolated, :raw]}])
    end
  end

  describe "Macros.resolve/1" do
    test "accepts the 4-tuple and 3-tuple (arity :any) forms" do
      assert [%Spec{module: [:Kernel], name: :match?, arity: 2, args: [:pattern, :expression]}] =
               Macros.resolve([{Kernel, :match?, 2, [:pattern, :expression]}])

      assert [%Spec{module: [:Ecto, :Query], name: :from, arity: :any, args: :raw}] =
               Macros.resolve([{Ecto.Query, :from, :raw}])
    end

    test "a name list resolves to one spec per name, kept together by resolve_entries/1" do
      assert [
               [
                 %Spec{module: [:Logger], name: :debug, arity: :any, args: :skip},
                 %Spec{module: [:Logger], name: :info, arity: :any, args: :skip}
               ],
               [%Spec{name: :from}]
             ] =
               Macros.resolve_entries([
                 {Logger, [:debug, :info], :skip},
                 {Ecto.Query, :from, :raw}
               ])

      assert [%Spec{name: :debug, arity: 1}, %Spec{name: :info, arity: 1}] =
               Macros.resolve([{Logger, [:debug, :info], 1, :skip}])
    end

    test "a name list must be non-empty, wildcard-free and duplicate-free, each name valid" do
      assert_raise ArgumentError, ~r/name list must not be empty/, fn ->
        Macros.resolve([{Logger, [], :skip}])
      end

      assert_raise ArgumentError, ~r/cannot contain :\*/, fn ->
        Macros.resolve([{Logger, [:info, :*], :skip}])
      end

      assert_raise ArgumentError, ~r/name list repeats \[:info\]/, fn ->
        Macros.resolve([{Logger, [:info, :info], :skip}])
      end

      assert_raise ArgumentError, ~r/name must be an atom/, fn ->
        Macros.resolve([{Logger, [:info, "debug"], :skip}])
      end

      # Each name meets the single-name rules: a structural form takes only :skip.
      assert_raise ArgumentError, ~r/accepts only :skip/, fn ->
        Macros.resolve([{Kernel, [:max, :if], 2, :raw}])
      end
    end

    test "a module list resolves to one spec per module, crossed with a name list" do
      assert [
               [
                 %Spec{module: [:Mixpanel], name: :track, arity: :any},
                 %Spec{module: :segment, name: :track, arity: :any}
               ]
             ] = Macros.resolve_entries([{[Mixpanel, :segment], :track, :skip}])

      assert [
               %Spec{module: [:Logger], name: :debug, arity: 1},
               %Spec{module: [:Logger], name: :info, arity: 1},
               %Spec{module: [:MyApp, :Log], name: :debug, arity: 1},
               %Spec{module: [:MyApp, :Log], name: :info, arity: 1}
             ] = Macros.resolve([{[Logger, MyApp.Log], [:debug, :info], 1, :skip}])

      # Each module wholesale.
      assert [%Spec{module: [:Sentry], name: :*}, %Spec{module: [:Mixpanel], name: :*}] =
               Macros.resolve([{[Sentry, Mixpanel], :*, :skip}])
    end

    test "a module list must be non-empty, wildcard-free and duplicate-free, each module valid" do
      assert_raise ArgumentError, ~r/module list must not be empty/, fn ->
        Macros.resolve([{[], :info, :skip}])
      end

      assert_raise ArgumentError, ~r/module list cannot contain :\*/, fn ->
        Macros.resolve([{[Logger, :*], :info, :skip}])
      end

      assert_raise ArgumentError, ~r/module list repeats \[Logger\]/, fn ->
        Macros.resolve([{[Logger, MyApp.Log, Logger], :info, :skip}])
      end

      assert_raise ArgumentError, ~r/call route module must be a module/, fn ->
        Macros.resolve([{[Logger, "MyApp.Log"], :info, :skip}])
      end
    end

    test "a name list overlapping another configured entry is a duplicate override" do
      assert_raise ArgumentError, ~r/duplicate declarative :call_routes entries/, fn ->
        Macros.build([{Logger, [:debug, :info], :skip}, {Logger, :info, :any, :raw}], [])
      end
    end

    test "is idempotent on an already-resolved spec" do
      spec = Spec.new(Kernel, :match?, 2, [:pattern])
      assert Macros.resolve([spec]) == [spec]
    end

    test "raises on a malformed entry" do
      assert_raise ArgumentError, fn -> Macros.resolve([{Kernel, :match?}]) end
      assert_raise ArgumentError, fn -> Macros.resolve(:nope) end
    end
  end

  describe "Macros.builtin/0" do
    test "match? and destructure are built in, routing arg 0 as a pattern" do
      registry = Macros.build([], [])
      # `match?` routes arg 0 as `:pattern`, arg 1 as `:expression`.
      assert %Entry{spec: %Spec{args: [:pattern, :expression]}} =
               Macros.lookup(registry, [:Kernel], :match?, 2)

      # `destructure`'s bindings escape, so arg 0 is the richer `:binding_pattern`
      # (structural mutants in a value-discarded position); `match?`'s stay `:pattern`.
      assert %Entry{spec: %Spec{args: [:binding_pattern, :expression]}} =
               Macros.lookup(registry, [:Kernel], :destructure, 2)
    end

    test "the logging calls are skipped, Elixir's and Erlang's, at any arity" do
      registry = Macros.build([], [])

      for {module, name} <-
            [{[:Logger], :info}, {[:Logger], :warn}, {[:Logger], :bare_log}] ++
              [{:logger, :log}, {:logger, :emergency}],
          arity <- [1, 2, 3] do
        assert %Entry{spec: %Spec{args: :skip}} = Macros.lookup(registry, module, name, arity)
      end

      assert Macros.lookup(registry, [:Logger], :metadata, 1) == nil
      assert Macros.lookup(registry, :logger, :macro_log, 3) == nil
    end

    test "a provider's route at a default's key displaces the default without conflict" do
      [ext | _] = GeneratedRoutes.providers()
      GeneratedRoutes.put(ext, [{Logger, :info, :any, :expression}])
      registry = Macros.build([], [], [ext])

      assert %Entry{spec: %Spec{args: :expression}, sources: [{:extension, ^ext}]} =
               Macros.lookup(registry, [:Logger], :info, 1)

      # The other defaults stand.
      assert %Entry{spec: %Spec{args: :skip}, sources: [{:default, Macros}]} =
               Macros.lookup(registry, [:Logger], :debug, 1)
    end

    test "a displaced default is gone: a configured skip over the provider means the provider's route" do
      [ext | _] = GeneratedRoutes.providers()
      GeneratedRoutes.put(ext, [{Logger, :info, :any, :expression}])
      registry = Macros.build([{Logger, :info, :skip}], [], [ext])

      assert %Entry{spec: %Spec{args: :skip}, sources: [:config]} =
               Macros.lookup(registry, [:Logger], :info, 1)

      assert %Spec{args: :expression} = Macros.meaning(registry, [:Logger], :info, 1)
    end

    test "only the same key displaces a default, as for a configured entry" do
      [ext | _] = GeneratedRoutes.providers()
      GeneratedRoutes.put(ext, [{Logger, :*, :any, :expression}])
      registry = Macros.build([], [], [ext])

      # The default's `{Logger, :info, :any}` is more specific than the module-wide route.
      assert %Entry{spec: %Spec{args: :skip}} = Macros.lookup(registry, [:Logger], :info, 1)

      assert %Entry{spec: %Spec{args: :expression}} =
               Macros.lookup(registry, [:Logger], :metadata, 1)
    end

    test "a provider that routes a pattern built-in otherwise still conflicts" do
      [ext | _] = GeneratedRoutes.providers()
      GeneratedRoutes.put(ext, [{Kernel, :match?, 2, :raw}])

      assert_raise ContractError,
                   ~r/conflicting macro routes for \{\[:Kernel\], :match\?, 2\}/,
                   fn ->
                     Macros.build([], [], [ext])
                   end
    end

    test "an unmatched module/name/arity returns nil" do
      registry = Macros.build([], [])
      assert Macros.lookup(registry, [:SomeMod], :match?, 2) == nil
      assert Macros.lookup(registry, [:Kernel], :other, 2) == nil
      assert Macros.lookup(registry, [:Kernel], :match?, 3) == nil
    end
  end

  describe "Macros.build/3 — merge, precedence, :any fallback" do
    test "declarative entries override a built-in of the same key" do
      registry = Macros.build([{Kernel, :match?, 2, :raw}], [])
      assert %Entry{spec: %Spec{args: :raw}} = Macros.lookup(registry, [:Kernel], :match?, 2)
    end

    test "an exact-arity entry wins over an :any entry" do
      registry = Macros.build([{Foo, :bar, :raw}, {Foo, :bar, 1, [:pattern]}], [])

      assert %Entry{spec: %Spec{arity: 1, args: [:pattern]}} =
               Macros.lookup(registry, [:Foo], :bar, 1)

      assert %Entry{spec: %Spec{arity: :any, args: :raw}} =
               Macros.lookup(registry, [:Foo], :bar, 2)
    end

    test "a mutator's call_routes/0 contributes entries" do
      specs = Mutator.Spec.for_module(Mutare.Test.QueryMutator)
      registry = Macros.build([], [specs])

      assert %Entry{spec: %Spec{args: :raw}} =
               Macros.lookup(registry, [:Mutare, :Test, :QueryDSL], :query, 1)
    end

    test "a mutator without call_routes/0 contributes nothing" do
      specs = Mutator.Spec.for_module(Mutare.Test.AndOrMutator)
      assert Macros.from_mutators([specs]) == []
    end

    test "an explicit :call_routes config entry wins over a mutator's call_routes/0 for the same key" do
      # QueryMutator registers {Mutare.Test.QueryDSL, :query, 1, :raw}; an explicit config entry
      # for the same key overrides it (config is the final authority — folded last).
      specs = Mutator.Spec.for_module(Mutare.Test.QueryMutator)
      registry = Macros.build([{Mutare.Test.QueryDSL, :query, 1, [:expression]}], [specs])

      assert %Entry{spec: %Spec{args: [:expression]}} =
               Macros.lookup(registry, [:Mutare, :Test, :QueryDSL], :query, 1)
    end

    test "an explicit :call_routes config entry resolves code-provider conflicts for the same key" do
      # Config is the final authority. If a user explicitly routes the same macro, the registry
      # must not reject two enabled code providers before the override can break the tie.
      specs = Mutator.Spec.for_module(Mutare.Test.QueryMutator)

      registry =
        Macros.build(
          [{Mutare.Test.QueryDSL, :query, 1, [:expression]}],
          [specs],
          [Mutare.Test.ConflictingQueryRoutingExtension]
        )

      assert %Entry{spec: %Spec{args: [:expression]}, sources: [:config]} =
               Macros.lookup(registry, [:Mutare, :Test, :QueryDSL], :query, 1)
    end

    # A configured `:skip` withholds mutation, not what the arguments mean: `meaning/4` answers
    # with the declaration the skip displaced at its own key, or shadowed through the
    # specificity cascade — the route that would govern the call were no skip configured
    # (read by `Mutare.Transform.Resolve.RouteStamp.declared_routing/4`).
    test "a configured :skip means the declaration it displaced" do
      registry = Macros.build([{Kernel, :destructure, 2, :skip}], [])

      assert %Entry{spec: %Spec{args: :skip}} =
               Macros.lookup(registry, [:Kernel], :destructure, 2)

      assert %Spec{args: [:binding_pattern, :expression]} =
               Macros.meaning(registry, [:Kernel], :destructure, 2)
    end

    test "a skip that displaced nothing means itself; a configured treatment means itself" do
      registry = Macros.build([{Mixpanel, :track, 3, :skip}, {Kernel, :match?, 2, :raw}], [])

      assert %Spec{args: :skip} = Macros.meaning(registry, [:Mixpanel], :track, 3)
      assert %Spec{args: :raw} = Macros.meaning(registry, [:Kernel], :match?, 2)
      assert Macros.meaning(registry, [:Mixpanel], :track, 4) == nil
    end

    test "an unskipped call means its route, a classifier included" do
      registry = Macros.build([], [], [Mutare.Test.AnyArityUnpackClassifier])

      assert %Spec{args: [:binding_pattern, :expression]} =
               Macros.meaning(registry, [:Kernel], :destructure, 2)

      assert %Spec{args: :routing} =
               Macros.meaning(registry, [:Mutare, :Test, :QueryDSL], :unpack, 2)
    end

    test "a configured :skip over disagreeing providers means unknown" do
      specs = Mutator.Spec.for_module(Mutare.Test.QueryMutator)

      registry =
        Macros.build(
          [{Mutare.Test.QueryDSL, :query, 1, :skip}],
          [specs],
          [Mutare.Test.ConflictingQueryRoutingExtension]
        )

      assert %Entry{spec: %Spec{args: :skip}} =
               Macros.lookup(registry, [:Mutare, :Test, :QueryDSL], :query, 1)

      assert Macros.meaning(registry, [:Mutare, :Test, :QueryDSL], :query, 1) == :unknown
    end

    # An exact skip wins the cascade without replacing the broader entry that carries the
    # declaration; the meaning is that declaration, found by the same cascade with the skip
    # left out.
    for {label, provider} <- [
          {"any-arity", Mutare.Test.AnyArityUnpackRoutes},
          {"module-wide", Mutare.Test.ModuleWideUnpackRoutes},
          {"name-only", Mutare.Test.NameOnlyUnpackRoutes}
        ] do
      test "an exact :skip means the #{label} declaration it shadows" do
        registry =
          Macros.build([{Mutare.Test.QueryDSL, :unpack, 2, :skip}], [], [unquote(provider)])

        key = [:Mutare, :Test, :QueryDSL]

        assert %Entry{spec: %Spec{args: :skip}} = Macros.lookup(registry, key, :unpack, 2)

        assert %Spec{args: [:binding_pattern, :expression]} =
                 Macros.meaning(registry, key, :unpack, 2)
      end
    end

    test "an exact :skip over a shadowed classifier means that classifier" do
      registry =
        Macros.build([{Mutare.Test.QueryDSL, :unpack, 2, :skip}], [], [
          Mutare.Test.AnyArityUnpackClassifier
        ])

      assert %Spec{args: :routing} =
               Macros.meaning(registry, [:Mutare, :Test, :QueryDSL], :unpack, 2)
    end

    test "a configured positional route shadowed by an exact :skip is the meaning: the user said" do
      registry =
        Macros.build(
          [
            {Mutare.Test.QueryDSL, :unpack, 2, :skip},
            {Mutare.Test.QueryDSL, :unpack, :any, :raw}
          ],
          [],
          [Mutare.Test.AnyArityUnpackRoutes]
        )

      assert %Spec{args: :raw} = Macros.meaning(registry, [:Mutare, :Test, :QueryDSL], :unpack, 2)
    end

    test "a configured :skip at a broader key does not shadow an exact code declaration" do
      registry = Macros.build([{Kernel, :destructure, :any, :skip}], [])

      assert %Entry{spec: %Spec{args: [:binding_pattern, :expression]}} =
               Macros.lookup(registry, [:Kernel], :destructure, 2)

      assert %Spec{args: :skip} = Macros.meaning(registry, [:Kernel], :destructure, 3)
    end
  end

  describe "the :hosted treatment and :routing classifier" do
    test "treatments/0 includes :hosted" do
      assert :hosted in Spec.treatments()
    end

    test "Spec.new accepts :hosted in a list and the :routing classifier sentinel" do
      assert %Spec{args: [:expression, :hosted]} =
               Spec.new(Ecto.Query, :where, 2, [:expression, :hosted])

      assert %Spec{args: :routing} = Spec.new(Ecto.Query, :where, :any, :routing)
    end

    test "classifier?/1 and host_required?/1 distinguish routing from hosting" do
      assert Spec.classifier?(Spec.new(Foo, :bar, :any, :routing))
      refute Spec.classifier?(Spec.new(Foo, :bar, 2, [:expression, :hosted]))

      refute Spec.host_required?(Spec.new(Foo, :bar, :any, :routing))
      assert Spec.host_required?(Spec.new(Foo, :bar, 2, [:expression, :hosted]))
      assert Spec.host_required?(Spec.new(Foo, :bar, 1, :hosted))
      refute Spec.host_required?(Spec.new(Foo, :bar, 2, [:pattern, :expression]))
    end

    test "routing/2 refuses to expand a :routing spec without the call node" do
      assert_raise ArgumentError, ~r/resolved per call node/, fn ->
        Spec.routing(Spec.new(Foo, :bar, :any, :routing), 2)
      end
    end
  end

  describe "router and host composition" do
    test "from_mutators stamps only routing provenance; hosts are independent subscriptions" do
      specs = Mutator.Spec.for_module(Mutare.Test.HostMutator)
      contributed = Macros.from_mutators([specs])

      assert Enum.all?(contributed, &(&1.hosts == []))
      assert Enum.all?(contributed, &(&1.spec.module == [:Mutare, :Test, :HostDSL]))

      filter = Enum.find(contributed, &(&1.spec.name == :filter))
      assert filter.spec.args == :routing
      assert filter.router == Mutare.Test.HostMutator

      pick = Enum.find(contributed, &(&1.spec.name == :pick))
      assert pick.spec.args == [:binding_pattern, :hosted]
      assert pick.router == nil
    end

    test "build/3 resolves a host-needing macro through a mutator" do
      specs = Mutator.Spec.for_module(Mutare.Test.HostMutator)
      registry = Macros.build([], [specs])

      assert %Entry{
               spec: %Spec{args: :routing},
               router: Mutare.Test.HostMutator,
               hosts: [Mutare.Test.HostMutator]
             } =
               Macros.lookup(registry, [:Mutare, :Test, :HostDSL], :filter, 2)
    end

    test "several host mutators subscribe to one independently-owned route" do
      router = Mutator.Spec.for_module(Mutare.Test.HostMutator)
      second_host = Mutator.Spec.for_module(Mutare.Test.SecondHostMutator)
      registry = Macros.build([], [router, second_host])

      assert %Entry{hosts: hosts} =
               Macros.lookup(registry, [:Mutare, :Test, :HostDSL], :filter, 2)

      assert MapSet.new(hosts) ==
               MapSet.new([Mutare.Test.HostMutator, Mutare.Test.SecondHostMutator])
    end

    test "a declarative entry may not use an adapter-grade treatment" do
      # `:interpolated`, `{:keyword, …}`, and `:hosted` assert DSL facts Mutare cannot check, so they
      # are reserved for code providers (a `Mutare.CallRouting` module under `:mutators` /
      # `:extensions`) — even when an enabled host could deliver the `:hosted` position.
      host = Mutator.Spec.for_module(Mutare.Test.SecondHostMutator)

      assert_raise ArgumentError, ~r/adapter-grade treatment.*:hosted/s, fn ->
        Macros.build([{Mutare.Test.HostDSL, :filter, 2, [:expression, :hosted]}], [host])
      end

      assert_raise ArgumentError, ~r/adapter-grade treatment.*:interpolated/s, fn ->
        Macros.build([{Mutare.Test.HostDSL, :set, 2, [:expression, :interpolated]}], [])
      end

      assert_raise ArgumentError, ~r/adapter-grade treatment.*:keyword/s, fn ->
        Macros.build([{Mutare.Test.HostDSL, :set, 2, [:expression, {:keyword, [:raw]}]}], [])
      end
    end

    test "a declarative entry may not forge the resolver's internal {:hosted, hosts} stamp" do
      # `Mutare.Transform.Resolve.RouteStamp` rewrites a code provider's `:hosted` to
      # `{:hosted, hosts}` with the hosts the registry matched. That form is internal, not
      # vocabulary: a configuration entry written in it is rejected outright, as an unknown
      # treatment, at every depth. Were it accepted, the forged list would bypass the stamp and
      # pick which enabled mutators receive `host/2`.
      host = Mutator.Spec.for_module(Mutare.Test.SecondHostMutator)
      forged = {:hosted, [Mutare.Test.SecondHostMutator]}

      for args <- [
            [:expression, forged],
            forged,
            [:expression, [:raw, on: forged]],
            [:expression, {:keyword, [forged]}]
          ] do
        assert_raise ArgumentError, ~r/treatment must be one of.*got: \{:hosted,/s, fn ->
          Macros.build([{Mutare.Test.HostDSL, :filter, 2, args}], [host])
        end
      end

      # The predicate on an already-built spec answers truthfully too.
      assert Spec.adapter_graded?(%Spec{module: [:X], name: :f, arity: 1, args: [forged]})
    end

    test "conflicting code-provided routes raise instead of depending on provider order" do
      mutator = Mutator.Spec.for_module(Mutare.Test.QueryMutator)

      assert_raise Mutare.CallRouting.ContractError, ~r/conflicting macro routes/, fn ->
        Macros.build([], [mutator], [Mutare.Test.ConflictingQueryRoutingExtension])
      end
    end

    test "identical static declarations from independent providers coalesce" do
      mutator = Mutator.Spec.for_module(Mutare.Test.QueryMutator)

      registry = Macros.build([], [mutator], [Mutare.Test.IdenticalQueryRoutingExtension])

      assert %Entry{spec: %Spec{args: :raw}, sources: sources} =
               Macros.lookup(registry, [:Mutare, :Test, :QueryDSL], :query, 1)

      assert {:mutator, Mutare.Test.QueryMutator} in sources
      assert {:extension, Mutare.Test.IdenticalQueryRoutingExtension} in sources
    end

    test "a broad static hosted route requires a host subscription covering its full selector" do
      # The fixture routes the whole module `:hosted` but subscribes to only one macro, so some
      # matched call would have no deliverer.
      broad = Mutator.Spec.for_module(Mutare.Test.BroadHostedRouteMutator)

      assert_raise Mutare.CallRouting.ContractError, ~r/no enabled.*MacroHost/s, fn ->
        Macros.build([], [broad])
      end
    end

    test "a broader dynamic route does not make a host reachable through a shadowing exact route" do
      host = Mutator.Spec.for_module(Mutare.Test.ShadowedHostMutator)

      assert_raise Mutare.CallRouting.ContractError, ~r/no active.*route can reach/s, fn ->
        Macros.build([], [host], [Mutare.Test.ShadowingRoutingExtension])
      end
    end

    test "a host-only mutator must subscribe to at least one macro" do
      host = Mutator.Spec.for_module(Mutare.Test.EmptySubscriptionHostMutator)

      assert_raise Mutare.CallRouting.ContractError, ~r/returned an empty list/, fn ->
        Macros.build([], [host])
      end
    end

    test "build/3 raises when a declarative entry asks for callback-backed routing" do
      assert_raise ArgumentError, ~r/requires call_routes\/0 and route_arguments\/1/, fn ->
        Macros.build([{Ecto.Query, :where, :any, :routing}], [])
      end

      assert_raise ArgumentError, ~r/adapter-grade treatment/, fn ->
        Macros.build([{Ecto.Query, :where, 2, [:expression, :hosted]}], [])
      end
    end

    test "build/3 raises when a mutator registers :hosted but omits host/2" do
      # A static `:hosted` route requires its contributing mutator to export `host/2` to deliver
      # it; the missing callback is named clearly at build rather than failing cryptically at
      # delivery later.
      specs = Mutator.Spec.for_module(Mutare.Test.IncompleteHostMutator)

      assert_raise Mutare.CallRouting.ContractError, ~r/no enabled.*MacroHost/s, fn ->
        Macros.build([], [specs])
      end
    end

    test "a shape-aware router need not implement MacroHost" do
      specs = Mutator.Spec.for_module(Mutare.Test.NoDeliveryHostMutator)
      registry = Macros.build([], [specs])

      assert %Entry{
               spec: %Spec{args: :routing},
               router: Mutare.Test.NoDeliveryHostMutator,
               hosts: []
             } = Macros.lookup(registry, [:Mutare, :Test, :HostDSL], :filter, 2)
    end

    test "build/3 rejects a host/2 no route reaches (silently-inert safety net)" do
      specs = Mutator.Spec.for_module(Mutare.Test.DeadHostMutator)

      assert_raise Mutare.CallRouting.ContractError,
                   ~r/subscribes to.*no active/s,
                   fn ->
                     Macros.build([], [specs])
                   end
    end

    test "build/3 rejects a route_arguments/1 no :routing route reaches" do
      specs = Mutator.Spec.for_module(Mutare.Test.DeadRouterMutator)

      assert_raise Mutare.CallRouting.ContractError,
                   ~r/implements route_arguments\/1 but registers no :routing route/,
                   fn ->
                     Macros.build([], [specs])
                   end
    end
  end

  describe "Macros.lookup/4" do
    test "returns the whole entry, exact arity over :any" do
      registry = Macros.build([{Foo, :bar, :raw}, {Foo, :bar, 1, [:pattern]}], [])

      assert %Entry{spec: %Spec{arity: 1, args: [:pattern]}} =
               Macros.lookup(registry, [:Foo], :bar, 1)

      assert %Entry{spec: %Spec{arity: :any, args: :raw}} =
               Macros.lookup(registry, [:Foo], :bar, 2)

      assert Macros.lookup(registry, [:Foo], :baz, 1) == nil
    end
  end

  describe "wildcard entries (`:*`)" do
    test "Spec.wildcard/0 is the glob atom" do
      assert Spec.wildcard() == :*
    end

    test "a whole-module entry routes every macro in the module" do
      registry = Macros.build([{Foo, :*, :raw}], [])

      assert %Entry{spec: %Spec{module: [:Foo], name: :*, args: :raw}} =
               Macros.lookup(registry, [:Foo], :bar, 1)

      assert %Entry{spec: %Spec{args: :raw}} = Macros.lookup(registry, [:Foo], :anything_else, 3)
      # …but only in that module.
      assert Macros.lookup(registry, [:Other], :bar, 1) == nil
    end

    test "a more specific entry overrides a whole-module one (per-macro override)" do
      registry = Macros.build([{Foo, :*, :raw}, {Foo, :bar, 2, [:pattern, :expression]}], [])

      assert %Entry{spec: %Spec{args: [:pattern, :expression]}} =
               Macros.lookup(registry, [:Foo], :bar, 2)

      # The override is arity-specific; bar/1 still falls through to the whole-module :skip.
      assert %Entry{spec: %Spec{name: :*, args: :raw}} = Macros.lookup(registry, [:Foo], :bar, 1)
      assert %Entry{spec: %Spec{name: :*, args: :raw}} = Macros.lookup(registry, [:Foo], :baz, 9)
    end

    test "a name-only entry matches the name in any module — including an unresolved (nil) one" do
      registry = Macros.build([{:*, :sigil_X, :raw}], [])

      assert %Entry{spec: %Spec{module: :*, name: :sigil_X, args: :raw}} =
               Macros.lookup(registry, [:AnyMod], :sigil_X, 1)

      assert %Entry{spec: %Spec{args: :raw}} =
               Macros.lookup(registry, [:Totally, :Different], :sigil_X, 2)

      # The escape hatch's whole point: it fires even when the module couldn't be resolved.
      assert %Entry{spec: %Spec{args: :raw}} = Macros.lookup(registry, nil, :sigil_X, 0)
      # but not for a different name
      assert Macros.lookup(registry, [:AnyMod], :other, 1) == nil
    end

    test "name-only is the last resort — a module-specific or built-in entry wins" do
      registry =
        Macros.build([{:*, :match?, :raw}, {Foo, :match?, 2, [:pattern, :expression]}], [])

      # The built-in Kernel.match?/2 (a pattern) is not shadowed by the name-only :skip.
      assert %Entry{spec: %Spec{module: [:Kernel], args: [:pattern, :expression]}} =
               Macros.lookup(registry, [:Kernel], :match?, 2)

      # A module-specific entry beats the name-only one too.
      assert %Entry{spec: %Spec{module: [:Foo], args: [:pattern, :expression]}} =
               Macros.lookup(registry, [:Foo], :match?, 2)

      # An unrelated module falls through to the name-only escape hatch.
      assert %Entry{spec: %Spec{module: :*, args: :raw}} =
               Macros.lookup(registry, [:Bar], :match?, 2)
    end

    test ":* is a synonym for :any in the arity slot" do
      assert %Spec{arity: :any} = Spec.new(Foo, :bar, :*, :raw)
    end

    test "rejects wildcarding both module and name" do
      assert_raise ArgumentError, ~r/cannot wildcard both/, fn ->
        Spec.new(:*, :*, :any, :raw)
      end

      assert_raise ArgumentError, ~r/cannot wildcard both/, fn ->
        Macros.resolve([{:*, :*, :raw}])
      end
    end

    test "rejects a whole-module entry pinned to a specific arity" do
      assert_raise ArgumentError, ~r/cannot also pin arity/, fn -> Spec.new(Foo, :*, 2, :raw) end

      assert_raise ArgumentError, ~r/cannot also pin arity/, fn ->
        Macros.resolve([{Foo, :*, 2, :raw}])
      end
    end
  end
end
