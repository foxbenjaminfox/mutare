defmodule Mutare.Transform.Analyze.CallOptions do
  @moduledoc false

  # The "call-option key" sub-concern of the analyze pass: detecting that a runtime
  # node is a *call* whose trailing argument is a keyword list, and tagging that list's
  # *key* candidates `call_option_key?` so emission (`Transform.gate_candidates/2`) can
  # ask their producing mutator whether to keep them. A pure leaf — it transforms an
  # already-analyzed node and never calls back into the descent.
  #
  # `Mutare.Transform.Analyze` runs `mark/1` over every runtime call (`recurse_runtime/2`)
  # and over a known macro's offered node; `keyword_list_shaped?/1` is the generic
  # keyword-list predicate also shared by the known-macro keyword routing.

  alias Mutare.AST
  alias Mutare.Transform.Candidate

  # Data/structural forms that reach the generic runtime clause but are *not* calls,
  # so a keyword-list-shaped trailing element (a `%{a: 1}` pair list, a `{a, [b: 1]}`
  # tuple's last element) is never mistaken for a call's trailing options (`call_form?/1`).
  @non_call_forms [:{}, :%{}, :<<>>, :__block__, :__aliases__]

  # When this runtime node is a *call* whose final argument is a keyword list
  # (`foo(x, timeout: 5, retries: 3)` — the trailing-keyword sugar, the same AST as
  # an explicit `[timeout: 5, …]` last arg), tag each of that list's *key* candidates
  # `call_option_key?`. Emission (`Transform.gate_candidates/2`) then drops a tagged
  # candidate whose mutator's `mutate_call_option_keys?/1` policy returns false — leaving
  # that option name unmutated while its value still mutates. A data/structural form
  # (`%{}`, a 3+-tuple) is not a call, so its trailing element is left alone; only the
  # call context (known here) can make this distinction. The marking is shallow: nested
  # maps/lists inside an option *value* keep their own keys.
  @spec mark(Macro.t()) :: Macro.t()
  def mark({form, meta, args} = node) when is_list(args) and args != [] do
    last = List.last(args)

    if call_form?(form) and keyword_list_shaped?(last) do
      {init, [_last]} = Enum.split(args, -1)
      {form, meta, init ++ [tag_option_keys(last)]}
    else
      node
    end
  end

  def mark(node), do: node

  @doc """
  Whether `list` is a non-empty list every element of which is a `{key, value}` pair —
  the AST shape of a keyword list (a call's trailing options, or an explicit `[k: v]`).
  Shared by `mark/1` and the known-macro keyword routing.
  """
  @spec keyword_list_shaped?(term()) :: boolean()
  def keyword_list_shaped?(list) when is_list(list) and list != [],
    do: Enum.all?(list, &match?({_k, _v}, &1))

  def keyword_list_shaped?(_other), do: false

  @doc """
  The pairs of a literal keyword-list argument in either shape — the bare trailing sugar
  (`f(x, timeout: 5)`) or the Sourceror `{:__block__, _, [list]}` wrap an explicit `[k: v]`
  takes — plus a `rewrap` that puts a routed pair list back into the same shape (so the
  rendering metadata survives). `:error` for anything that isn't a keyword literal. The keyed
  refinement's shape probe, shared by the body path (`Mutare.Transform.Analyze.Routed`) and the
  guard path (`Mutare.Transform.Tag`).
  """
  @spec keyword_pairs(Macro.t()) ::
          {:ok, [{Macro.t(), Macro.t()}], ([{Macro.t(), Macro.t()}] -> Macro.t())} | :error
  def keyword_pairs({:__block__, meta, [list]}) when is_list(list) do
    case keyword_pairs(list) do
      {:ok, pairs, _rewrap} -> {:ok, pairs, fn routed -> {:__block__, meta, [routed]} end}
      :error -> :error
    end
  end

  def keyword_pairs(list) when is_list(list) do
    if keyword_list_shaped?(list),
      do: {:ok, list, fn routed -> routed end},
      else: :error
  end

  def keyword_pairs(_arg), do: :error

  @doc "The sole shorthand option of a call, if deleting it would remove an argument."
  @spec sole_option(Macro.t()) :: {Macro.t(), Macro.t()} | nil
  def sole_option({form, _meta, args}) when is_list(args) do
    # Explicit brackets put a __block__ around the list. Neither that block
    # nor a tuple ending in a keyword list is a call with an option to drop.
    with true <- call_form?(form),
         [{_, _} = pair] <- List.last(args) do
      pair
    else
      _ -> nil
    end
  end

  def sole_option(_node), do: nil

  # A genuine call: a remote `Foo.bar(…)` (`{:., …}` form) or a local/operator call (an
  # atom form), minus the data/structural forms that also reach the generic runtime
  # clause and could carry a keyword-list-shaped trailing element without being a call.
  defp call_form?({:., _meta, _args}), do: true
  defp call_form?(form) when is_atom(form), do: form not in @non_call_forms
  defp call_form?(_form), do: false

  defp tag_option_keys(kw) do
    Enum.map(kw, fn
      {key, value} -> {tag_option_key(key), value}
      other -> other
    end)
  end

  # Stamp `call_option_key?` onto each candidate already attached to a key node. A key
  # with no candidates (a block key, or a key no mutator matched) is left untouched.
  defp tag_option_key(key),
    do: Candidate.update_candidates(key, fn cands -> Enum.map(cands, &as_call_option/1) end)

  defp as_call_option(%Candidate.InPlace{} = c), do: %{c | call_option_key?: true}
  defp as_call_option(other), do: other

  # A `{:keyword, value_treatments}` routing is a per-pair contract: a list shorter than the pairs
  # would silently leave the unnamed values raw (an author who *meant* `:raw` can write it), and a
  # longer one names positions that don't exist — either way the route and the call disagree about
  # the argument's shape, so fail loud rather than under- or over-route. A static route can only
  # satisfy this when every call site has the same pair count; variable shapes belong to `:routing`,
  # whose classifier sees the concrete call.
  @doc false
  def validate_keyword_treatments!(pairs, value_treatments) do
    if length(pairs) != length(value_treatments) do
      raise ArgumentError,
            "a {:keyword, value_treatments} macro routing must name exactly one treatment per " <>
              "pair, but #{length(value_treatments)} treatment(s) were declared for the " <>
              "#{length(pairs)}-pair `#{AST.to_string(pairs)}`. Name every pair (use :raw to " <>
              "leave a value as written); when call sites vary in pair count, register the macro with " <>
              ":routing and classify each call's shape in route_arguments/1."
    end
  end
end
