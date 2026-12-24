defmodule Mutare.Schema.Source do
  @moduledoc false

  # One captured file, a zero-site file included. Count facts survive
  # the worker that produced them; its AST does not. Recovery reuses these facts and
  # bytes, replacing only `rendered`. The source, ID origin and dispatch variable
  # consequently travel together to hydration and poison attribution.
  alias Mutare.Transform.CountReport

  defmodule Rendered do
    @moduledoc false
    # Hydration needs the same branches as the build. They determine capture arities.
    @enforce_keys [:start_id, :metamutant, :dispatch_var, :emit_ids, :skip_ids]
    # Local ids the full render withheld for an ignore or compile failure.
    # They retire earlier observations even beyond a selection or stream cap.
    defstruct @enforce_keys ++ [inactive_ids: []]

    @type t :: %__MODULE__{
            start_id: pos_integer(),
            metamutant: String.t(),
            dispatch_var: atom(),
            emit_ids: MapSet.t(pos_integer()) | nil,
            skip_ids: MapSet.t(pos_integer()),
            inactive_ids: [pos_integer()]
          }
  end

  @enforce_keys [:rel, :source, :report]
  defstruct @enforce_keys ++ [rendered: nil]

  @type t :: %__MODULE__{
          rel: String.t(),
          source: String.t(),
          report: CountReport.t(),
          rendered: Rendered.t() | nil
        }
end
