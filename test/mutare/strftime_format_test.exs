defmodule Mutare.StrftimeFormatTest do
  # `Mutare.Mutators.StrftimeFormat`: the directive replacements themselves (`mutate/1` over a
  # format), the claim the family rests on (each replacement prints the original's text for
  # some values and other text for others), the positions it reaches through the
  # `:strftime_format` argument mark, and the source patches of its sites.
  use ExUnit.Case, async: true

  import Mutare.Test, only: [diffs_for: 3, diffs_for: 4]
  import Mutare.Test.SourcePatch, only: [assert_patches: 3]

  alias Mutare.Mutators.StrftimeFormat

  @family [StrftimeFormat]

  describe "replacements" do
    test "clock: %H and %I are exchanged" do
      assert {"clock", "%I"} in formats("%H")
      assert {"clock", "%H"} in formats("%I")
    end

    test "field: %m/%d and %M/%S are exchanged" do
      assert {"field", "%d"} in formats("%m")
      assert {"field", "%m"} in formats("%d")
      assert formats("%M") == [{"field", "%S"}]
      assert formats("%S") == [{"field", "%M"}]
    end

    test "padding: the - flag is added to an unflagged directive and removed from a flagged one" do
      for conversion <- ~w(d m H I j) do
        assert {"padding", "%-#{conversion}"} in formats("%#{conversion}")
        assert {"padding", "%#{conversion}"} in formats("%-#{conversion}")
      end
    end

    test "a replaced directive keeps its flag and width" do
      assert formats("%-H") == [{"clock", "%-I"}, {"padding", "%H"}]
      assert formats("%_5d") == [{"field", "%_5m"}]
      assert formats("%03S") == [{"field", "%03M"}]
    end

    test "padding is offered only between the unflagged and the - form" do
      for format <- ["%_d", "%0d", "%5d", "%-5d"] do
        refute Enum.any?(formats(format), &match?({"padding", _}, &1)), format
      end
    end

    test "one mutant per changed directive, in the order the directives are written" do
      assert formats("%Y-%m-%d %H:%M:%S") == [
               {"field", "%Y-%d-%d %H:%M:%S"},
               {"padding", "%Y-%-m-%d %H:%M:%S"},
               {"padding", "%Y-%m-%-d %H:%M:%S"},
               {"clock", "%Y-%m-%d %I:%M:%S"},
               {"padding", "%Y-%m-%d %-H:%M:%S"},
               {"field", "%Y-%m-%d %H:%S:%S"}
             ]
    end

    test "a field exchange is offered once per pair, at the pair's first directive" do
      assert fields("%d/%m") == ["%m/%m"]
      assert fields("%m/%d") == ["%d/%d"]
      assert fields("%m %m %d") == ["%d %m %d"]
      assert fields("%S past %M") == ["%M past %M"]
      # The two pairs are independent.
      assert fields("%M on %d") == ["%S on %d", "%M on %m"]
    end

    test "directives that print different text for every value are left alone" do
      for format <- ~w(%Y %y %a %A %b %B %p %P %z %Z %f %q %u %c %x %X) do
        assert StrftimeFormat.mutate(literal(format)) == :skip, format
      end
    end

    test "text, and a literal %%, are not directives" do
      assert StrftimeFormat.mutate(literal("on the hour")) == :skip
      assert StrftimeFormat.mutate(literal("")) == :skip
      assert StrftimeFormat.mutate(literal("100%%")) == :skip
      assert formats("%%H %H") == [{"clock", "%%H %I"}, {"padding", "%%H %-H"}]
    end

    test "a format Calendar.strftime/3 rejects gets no mutants" do
      # `%e` is another dialect's day of the month; the rest are malformed.
      for format <- ["%e %H", "%H %", "%", "%-", "%0-d", "%--d %H", "%5"] do
        assert_raise ArgumentError, fn -> Calendar.strftime(~U[2024-03-05 14:07:09Z], format) end
        assert StrftimeFormat.mutate(literal(format)) == :skip, format
      end
    end

    test "only a plain string literal is read as a format" do
      assert StrftimeFormat.mutate(Mutare.AST.parse!("format")) == :skip
      assert StrftimeFormat.mutate(Mutare.AST.parse!("@format")) == :skip
      assert StrftimeFormat.mutate(Mutare.AST.parse!(~S("%H:#{minute}"))) == :skip
      assert StrftimeFormat.mutate(Mutare.AST.parse!("~c\"%H\"")) == :skip
      assert StrftimeFormat.mutate(Mutare.AST.parse!(":\"%H\"")) == :skip
    end

    test "name and variant vocabulary" do
      assert StrftimeFormat.name() == :strftime
      assert StrftimeFormat.variants() == ~w(clock field padding)
      assert Mutare.Mutators.resolve([:strftime]) |> hd() |> Map.fetch!(:module) == StrftimeFormat
    end
  end

  # What separates this family from a directive change the string sentinel already covers:
  # the mutant's text equals the original's for some values, so a suite kills it only by
  # formatting one of the others.
  describe "every replacement agrees with the original on some values and not on others" do
    @values for date <- [~D[2024-01-01], ~D[2024-03-05], ~D[2024-12-25]],
                time <- [~T[00:00:00], ~T[09:05:30], ~T[10:00:00], ~T[14:07:09]],
                do: NaiveDateTime.new!(date, time)

    for format <- [
          "%Y-%m-%d %H:%M:%S",
          "%-d %B %Y at %-I:%M %p",
          "%d/%m/%y",
          "%S.%f past %M",
          "day %j",
          "day %-j",
          "%-m/%-d %-H"
        ] do
      test "#{format}" do
        original = unquote(format)
        mutants = formats(original)
        assert mutants != []

        for {label, mutant} <- mutants do
          {same, different} =
            Enum.split_with(@values, fn value ->
              Calendar.strftime(value, mutant) == Calendar.strftime(value, original)
            end)

          assert same != [], "#{label} #{mutant} never prints what #{original} prints"
          assert different != [], "#{label} #{mutant} always prints what #{original} prints"
        end
      end
    end
  end

  # The fixtures the triage reference recommends for the family's survivors.
  describe "one value tells every mutant of a format apart" do
    test "an hour just after midnight for a 24-hour format" do
      assert survivors("%Y-%m-%d %H:%M:%S day %j", ~N[2024-03-05 00:07:09]) == []
    end

    test "an afternoon hour for a 12-hour format, which leaves a 24-hour padding alive" do
      assert survivors("%-d/%-m at %I:%M:%S %p day %-j", ~N[2024-03-05 14:07:09]) == []

      assert survivors("%Y-%m-%d %H:%M:%S day %j", ~N[2024-03-05 14:07:09]) ==
               ["%Y-%m-%d %-H:%M:%S day %j"]
    end
  end

  describe "positions" do
    test "the format argument of Calendar.strftime/2, however the call is written" do
      for call <- [
            "Calendar.strftime(at, \"%H:%M\")",
            "at |> Calendar.strftime(\"%H:%M\")",
            ":\"Elixir.Calendar\".strftime(at, \"%H:%M\")"
          ] do
        assert strftime_diffs("def f(at), do: #{call}") == [
                 {~S("%H:%M"), ~S("%I:%M")},
                 {~S("%H:%M"), ~S("%-H:%M")},
                 {~S("%H:%M"), ~S("%H:%S")}
               ],
               call
      end
    end

    test "an aliased or imported call" do
      aliased = "alias Calendar, as: Cal\n  def f(at), do: Cal.strftime(at, \"%H\")"
      imported = "import Calendar, only: [strftime: 2]\n  def f(at), do: strftime(at, \"%H\")"

      for body <- [aliased, imported] do
        assert strftime_diffs(body) == [{~S("%H"), ~S("%I")}, {~S("%H"), ~S("%-H")}], body
      end
    end

    test "Calendar.strftime/3: the format, and nothing in the options" do
      body = ~S|def f(at), do: Calendar.strftime(at, "%I %p", am_pm_names: fn _ -> "%H" end)|
      assert strftime_diffs(body) == [{~S("%I %p"), ~S("%H %p")}, {~S("%I %p"), ~S("%-I %p")}]
    end

    test "a string that is not a strftime format is not read as one" do
      for body <- [
            ~S|def f(at), do: String.replace(at, "%H", "%M")|,
            ~S|def f(at), do: Other.strftime(at, "%H")|,
            ~S|def f(at), do: Calendar.strftime("%H", at)|,
            ~S|def f, do: "%H:%M"|
          ] do
        assert strftime_diffs(body) == [], body
      end
    end

    test "a shadowing alias is not Calendar" do
      body = "alias MyApp.Calendar\n  def f(at), do: Calendar.strftime(at, \"%H\")"
      assert strftime_diffs(body) == []
    end

    test "a format that is not a literal at the position gets no mutants" do
      for body <- [
            "@format \"%H:%M\"\n  def f(at), do: Calendar.strftime(at, @format)",
            ~S|def f(at, format), do: Calendar.strftime(at, format)|,
            ~S|def f(at, sep), do: Calendar.strftime(at, "%H#{sep}%M")|
          ] do
        assert strftime_diffs(body) == [], body
      end
    end

    test "the string sentinel still replaces the whole format beside it" do
      body = ~S|def f(at), do: Calendar.strftime(at, "%H")|
      source = fixture(body)

      assert diffs_for(source, [:string, :strftime], :string) == [
               {~S("%H"), ~S("")},
               {~S("%H"), ~S("mutare")}
             ]

      assert diffs_for(source, [:string, :strftime], :strftime) == strftime_diffs(body)
    end

    test "the family runs by default" do
      source = fixture(~S|def f(at), do: Calendar.strftime(at, "%H")|)
      assert diffs_for(source, Mutare.Mutators.all(), :strftime) != []
    end
  end

  describe "configured positions (the `argument_marks:` option)" do
    @body ~S|def f(at), do: MyApp.Format.time(at, "%H:%M", :short)|

    test "a function of the project's own takes a format where it says" do
      marks = [{MyApp.Format, :time, 3, [1], StrftimeFormat.mark()}]

      assert strftime_diffs(@body) == []

      assert strftime_diffs(@body, argument_marks: marks) == [
               {~S("%H:%M"), ~S("%I:%M")},
               {~S("%H:%M"), ~S("%-H:%M")},
               {~S("%H:%M"), ~S("%H:%S")}
             ]
    end

    test "the label is a built-in's: known to a run narrowed below the family, which reads none" do
      marks = [{MyApp.Format, :time, 3, [1], :strftime_format}]

      assert %Mutare.Options{} = Mutare.Options.new(mutators: [:string], argument_marks: marks)

      assert diffs_for(fixture(@body), [:string], :strftime, argument_marks: marks) == []
    end
  end

  describe "ignore qualifiers" do
    test "[strftime:padding] suppresses the padding mutants and leaves the others" do
      source = """
      defmodule Ig do
        def f(at), do: Calendar.strftime(at, "%d %H")   # mutare:ignore[strftime:padding]
      end
      """

      %{sites: sites} = Mutare.Transform.transform_string_with_sites(source, mutators: @family)
      {padding, others} = Enum.split_with(sites, &("padding" in &1.variant))

      assert length(padding) == 2
      assert Enum.all?(padding, & &1.ignored)
      assert Enum.map(others, & &1.variant) == [["field"], ["clock"]]
      refute Enum.any?(others, & &1.ignored)
    end
  end

  describe "source patches" do
    # Midnight on the first of January agrees with every field and clock mutant's opposite
    # reading and shows every padding; the afternoon value tells the fields and clocks apart.
    @calls [
      show: [~N[2024-01-01 00:00:00]],
      show: [~N[2024-03-05 14:07:09]],
      show: [~N[2024-12-25 10:30:30]]
    ]

    test "a format written inline, piped, and with options" do
      source = """
      defmodule StrftimePatchInline do
        def show(at) do
          {Calendar.strftime(at, "%Y-%m-%d %H:%M:%S"), at |> Calendar.strftime("%-d/%-m at %I %p"),
           Calendar.strftime(at, "%j %B", month_names: fn month -> "month \#{month}" end)}
        end
      end
      """

      assert length(assert_patches(source, @family, @calls)) == 12
    end

    test "a format whose text needs escaping, and one written as a heredoc" do
      source = ~S'''
      defmodule StrftimePatchEscapes do
        def show(at) do
          quoted = Calendar.strftime(at, "say \"%H\"\t\\ \#{%M} é")

          heredoc =
            Calendar.strftime(at, """
            on %d
              at "%H"
            """)

          {quoted, heredoc}
        end
      end
      '''

      assert length(assert_patches(source, @family, @calls)) == 7
    end
  end

  defp formats(format) do
    for %Mutare.Mutator.Mutation{node: {:__block__, _meta, [mutant]}, variant: label} <-
          StrftimeFormat.mutate(literal(format)),
        do: {label, mutant}
  end

  defp fields(format), do: for({"field", mutant} <- formats(format), do: mutant)

  # The mutants of `format` that print for `value` what `format` prints.
  defp survivors(format, value) do
    for {_label, mutant} <- formats(format),
        Calendar.strftime(value, mutant) == Calendar.strftime(value, format),
        do: mutant
  end

  defp literal(format), do: Mutare.AST.literal(format)

  defp strftime_diffs(body, opts \\ []),
    do: diffs_for(fixture(body), @family, :strftime, opts)

  defp fixture(body), do: "defmodule StrftimeFixture do\n  #{body}\nend\n"
