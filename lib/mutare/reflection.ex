defmodule Mutare.Reflection do
  @moduledoc false
  # The one home for the capability probe every optional-callback check runs: load `module` on
  # demand, then ask whether it exports `fun`/`arity`. `function_exported?/3` alone answers `false`
  # for a module that merely hasn't been loaded yet, so every site that discovers a capability
  # (a mutator's `init/1`, a host's `hosted_macros/0`, an extension's `expand_use/3`, a
  # behaviour's `behaviour_info/1`, …) needs the load first — and spelling the pair out at each
  # site is how one of them forgets. `Code.ensure_loaded?/1` is idempotent and cheap once the
  # module is loaded, so probing several arities of one module is fine.
  #
  # Total over any term: a non-atom (a string in `.mutare.exs`, `nil`) exports nothing, so a
  # caller can report it rather than crash on a guard.
  #
  # It also holds `defines?/4`, the transform's question of which module provides a written
  # call. That one loads nothing; what it adds over the reflection BIFs is the arity bound.

  @spec exports?(term(), atom(), arity()) :: boolean()
  def exports?(module, fun, arity) when is_atom(module) and is_atom(fun) and is_integer(arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, fun, arity)

  def exports?(_term, _fun, _arity), do: false

  @max_arity 255

  @doc "The largest arity the BEAM supports."
  @spec max_arity() :: arity()
  def max_arity, do: @max_arity

  # Whether a loaded `module` defines `fun` at a node's **argument count**, which is not always
  # an arity: a `%{}`, `{}` or `<<>>` literal is a node with one argument per element. Nothing
  # can be defined past 255 arguments, so the answer there is `false` — which
  # `function_exported?/3` gives and `macro_exported?/3` raises instead of giving. Every reading
  # of a written call's provider asks here, so a large literal table resolves as any other
  # special form does.
  @spec defines?(module(), atom(), non_neg_integer(), :functions | :macros | :any) :: boolean()
  def defines?(_module, _fun, count, _kind) when count > @max_arity, do: false
  def defines?(module, fun, arity, :functions), do: function_exported?(module, fun, arity)
  def defines?(module, fun, arity, :macros), do: macro_exported?(module, fun, arity)

  def defines?(module, fun, arity, :any),
    do: function_exported?(module, fun, arity) or macro_exported?(module, fun, arity)
end
