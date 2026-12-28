defmodule Mutare.Transform.ConfigMatches do
  @moduledoc false

  # The count pass's side channel for the **ineffective configuration** diagnostic: which of the
  # run's configured entries the resolved code of one source actually reached — the `:skip_lifting`
  # entries any statement sequence matched (`Mutare.Transform.ModulePlan` reports them), the
  # call-route keys (`Mutare.CallRouting.Spec.key/0`, wildcards included), and the mark-declaration
  # keys (`{module_key, fun, arity}`) the resolved calls hit. `Mutare.Schema` unions these across
  # every scanned file and reports the configured `skip_lifting:` / `call_routes:` /
  # `argument_marks:` entries that reached nothing anywhere — the mirror of an ineffective
  # `# mutare:ignore` directive, for the same reason: a typo'd module or a wrong arity otherwise
  # leaves the entry silently inert.
  #
  # Lives on `Mutare.Transform.Ctx` as its own `matches` field — sink-independent, and never
  # touched by id claiming (`Mutare.Transform.ClaimState`). The route/mark facts are read off
  # stamps `Mutare.Transform.Resolve` already placed on the annotated tree (`collect/2` — the
  # routed-call identity `:mutare_route_call`, whose registry lookup yields the winning route's
  # key, and the mark-call key `:mutare_mark_call`), so that is one cheap prewalk with no
  # resolution logic of its own, and it can't drift from what the resolver matched.
  #
  # One fact here is the opposite of a match: `unreadable_imports`, the whole-imported modules
  # that can't be loaded, that a whole-module route covers, and under which some bare call was
  # answered by no import, `Kernel` or special form (`:mutare_unreadable_imports`). Such a route reaches no bare call there, and
  # `Mutare.Schema` reports it with what to configure instead.

  alias Mutare.CallRouting.Registry
  alias Mutare.CallRouting.Registry.Entry
  alias Mutare.Transform.Meta

  @type t :: %__MODULE__{
          skip_lifting: MapSet.t(Mutare.Lifting.skip_entry()),
          routes: MapSet.t(tuple()),
          marks: MapSet.t(tuple()),
          unreadable_imports: MapSet.t(Mutare.CallRouting.Spec.module_key())
        }

  defstruct skip_lifting: MapSet.new(),
            routes: MapSet.new(),
            marks: MapSet.new(),
            unreadable_imports: MapSet.new()

  @doc """
  Collect resolution facts from host-declared Elixir islands during one count pass.

  The host API returns mutations only, including an empty list when no family produces any.
  An explicit, scan-local sink therefore carries diagnostics independently of those mutations.
  It stores keys only, lives for this callback, and is deleted even when an adapter raises.
  """
  def with_islands(:count, registry, run) do
    # A host may generate independent islands in Tasks. The unnamed table belongs to this
    # scan, but writes through the callback must also work in those child processes.
    table = :ets.new(__MODULE__, [:set, :public])

    record = fn ast ->
      matches = collect(ast, registry)

      for kind <- [:routes, :marks, :unreadable_imports], key <- Map.fetch!(matches, kind) do
        :ets.insert(table, {{kind, key}})
      end

      :ok
    end

    try do
      {tree, ctx} = run.(record)

      matches =
        Enum.reduce(:ets.tab2list(table), %__MODULE__{}, fn {{kind, key}}, matches ->
          Map.update!(matches, kind, &MapSet.put(&1, key))
        end)

      {tree, Mutare.Transform.Ctx.update_matches(ctx, &union(&1, matches))}
    after
      :ets.delete(table)
    end
  end

  def with_islands(:render, _registry, run), do: run.(fn _ast -> :ok end)

  @doc "Collect the route keys and mark-declaration keys the calls in `ast` matched."
  @spec collect(Macro.t(), Registry.registry()) :: t()
  def collect(ast, registry) do
    {_ast, acc} =
      Macro.prewalk(ast, %__MODULE__{}, fn
        {_head, meta, args} = node, acc when is_list(meta) and (is_list(args) or is_nil(args)) ->
          # A call written as a pipe holds that `|>`'s meta, and the `|>` is a routable call too
          # (`{Kernel, :|>, 2, :skip}`).
          pipe_meta = Meta.written_pipe_meta(node)

          {node,
           acc
           |> add_route(meta, registry)
           |> add_route(pipe_meta, registry)
           |> add_mark(meta)
           |> add_unreadable_imports(meta)}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  @doc "Record the `:skip_lifting` entries a statement sequence matched."
  @spec add_skip_lifting(t(), MapSet.t(Mutare.Lifting.skip_entry())) :: t()
  def add_skip_lifting(%__MODULE__{} = matches, entries),
    do: %{matches | skip_lifting: MapSet.union(matches.skip_lifting, entries)}

  @doc "The field-wise union of two match records (one per scanned file, folded by `Mutare.Schema`)."
  @spec union(t(), t()) :: t()
  def union(%__MODULE__{} = a, %__MODULE__{} = b) do
    %__MODULE__{
      skip_lifting: MapSet.union(a.skip_lifting, b.skip_lifting),
      routes: MapSet.union(a.routes, b.routes),
      marks: MapSet.union(a.marks, b.marks),
      unreadable_imports: MapSet.union(a.unreadable_imports, b.unreadable_imports)
    }
  end

  defp add_route(acc, meta, registry) do
    case Meta.routed_call(meta) do
      {module_key, fun, arity} ->
        case Registry.lookup(registry, module_key, fun, arity) do
          %Entry{} = entry -> %{acc | routes: MapSet.put(acc.routes, Entry.key(entry))}
          nil -> acc
        end

      nil ->
        acc
    end
  end

  defp add_unreadable_imports(acc, meta) do
    case Meta.unreadable_imports(meta) do
      [] -> acc
      keys -> %{acc | unreadable_imports: MapSet.union(acc.unreadable_imports, MapSet.new(keys))}
    end
  end

  defp add_mark(acc, meta) do
    case Meta.mark_call(meta) do
      {_module_key, _fun, _arity} = key -> %{acc | marks: MapSet.put(acc.marks, key)}
      _ -> acc
    end
  end
end
