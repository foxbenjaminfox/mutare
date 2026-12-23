defmodule Mutare.Transform.Parsed do
  @moduledoc false

  # A source that parsed, with the tree it parsed to. `Mutare.Transform.parse/1` is the one
  # place a source is found not to be Elixir, so a pass handed one of these has no malformed
  # input left to meet: a parser exception raised from inside it comes from the tool or a
  # mutator, and is not rescued as bad input.

  @enforce_keys [:source, :ast]
  defstruct @enforce_keys

  @type t :: %__MODULE__{source: String.t(), ast: Macro.t()}

  # What Elixir's parser raises on a source it cannot read: the three syntax exceptions,
  # and `UnicodeConversionError` for bytes that are not UTF-8.
  @type error ::
          %SyntaxError{}
          | %TokenMissingError{}
          | %MismatchedDelimiterError{}
          | %UnicodeConversionError{}
end
