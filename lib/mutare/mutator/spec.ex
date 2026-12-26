defmodule Mutare.Mutator.Spec do
  @moduledoc """
  A resolved mutator module, report name, and per-instance options.

  A bare module uses its `name/0` and receives empty options. A `{module, opts}` entry passes `opts` to context-taking callbacks; the reserved `:as` option changes the report and `# mutare:ignore` name and is removed before the mutator receives the remaining options.

  Building a spec also verifies the module's declared environment (`c:Mutare.Mutator.required_modules/0`, when exported — a missing module raises `Mutare.EnvironmentError` here, at resolution time) and then runs the mutator's `c:Mutare.Mutator.init/1` (when exported) on those remaining options, storing the result as the spec's `config` — so environment checking and option parsing happen once per resolved instance, and an invalid option raises here too. Without `init/1`, `config` is the options themselves. Dispatch delivers it to every context-aware callback as `context.config`.

  The transform also attaches the enclosing module's `@behaviour` set before invoking a mutator.

  A module may be listed more than once, and each entry is a spec of its own. `Mutare.Mutators.resolve/1` records on each spec the specs of the same module listed before it (`earlier_instances`, `with_earlier_instances/1`), which dispatch delivers as `context.earlier_instances`.
  """

  @enforce_keys [:module, :name]
  defstruct [
    :module,
    :name,
    opts: [],
    config: [],
    behaviours: MapSet.new(),
    disabled_callbacks: MapSet.new(),
    earlier_instances: []
  ]

  @type t :: %__MODULE__{
          module: module(),
          name: atom(),
          opts: term(),
          config: term(),
          behaviours: MapSet.t(module()),
          disabled_callbacks: MapSet.t({atom(), arity()}),
          earlier_instances: [t()]
        }

  @doc """
  A spec for a bare module (no opts), named by its `name/0`.

      iex> spec = Mutare.Mutator.Spec.for_module(Mutare.Mutators.Arithmetic)
      iex> {spec.module, spec.name, spec.opts}
      {Mutare.Mutators.Arithmetic, :arithmetic, []}
  """
  @spec for_module(module()) :: t()
  def for_module(module) when is_atom(module),
    do: %__MODULE__{module: module, name: module.name(), opts: [], config: init(module, [])}

  @doc """
  Builds a spec for `module` with configuration `opts`.

  For keyword options, `:as` overrides the recorded family name and is removed
  before the remaining options are passed to the mutator. Other option values are
  passed through unchanged.

      iex> spec = Mutare.Mutator.Spec.configured(
      ...>   Mutare.Mutators.Arithmetic,
      ...>   as: :strict,
      ...>   threshold: 5
      ...> )
      iex> {spec.name, spec.opts}
      {:strict, [threshold: 5]}
  """
  @spec configured(module(), keyword() | term()) :: t()
  def configured(module, opts) when is_atom(module) do
    if Keyword.keyword?(opts) do
      {name, rest} = Keyword.pop(opts, :as)

      %__MODULE__{
        module: module,
        name: name || module.name(),
        opts: rest,
        config: init(module, rest)
      }
    else
      %__MODULE__{module: module, name: module.name(), opts: opts, config: init(module, opts)}
    end
  end

  # The instance's normalized configuration: `init/1`'s return when the module exports it
  # (called here — once per resolved instance, before any file is read — so an invalid option
  # raises at resolution time), else the raw options. The declared-environment check
  # (`required_modules/0`) runs first, so a plugin whose library is absent fails on the
  # deployment error, never on whatever `init/1` does without it.
  defp init(module, opts) do
    Mutare.EnvironmentError.verify!(module)

    if Mutare.Reflection.exports?(module, :init, 1),
      do: module.init(opts),
      else: opts
  end

  @doc """
  Normalize any entry to a spec; a `%Spec{}` passes through unchanged (idempotent).

      iex> spec = Mutare.Mutator.Spec.for_module(Mutare.Mutators.Arithmetic)
      iex> Mutare.Mutator.Spec.coerce(spec) == spec
      true
      iex> Mutare.Mutator.Spec.coerce(Mutare.Mutators.Arithmetic) == spec
      true
  """
  @spec coerce(t() | module()) :: t()
  def coerce(%__MODULE__{} = spec), do: spec
  def coerce(module) when is_atom(module), do: for_module(module)

  @doc """
  Records on each of `specs` its **earlier instances**: the specs of the same module that
  precede it in the list, in listed order — `[]` unless a mutator is listed more than once.

  Assigned by position, not by comparing specs: `:as` names need not differ, and two entries
  equal in every field are still two entries, the second of which has the first before it.
  `Mutare.Mutators.resolve/1` applies this to the list it returns, so the specs of a run carry
  it; a list built another way carries none until passed through here.

      iex> a = Mutare.Mutator.Spec.configured(Mutare.Mutators.Arithmetic, as: :a)
      iex> b = Mutare.Mutator.Spec.configured(Mutare.Mutators.Arithmetic, as: :b)
      iex> r = Mutare.Mutator.Spec.for_module(Mutare.Mutators.Relational)
      iex> for spec <- Mutare.Mutator.Spec.with_earlier_instances([a, r, b]),
      ...>     do: {spec.name, Enum.map(spec.earlier_instances, & &1.name)}
      [a: [], relational: [], b: [:a]]
  """
  @spec with_earlier_instances([t()]) :: [t()]
  def with_earlier_instances(specs) when is_list(specs) do
    {stamped, _seen} =
      Enum.map_reduce(specs, %{}, fn %__MODULE__{module: module} = spec, seen ->
        earlier = Map.get(seen, module, [])
        spec = %{spec | earlier_instances: Enum.reverse(earlier)}
        {spec, Map.put(seen, module, [spec | earlier])}
      end)

    stamped
  end

  @doc false
  @spec disable_callbacks(t(), [{atom(), arity()}]) :: t()
  def disable_callbacks(%__MODULE__{} = spec, callbacks) when is_list(callbacks) do
    %{spec | disabled_callbacks: MapSet.union(spec.disabled_callbacks, MapSet.new(callbacks))}
  end

  @doc """
  Returns the spec in `specs` for `module`, or `nil`.

      iex> specs = Mutare.Mutators.resolve([:arithmetic, :relational])
      iex> Mutare.Mutator.Spec.find(specs, Mutare.Mutators.Relational).name
      :relational
      iex> Mutare.Mutator.Spec.find(specs, Enum)
      nil
  """
  @spec find([t()], module()) :: t() | nil
  def find(specs, module) when is_list(specs),
    do: Enum.find(specs, &(&1.module == module))
end
