defmodule Mutare.Transform.BindingsEscapeTest do
  @moduledoc """
  `Bindings.escape/2`: how the names an expression may write leave a selector around it, read
  off a scope stamp. The gate and both exporters take this one answer
  (`binding_export_test.exs` checks what they do with it); here each way out is pinned
  against a stamp written by hand.
  """
  use ExUnit.Case, async: true

  alias Mutare.Transform.{Bindings, Meta}
  alias Mutare.Transform.Bindings.{Escape, Stamp}

  defp stamp(fields) do
    struct!(
      Stamp,
      Keyword.merge(
        [bound: [], conflicts: [], uncertain: [], later: []],
        fields
      )
      |> Map.new(fn
        {:later, :all} -> {:later, :all}
        {field, names} -> {field, MapSet.new(names)}
      end)
    )
  end

  defp parse(source), do: Sourceror.parse_string!(source)

  # `consume(<source>)`, its argument evaluated at the callee's discretion: a match there is
  # a possible write, and no guaranteed binding.
  defp lazy(source),
    do: {:consume, Meta.stamp_routing([], [:lazy_expression]), [parse(source)]}

  defp escape(expression, fields), do: Bindings.escape(stamp(fields), expression)

  test "a name bound on entry that the expression may rebind is incoming" do
    assert %Escape{incoming: [:p], fresh: [], unvouched: []} =
             escape(parse("f(p = 1)"), bound: [:p], later: [:p])
  end

  test "it is incoming whether or not anything reads it after" do
    assert %Escape{incoming: [:p]} = escape(parse("f(p = 1)"), bound: [:p])
  end

  test "it is incoming where only a possible write rebinds it" do
    assert %Escape{incoming: [:p], fresh: [], unvouched: []} =
             escape(lazy("p = 1"), bound: [:p], later: [:p])
  end

  test "a guaranteed binding that is not bound on entry is fresh where something reads it" do
    assert %Escape{incoming: [], fresh: [:p], unvouched: []} =
             escape(parse("f(p = 1)"), later: [:p])
  end

  test "an unread fresh name stays trapped" do
    assert %Escape{incoming: [], fresh: [], unvouched: []} = escape(parse("f(p = 1)"), [])
  end

  test "a name an earlier sibling writes is fresh, not incoming, though bound on entry" do
    assert %Escape{incoming: [], fresh: [:p], unvouched: []} =
             escape(parse("f(p = 1)"), bound: [:p], conflicts: [:p], later: [:p])
  end

  test "a possible write of a name in conflict that is read after is unvouched" do
    assert %Escape{incoming: [], fresh: [], unvouched: [:p]} =
             escape(lazy("p = 1"), bound: [:p], conflicts: [:p], later: [:p])
  end

  test "so is a possible write of an uncertain name" do
    assert %Escape{incoming: [], fresh: [], unvouched: [:p]} =
             escape(lazy("p = 1"), uncertain: [:p], later: [:p])
  end

  test "a guaranteed binding of an uncertain name is fresh: every branch that keeps it binds it" do
    assert %Escape{incoming: [], fresh: [:p], unvouched: []} =
             escape(parse("f(p = 1)"), uncertain: [:p], later: [:p])
  end

  test "a possible write nothing reads after, or of a name nothing doubts, stays trapped" do
    empty = %Escape{incoming: [], fresh: [], unvouched: [], exported: []}

    assert escape(lazy("p = 1"), uncertain: [:p]) == empty
    assert escape(lazy("p = 1"), bound: [:p], conflicts: [:p]) == empty
    assert escape(lazy("p = 1"), later: [:p]) == empty
  end

  test "an unstamped node's scope binds nothing and reads everything: every guaranteed name is fresh" do
    assert %Escape{incoming: [], fresh: [:p, :q], unvouched: []} =
             Bindings.escape(Stamp.unstamped(), parse("f(p = 1, q = 2)"))

    assert Meta.bindings(parse("f(p = 1)")) == Stamp.unstamped()
  end

  test "each name leaves one way, among the others of one expression" do
    expression = {:{}, [], [parse("p = 1"), parse("q = 2"), lazy("r = 3"), parse("s = 4")]}

    assert %Escape{incoming: [:p], fresh: [:q], unvouched: [:r]} =
             escape(expression, bound: [:p], uncertain: [:r], later: [:p, :q, :r])
  end

  test "the incoming and the fresh are exported together, in the order written" do
    expression = {:{}, [], [parse("q = 2"), parse("p = 1"), lazy("r = 3"), parse("s = 4")]}

    assert %Escape{incoming: [:p], fresh: [:q], exported: [:q, :p]} =
             escape(expression, bound: [:p], uncertain: [:r], later: [:p, :q, :r])
  end

  test "incoming names come in the order written, fresh ones in the order bound" do
    assert %Escape{incoming: [:a, :b], fresh: []} =
             escape(parse("a = (b = 1)"), bound: [:a, :b])

    assert %Escape{incoming: [], fresh: [:b, :a]} =
             escape(parse("a = (b = 1)"), later: :all)
  end
end
