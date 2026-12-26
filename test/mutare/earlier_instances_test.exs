defmodule Mutare.EarlierInstancesTest do
  @moduledoc """
  `context.earlier_instances`: a mutator listed more than once is told, on every `mutate/2`,
  `host/2` and `finalize/2` call and in the structural context, which entries of its own
  module precede the one being called — the fact an entry needs to yield a mutant an earlier
  entry already takes.
  """
  use ExUnit.Case, async: true

  alias Mutare.Mutator.{Dispatch, Spec}
  alias Mutare.Test.HostMutator

  setup {Mutare.Test, :isolate_selector}

  # One mutator on both delivery paths: an integer literal through `mutate/2`, a hosted
  # `filter` condition through `host/2` (the routing and the catalog are `HostMutator`'s).
  # Every callback reports the instances it was told of; `finalize/2` drops a mutant whose
  # path an earlier instance is configured to take.
  defmodule Yielding do
    @behaviour Mutare.Mutator
    @behaviour Mutare.CallRouting
    @behaviour Mutare.Mutator.MacroHost

    alias Mutare.Mutator.Mutation

    @impl Mutare.Mutator
    def name, do: :yielding

    @impl Mutare.Mutator
    def init(opts), do: Keyword.get(opts, :takes, [:plain, :hosted])

    @impl Mutare.Mutator
    defdelegate variants, to: HostMutator

    @impl Mutare.CallRouting
    defdelegate call_routes, to: HostMutator

    @impl Mutare.CallRouting
    defdelegate route_arguments(call), to: HostMutator

    @impl Mutare.Mutator.MacroHost
    defdelegate hosted_macros, to: HostMutator

    @impl Mutare.Mutator
    def mutate({:__block__, _meta, [7]}, context) do
      told(:mutate, context)
      [Mutation.new(Mutare.AST.literal(8), note: "plain")]
    end

    def mutate(_node, _context), do: :skip

    @impl Mutare.Mutator.MacroHost
    def host(call, context) do
      told(:host, context)

      for target <- HostMutator.host(call, context) do
        %{target | mutants: Enum.map(target.mutants, &hosted/1)}
      end
    end

    @impl Mutare.Mutator
    def finalize(%Mutation{note: path} = mutation, %{config: takes} = context) do
      told(:finalize, context)
      path = String.to_existing_atom(path)

      if path in takes and not Enum.any?(context.earlier_instances, &(path in &1.config)),
        do: mutation,
        else: :skip
    end

    defp hosted(%Mutation{} = mutation), do: %{mutation | note: "hosted"}
    defp hosted(node), do: Mutation.new(node, note: "hosted")

    defp told(callback, %{name: name, earlier_instances: earlier}),
      do: send(self(), {callback, name, Enum.map(earlier, & &1.name)})
  end

  # A structural mutator that reports the instances its return-tail hook was told of.
  defmodule Tail do
    @behaviour Mutare.Mutator
    @behaviour Mutare.Mutator.Structural

    @impl Mutare.Mutator
    def name, do: :tail

    @impl Mutare.Mutator.Structural
    def return_replacements(_tail, %{earlier_instances: earlier}) do
      send(self(), {:structural, Enum.map(earlier, & &1.name)})
      []
    end
  end

  @source """
  defmodule Mutare.EarlierInstancesFixture do
    import Mutare.Test.HostDSL

    def plain, do: 7

    def hosted(x), do: filter([:ok], x > 1)
  end
  """

  defp sites(mutators) do
    %{sites: sites} =
      Mutare.Transform.transform_string_with_sites(@source, file: "f.ex", mutators: mutators)

    sites
  end

  defp told(callback) do
    {:messages, messages} = Process.info(self(), :messages)
    for({^callback, name, earlier} <- messages, do: {name, earlier}) |> Enum.uniq()
  end

  test "a mutator listed once has no earlier instance" do
    sites([Yielding, :arithmetic])

    for callback <- [:mutate, :host, :finalize] do
      assert told(callback) == [yielding: []]
    end
  end

  test "each entry is told the entries of its own module listed before it, on every callback" do
    sites([{Yielding, as: :a}, :arithmetic, {Yielding, as: :b}, {Yielding, as: :c}])

    for callback <- [:mutate, :host, :finalize] do
      assert Enum.sort(told(callback)) == [a: [], b: [:a], c: [:a, :b]]
    end
  end

  test "an entry can yield, per mutant, what an earlier entry takes" do
    sites =
      sites([
        {Yielding, as: :a, takes: [:hosted]},
        {Yielding, as: :b},
        {Yielding, as: :c}
      ])

    recorded = sites |> Enum.map(&{&1.mutator, &1.note}) |> Enum.uniq() |> Enum.sort()
    assert recorded == [a: "hosted", b: "plain"]
  end

  test "an entry equal to an earlier one in every field still sees it" do
    assert [_ | _] = once = sites([Yielding])
    assert length(sites([Yielding, Yielding])) == length(once)
  end

  test "the structural context carries it" do
    [_first, second] = Mutare.Mutators.resolve([{Tail, as: :a}, {Tail, as: :b}])

    assert Dispatch.return_replacements(second, Mutare.AST.literal(:ok)) == []
    assert_received {:structural, [:a]}
  end

  test "a list resolved again is numbered by its own order" do
    [a, b] = Mutare.Mutators.resolve([{Yielding, as: :a}, {Yielding, as: :b}])
    assert Enum.map(b.earlier_instances, & &1.name) == [:a]

    assert [b_first, a_second] = Mutare.Mutators.resolve([b, a])
    assert b_first.earlier_instances == []
    assert Enum.map(a_second.earlier_instances, & &1.name) == [:b]

    # A spec built outside a resolved list has none until the list is passed through.
    assert Spec.configured(Yielding, as: :c).earlier_instances == []
  end

  test "Mutare.Test.node_mutations/2 tells directly dispatched specs of each other" do
    specs = [Spec.configured(Yielding, as: :a), Spec.configured(Yielding, as: :b)]

    Mutare.Test.node_mutations("7", specs)
    assert Enum.sort(told(:mutate)) == [a: [], b: [:a]]
  end
end
