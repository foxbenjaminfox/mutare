defmodule Mutare.Transform.Bindings.Escape do
  @moduledoc false

  # How the names an expression may write leave a selector around it, in the scope the
  # expression stands in: `Mutare.Transform.Bindings.escape/2`'s answer. A selector is a
  # `case`, whose branches trap what they bind, so each name the expression may write leaves
  # in one of three ways, or in none and stays trapped in the branch that binds it:
  #
  #   * `incoming` — every branch can export it, whether the branch rebinds it or not;
  #   * `fresh` — only a branch that binds it can export it, and something reads it after;
  #   * `unvouched` — neither exporting nor trapping it is faithful, and something reads it
  #     after.
  #
  # `incoming` and `fresh` share no name. `incoming` is in the order the names are written,
  # `fresh` in the order they are bound. `exported` is the two together, in the order
  # written: what a selector exports whose every branch evaluates the expression whole. A
  # selector whose branches differ exports `incoming`, then the `fresh` names every branch
  # binds. (The two orders are what each exporter has always written; the export tuple is
  # built and matched from one list, so neither order means anything.)

  @type t :: %__MODULE__{
          incoming: [atom()],
          fresh: [atom()],
          unvouched: [atom()],
          exported: [atom()]
        }

  @enforce_keys [:incoming, :fresh, :unvouched, :exported]
  defstruct @enforce_keys
end
