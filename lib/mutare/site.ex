defmodule Mutare.Site do
  @moduledoc """
  One mutant: a single mutation applied at a single source location.

  One source expression may produce several sites, one for each replacement. Each site records its id, source range, mutator, replacement kind, before/after code, ignore state, and optional variant or advisory note. `Mutare.transform_string/2` returns sites alongside the generated metamutant source.

  `id` is the run's report number. Schema builds also record `runtime_id` as
  `{root_relative_file, local_id}`; standalone transforms leave it `nil`, using
  `id` for selection too. `Mutare.RuntimeId` implements the boundary conversions. The
  public `Mutare.MutationSite` DTO and every reporter retain integer report ids.

  A runner may defer rendering `original_code` and `mutated_code`, leaving them `nil` until the result needs to be displayed. `summary` may hold a cheaper one-line description for live progress. `Mutare.transform_string/2` renders the code fields by default.
  """

  alias Mutare.AST
  alias Mutare.Site.Parenthesize
  alias Mutare.Transform.WrittenPipe

  @type t :: %__MODULE__{
          id: pos_integer(),
          runtime_id: Mutare.RuntimeId.t() | nil,
          file: String.t(),
          line: pos_integer() | nil,
          column: pos_integer() | nil,
          position_end: keyword() | nil,
          range: Sourceror.Range.t() | nil,
          mutator: atom(),
          kind: :in_place | :lifted,
          operation: :replace | :delete,
          ignored: boolean(),
          ignore_reason: String.t() | nil,
          poisoned: boolean(),
          original_form: atom() | nil,
          mutated_form: atom() | nil,
          original_code: String.t() | nil,
          mutated_code: String.t() | nil,
          summary: String.t() | nil,
          variant: [String.t()],
          note: String.t() | nil,
          block_macro: {atom(), non_neg_integer()} | nil
        }

  defstruct [
    :id,
    # nil for standalone transforms; schema builds carry {file namespace, local id}.
    :runtime_id,
    :file,
    :line,
    :column,
    # Where the span that starts at `line`/`column` ends (`[line:, column:]`, the column
    # exclusive, as in `range`): the two together are where the mutant *is*, the region a
    # finding marks. That is `range` itself except for a site keyed inside its range — a
    # whole-pipe mutant's is its stage.
    :position_end,
    :range,
    :mutator,
    :kind,
    :original_form,
    :mutated_form,
    :original_code,
    :mutated_code,
    # The cheap `Macro.to_string`-rendered `mutator  orig → mutated` one-liner for the live
    # in-flight activity line, or `nil` when not requested via `summary?`.
    :summary,
    # The mutator-declared **variant label(s)** of this mutation (downcased), or `[]` when the
    # producing mutator did not opt in (no `c:Mutare.Mutator.variants/0` vocabulary) or this
    # mutation has no label (a delete site, or an unlabeled mutant). A list because one mutant may
    # belong to several kinds (`Mutare.Mutators.IntegerLiteral`'s deduped `1 - 1`/`0` is both `pred` and
    # `zero`), and a qualified `# mutare:ignore[family:label]` filter matches if *any* of these
    # labels equals its token — declared by the mutator, *not* derived from the rendered AST (so
    # `relational:>` names the `>` swap, `return_value:empty` the empty constant). Set by
    # `Mutare.Mutator.Dispatch.variant/3` — the label the producing mutator tagged on its
    # `%Mutare.Mutator.Mutation{}`, else derived via `c:Mutare.Mutator.variant/2`.
    variant: [],
    operation: :replace,
    ignored: false,
    ignore_reason: nil,
    poisoned: false,
    # An optional advisory note recorded with the mutation and surfaced in the report
    # (e.g. a hosting mutator flagging "kill may require NULL/boundary data"). Distinct from
    # `ignore_reason` (which suppresses the mutant): a noted mutant is live and scored, the note
    # is just extra signal for a survivor. Set via `in_place/7`; `nil` for an ordinary mutation.
    note: nil,
    # The `{name, nid}` identity of the *unknown* module-level block macro
    # invocation whose `do` body this mutation lives in, or `nil`. The transform
    # mutates such a body on the guess that the DSL unquotes it into a function, but
    # the injected selector `case` may be illegal in the DSL and poison the single
    # build. The tag lets poison recovery skip the *whole* block at once
    # (`Mutare.Runner`) — the runtime-stable equivalent of routing it `:raw` —
    # instead of dropping one mutant at a time and re-hitting the next selector. The
    # `nid` (the block-macro statement node's stable DFS identity) makes it
    # **per-invocation**: a poison in `guarded :guard do …` must not suppress a
    # sibling `guarded :body do …` of the same macro that expands differently. A
    # *registered* macro is left untagged: the user's `:call_routes` routing is honoured,
    # never auto-skipped.
    block_macro: nil
  ]

  # === construction ==========================================================
  #
  # Named constructors own the struct's shape — how each field is derived from
  # the mutation (op extraction, code rendering, location). `Mutare.Transform`
  # decides *which* one to call from a node's position; it never stuffs fields.

  @doc """
  Builds a site for a node replacement delivered by an in-place selector.

  `range` identifies the original node. The recorded family name comes from
  `mutator`.

  Options:

    * `:note` — advisory text shown in reports
    * `:position` — the span inside `range` to key the site at, when that is not `range`
      itself
    * `:variant` — one or more ignore labels; when absent, the mutator callback
      derives the variant
    * `:classified` — the `{original, mutated}` pair that callback derives it from, when that
      is not the reported pair
    * `:render?` — render `original_code` and `mutated_code` immediately; defaults
      to `true`
    * `:summary?` — build the lightweight live-progress summary; defaults to
      `false`
  """
  @spec in_place(
          pos_integer(),
          String.t(),
          Sourceror.Range.t(),
          Macro.t(),
          Macro.t(),
          Mutare.Mutator.Spec.t(),
          keyword()
        ) :: t()
  def in_place(id, file, range, original_node, mutated_node, mutator, opts \\ []),
    do: replace(id, file, range, original_node, mutated_node, mutator, :in_place, opts)

  @doc """
  Builds a site for a node replacement delivered through function lifting.

  Lifted delivery is used where an in-place selector is not legal, including guards
  and clause-head patterns. The site records `kind: :lifted`. Options are the same
  as for `in_place/7`.
  """
  @spec lifted_replace(
          pos_integer(),
          String.t(),
          Sourceror.Range.t(),
          Macro.t(),
          Macro.t(),
          Mutare.Mutator.Spec.t(),
          keyword()
        ) :: t()
  def lifted_replace(id, file, range, original_node, mutated_node, mutator, opts \\ []),
    do: replace(id, file, range, original_node, mutated_node, mutator, :lifted, opts)

  # The id/file/location fields every constructor sets identically from the mutant id, source file,
  # and Sourceror range. Extracted so a change to how a location is read (the `range` shape, a new
  # location field) touches one place, not every constructor; each constructor fills the rest with
  # the struct-update syntax.
  defp base_site(id, file, range) do
    %__MODULE__{
      id: id,
      file: file,
      range: range
    }
    |> keyed_at(range)
  end

  # The span a site is keyed at: its range, unless a narrower one is given. A pipe stage's
  # mutant that patches the whole pipe is located at the stage — its start for
  # `# mutare:ignore` and `--line`, its whole span for a reporter that marks a region.
  defp keyed_at(site, nil), do: site

  defp keyed_at(site, %{start: start, end: finish}),
    do: %{site | line: start[:line], column: start[:column], position_end: finish}

  @doc """
  Builds a lifted deletion site for a function clause.

  The site is recorded under the `clause_drop` family. `:render?` defaults to
  `true`; `:summary?` defaults to `false`.
  """
  @spec clause_drop(pos_integer(), String.t(), Sourceror.Range.t(), Macro.t(), keyword()) :: t()
  def clause_drop(id, file, range, clause_node, opts \\ []) do
    delete_site(id, file, range, clause_node, :clause_drop, :lifted, opts)
  end

  @doc """
  Builds an in-place deletion site for a `rescue` clause.

  `mutator` supplies the recorded family name. The deleted clause has no mutated
  AST or replacement code.
  """
  @spec in_place_drop(
          pos_integer(),
          String.t(),
          Sourceror.Range.t(),
          Macro.t(),
          Mutare.Mutator.Spec.t(),
          keyword()
        ) :: t()
  def in_place_drop(id, file, range, clause_node, mutator, opts \\ []) do
    delete_site(
      id,
      file,
      range,
      clause_node,
      mutator.name,
      :in_place,
      Keyword.put(
        opts,
        :variant,
        Mutare.Mutator.Dispatch.variant(mutator, :delete, opts[:variant])
      )
    )
    |> keyed_at(opts[:position])
  end

  # The shared body of the two delete-site constructors (`clause_drop/4`, `in_place_drop/5`):
  # a `:delete` mutation removes the whole clause, so there is no mutated node, op, or code — the
  # constructors differ only in `mutator` and `kind`. One home so a change to how a delete site is
  # built (a new field, the `clause_code/1` rendering) lands once. `opts` carries the two render
  # flags (`:render?` for the `Sourceror` `original_code`, `:summary?` for the `Macro` summary), and
  # an optional already-normalized `:variant`/`:note` an attribution drop threads through (a plain
  # clause/rescue drop passes neither, keeping the pre-attribution `variant: []`, `note: nil`).
  defp delete_site(id, file, range, clause_node, mutator_name, kind, opts) do
    %{
      base_site(id, file, range)
      | mutator: mutator_name,
        kind: kind,
        operation: :delete,
        original_form: nil,
        mutated_form: nil,
        original_code: clause_code(clause_node, Keyword.get(opts, :render?, true), range),
        mutated_code: "",
        note: opts[:note],
        variant: Keyword.get(opts, :variant, []),
        summary: delete_summary(mutator_name, clause_node, Keyword.get(opts, :summary?, false))
    }
  end

  # The `original_code` renderer shared by both delete-site constructors
  # (`clause_drop/4`, `in_place_drop/5`), via `code_renderer/1` (Sourceror, minus the comments
  # the clause's nodes carry — see `Mutare.AST.strip_comments/1`). Lazy mode (`render?` false)
  # records no diff text — the scan defers it, and the report re-derives it for the few sites it
  # actually shows (see `Mutare.Runner.Hydrate`).
  defp clause_code(_node, false, _range), do: nil
  defp clause_code(node, true, range), do: clause_form(node, code_renderer(range))

  # The `Sourceror` renderer for a site's code fields, chosen by the site's range. `Sourceror`
  # re-flows a fragment at the formatter's 98 columns, measured from column 0 — it can't see the
  # column the report will splice it at — so a long *single-line* original would come back
  # wrapped while the diff's `-` side (source bytes, `Mutare.Report.patch/2`) stays one line, and
  # the reader hunts for the changed token across a re-flow. A one-line range renders unbounded:
  # `:infinity` drops only fits-based breaks (operator chains, call arguments); forced ones
  # (`do`/`end`, clauses) still break. A multi-line range keeps the default — Sourceror can't
  # reproduce the original's operator-chain breaks at any width, so neither choice is exact
  # there, and the default at least matches how the source was formatted.
  #
  # Every renderer spells a call written as a pipe as that pipe again
  # (`Mutare.Transform.WrittenPipe`): a Site shows the user's source, whichever constructor
  # built it and however deep in the node the call sits.
  defp code_renderer(range) do
    if range.start[:line] == range.end[:line],
      do: &(&1 |> WrittenPipe.resugar() |> AST.to_string(line_length: :infinity)),
      else: &(&1 |> WrittenPipe.resugar() |> AST.to_string())
  end

  # Render a clause-shaped node to a one-line source fragment with the given `renderer`
  # (`Sourceror.to_string/1` for the report diff, `Macro.to_string/1` for the live summary). A
  # `rescue` clause is a bare `->` node, which both renderers print in call form (`->(head, body)`);
  # render it in arrow syntax (`head -> body`) instead. A bare keyword *pair* (`select: 2`, an
  # attributed clause drop — see `keyword_pair/1`) renders in tuple form (`{:select, 2}`) for the
  # same reason; render the `key: value` shorthand. Anything else — a dropped `def`/`defp` function
  # clause included — falls back to the plain rendering. (The `-`/`+` diff reads source lines by
  # range, so it is unaffected either way.)
  defp clause_form({:->, _meta, [[head], body]}, renderer),
    do: "#{renderer.(head)} -> #{renderer.(body)}"

  defp clause_form(node, renderer) do
    case keyword_pair(node) do
      {:ok, key, value} -> keyword_pair_code(key, value, renderer)
      :error -> renderer.(node)
    end
  end

  # The live-summary builders (`summary?` true) — the cheap `Macro`-rendered counterparts of
  # `describe/1`, gated to `nil` when not requested. A replacement shows `mutator  orig → mutated`;
  # a delete shows `mutator  (drop) <clause>`.
  defp replace_summary(_mutator, _orig, _mutated, false), do: nil

  defp replace_summary(mutator, orig, mutated, true),
    do: "#{mutator}  #{one_line(macro(orig))} → #{one_line(macro(mutated))}"

  defp delete_summary(_mutator, _clause, false), do: nil

  defp delete_summary(mutator, clause, true),
    do: "#{mutator}  (drop) #{one_line(macro(clause))}"

  # Render a node to source via `Macro.to_string/1` for the live summary — far cheaper than
  # `Sourceror.to_string/1` and fine for an ephemeral one-liner (it normalises formatting, which
  # the report/JSON/SARIF can't tolerate but a spinner line can). Shares `clause_form/2` with
  # `clause_code/2` so the `->`/keyword-pair shape handling can't drift between the two. Comments
  # are stripped as `AST.to_string/2` strips them: `Macro.to_string/1` on Elixir main renders a
  # node's `:leading_comments`, which would put a dropped clause's preceding comment in its summary.
  defp macro(node) do
    clause_form(node, &(&1 |> AST.strip_comments() |> WrittenPipe.resugar() |> Macro.to_string()))
  end

  # A Sourceror keyword pair: a two-tuple whose key node carries `format: :keyword`.
  # This is the shape an attributed whole-clause replace/delete takes. Render it as
  # `key: value`; otherwise Sourceror/Macro see a bare two-tuple outside a keyword list
  # and print tuple syntax (`{:key, value}`), which is not the source fragment the report patches.
  defp keyword_pair({key, value}) do
    if keyword_key?(key), do: {:ok, key, value}, else: :error
  end

  defp keyword_pair(_node), do: :error

  defp keyword_pair_code(key, value, renderer),
    do: "#{keyword_key_code(key, renderer)} #{renderer.(value)}"

  # Render a keyword *key* node (`keyword_key?/1`) in `key:` form — the one home for it, shared by
  # the keyword-pair renderer above and a replaced key's own code (`render_code/4`): `Sourceror`
  # renders the bare atom node as `:trim`, which spliced over the `trim:` span the site's range
  # covers would yield invalid `:mutare true`.
  defp keyword_key_code({:__block__, _meta, [atom]}, _renderer) when is_atom(atom),
    do: Macro.inspect_atom(:key, atom)

  # An interpolated atom key renders as the value form (`:"k#{x}"`); move the leading
  # colon to the end to recover keyword syntax (`"k#{x}":`).
  defp keyword_key_code({{:., _, [:erlang, :binary_to_atom]}, _meta, _args} = node, renderer) do
    ":" <> content = renderer.(node)
    content <> ":"
  end

  @doc """
  Builds an in-place site for a return-expression replacement.

  The recorded family name comes from `mutator`. `:render?` controls immediate
  source rendering and defaults to `true`; `:summary?` controls the live-progress
  summary and defaults to `false`.
  """
  @spec return_value(
          pos_integer(),
          String.t(),
          Sourceror.Range.t(),
          Macro.t(),
          Macro.t(),
          Mutare.Mutator.Spec.t(),
          keyword()
        ) :: t()
  def return_value(id, file, range, original_node, mutated_node, mutator, opts \\ []) do
    render? = Keyword.get(opts, :render?, true)
    summary? = Keyword.get(opts, :summary?, false)

    %{
      base_site(id, file, range)
      | mutator: mutator.name,
        kind: :in_place,
        operation: :replace,
        original_form: nil,
        mutated_form: nil,
        original_code: maybe_render(original_node, render?, range),
        mutated_code:
          mutated_node
          |> maybe_render(render?, range)
          |> Parenthesize.in_position(original_node, mutated_node),
        summary: replace_summary(mutator.name, original_node, mutated_node, summary?),
        variant: Mutare.Mutator.Dispatch.variant(mutator, {:replace, original_node, mutated_node})
    }
  end

  # Render a node to source, or `nil` in lazy mode (`render?` false). The single gate the
  # node-rendering constructors share so deferral is one decision, not three.
  defp maybe_render(_node, false, _range), do: nil
  defp maybe_render(node, true, range), do: render_source_code(node, code_renderer(range))

  # The one body behind the replace-site constructors — in-place and lifted sites differ only in
  # `kind`: both are a node replacement recorded with the original/mutated nodes, their AST
  # *forms* (the node's head tag — `:+`/`:==` for an operator swap, `:__block__` for a literal),
  # rendered code, and the optional `:note`/`:variant` the delivery layer threads through.
  defp replace(id, file, range, original_node, mutated_node, mutator, kind, opts) do
    variant = opts[:variant]
    {classified, classified_as} = opts[:classified] || {original_node, mutated_node}
    render? = Keyword.get(opts, :render?, true)
    summary? = Keyword.get(opts, :summary?, false)

    # When the mutated node is a *keyword-list key* (`trim:`), its recorded `range`
    # spans the `name:` source — colon included — so the report's textual patch must
    # render it in keyword form too. `Sourceror.to_string/1` of the bare atom node
    # gives `:trim`, which spliced over that span yields invalid `:mutare true`; the
    # decision is read from the *original* node, since a mutated atom carries fresh,
    # format-less meta. (`true`/`false`/`nil` keys included — they are atoms too.)
    keyword_key? = keyword_key?(original_node)
    renderer = code_renderer(range)

    %{
      (id
       |> base_site(file, range)
       |> keyed_at(opts[:position]))
      | mutator: mutator.name,
        kind: kind,
        original_form: node_form(original_node),
        mutated_form: node_form(mutated_node),
        original_code: render_code(original_node, keyword_key?, render?, renderer),
        mutated_code:
          mutated_node
          |> render_code(keyword_key?, render?, renderer)
          |> Parenthesize.in_position(original_node, mutated_node),
        summary: replace_summary(mutator.name, original_node, mutated_node, summary?),
        note: opts[:note],
        variant:
          Mutare.Mutator.Dispatch.variant(mutator, {:replace, classified, classified_as}, variant)
    }
  end

  # The AST *form* (head tag) of a replaced node — `:+`/`:==` for an operator, `:__block__` for a
  # literal. A `mutate/2` in-place original/mutated is normally a 3-tuple, but a whole-node
  # rewrite's `:attribution` clause (`Mutare.Mutator.Mutation.at/2`) may be a bare keyword-list
  # value (`[asc: p.title]`) or other non-tuple node; it has no head tag, so record `nil` rather
  # than crash on `elem/2`.
  # A remote form can contain a runtime receiver with routed calls of its own. Their lexical
  # environments belong only to analysis, never to the retained report or its identity.
  defp node_form(node) when is_tuple(node),
    do: node |> elem(0) |> Mutare.Transform.Meta.Lifecycle.release_analysis()

  defp node_form(_node), do: nil

  defp keyword_key?({:__block__, meta, [atom]}) when is_atom(atom), do: meta[:format] == :keyword

  # An interpolated quoted-atom key (`"k#{x}": v`) — the same keyword shorthand, parsed as an
  # `:erlang.binary_to_atom` call (the `:delimiter` marks genuine atom syntax; its range is
  # colon-corrected in `Mutare.Transform.NodeRange`).
  defp keyword_key?({{:., _, [:erlang, :binary_to_atom]}, meta, _args}),
    do: meta[:format] == :keyword and Keyword.has_key?(meta, :delimiter)

  defp keyword_key?(_node), do: false

  defp render_code(_node, _keyword_key?, false, _renderer), do: nil
  defp render_code(node, true, true, renderer), do: keyword_key_code(node, renderer)
  defp render_code(node, false, true, renderer), do: render_source_code(node, renderer)

  # `renderer` is an `AST.to_string` closure (`code_renderer/1`), not `Sourceror.to_string/1`
  # directly: the node's subtree carries the comments Sourceror parked on it (a trailing
  # `# mutare:ignore` on the leftmost leaf of its line), and the mutated node inherits them via
  # the reused operands. The code fields are the source *at the site* — and the report splices
  # `mutated_code` over the range, so a comment here would land in the diff twice.
  defp render_source_code(node, renderer) do
    case keyword_pair(node) do
      {:ok, key, value} -> keyword_pair_code(key, value, renderer)
      :error -> renderer.(node)
    end
  end

  @doc """
  Returns where a site is, as `file:line:column` — the compiler's diagnostic form, so an
  editor or terminal can jump to it. The column tells apart two mutants a line's repeated
  text would otherwise describe identically. A site with no column reads as `file:line`.

      iex> Mutare.Site.location(%Mutare.Site{file: "lib/x.ex", line: 42, column: 7})
      "lib/x.ex:42:7"

      iex> Mutare.Site.location(%Mutare.Site{file: "lib/x.ex", line: 42})
      "lib/x.ex:42"
  """
  @spec location(t()) :: String.t()
  def location(%__MODULE__{file: file} = site), do: "#{file}:#{position(site)}"

  @doc """
  Returns a site's `line:column` within its file, or `line` when it has no column.

      iex> Mutare.Site.position(%Mutare.Site{line: 42, column: 7})
      "42:7"
  """
  @spec position(t()) :: String.t()
  def position(%__MODULE__{line: line, column: column}) when is_integer(column),
    do: "#{line}:#{column}"

  def position(%__MODULE__{line: line}), do: "#{line}"

  @doc """
  Returns the span a site is positioned at: from its `line` and `column` to its
  `position_end`. `position/1` prints where it starts.

  A reporter that marks where a finding *is* reads this; one that splices `mutated_code` reads
  `range`. The two are one span except for a site whose replacement covers more than it
  changes: removing a pipe stage rewrites the whole pipe and is positioned at the stage.
  An insertion starts and ends at the same point.

      iex> site = %Mutare.Site{line: 5, column: 8, position_end: [line: 5, column: 19]}
      iex> Mutare.Site.position_range(site)
      %Sourceror.Range{start: [line: 5, column: 8], end: [line: 5, column: 19]}
  """
  @spec position_range(t()) :: Sourceror.Range.t()
  def position_range(%__MODULE__{line: line, column: column, position_end: [_ | _] = finish})
      when is_integer(line) and is_integer(column),
      do: Sourceror.Range.new([line: line, column: column], finish)

  @doc """
  Returns a one-line description of a site.

      iex> Mutare.Site.describe(%Mutare.Site{
      ...>   mutator: :relational,
      ...>   operation: :replace,
      ...>   original_code: "a >= b",
      ...>   mutated_code: "a > b"
      ...> })
      "relational  a >= b → a > b"

      iex> Mutare.Site.describe(%Mutare.Site{
      ...>   mutator: :clause_drop,
      ...>   operation: :delete,
      ...>   original_code: "def f(_), do: :ok"
      ...> })
      "clause_drop  (drop) def f(_), do: :ok"
  """
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{operation: :delete} = site) do
    "#{site.mutator}  (drop) #{one_line(site.original_code)}"
  end

  def describe(%__MODULE__{} = site) do
    "#{site.mutator}  #{one_line(site.original_code)} → #{one_line(site.mutated_code)}"
  end

  @doc """
  Returns the live-progress description for a site.

  Uses the lightweight `summary` when present and otherwise falls back to
  `describe/1`.
  """
  @spec summary_line(t()) :: String.t()
  def summary_line(%__MODULE__{summary: nil} = site), do: describe(site)
  def summary_line(%__MODULE__{summary: summary}), do: summary

  # Sourceror renders a multi-line node (a dropped `case` clause, a wrapped tuple,
  # a multi-line return) as multi-line code. `describe/1` promises a *one*-liner —
  # and its consumers depend on it: the live status block counts list elements, not
  # physical rows, so an embedded newline in the in-flight activity line would
  # under-erase and leave stale rows on screen; a SARIF message wants one line too.
  # Collapse each newline (plus the indentation around it) to a single space; spaces
  # *within* a line (e.g. inside a string literal) are left intact. The raw
  # `original_code`/`mutated_code` fields stay multi-line for the diff/JSON reports.
  # `nil` (a deferred, un-hydrated site reached via `describe/1`) collapses to "" rather
  # than raising — the summary path is what such a site should use, but `describe/1` stays
  # total so a stray call can never crash the reporter that owns the terminal.
  defp one_line(nil), do: ""

  defp one_line(code) do
    code |> String.replace(~r/\s*\n\s*/, " ") |> String.trim()
  end
end
