defmodule Mutare.Transform.Claimed do
  @moduledoc false

  # A live claim: a candidate that took an id and is delivered into the metamutant
  # (`Mutare.Transform.SelectorEmit.claim_items/3`), together with the import witness its
  # branch owes the compiler (`Mutare.Transform.ImportWitness`).
  #
  # The witness is read once, where the id is claimed, so that it reaches every delivery with
  # the id it must be compiled beside. A delivery that gives the mutant an expression of its own
  # builds it here: `arrow/2` for a selector branch, `witnessed/2` for the body of a clause
  # gated on the id. One whose mutant has none — a `when` alternative of a guard sequence, a
  # lifted guard variant sharing its clause — reads `witness` and gives it a place of its own
  # (`ClauseGuardEmit`'s witness selector, `LiftedEmit`'s grouping by equal witness).

  alias Mutare.Transform.{Candidate, ImportWitness}

  @enforce_keys [:id, :candidate, :witness]
  defstruct [:id, :candidate, :witness]

  @type t(candidate) :: %__MODULE__{
          id: pos_integer(),
          candidate: candidate,
          witness: ImportWitness.witness_set()
        }

  @type t :: t(Candidate.t())

  @doc "The claim of `candidate` under `id`, carrying the candidate's import witness."
  @spec new(pos_integer(), candidate) :: t(candidate) when candidate: Candidate.t()
  def new(id, candidate),
    do: %__MODULE__{id: id, candidate: candidate, witness: ImportWitness.for_candidate(candidate)}

  @doc "The selector clause `<id> -> <body>` that runs `body` under this mutant, witness first."
  @spec arrow(t(), Macro.t()) :: Macro.t()
  def arrow(%__MODULE__{id: id} = claimed, body), do: {:->, [], [[id], witnessed(claimed, body)]}

  @doc "`body`, the expression only this mutant runs, preceded by its witness."
  @spec witnessed(t(), Macro.t()) :: Macro.t()
  def witnessed(%__MODULE__{witness: witness}, body), do: ImportWitness.wrap(body, witness)
end
