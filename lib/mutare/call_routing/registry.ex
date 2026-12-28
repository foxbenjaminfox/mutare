defmodule Mutare.CallRouting.Registry do
  @moduledoc false

  alias Mutare.CallRouting.Spec
  alias Mutare.CallRouting.ContractError
  alias Mutare.CallRouting.Registry.Entry
  alias Mutare.Mutator
  alias Mutare.Mutator.Dispatch
  alias Mutare.Reflection

  @log_levels [:emergency, :alert, :critical, :error, :warning, :notice, :info, :debug]

  # Built-in routes say what a call's arguments *are*: a provider that routes one otherwise is
  # wrong, so they are code declarations like any provider's, and a disagreement is a conflict.
  @builtin [
    {Kernel, :match?, 2, [:pattern, :expression]},
    {Kernel, :destructure, 2, [:binding_pattern, :expression]}
  ]

  # Defaults say only which calls are usually not worth mutating. A mutator or extension that
  # routes a call at the same key knows its case better, so its declaration displaces the
  # default instead of conflicting with it, as a configured entry does — NOTES "Defaults yield
  # to providers".
  #
  # A call whose only effect is a log event is skipped: a mutant in its message or metadata is
  # seen only by a test that captures the log, and a mutant of the call itself only by a caller
  # asserting the `:ok` it always returns. `Logger.warn` is the deprecated `warning`. Calls that
  # change state a program can read back (`Logger.metadata/1`, `configure/1`, the level setters)
  # are ordinary calls. The macros evaluate their arguments only at an enabled level; the
  # functions always do — NOTES "Logging calls are skipped by default".
  @defaults [
    {Logger, [:log, :warn, :bare_log | @log_levels], :any, :skip},
    {:logger, [:log | @log_levels], :any, :skip}
  ]

  @type selector :: {Spec.module_key(), atom(), non_neg_integer() | :any}
  @type host_subscription :: %{selector: selector(), module: module()}

  # `routes` is what a call is *routed* by — every mutation walk reads it, through `lookup/4`.
  # `declarations` is what a call's arguments *mean*: the same keys with every configured
  # `:skip` left out, so a lookup in it finds the declaration that would govern the call were
  # no skip configured — the code declaration at the skip's own key, or a broader one the
  # skip shadowed through the specificity cascade. A key holds more than one declaration only
  # where code providers disagreed and a configured entry settled the conflict for routing;
  # what the arguments mean is then unknown (`meaning/4`). Read by `meaning/4` alone.
  @type registry :: %__MODULE__{
          routes: %{optional(selector()) => Entry.t()},
          declarations: %{optional(selector()) => [Spec.t(), ...]},
          hosts: [host_subscription()]
        }

  @enforce_keys [:routes, :hosts]
  defstruct [:routes, :hosts, declarations: %{}]

  @spec builtin() :: [Entry.t()]
  def builtin,
    do: @builtin |> resolve() |> Enum.map(&Entry.static(&1, {:builtin, __MODULE__}))

  @spec defaults() :: [Entry.t()]
  def defaults,
    do: @defaults |> resolve() |> Enum.map(&Entry.static(&1, {:default, __MODULE__}))

  @typedoc """
  One route entry, resolved: a spec per call it names — one for an entry naming a module and a
  function, and one per pair for a module list and/or a name list
  (`{[Logger, MyApp.Log], [:debug, :info], :any, :skip}` is four). Kept together where a
  diagnostic must speak of the entry as written (`Mutare.Schema`'s ineffective-route check).
  An already-resolved entry passes through `resolve_entries/1` unchanged, so `Mutare.Options.new/1`
  can take back the `Options` it built.
  """
  @type resolved_entry :: [Spec.t(), ...]

  @type input :: Mutare.CallRouting.route() | Spec.t() | resolved_entry()

  @spec resolve([input()] | term()) :: [Spec.t()]
  def resolve(entries), do: entries |> resolve_entries() |> Enum.concat()

  @spec resolve_entries([input()] | term()) :: [resolved_entry()]
  def resolve_entries(entries) when is_list(entries), do: Enum.map(entries, &resolve!/1)

  def resolve_entries(other) do
    raise ArgumentError, ":call_routes must be a list of route entries, got: #{inspect(other)}"
  end

  defp resolve!(%Spec{} = spec), do: [spec]
  defp resolve!({module, name, arity, args}), do: expand(module, name, arity, args)
  defp resolve!({module, name, args}), do: expand(module, name, :any, args)

  defp resolve!([%Spec{} | _] = entry) do
    if Enum.all?(entry, &is_struct(&1, Spec)), do: entry, else: invalid_entry!(entry)
  end

  defp resolve!(other), do: invalid_entry!(other)

  @spec invalid_entry!(term()) :: no_return()
  defp invalid_entry!(other) do
    raise ArgumentError,
          "a macro route must be {module, name, arity, treatments} or " <>
            "{module, name, treatments}, got: #{inspect(other)}"
  end

  # A module list and a name list are shorthand for one entry per module × name pair, sharing
  # arity and treatment. Each module and name is validated by `Spec.new/4`; what is checked here
  # is what only a list can get wrong. The wildcard is refused inside one: beside `:*` every
  # other element is redundant.
  defp expand(module, name, arity, args) do
    for module <- slot!(module, "module"),
        name <- slot!(name, "name"),
        do: Spec.new(module, name, arity, args)
  end

  defp slot!(values, slot) when is_list(values) do
    wildcard = inspect(Spec.wildcard())

    cond do
      values == [] ->
        raise ArgumentError, "a call route's #{slot} list must not be empty"

      Spec.wildcard() in values ->
        raise ArgumentError,
              "a call route's #{slot} list cannot contain #{wildcard}; use #{wildcard} alone " <>
                "in the #{slot} slot"

      values != Enum.uniq(values) ->
        raise ArgumentError,
              "a call route's #{slot} list repeats #{inspect(values -- Enum.uniq(values))}"

      true ->
        values
    end
  end

  defp slot!(value, _slot), do: [value]

  @spec from_mutators([Mutator.Spec.t()]) :: [Entry.t()]
  def from_mutators(mutator_specs) when is_list(mutator_specs) do
    mutator_specs
    |> modules()
    |> collect_routes(:mutator)
  end

  @spec from_extensions([Mutare.Extension.Spec.t() | module()]) :: [Entry.t()]
  def from_extensions(extensions) when is_list(extensions) do
    extensions
    |> Enum.map(&extension_module/1)
    |> Enum.uniq()
    |> collect_routes(:extension)
  end

  @spec build(
          [Mutare.CallRouting.route() | Spec.t()],
          [Mutator.Spec.t()],
          [Mutare.Extension.Spec.t() | module()]
        ) :: registry()
  def build(config_routes, mutator_specs, extensions \\ []) do
    mutator_modules = modules(mutator_specs)
    hosts = collect_hosts(mutator_modules)

    config_entries =
      config_routes
      |> resolve()
      |> validate_config!()
      |> reject_duplicate_config!()

    config_keys = MapSet.new(config_entries, &Entry.key/1)

    provided = from_mutators(mutator_specs) ++ from_extensions(extensions)
    provided_keys = MapSet.new(provided, &Entry.key/1)

    # A default a provider displaced is gone, not merely outranked: what the call means is the
    # provider's to say, so the default stays out of `declarations` too.
    code_routes =
      builtin() ++
        Enum.reject(defaults(), &MapSet.member?(provided_keys, Entry.key(&1))) ++ provided

    # A configured entry is the final word at its key; the code entries it overrides are never
    # merged (a conflict among them is the user's to settle, and the override settles it).
    {overridden, code_routes} =
      Enum.split_with(code_routes, &MapSet.member?(config_keys, Entry.key(&1)))

    merged = merge_code_routes(code_routes)
    routes = apply_config_routes(merged, config_entries)

    validate_hosts!(routes, hosts)

    %__MODULE__{
      routes: routes,
      declarations: declarations(merged, overridden, config_entries),
      hosts: hosts
    }
  end

  # What a call's arguments mean, where a configured `:skip` says only that the call is not
  # worth mutating: the declaration that would govern the call were no skip configured, found
  # by the same specificity cascade `lookup/4` walks, in `declarations` — code declarations at
  # every key, configured positional routes at theirs (the user said what the positions are),
  # and no configured skip at any. A skip that shadows nothing means the ordinary call it
  # leaves (its own spec); code providers that disagreed at the settled key mean `:unknown`.
  # Any other winning route means what it routes by. `nil` where nothing matches the call.
  #
  # This is a read-only question: nothing it returns is stamped as a route, offered, hosted,
  # or classified — a `:routing` declaration is returned as declared, and the reader that
  # cannot invoke it reads `:unknown` (`Mutare.Transform.Resolve.RouteStamp.declared_routing/4`).
  @spec meaning(registry(), Spec.module_key() | nil, atom(), non_neg_integer()) ::
          Spec.t() | :unknown | nil
  def meaning(%__MODULE__{routes: routes, declarations: declarations}, module_key, name, arity) do
    case lookup_route(routes, module_key, name, arity) do
      %Entry{spec: spec} = entry ->
        if config_skip?(entry),
          do: shadowed_declaration(declarations, module_key, name, arity, spec),
          else: spec

      nil ->
        nil
    end
  end

  defp shadowed_declaration(declarations, module_key, name, arity, skip) do
    case lookup_route(declarations, module_key, name, arity) do
      nil -> skip
      [%Spec{} = declaration] -> declaration
      [_ | _] -> :unknown
    end
  end

  @spec lookup(registry(), Spec.module_key() | nil, atom(), non_neg_integer()) :: Entry.t() | nil
  def lookup(%__MODULE__{routes: routes, hosts: hosts}, module_key, name, arity) do
    case lookup_route(routes, module_key, name, arity) do
      nil -> nil
      %Entry{} = entry -> %{entry | hosts: matching_hosts(hosts, {module_key, name, arity})}
    end
  end

  # Internal callers historically use `%{}` for "no registered macros" in focused resolver tests.
  # Keep that empty value accepted without making the registry representation public.
  def lookup(routes, module_key, name, arity) when is_map(routes) do
    lookup(%__MODULE__{routes: routes, hosts: []}, module_key, name, arity)
  end

  # Whether a route keyed on `module_key` names `name`, at this arity or at any: the assertion
  # that the module provides the function, which `Mutare.Transform.Resolve` takes where it
  # cannot ask the module. Neither wildcard is one — a whole-module route names no function, a
  # name-only route no module — and a function called `*` cannot be named, its any-arity key
  # being the whole-module route's.
  @spec names?(registry(), Spec.module_key(), atom(), non_neg_integer()) :: boolean()
  def names?(%__MODULE__{routes: routes}, module_key, name, arity) do
    name != Spec.wildcard() and
      (Map.has_key?(routes, {module_key, name, arity}) or
         Map.has_key?(routes, {module_key, name, :any}))
  end

  def names?(routes, module_key, name, arity) when is_map(routes),
    do: names?(%__MODULE__{routes: routes, hosts: []}, module_key, name, arity)

  # Whether `module_key` has a whole-module route (`{Mod, :*, …}`).
  @spec whole_module?(registry(), Spec.module_key()) :: boolean()
  def whole_module?(%__MODULE__{routes: routes}, module_key),
    do: Map.has_key?(routes, {module_key, Spec.wildcard(), :any})

  def whole_module?(routes, module_key) when is_map(routes),
    do: whole_module?(%__MODULE__{routes: routes, hosts: []}, module_key)

  @spec entries(registry()) :: [Entry.t()]
  def entries(%__MODULE__{routes: routes, hosts: hosts}) do
    Enum.map(routes, fn {_key, entry} ->
      matching =
        hosts
        |> Enum.filter(&selectors_overlap?(Spec.key(entry.spec), &1.selector))
        |> Enum.map(& &1.module)
        |> Enum.uniq()

      %{entry | hosts: matching}
    end)
  end

  defp modules(mutator_specs), do: mutator_specs |> Enum.map(& &1.module) |> Enum.uniq()

  defp extension_module(%Mutare.Extension.Spec{module: module}), do: module
  defp extension_module(module) when is_atom(module), do: module

  defp collect_routes(modules, kind) do
    Enum.flat_map(modules, fn module ->
      has_routes? = Reflection.exports?(module, :call_routes, 0)
      has_router? = Reflection.exports?(module, :route_arguments, 1)

      entries =
        if has_routes? do
          module
          |> invoke!(:call_routes, 0, [])
          |> resolve_provider_routes!(module)
          |> Enum.map(&prepare_route!(&1, module, kind))
        else
          []
        end

      if has_router? and not Enum.any?(entries, &Spec.classifier?(&1.spec)) do
        contract_error!(
          provider: module,
          callback: {:route_arguments, 1},
          reason: :unused_callback,
          message:
            "#{inspect(module)} implements route_arguments/1 but registers no :routing route; " <>
              "add one to call_routes/0 or remove the callback"
        )
      end

      entries
    end)
  end

  defp resolve_provider_routes!(routes, module) do
    resolve(routes)
  rescue
    error in ArgumentError ->
      contract_error!(
        provider: module,
        callback: {:call_routes, 0},
        value: routes,
        reason: :invalid_routes,
        message: "#{inspect(module)} returned invalid macro routes: #{Exception.message(error)}"
      )
  end

  defp prepare_route!(spec, module, kind) do
    if Spec.classifier?(spec) and not Reflection.exports?(module, :route_arguments, 1) do
      contract_error!(
        provider: module,
        route: Spec.key(spec),
        callback: {:route_arguments, 1},
        reason: :missing_callback,
        message:
          "#{inspect(module)} registers :routing for #{inspect(Spec.key(spec))} but does not " <>
            "implement route_arguments/1"
      )
    end

    %Entry{
      spec: spec,
      router: if(Spec.classifier?(spec), do: module),
      sources: [{kind, module}]
    }
  end

  defp collect_hosts(modules) do
    Enum.flat_map(modules, fn module ->
      # `Dispatch.host?/1` is the one "is a host" decision; the two partial cases below exist
      # only to name which half of the `MacroHost` pair is missing.
      cond do
        Dispatch.host?(module) ->
          module
          |> invoke!(:hosted_macros, 0, [])
          |> resolve_host_selectors!(module)
          |> Enum.map(&%{selector: &1, module: module})

        Reflection.exports?(module, :host, 2) ->
          contract_error!(
            provider: module,
            callback: {:hosted_macros, 0},
            reason: :missing_callback,
            message:
              "#{inspect(module)} implements host/2 but not hosted_macros/0; declare the macros " <>
                "the host subscribes to"
          )

        Reflection.exports?(module, :hosted_macros, 0) ->
          contract_error!(
            provider: module,
            callback: {:host, 2},
            reason: :missing_callback,
            message: "#{inspect(module)} implements hosted_macros/0 but not host/2"
          )

        true ->
          []
      end
    end)
  end

  defp resolve_host_selectors!([], module) do
    contract_error!(
      provider: module,
      callback: {:hosted_macros, 0},
      value: [],
      reason: :empty_selectors,
      message:
        "#{inspect(module)} hosted_macros/0 returned an empty list; a host mutator must " <>
          "subscribe to at least one macro"
    )
  end

  defp resolve_host_selectors!(selectors, module) when is_list(selectors) do
    Enum.map(selectors, fn
      {route_module, name} -> selector!(route_module, name, :any, module)
      {route_module, name, arity} -> selector!(route_module, name, arity, module)
      other -> invalid_selector!(module, other)
    end)
  end

  defp resolve_host_selectors!(other, module), do: invalid_selector!(module, other)

  defp selector!(module, name, arity, provider) do
    Spec.new(module, name, arity, :raw) |> Spec.key()
  rescue
    error in ArgumentError ->
      contract_error!(
        provider: provider,
        callback: {:hosted_macros, 0},
        value: {module, name, arity},
        reason: :invalid_selector,
        message:
          "#{inspect(provider)} returned an invalid hosted macro: #{Exception.message(error)}"
      )
  end

  @spec invalid_selector!(module(), term()) :: no_return()
  defp invalid_selector!(module, value) do
    contract_error!(
      provider: module,
      callback: {:hosted_macros, 0},
      value: value,
      reason: :invalid_selector,
      message:
        "#{inspect(module)} hosted_macros/0 must return {module, name} or " <>
          "{module, name, arity} selectors, got: #{inspect(value)}"
    )
  end

  defp merge_code_routes(entries) do
    Enum.reduce(entries, %{}, fn entry, routes ->
      Map.update(routes, Entry.key(entry), entry, &merge_code_entry!(&1, entry))
    end)
  end

  defp merge_code_entry!(left, right) do
    cond do
      left.spec.args != right.spec.args ->
        conflict!(left, right, :conflicting_treatments)

      left.router && right.router && left.router != right.router ->
        conflict!(left, right, :conflicting_routers)

      true ->
        %{
          left
          | router: left.router || right.router,
            sources: Enum.uniq(left.sources ++ right.sources)
        }
    end
  end

  @spec conflict!(Entry.t(), Entry.t(), atom()) :: no_return()
  defp conflict!(left, right, reason) do
    contract_error!(
      route: Entry.key(left),
      value: %{left: left.sources, right: right.sources},
      reason: reason,
      message:
        "conflicting macro routes for #{inspect(Entry.key(left))} from " <>
          "#{inspect(left.sources)} and #{inspect(right.sources)}; identical static declarations " <>
          "coalesce, but incompatible treatments or dynamic routers require one owner"
    )
  end

  defp validate_config!(specs) do
    Enum.map(specs, fn spec ->
      cond do
        Spec.classifier?(spec) ->
          raise ArgumentError,
                "declarative :call_routes entry #{inspect(Spec.key(spec))} uses :routing, which " <>
                  "requires call_routes/0 and route_arguments/1 on an enabled provider"

        Spec.adapter_graded?(spec) ->
          raise ArgumentError,
                "declarative :call_routes entry #{inspect(Spec.key(spec))} uses an " <>
                  "adapter-grade treatment (#{inspect(spec.args)}); :interpolated, :hosted, and " <>
                  "{:keyword, ...} assert DSL facts Mutare cannot check, so they must come from " <>
                  "a module implementing Mutare.CallRouting (a :mutators or :extensions " <>
                  "entry), not from configuration"

        true ->
          %Entry{spec: spec, sources: [:config]}
      end
    end)
  end

  defp apply_config_routes(routes, config_entries) do
    Enum.reduce(config_entries, routes, fn entry, acc -> Map.put(acc, Entry.key(entry), entry) end)
  end

  # The `declarations` cascade (`meaning/4`): the merged code routes, the code declarations a
  # configured entry overrode (kept at their key, coalesced by treatment — two that disagree
  # stay two), and over both every configured entry that is not a `:skip`. A configured skip
  # withholds mutation, not what the arguments mean, so it appears nowhere here; any other
  # configured treatment *replaces* the meaning too — the user said what the positions are.
  defp declarations(merged, overridden, config_entries) do
    code = Map.new(merged, fn {key, %Entry{spec: spec}} -> {key, [spec]} end)

    settled =
      overridden
      |> Enum.group_by(&Entry.key/1, & &1.spec)
      |> Map.new(fn {key, specs} -> {key, Enum.uniq_by(specs, & &1.args)} end)

    configured =
      config_entries
      |> Enum.reject(&Spec.skip?(&1.spec))
      |> Map.new(fn %Entry{spec: spec} = entry -> {Entry.key(entry), [spec]} end)

    code |> Map.merge(settled) |> Map.merge(configured)
  end

  defp reject_duplicate_config!(entries) do
    Enum.reduce(entries, {%{}, []}, fn entry, {seen, ordered} ->
      key = Entry.key(entry)

      if Map.has_key?(seen, key) do
        raise ArgumentError,
              "duplicate declarative :call_routes entries for #{inspect(key)}; one explicit " <>
                "override per route is allowed"
      end

      {Map.put(seen, key, true), [entry | ordered]}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp validate_hosts!(routes, hosts) do
    Enum.each(routes, fn {_key, entry} ->
      if Spec.host_required?(entry.spec) and not any_covering_host?(entry.spec, hosts) do
        contract_error!(
          route: Entry.key(entry),
          reason: :missing_host,
          message:
            "macro route #{inspect(Entry.key(entry))} contains :hosted but no enabled " <>
              "Mutare.Mutator.MacroHost subscribes to it"
        )
      end
    end)

    Enum.each(hosts, fn host ->
      reachable? = host_reachable?(routes, host.selector)

      if not reachable? do
        contract_error!(
          provider: host.module,
          route: host.selector,
          callback: {:host, 2},
          reason: :unused_callback,
          message:
            "#{inspect(host.module)} subscribes to #{inspect(host.selector)}, but no active " <>
              ":hosted or :routing macro route can reach its host/2 callback"
        )
      end
    end)
  end

  defp any_covering_host?(spec, hosts),
    do: Enum.any?(hosts, &selector_covers?(&1.selector, Spec.key(spec)))

  defp matching_hosts(hosts, concrete),
    do:
      hosts
      |> Enum.filter(&selector_matches?(&1.selector, concrete))
      |> Enum.map(& &1.module)
      |> Enum.uniq()

  # A host is reachable only when some concrete call matching its selector resolves, through the
  # same specificity cascade as `lookup/4`, to a hosted or shape-aware route. Testing every route
  # constant plus one unmatched representative per wildcard dimension is exhaustive for this
  # equality/wildcard pattern language: calls within each resulting class have identical lookup
  # behaviour.
  #
  # A **configured** call-level `:skip` counts as reachable too: the user displaced the adapter's
  # hosted/shape-aware route on purpose ("don't touch this call at all"), which must not surface as
  # a contract error against the adapter. A *code-provided* `:skip` alongside a host subscription
  # is still the genuine misconfiguration this check exists for.
  defp host_reachable?(routes, {host_module, host_name, host_arity} = host_selector) do
    modules = witness_values(routes, 0, host_module, Spec.wildcard())
    names = witness_values(routes, 1, host_name, Spec.wildcard())
    arities = witness_values(routes, 2, host_arity, :any)

    Enum.any?(modules, fn module ->
      Enum.any?(names, fn name ->
        Enum.any?(arities, fn arity ->
          concrete = {module, name, arity}

          selector_matches?(host_selector, concrete) and
            case lookup_route(routes, module, name, arity) do
              %Entry{spec: spec} = entry ->
                Spec.host_required?(spec) or Spec.classifier?(spec) or config_skip?(entry)

              nil ->
                false
            end
        end)
      end)
    end)
  end

  defp config_skip?(%Entry{spec: spec, sources: [:config]}), do: Spec.skip?(spec)
  defp config_skip?(%Entry{}), do: false

  defp witness_values(_routes, _position, host_value, wildcard) when host_value != wildcard,
    do: [host_value]

  defp witness_values(routes, position, _host_value, wildcard) do
    values =
      routes
      |> Map.keys()
      |> Enum.map(&elem(&1, position))
      |> Enum.reject(&(&1 == wildcard))
      |> Enum.uniq()

    Enum.uniq(values ++ unmatched_witness(position, values))
  end

  # These sentinels cannot be valid normalized route slots, so unlike a made-up atom/integer they
  # are guaranteed not to collide with a user declaration. Lookup only compares them for equality
  # or against a wildcard, which is exactly the equivalence class they represent.
  defp unmatched_witness(0, _values), do: [nil]
  defp unmatched_witness(1, _values), do: [{:__mutare_unmatched__, :name}]
  defp unmatched_witness(2, _values), do: [-1]

  defp selector_matches?({module, name, arity}, {actual_module, actual_name, actual_arity}) do
    slot_matches?(module, actual_module, Spec.wildcard()) and
      slot_matches?(name, actual_name, Spec.wildcard()) and
      slot_matches?(arity, actual_arity, :any)
  end

  defp lookup_route(routes, module_key, name, arity) do
    wild = Spec.wildcard()

    Map.get(routes, {module_key, name, arity}) ||
      Map.get(routes, {module_key, name, :any}) ||
      Map.get(routes, {module_key, wild, :any}) ||
      Map.get(routes, {wild, name, arity}) ||
      Map.get(routes, {wild, name, :any})
  end

  defp selectors_overlap?({lm, ln, la}, {rm, rn, ra}) do
    slots_overlap?(lm, rm, Spec.wildcard()) and
      slots_overlap?(ln, rn, Spec.wildcard()) and
      slots_overlap?(la, ra, :any)
  end

  defp selector_covers?({hm, hn, ha}, {rm, rn, ra}) do
    slot_covers?(hm, rm, Spec.wildcard()) and
      slot_covers?(hn, rn, Spec.wildcard()) and
      slot_covers?(ha, ra, :any)
  end

  defp slot_matches?(wildcard, _actual, wildcard), do: true
  defp slot_matches?(expected, actual, _wildcard), do: expected == actual

  defp slots_overlap?(wildcard, _right, wildcard), do: true
  defp slots_overlap?(_left, wildcard, wildcard), do: true
  defp slots_overlap?(left, right, _wildcard), do: left == right

  # A host selector "covers" a route key by the exact rule a concrete call "matches" one: a wildcard
  # slot covers/matches anything, otherwise equality. Two questions (does this resolved call hit the
  # route? / does this host's selector claim the route?), one predicate — delegate so they can't drift.
  defp slot_covers?(host, route, wildcard), do: slot_matches?(host, route, wildcard)

  defp invoke!(module, fun, arity, args) do
    apply(module, fun, args)
  rescue
    error ->
      contract_error!(
        provider: module,
        callback: {fun, arity},
        reason: :callback_failed,
        message: "#{inspect(module)}.#{fun}/#{arity} failed: #{Exception.message(error)}"
      )
  end

  @spec contract_error!(keyword()) :: no_return()
  defp contract_error!(opts), do: raise(ContractError, opts)
end
