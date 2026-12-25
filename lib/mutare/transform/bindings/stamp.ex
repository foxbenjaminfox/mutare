defmodule Mutare.Transform.Bindings.Stamp do
  @moduledoc false

  # What `Mutare.Transform.Bindings` says of the scope a binding-bearing node stands in — the
  # names around it, each set erring to one side only (the pass's header says which):
  #
  #   * `bound` — bound on entry;
  #   * `conflicts` — written by an earlier sibling of the same expression;
  #   * `uncertain` — an earlier statement may have bound them, and core could not tell;
  #   * `later` — referenced after the node, or `:all` where what follows is unknown.
  #
  # A stamp is read through `Bindings.escape/2` (and `Bindings.incoming?/2`, for a name no
  # expression is asked about); the fields are for the pass that writes them and the oracle
  # that checks them against the compiler.

  @type t :: %__MODULE__{
          bound: MapSet.t(atom()),
          conflicts: MapSet.t(atom()),
          uncertain: MapSet.t(atom()),
          later: MapSet.t(atom()) | :all
        }

  @enforce_keys [:bound, :conflicts, :uncertain, :later]
  defstruct @enforce_keys

  @doc """
  The stamp of a node the pass did not stamp — one binding nothing, or a host's island, whose
  enclosing scope core never sees: nothing bound, nothing in conflict, nothing uncertain,
  everything read.
  """
  @spec unstamped() :: t()
  def unstamped do
    %__MODULE__{
      bound: MapSet.new(),
      conflicts: MapSet.new(),
      uncertain: MapSet.new(),
      later: :all
    }
  end
end
