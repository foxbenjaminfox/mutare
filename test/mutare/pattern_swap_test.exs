defmodule Mutare.Mutators.PatternSwapTest do
  use ExUnit.Case, async: true
  use PropCheck

  import ExUnit.CaptureLog

  alias Mutare.Mutators.PatternSwap

  # The notice tests transform outside `Mutare.Test`'s helpers.
  setup {Mutare.Test, :isolate_selector}

  # Render each mutated head-arg list back as `f(...)` so assertions read like source.
  defp swaps(args_src, opts \\ []) do
    {:def, _meta, [call | _rest]} = Sourceror.parse_string!("def f(#{args_src}), do: nil")
    {name, meta, args} = call

    args
    |> mutations(opts)
    |> Enum.map(&Sourceror.to_string({name, meta, &1}))
  end

  # The callback as dispatch calls it for a `{:pattern_swap, opts}` entry.
  defp mutations(args, opts) do
    context = %{opts: opts, config: PatternSwap.init(opts), behaviours: MapSet.new()}
    PatternSwap.pattern_mutations(args, MapSet.new(), context)
  end

  defp names(count), do: Enum.map(1..count//1, &"v#{&1}")

  test "does not implement mutate/1 — it is a structural mutator, not node-level" do
    refute function_exported?(PatternSwap, :mutate, 1)
    assert PatternSwap.name() == :pattern_swap
  end

  describe "distance" do
    test "the default reaches ten siblings: every pair of eleven, all but the ends of twelve" do
      eleven = Enum.join(names(11), ", ")
      twelve = Enum.join(names(12), ", ")

      assert length(swaps("{#{eleven}}")) == 55
      assert length(swaps("{#{twelve}}")) == 65

      ends_swapped = "f({v12, #{Enum.join(Enum.slice(names(12), 1..10), ", ")}, v1})"
      refute ends_swapped in swaps("{#{twelve}}")
      assert ends_swapped in swaps("{#{twelve}}", max_distance: :infinity)
    end

    test "max_distance: 1 swaps neighbours only" do
      assert swaps("{x, y, z}", max_distance: 1) == ["f({y, x, z})", "f({x, z, y})"]
    end

    test "max_distance: :infinity swaps every pair" do
      assert length(swaps("{#{Enum.join(names(30), ", ")}}", max_distance: :infinity)) == 435
    end

    test "distance counts swappable siblings, not what sits between them" do
      assert swaps("{a, 1, _, {2, 3}, b}", max_distance: 1) == ["f({b, 1, _, {2, 3}, a})"]
      assert swaps("<<a, ?-, ?-, b>>", max_distance: 1) == ["f(<<b, ?-, ?-, a>>)"]
    end

    test "a same-named sibling takes a place without swapping" do
      # `x` and its repeat are one place apart and never swap; `y` is two places from the
      # first `x`, out of reach, and one from the second.
      assert swaps("{x, x, y}", max_distance: 1) == ["f({x, y, x})"]
    end

    test "bounds every kind of container alike" do
      for pattern <- [
            "{a, b, c}",
            "[a, b, c]",
            "[a, b, c | _]",
            "%{k1: a, k2: b, k3: c}",
            "[k1: a, k2: b, k3: c]",
            "<<a, b, c>>"
          ] do
        assert length(swaps(pattern)) == 3
        assert length(swaps(pattern, max_distance: 1)) == 2
      end
    end

    test "a nested container is bounded by its own siblings" do
      assert swaps("{x, {a, b, c}}", max_distance: 1) ==
               ["f({x, {b, a, c}})", "f({x, {a, c, b}})"]
    end

    test "rejects a distance that is not a positive integer or :infinity" do
      for bad <- [0, -1, 1.5, :all, nil] do
        assert_raise ArgumentError,
                     ~r/:max_distance must be a positive integer or :infinity/,
                     fn ->
                       PatternSwap.init(max_distance: bad)
                     end
      end
    end

    test "rejects unknown options at resolution" do
      assert_raise ArgumentError, ~r/unknown pattern_swap options: \[:distance\]/, fn ->
        Mutare.Mutators.resolve([{:pattern_swap, distance: 3}])
      end

      assert_raise ArgumentError, ~r/must be a keyword list/, fn ->
        Mutare.Mutators.resolve([{:pattern_swap, :infinity}])
      end
    end
  end

  # A container's elements: fresh variables, repeats of one name, and what never swaps.
  defp element do
    frequency([
      {6, :fresh},
      {2, :repeat},
      {1, :literal},
      {1, :underscore}
    ])
  end

  defp distance, do: oneof([:infinity, integer(1, 14)])

  defp element_sources(kinds) do
    kinds
    |> Enum.with_index()
    |> Enum.map(fn
      {:fresh, index} -> "v#{index}"
      {:repeat, _index} -> "same"
      {:literal, index} -> Integer.to_string(index)
      {:underscore, _index} -> "_"
    end)
  end

  defp tuple_args(sources) do
    {:def, _meta, [{:f, _, args} | _rest]} =
      Sourceror.parse_string!("def f({#{Enum.join(sources, ", ")}}), do: nil")

    args
  end

  # The pair of element positions a variant exchanged: the two whose variable changed, each
  # now holding the other's. Everything else must be where it was written.
  defp exchanged([original], [variant]) do
    before = original |> tuple_node() |> Enum.map(&variable/1)
    now = variant |> tuple_node() |> Enum.map(&variable/1)

    [i, j] =
      for {{was, is}, index} <- Enum.with_index(Enum.zip(before, now)), was != is, do: index

    assert Enum.at(now, i) == Enum.at(before, j)
    assert Enum.at(now, j) == Enum.at(before, i)
    {i, j}
  end

  defp variable({name, _meta, context}) when is_atom(name) and is_atom(context), do: name
  defp variable(_other), do: nil

  # A tuple pattern's elements. Sourceror keeps a 2-tuple literal unwrapped.
  defp tuple_node({:{}, _meta, elements}), do: elements
  defp tuple_node({:__block__, _meta, [{a, b}]}), do: [a, b]
  defp tuple_node({a, b}), do: [a, b]

  # The definition, by index arithmetic: positions `p < q` among the swappable elements,
  # differently named and at most `max_distance` apart.
  defp expected_pairs(sources, max_distance) do
    swappable =
      for {source, index} <- Enum.with_index(sources), source =~ ~r/^[a-z]/, do: {index, source}

    for {{i, a}, p} <- Enum.with_index(swappable),
        {{j, b}, q} <- Enum.with_index(swappable),
        p < q,
        max_distance == :infinity or q - p <= max_distance,
        a != b,
        do: {i, j}
  end

  describe "the pairs generated" do
    property "are those within the distance, counted among swappable siblings", numtests: 200 do
      forall {kinds, max_distance} <- {list(element()), distance()} do
        sources = element_sources(kinds)

        args = tuple_args(sources)

        generated =
          args
          |> mutations(max_distance: max_distance)
          |> Enum.map(&exchanged(args, &1))

        generated == expected_pairs(sources, max_distance)
      end
    end

    property "appending an element adds swaps and removes none", numtests: 200 do
      forall {kinds, last, max_distance} <- {non_empty(list(element())), element(), distance()} do
        sources = element_sources(kinds ++ [last])
        shorter = Enum.drop(sources, -1)

        pairs = fn sources ->
          args = tuple_args(sources)
          args |> mutations(max_distance: max_distance) |> MapSet.new(&exchanged(args, &1))
        end

        MapSet.subset?(pairs.(shorter), pairs.(sources))
      end
    end

    property "number min(all pairs, d·n − d(d+1)/2) for n distinct variables", numtests: 100 do
      forall {count, max_distance} <- {integer(0, 40), integer(1, 14)} do
        all = div(count * (count - 1), 2)
        bounded = max_distance * count - div(max_distance * (max_distance + 1), 2)
        expected = if count > max_distance, do: min(all, bounded), else: all

        generated = count |> names() |> tuple_args() |> mutations(max_distance: max_distance)
        length(generated) == expected
      end
    end
  end

  describe "the notice of withheld pairs" do
    defp scan_log(file, pattern, mutators \\ [:pattern_swap], opts \\ []) do
      source = "defmodule M do\n  def f(#{pattern}), do: :ok\nend\n"

      capture_log(fn ->
        Mutare.Transform.transform_string_with_sites(
          source,
          [file: file, mutators: mutators] ++ opts
        )
      end)
    end

    defp wide(count), do: "{#{Enum.join(names(count), ", ")}}"

    defp notices(log, file), do: log |> String.split(file <> ":") |> length() |> Kernel.-(1)

    test "names the file and line, the counts, and the setting that generates the rest" do
      log = scan_log("notice_wide.ex", wide(12))

      assert notices(log, "notice_wide.ex") == 1
      assert log =~ "notice_wide.ex:2: pattern_swap exchanged only variables at most 10 places"
      assert log =~ "65 of the 66 swaps among the 12 variables"
      assert log =~ "{:pattern_swap, max_distance: :infinity}"
    end

    test "says nothing where every pair was generated" do
      assert notices(scan_log("notice_narrow.ex", wide(11)), "notice_narrow.ex") == 0
      # Twelve siblings, but the one pair out of reach is a repeated name, which never swaps.
      repeated = "{same, #{Enum.join(names(10), ", ")}, same}"
      assert notices(scan_log("notice_repeat.ex", repeated), "notice_repeat.ex") == 0
    end

    test "a configured distance is silent, the default's own value included" do
      for {distance, index} <- Enum.with_index([:infinity, 10, 3]) do
        file = "notice_configured_#{index}.ex"
        log = scan_log(file, wide(12), [{:pattern_swap, max_distance: distance}])
        assert notices(log, file) == 0
      end
    end

    test "says nothing of a pattern the family is told to ignore" do
      silent = [
        {"# mutare:ignore-file\ndefmodule M do\n  def f(#{wide(12)}), do: :ok\nend\n", "file"},
        {"defmodule M do\n  # mutare:ignore\n  def f(#{wide(12)}), do: :ok\nend\n", "line"},
        {"defmodule M do\n  def f(#{wide(12)}), do: :ok # mutare:ignore[pattern_swap]\nend\n",
         "family"},
        {"defmodule M do\n  # mutare:ignore-start generated\n  def f(#{wide(12)}), do: :ok\n" <>
           "  # mutare:ignore-end\nend\n", "region"}
      ]

      for {source, label} <- silent do
        file = "notice_ignored_#{label}.ex"

        log =
          capture_log(fn ->
            Mutare.Transform.transform_string_with_sites(source,
              file: file,
              mutators: [:pattern_swap]
            )
          end)

        assert notices(log, file) == 0, log
      end

      # A directive for another family leaves this one's pattern, and its notice, alone.
      other = "defmodule M do\n  def f(#{wide(12)}), do: :ok # mutare:ignore[integer]\nend\n"

      log =
        capture_log(fn ->
          Mutare.Transform.transform_string_with_sites(other,
            file: "notice_ignored_other.ex",
            mutators: [:pattern_swap, :integer]
          )
        end)

      assert notices(log, "notice_ignored_other.ex") == 1
    end

    test "names the family as the instance is named" do
      log = scan_log("notice_renamed.ex", wide(12), [{:pattern_swap, as: :swaps}])
      assert log =~ "notice_renamed.ex:2: swaps exchanged only variables"
    end

    test "is printed by the pass that warns and not by one that does not" do
      log = scan_log("notice_quiet.ex", wide(12), [:pattern_swap], warnings: false)
      assert notices(log, "notice_quiet.ex") == 0
    end

    test "is printed once per container, whichever way the pattern is delivered" do
      for {{body, line}, index} <-
            Enum.with_index([
              {"case x do\n      #{wide(12)} -> :ok\n    end", 4},
              {"fn #{wide(12)} -> :ok end", 3},
              {"#{wide(12)} = x\n    :ok", 3},
              {"receive do\n      #{wide(12)} -> :ok\n    end", 4}
            ]) do
        file = "notice_delivery_#{index}.ex"
        source = "defmodule M do\n  def f(x) do\n    #{body}\n  end\nend\n"

        log =
          capture_log(fn ->
            Mutare.Transform.transform_string_with_sites(source,
              file: file,
              mutators: [:pattern_swap]
            )
          end)

        assert notices(log, file) == 1, "#{body}\n#{log}"
        assert log =~ "#{file}:#{line}: pattern_swap"
      end
    end
  end

  describe "containers" do
    test "swaps the two variables of a 2-tuple" do
      assert swaps("{x, y}") == ["f({y, x})"]
    end

    test "swaps every distinct pair of a 3-tuple" do
      assert swaps("{x, y, z}") == ["f({y, x, z})", "f({z, y, x})", "f({x, z, y})"]
    end

    test "swaps list elements" do
      assert swaps("[a, b]") == ["f([b, a])"]
    end

    test "swaps non-adjacent variables across an intervening literal" do
      assert swaps("{a, 1, b}") == ["f({b, 1, a})"]
      assert swaps("[a, 1, b]") == ["f([b, 1, a])"]
    end

    test "treats every element before a cons tail as a swap sibling, tail fixed" do
      # `[a, b, c | _]` parses with `c` inside the `{:|, …}` node; all three proper
      # elements are still symmetric, while the `_` tail stays pinned.
      assert swaps("[a, b, c | _]") == [
               "f([b, a, c | _])",
               "f([c, b, a | _])",
               "f([a, c, b | _])"
             ]
    end

    test "a cons tail variable is not swapped with the head elements" do
      # In `[a, b | c]` the `c` *is* the tail (binds the remainder), so only a/b swap.
      assert swaps("[a, b | c]") == ["f([b, a | c])"]
      assert swaps("[a, b | rest]") == ["f([b, a | rest])"]
    end

    test "a cons list with a single proper element has nothing to swap" do
      assert swaps("[h | t]") == []
    end

    test "swaps map values, keeping keys fixed" do
      assert swaps("%{lat: la, lng: ln}") == ["f(%{lat: ln, lng: la})"]
    end

    # A keyword list renders bracket-less as the sole call argument, so `[a: y, b: x]`
    # prints as `f(a: y, b: x)` — same AST.
    test "swaps keyword-list values, keeping labels fixed" do
      assert swaps("[a: x, b: y]") == ["f(a: y, b: x)"]
    end

    test "swaps every distinct keyword-value pair across three entries" do
      assert swaps("[a: x, b: y, c: z]") ==
               ["f(a: y, b: x, c: z)", "f(a: z, b: y, c: x)", "f(a: x, b: z, c: y)"]
    end

    test "does not cross-swap keyword values that are not distinct variables" do
      assert swaps("[a: x, b: x]") == []
      assert swaps("[a: x, b: 1]") == []
    end

    test "swaps within a keyword value without cross-swapping entries" do
      assert swaps("[a: {x, y}, b: z]") == ["f(a: {y, x}, b: z)"]
    end

    # A plain 2-tuple list element is not a keyword entry: it keeps its ordinary
    # element-swap (both members), and its second member is never cross-swapped with
    # another element's as if it were a value.
    test "a list of plain tuples is not treated as keyword pairs" do
      assert swaps("[{x, y}, {a, b}]") == ["f([{y, x}, {a, b}])", "f([{x, y}, {b, a}])"]
    end

    test "swaps the field values of a struct pattern" do
      assert swaps("%Point{x: a, y: b}") == ["f(%Point{x: b, y: a})"]
    end

    test "recurses into a map value's nested container, keeping the key fixed" do
      assert swaps("%{a: {x, y}}") == ["f(%{a: {y, x}})"]
    end
  end

  describe "bitstrings" do
    test "swaps the values of two segments, keeping the specs pinned in place" do
      assert swaps("<<a::integer, b::integer>>") == ["f(<<b::integer, a::integer>>)"]
      assert swaps("<<a::8, b::16>>") == ["f(<<b::8, a::16>>)"]
    end

    test "swaps bare (spec-less) segments" do
      assert swaps("<<a, b>>") == ["f(<<b, a>>)"]
    end

    test "swaps every distinct pair across three segments" do
      assert swaps("<<a::8, b::16, c::8>>") ==
               [
                 "f(<<b::8, a::16, c::8>>)",
                 "f(<<c::8, b::16, a::8>>)",
                 "f(<<a::8, c::16, b::8>>)"
               ]
    end

    test "swaps a bitstring segment value nested inside another container" do
      assert swaps("{<<a::8, b::8>>, c}") == ["f({<<b::8, a::8>>, c})"]
    end

    # A value read as a size elsewhere in the binary must not be relocated — Elixir
    # requires it bound earlier in the same binary, so moving it is a CompileError.
    test "never moves a value that is read as a size" do
      assert swaps("<<n, rest::binary-size(n)>>") == []
    end

    test "swaps other segment values while leaving a size variable in place" do
      assert swaps("<<a::8, n::8, rest::binary-size(n)>>") ==
               ["f(<<rest::8, n::8, a::binary-size(n)>>)"]
    end

    test "does not swap same-named segment values (wildcard's domain) or literals" do
      assert swaps("<<a::8, a::8>>") == []
      assert swaps("<<a::8, 5::8>>") == []
    end
  end

  describe "pins" do
    test "swaps two pinned variables, like plain bindings" do
      assert swaps("{^a, ^b}") == ["f({^b, ^a})"]
      assert swaps("[^a, ^b]") == ["f([^b, ^a])"]
      assert swaps("<<^a::8, ^b::8>>") == ["f(<<^b::8, ^a::8>>)"]
    end

    test "swaps pinned map values, keeping keys fixed" do
      assert swaps("%{k1: ^a, k2: ^b}") == ["f(%{k1: ^b, k2: ^a})"]
    end

    # A pinned *key* with a bound value (`%{^k => v}`, the arrow-form pair) is not a
    # swappable tuple: transposing it yields `%{v => ^k}`, an illegal pattern key
    # ("cannot use variable v as map key"). These occur in `case`/`fn`/`receive` clause
    # patterns — e.g. plug's `case map do %{^level => entries} -> …` — which is where
    # this structural path delivers swaps. Keys stay fixed; only values across pairs swap.
    test "does not transpose a pinned key with its bound value (illegal map key)" do
      assert swaps("%{^k => v}") == []
    end

    test "swaps the values of a pinned-key map, keeping the pinned keys fixed" do
      assert swaps("%{^k1 => a, ^k2 => b}") == ["f(%{^k1 => b, ^k2 => a})"]
    end

    test "swaps a pin with a distinct-named plain binding" do
      assert swaps("{^a, b}") == ["f({b, ^a})"]
    end

    test "swaps pins in all the same shapes as bindings (cons, non-adjacent)" do
      assert swaps("[^a, ^b, ^c | _]") ==
               ["f([^b, ^a, ^c | _])", "f([^c, ^b, ^a | _])", "f([^a, ^c, ^b | _])"]

      assert swaps("{^a, 1, ^b}") == ["f({^b, 1, ^a})"]
    end

    test "does not swap a pin and a plain binding of the same name (a no-op)" do
      assert swaps("{^a, ^a}") == []
      assert swaps("{^a, a}") == []
    end
  end

  describe "scope" do
    test "does not transpose top-level arguments (containers only)" do
      assert swaps("x, y") == []
    end

    test "swaps inside a container but leaves sibling arguments alone" do
      assert swaps("{x, y}, z") == ["f({y, x}, z)"]
    end

    test "recurses into nested containers" do
      assert swaps("{x, {a, b}}") == ["f({x, {b, a}})"]
    end
  end

  describe "no-ops" do
    test "does not swap two occurrences of the same variable" do
      assert swaps("{x, x}") == []
    end

    test "does not swap a variable with a non-variable" do
      assert swaps("{x, 5}") == []
      assert swaps("{x, {1, 2}}") == []
    end

    test "does not swap underscore variables" do
      assert swaps("{x, _}") == []
      assert swaps("{x, _ignored}") == []
    end

    test "a single variable has nothing to swap with" do
      assert swaps("x") == []
      assert swaps("{x}") == []
    end
  end
end
