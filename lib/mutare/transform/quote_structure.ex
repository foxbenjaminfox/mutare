defmodule Mutare.Transform.QuoteStructure do
  @moduledoc """
  Says which parts of a `quote` run, without walking any of them.

  A `quote` expression that is itself evaluated has three kinds of part, and `parts/1` names
  each value's state:

    * `:live` — an option value (`bind_quoted:`, `unquote:`, `location:`, …). It is ordinary
      code, evaluated where the quote expression is.
    * `:quoted` — the `do:` body while unquoting is enabled. It is data, except for the
      argument of an `unquote`/`unquote_splicing` in it, which is `:live` again.
    * `:inert` — the `do:` body under `unquote: false` or `bind_quoted:` (which disables
      unquoting unless `unquote: true` re-enables it). Nothing in it is ever evaluated.

  Elixir rejects a `quote` whose arguments are not written as lists (a variable, a call), so
  lists are all `parts/1` reads, and anything else is a crash, not a guess. Before 1.21 it
  accepts a list element that is no pair (`quote([{:line, 1} | []], do: …)`); that element is
  `:inert`. Later versions reject it.

  Inside `:quoted` data, `quoted/1` reads one node: an escape whose argument is `:live`, a
  nested `quote`, or plain data to keep descending. Elixir quotes a nested quote's body with
  unquoting off, so neither `quote(do: quote(do: unquote(f())))` nor its stacked form
  `unquote(unquote(f()))` calls `f/0`, and there is no quote *level* to count: one escape
  leads from `:quoted` to `:live`, and nothing leads out of `:inert`.

  A nested quote's **options** are quoted as the data around them, escapes still on, so in
  `quote bind_quoted: [v: unquote(f())] do … end` `f/0` runs. `quoted/1` returns such a quote
  as `{:options, options, rebuild}`, with `options` still `:quoted`. Where one list holds the
  options and `do:` together (`quote(bind_quoted: [v: unquote(f())], do: v)`), the reading
  depends on the compiler: since elixir-lang/elixir#16129 (Elixir 1.21) it quotes every
  element but the `do:` pair that way, and `options` are those elements; before, it quoted the
  whole list with unquoting off, `f/0` did not run, and the quote is `:inert`. The compiler
  that builds this module is asked which (Mix rebuilds a dependency for a new Elixir, so it is
  the one that compiles the target).

  Resolve, body analysis, self-call rewriting, `super` forwarding and binding analysis share
  this reading, not a traversal: each decides what it does with a live expression, and
  whether a live option is its business at all.
  """

  alias Mutare.AST

  @type state :: :live | :quoted | :inert
  @type rebuild :: ([Macro.t()] -> [Macro.t()])

  @escapes [:unquote, :unquote_splicing]

  # The probe for the one-list reading in the moduledoc: the escape in the nested quote's
  # option is either evaluated here, at compile time, or kept as data.
  @one_list_probe quote(do: quote(line: unquote(1), do: :ok))
  @one_list_options_quoted match?({:quote, _meta, [[line: 1, do: :ok]]}, @one_list_probe)

  @doc false
  # For tests whose expectations follow the reading; the reading itself is checked against Elixir.
  # No `boolean()` spec: on any one compiler it returns a constant, and Dialyzer says so.
  def one_list_options_quoted?, do: @one_list_options_quoted

  @doc """
  The values in a live `quote`'s arguments, in source order, each with its state, and a
  rebuilder that puts replacement values back into the arguments' written shape.
  """
  @spec parts([Macro.t()]) :: {[{Macro.t(), state()}], rebuild()}
  def parts(args) do
    body = if unquote_enabled?(args), do: :quoted, else: :inert
    {Enum.flat_map(args, &arg_parts(&1, body)), &rebuild(args, &1)}
  end

  @doc """
  One node met inside `:quoted` data: `{:escape, argument, rebuild}` when its argument is
  live; for a nested quote, `{:options, options, rebuild}` when its options are still
  `:quoted`, else `:inert`; `:data` for anything else.
  """
  @spec quoted(Macro.t()) ::
          {:escape, Macro.t(), (Macro.t() -> Macro.t())}
          | {:options, Macro.t(), (Macro.t() -> Macro.t())}
          | :inert
          | :data
  def quoted({form, meta, [arg]}) when form in @escapes,
    do: {:escape, arg, &{form, meta, [&1]}}

  def quoted({:quote, meta, [options, body]}),
    do: {:options, options, &{:quote, meta, [&1, body]}}

  if @one_list_options_quoted do
    def quoted({:quote, meta, [arg]}), do: one_list_options(meta, arg)
  end

  # mutare:ignore[guard_drop] equivalent — without it a variable named `quote` reads as `:inert` where it read as `:data`, and a consumer does the same with either: a variable has no children
  def quoted({:quote, _meta, args}) when is_list(args), do: :inert
  def quoted(_node), do: :data

  if @one_list_options_quoted do
    # A one-list nested quote's elements but its `do:` pair, as `quoted/1` returns them; with no
    # such element it is `:inert`, as on every version. A single argument that is no list is
    # quoted with unquoting off.
    defp one_list_options(meta, arg) do
      with {elements, wrap} <- one_list(arg),
           [_ | _] = options <- Enum.reject(elements, &do_pair?/1) do
        {:options, options, &{:quote, meta, [wrap.(put_options(elements, &1))]}}
      else
        _ -> :inert
      end
    end

    defp one_list({:__block__, meta, [elements]}) when is_list(elements),
      do: {elements, &{:__block__, meta, [&1]}}

    defp one_list(elements) when is_list(elements), do: {elements, & &1}
    defp one_list(_arg), do: :error

    defp put_options(elements, options) do
      {elements, []} =
        Enum.map_reduce(elements, options, fn element, options ->
          if do_pair?(element), do: {element, options}, else: {hd(options), tl(options)}
        end)

      elements
    end

    defp do_pair?({key, _value}), do: AST.key_atom(key) == :do
    defp do_pair?(_element), do: false
  end

  # Sourceror wraps a keyword list written in brackets; the pairs inside read the same.
  defp arg_parts({:__block__, _meta, [keywords]}, body), do: arg_parts(keywords, body)

  defp arg_parts(keywords, body) do
    Enum.map(keywords, fn
      {key, value} -> {value, if(AST.key_atom(key) == :do, do: body, else: :live)}
      cons -> {cons, :inert}
    end)
  end

  defp rebuild(args, values) do
    {args, []} = Enum.map_reduce(args, values, &rebuild_arg/2)
    args
  end

  defp rebuild_arg({:__block__, meta, [keywords]}, values) do
    {keywords, values} = rebuild_arg(keywords, values)
    {{:__block__, meta, [keywords]}, values}
  end

  defp rebuild_arg(keywords, values) do
    Enum.map_reduce(keywords, values, fn
      {key, _value}, [value | values] -> {{key, value}, values}
      _cons, [value | values] -> {value, values}
    end)
  end

  @missing :__mutare_missing_quote_option__

  # An `unquote:` that is not a literal `false` may be true at runtime, so its body is read
  # as `:quoted`: a walk that treats a dead escape as live withholds or rewrites too much
  # there, where one that ignores a live escape would miss executing code.
  defp unquote_enabled?(args) do
    pairs = option_pairs(args)

    case AST.opts_get(pairs, :unquote, @missing) do
      @missing -> AST.opts_get(pairs, :bind_quoted, @missing) == @missing
      value -> not literal_false?(value)
    end
  end

  defp option_pairs(args) do
    args
    |> Enum.flat_map(fn
      {:__block__, _meta, [keywords]} -> keywords
      keywords -> keywords
    end)
    |> Enum.filter(&match?({_key, _value}, &1))
  end

  defp literal_false?(false), do: true
  defp literal_false?({:__block__, _meta, [false]}), do: true
  defp literal_false?(_other), do: false
end
