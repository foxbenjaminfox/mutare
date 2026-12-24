defmodule Mutare.Metamutant do
  @moduledoc """
  The shape of a selector `case` subject in the metamutant.

  This is the one piece of generated structure that `Mutare.Transform` writes
  and that `Mutare.Manifest` recognises for `Mutare.Poison` readback.
  Owning it in a single module keeps the producer from hand-building the same AST
  literal twice and keeps the consumer from re-deriving how to spot a selector.

  A selector `case` looks like:

      case :persistent_term.get(:mutare_active, 0) do
        17 -> <mutated>     # one clause per mutant id hosted here
        18 -> <mutated>
        _  -> <original>    # the catch-all: baseline + every inactive mutant
      end

  The subject is one of two shapes. A module-level / `:scaffold` / head-default
  selector reads `:persistent_term` **inline** (the form above). A selector inside a
  function *body* instead reads the **hoisted** active id — a bare reference to the
  dispatch variable `mutare_active`, bound once per function activation (the lifted
  dispatcher threads it as the base clause's first parameter; a non-lifted function
  binds it in a `:do`-block prologue), so the per-site `:persistent_term.get` is gone:

      case mutare_active do          # the hoisted read — same shape, cheaper subject
        17 -> <mutated>
        mutare_active -> <original>
      end

  Recognising the subject is enough to find every selector:

    * `subject_ast/0` builds the inline subject `Transform` splices in,
    * `subject?/2` recognises *either* shape — the inline read unconditionally, the
      hoisted bare variable only when the active-id variable name is supplied (the
      predicate `Mutare.Manifest` uses to walk a rendered metamutant, under the name the
      transform recorded for the file — `Mutare.Transform.Result.dispatch_var`).

  `subject?/2` is tolerant of how the subject is *parsed back*: bare ASTs may keep
  `:persistent_term`/`:mutare_active` as atoms, while `Mutare.Manifest`
  re-parses with `Code.string_to_quoted!` plus a literal encoder that wraps literals as
  `{:__block__, _, [literal]}` for `Sourceror.get_range/1` compatibility. The
  predicate must match both shapes.

  `Mutare.Selector` defines the runtime constants (the `:persistent_term` key and
  the baseline id); this module builds their AST.

  Schema builds pass a file namespace to `subject_ast/1`. Its read projects the
  single global selection before it is used by any local selector or lifted guard:

      case :persistent_term.get(:mutare_active, 0) do
        {:"lib/example.ex", mutare_local_id} when :erlang.is_integer(mutare_local_id) ->
          mutare_local_id

        mutare_local_id
        when :erlang.andalso(
               :erlang.is_integer(mutare_local_id),
               :erlang."=<"(mutare_local_id, 0)
             ) ->
          mutare_local_id

        _ ->
          :inactive
      end

  This projection is hoisted with the read in function bodies; default arguments
  and other inline positions keep it self-contained. Local gates and exclusions
  remain integer-based. The second clause passes either baseline through as stored
  (`Mutare.Selector`, "Two baselines"). `:inactive` differs from both so other files'
  coverage gates short-circuit without consulting the tracking flag, as the idle
  baseline's do in its own file. `subject?/2` recognises
  the complete projection, including after literal-encoded reparse. Its inner case
  has no positive integer branches and therefore contributes no mutant to Manifest.
  """

  alias Mutare.AST
  alias Mutare.Coverage.Recorder

  @baseline Mutare.Selector.baseline()

  # The key is read from `Mutare.Selector.key/0` at *runtime*, not baked as a
  # compile-time attribute: when Mutare dogfoods itself, the suite-under-test
  # building fixtures in the sandbox resolves it to its private `suite_key/0`,
  # while the harness process (where the real metamutant is built) resolves it to
  # `default_key/0` — so producer (`subject_ast/0`) and recognizer (`subject?/2`)
  # always agree *within a process*, and the two key-spaces stay disjoint.

  @doc """
  The selector subject `Transform` splices into every selector/dispatcher `case`:
  `:persistent_term.get(<key>, <baseline>)`, optionally projected into a file namespace.

  ## Examples

      iex> Mutare.Metamutant.subject_ast() |> Mutare.Metamutant.subject?()
      true
  """
  @spec subject_ast(String.t() | nil) :: Macro.t()
  def subject_ast(namespace \\ nil)

  def subject_ast(nil) do
    # Block-wrap the literal args (the clean-meta convention). Bare literals render
    # fine as a `case` *subject*, but as a match RHS — `mutare_active =
    # :persistent_term.get(:mutare_active, 0)` in a lifted dispatcher — the Elixir
    # formatter's `force_args?/2` inspects the call args and crashes on a bare atom
    # (it expects `{_, meta, _}` nodes). Wrapping makes every spliced subject render
    # cleanly in any position; `subject?/2` sees through the wrapping.
    {{:., [], [:persistent_term, :get]}, [],
     [{:__block__, [], [Mutare.Selector.key()]}, {:__block__, [], [@baseline]}]}
  end

  def subject_ast(namespace) when is_binary(namespace) and namespace != "" do
    # This binding lives only inside a generated clause with no user code. It
    # cannot capture a source variable or escape into the surrounding scope.
    local = {:mutare_local_id, [], nil}

    # The guard costs one tag test and tells the compiler what every later reader of the
    # projection holds: an integer or `:inactive`, never a float. Selectors then switch on
    # it without a type test, and the coverage gate's comparison with zero is exact.
    key = AST.literal(Mutare.Selector.namespace_key(namespace))
    selected = {:when, [], [{key, local}, AST.erlang_call(:is_integer, [local])]}

    # Either baseline (`Mutare.Selector`, "Two baselines") passes through as it is stored.
    # One guard admits both and no literal names the negative one, which a pattern built
    # as an AST cannot hold (`Mutare.AST.literal/1` writes it as a unary minus). A plain
    # positive integer is a standalone selection, and so no selection in this file.
    unmutated =
      AST.erlang_call(:andalso, [
        AST.erlang_call(:is_integer, [local]),
        AST.erlang_call(:"=<", [local, AST.literal(@baseline)])
      ])

    clauses = [
      {:->, [], [[selected], local]},
      {:->, [], [[{:when, [], [local, unmutated]}], local]},
      {:->, [], [[{:_, [], nil}], AST.literal(:inactive)]}
    ]

    {:case, [], [subject_ast(), [do: clauses]]}
  end

  @doc """
  Returns whether `node` is a selector subject.

  `Mutare.Manifest` uses this while walking rendered metamutant source. Three shapes
  match:

    * the inline read built by `subject_ast/0`:
      `:persistent_term.get(<key>, <baseline>)`
    * the namespace projection built by `subject_ast/1`
    * the hoisted read used inside function bodies: a bare reference to the active
      mutant variable `var`

  The hoisted form is recognised only when `var` is supplied. That prevents an
  ordinary source-level `case some_var do ...` from being treated as a selector.

  Literal wrappers added by `Mutare.Manifest`'s readback parse are accepted,
  as are bare atoms from ordinary quoted ASTs.

  ## Examples

      iex> Mutare.Metamutant.subject?(Mutare.Metamutant.subject_ast())
      true
      iex> Mutare.Metamutant.subject?({:mutare_active, [], nil})
      false
      iex> Mutare.Metamutant.subject?({:mutare_active, [], nil}, :mutare_active)
      true
  """
  @spec subject?(Macro.t(), atom() | nil) :: boolean()
  def subject?(node, var \\ nil)

  def subject?({{:., _, [mod, :get]}, _, [key | _]}, _var),
    do:
      AST.unwrap_literal(mod) == :persistent_term and
        AST.unwrap_literal(key) == Mutare.Selector.key()

  def subject?({:case, _, [read, [{key, clauses}]]}, _var) do
    with true <- AST.key_atom(key) == :do,
         [
           {:->, _, [[{:when, _, [pair, guard]}], returned]},
           {:->, _, [[{:when, _, [unmutated, baseline_guard]}], baseline_value]},
           {:->, _, [[{:_, _, _}], inactive]}
         ] <- clauses,
         {namespace, {name, _, context}} <- AST.unwrap_literal(pair),
         true <-
           namespace_key?(AST.unwrap_literal(namespace)) and is_atom(name) and is_atom(context),
         {:ok, [{^name, _, ^context}]} <- AST.erlang_call_args(guard, :is_integer),
         {^name, _, ^context} <- returned,
         {^name, _, ^context} <- unmutated,
         {^name, _, ^context} <- baseline_value,
         {:ok, [is_integer, at_most]} <- AST.erlang_call_args(baseline_guard, :andalso),
         {:ok, [{^name, _, ^context}]} <- AST.erlang_call_args(is_integer, :is_integer),
         {:ok, [{^name, _, ^context}, highest]} <- AST.erlang_call_args(at_most, :"=<") do
      subject?(read) and AST.literal_value(highest) == {:ok, @baseline} and
        AST.unwrap_literal(inactive) == :inactive
    else
      _ -> false
    end
  end

  def subject?({name, _meta, context}, var)
      when is_atom(name) and is_atom(context) and not is_nil(var),
      do: name == var

  def subject?(_node, _var), do: false

  # `Mutare.Selector.namespace_key/1`'s two forms.
  defp namespace_key?(key), do: is_binary(key) or (is_atom(key) and not is_nil(key))

  @doc """
  Build the tupled selector subject with one recording point after both inputs
  succeed. The clause-local temporaries never enter source clause scopes, and the
  original scrutinee's bindings escape unchanged. `pattern_subject?/2` reads this
  same structure after rendering; coverage gate construction belongs to Recorder.

  `active_var` must be the same variable the `record` was gated on — this function is
  the one place that pairs them, because the reader no longer can (see
  `pattern_subject?/2`).
  """
  @spec pattern_subject_ast(Macro.t(), Macro.t(), atom(), atom(), Macro.t()) :: Macro.t()
  def pattern_subject_ast(read, scrutinee, active_var, subject_var, record) do
    tuple = {{active_var, [], nil}, {subject_var, [], nil}}
    clause = {:->, [], [[tuple], {:__block__, [], [record, tuple]}]}
    {:case, [], [{read, scrutinee}, [do: [clause]]]}
  end

  @doc """
  Returns whether `node` is a tupled selector subject.

  The tuple-the-scrutinee path starts with `{<selector_subject>, <scrutinee>}`.
  A generated single-clause case records coverage after evaluating this tuple and returns
  the tuple unchanged; its temporary bindings stay outside source clause scopes. Recognise
  that wrapper only through its coverage record and matching input/output variables.
  The mutant clauses gate on the active id in guards.

  `var` is compared against the variable the *pattern* binds, not against anything inside
  the record: `Mutare.Coverage.Recorder.record?/1` deliberately ignores the gate, so the
  gate may later become a hoisted boolean without breaking attribution. That the gate and
  the pattern name the same variable is therefore an emitter invariant now, held by
  `pattern_subject_ast/5` and its caller building both from one `Config.active_var`, and
  not something this reader can re-check.

  Both the bare two-tuple and the `{:__block__, _, [{first, scrutinee}]}` wrapper
  produced by literal-encoded reparse are accepted. `var` is passed through so the
  hoisted selector-variable form is recognised too.

  ## Examples

      iex> subject = {Mutare.Metamutant.subject_ast(), {:value, [], nil}}
      iex> Mutare.Metamutant.pattern_subject?(subject)
      true

      iex> subject = {{:mutare_active, [], nil}, {:value, [], nil}}
      iex> Mutare.Metamutant.pattern_subject?(subject)
      false
      iex> Mutare.Metamutant.pattern_subject?(subject, :mutare_active)
      true
  """
  @spec pattern_subject?(Macro.t(), atom() | nil) :: boolean()
  def pattern_subject?(node, var \\ nil)
  def pattern_subject?({:__block__, _meta, [inner]}, var), do: pattern_subject?(inner, var)
  def pattern_subject?({first, _scrutinee}, var), do: subject?(first, var)

  def pattern_subject?({:case, _, [input, [{key, clauses}]]}, var) do
    with [{:->, _, [[pattern], {:__block__, _, [record, returned]}]}] <- clauses,
         true <- Recorder.record?(record),
         {recorded_var, _} = variables <- tuple_variables(pattern),
         true <- AST.key_atom(key) == :do,
         true <- is_nil(var) or var == recorded_var,
         true <- pattern_subject?(input, var) do
      tuple_variables(returned) == variables
    else
      _ -> false
    end
  end

  def pattern_subject?(_node, _var), do: false

  defp tuple_variables(node) do
    case AST.unwrap_literal(node) do
      {{first, _, first_ctx}, {second, _, second_ctx}}
      when is_atom(first) and is_atom(first_ctx) and is_atom(second) and is_atom(second_ctx) ->
        {first, second}

      _ ->
        nil
    end
  end
end
