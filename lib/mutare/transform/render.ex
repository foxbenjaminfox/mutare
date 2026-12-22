defmodule Mutare.Transform.Render do
  @moduledoc false

  alias Mutare.AST
  alias Mutare.Transform.{Meta, WrittenPipe}

  # Sourceror rendering workarounds for the metamutant, kept apart from the
  # semantic transform. The metamutant is a throwaway build artifact that only
  # has to compile with the same meaning as the emitted tree. The diff report patches the original source and
  # never touches any of this.

  @doc """
  Render the annotated metamutant AST to source.

  Spells every call written as a pipe as a pipe again and strips the analyzer's internal
  annotations (one walk), then prepares the rewritten tree for the formatter.
  """
  def to_source(ast) do
    ast
    |> Macro.prewalk(&(&1 |> written_spelling() |> strip_annotations()))
    |> AST.Formatter.prepare(:metamutant)
    |> Sourceror.to_string(AST.render_opts())
  end

  @doc """
  Wrap a node in a single-expression block so it renders safely in any position.

  A bare `case` used directly as a `key: value` value crashes Sourceror's
  formatter; the surrounding `{:__block__, [], [node]}` makes it render fine
  everywhere (e.g. an in-place selector replacing a `def f, do: <expr>` value).
  """
  def block_wrap(node), do: {:__block__, [], [node]}

  @doc """
  Build a selector `case` — `case <subject> do <clauses> end` — `block_wrap/1`ped so
  it renders safely in any position, and marked as emit-built (`Meta.put_selector/1`).

  This and `selector_case_parts/1` are the single home for the selector shape. A reader that
  must recognise a just-built selector (`written_spelling/1`, which keeps a generated pin over
  one the argument of its call) does so by the marker
  this builder stamps, not by reconstructing its shape — so a user's own `case` can never be
  mistaken for one, and the two can't drift apart silently (a mismatch would yield an
  uncompilable metamutant with no error pointing back here). The marker is internal node
  metadata, stripped with the rest before rendering.
  """
  def selector_case(subject, clauses),
    do: block_wrap(Meta.put_selector({:case, [], [subject, [do: clauses]]}))

  @doc """
  Destructure a node built by `selector_case/2` into `{:ok, subject, clauses}`, or
  `:error` for anything else — including a `case` of the same shape the emit did not build.
  The inverse of `selector_case/2`.
  """
  def selector_case_parts({:__block__, _bmeta, [{:case, _cmeta, [subject, [do: clauses]]} = c]}) do
    if Meta.selector?(c), do: {:ok, subject, clauses}, else: :error
  end

  def selector_case_parts(_node), do: :error

  # Remove the analyzer's internal annotations before rendering — every `:mutare_*` node-meta
  # key is bookkeeping that must never reach the source. The canonical list (and what each key
  # means) lives in `Mutare.Transform.MetaKeys`, so this scrub can't drift from the stamp sites.
  @internal_meta_keys Mutare.Transform.MetaKeys.all()

  # Equivalent: stripping is belt-and-suspenders — any leftover annotation metadata
  # never reaches the rendered source (Sourceror ignores unknown meta keys).
  # mutare:ignore[pattern_swap] form/meta swap only flips which binding is_list tests
  defp strip_annotations({form, meta, args}) when is_list(meta),
    do: {form, Keyword.drop(meta, @internal_meta_keys), args}

  defp strip_annotations(other), do: other

  # `Mutare.Transform.Resolve` made every `Kernel.|>/2` stage the direct call it is sugar for,
  # in ordinary Elixir, and emission leaves that call wherever it stood — in a clean copy,
  # a selector's branches, a stage with no selector, or a mutant's operand. Foreign syntax
  # was withheld by resolution and already keeps its written pipes. Each is spelled as the
  # pipe it was written as (`WrittenPipe.written/1`), around whatever argument 0 it now
  # holds, so a chain renders as flat as the user's source rather than one level deeper per
  # stage — NOTES "Evaluation is a route's to declare" measured 40 KB nested against 17 KB piped
  # at depth 32. The compiler desugars it again, so nothing depends on this. The `|>` is the
  # user's own (its meta), so it resolves as it did in their source: to `Kernel`, or the stage
  # would not have been rewritten.
  #
  # A generated pin over a selector stays the call's argument: Sourceror renders
  # `^case … end |> stage()`, which reparses as `^(case … end |> stage())`.
  defp written_spelling({_head, meta, [zero | _rest]} = call) when is_list(meta) do
    if generated_pin?(zero), do: call, else: WrittenPipe.written(call) || call
  end

  defp written_spelling(node), do: node

  defp generated_pin?({:^, _meta, [expression]}),
    do: match?({:ok, _subject, _clauses}, selector_case_parts(expression))

  defp generated_pin?(_node), do: false
end