end

defmodule Mutare.StrftimeFormatPropertyTest do
  # The two claims `Mutare.Mutators.StrftimeFormat` makes about every replacement, over
  # generated formats: `Calendar.strftime/3` accepts it (the family checks the original and
  # no candidate), and it prints the original's text for some values and other text for
  # others (what earns it a run beside the string sentinel).
  use ExUnit.Case, async: true
  use PropCheck

  alias Mutare.Mutators.StrftimeFormat

  @moduletag :property

  # A day equal to its month and days that are not, hours on both sides of noon and of ten,
  # a minute equal to its second and one that is not, and a day of the year past the 99th.
  @values for date <- [~D[2024-01-01], ~D[2024-03-05], ~D[2024-12-25]],
              time <- [~T[00:00:00], ~T[09:05:30], ~T[10:00:00], ~T[14:07:09]],
              do: DateTime.new!(date, time)

  property "every replacement is accepted, and agrees with the original on some values only",
    numtests: 500 do
    forall pieces <- list(oneof([text(), directive()])) do
      original = Enum.join(pieces)
      printed = Enum.map(@values, &Calendar.strftime(&1, original))

      Enum.all?(mutants(original), fn mutant ->
        agreements =
          @values
          |> Enum.zip(printed)
          |> Enum.count(fn {value, text} -> Calendar.strftime(value, mutant) == text end)

        agreements in 1..(length(@values) - 1)
      end)
    end
  end

  defp mutants(format) do
    case StrftimeFormat.mutate(Mutare.AST.literal(format)) do
      :skip -> []
      mutations -> for %{node: {:__block__, _meta, [mutant]}} <- mutations, do: mutant
    end
  end

  defp text, do: elements(["-", "/", ":", " ", " at ", "T", "é", "%%"])

  defp directive do
    let {flag, width, conversion} <- {
          elements(["", "-", "0", "_"]),
          elements(["", "1", "3", "10"]),
          elements(~w(a A b B c d f H I j m M p P q S u x X y Y z Z))
        } do
      "%" <> flag <> width <> conversion
    end
  end
end
