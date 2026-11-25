defmodule Mutare.Schema.Snapshot do
  @moduledoc false

  # Ordered source records and the build inputs that gave their IDs meaning. The
  # context retains configuration and rendering choices only, never progress hooks
  # or the project (whose discovery has already fixed the file list). The selection
  # is what that discovery resolved the scoping options into, so a rebuild keeps the
  # same mutants.
  alias Mutare.Run.Context
  alias Mutare.Schema.Source
  alias Mutare.Selection

  @enforce_keys [:files, :context, :selection]
  defstruct @enforce_keys

  @type t :: %__MODULE__{files: [Source.t()], context: Context.t(), selection: Selection.t()}

  @spec new([Source.t()], Context.t(), Selection.t()) :: t()
  def new(files, %Context{} = context, %Selection{} = selection) do
    %__MODULE__{
      files: files,
      selection: selection,
      context: %Context{
        options: context.options,
        defer_site_code: context.defer_site_code,
        summarize_sites: context.summarize_sites
      }
    }
  end
end
