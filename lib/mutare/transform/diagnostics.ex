defmodule Mutare.Transform.Diagnostics do
  @moduledoc false

  # One advisory sink for a transform invocation, including adapter re-entry.
  # Dynamic process scope avoids threading printing policy through every semantic helper.
  # Workers are isolated; nested invocations restore their caller's policy even on failure.
  # This is printing wiring only: scan facts still travel through CountReport, never a reparse.
  require Logger

  alias Mutare.Ignore.Directives

  @key {__MODULE__, :warnings}
  @source_key {__MODULE__, :source}

  @spec with_warnings(boolean(), (-> result)) :: result when result: var
  def with_warnings(enabled?, fun) do
    previous = Process.get(@key, true)
    Process.put(@key, previous and enabled?)

    try do
      fun.()
    after
      Process.put(@key, previous)
    end
  end

  # Hosts may collect islands in Tasks. Their retained resolution context carries the
  # originating pass's policy across that process boundary, just like its match collector.
  @spec with_context(map(), (-> result)) :: result when result: var
  def with_context(%{resolution: %{diag: %{warn?: enabled?, file: file}}}, fun),
    do: in_source(file, nil, fn -> with_warnings(enabled?, fun) end)

  def with_context(_context, fun), do: fun.()

  # The source `warn_at/3` speaks of, for a warning raised where neither is in reach — a
  # mutator's callback is handed syntax, not the pass's configuration: the file it names, and
  # the file's ignore directives (`nil` where the caller has none, across a host's Task).
  @spec in_source(String.t(), Directives.t() | nil, (-> result)) :: result when result: var
  def in_source(file, directives, fun) do
    previous = Process.get(@source_key)
    Process.put(@source_key, {file, directives})

    try do
      fun.()
    after
      if previous, do: Process.put(@source_key, previous), else: Process.delete(@source_key)
    end
  end

  # A logged warning about what `family` did at `line` of the source in scope
  # (`in_source/3`). Withheld where a directive ignores that family on that line: what a
  # family generated there is no longer the user's question.
  @spec warn_at(pos_integer() | nil, atom(), (-> String.t())) :: :ok
  def warn_at(line, family, message) do
    {file, directives} = Process.get(@source_key, {"nofile", nil})

    if ignored?(directives, line, family),
      do: :ok,
      else: warn(fn -> "#{file}:#{line}: " <> message.() end, :log)
  end

  defp ignored?(%Directives{} = directives, line, family) when is_integer(line),
    do: Mutare.Ignore.directive_for(directives, line, family) != nil

  defp ignored?(_directives, _line, _family), do: false

  @spec warn((-> String.t()), :io | :log) :: :ok
  def warn(message, channel \\ :io) do
    if Process.get(@key, true) do
      case channel do
        :io -> IO.warn(message.(), [])
        :log -> Logger.warning(message.())
      end
    end

    :ok
  end
end
