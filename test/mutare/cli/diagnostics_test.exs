defmodule Mutare.CLI.DiagnosticsTest do
  # The stderr warnings for configuration that matched nothing: `:call_routes` and `:argument_marks`
  # entries (the `:skip_lifting` mirrors). The detection lives in `Mutare.Schema` (see
  # `schema_test.exs`); this pins the wording a user sees.
  #
  # `async: false`: these capture the global `:stderr` device — one of them to assert it stays
  # *empty*, which any concurrently running module's `IO.warn` would break.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mutare.CLI.Diagnostics
  alias Mutare.{Options, Schema}

  test "an ineffective :call_routes entry is named as the user wrote it" do
    schema = %Schema{
      ineffective_call_routes: [
        [Mutare.CallRouting.Spec.new(Mixpanel, :track, 2, :skip)],
        [Mutare.CallRouting.Spec.new(Ecto.Query, :*, :any, :raw)],
        Mutare.CallRouting.Registry.resolve([{Logger, [:debug, :info], :skip}]),
        Mutare.CallRouting.Registry.resolve([{[Mixpanel, :segment], [:track, :page], 2, :skip}])
      ]
    }

    err = capture_io(:stderr, fn -> Diagnostics.surface(schema, Options.new([])) end)

    assert err =~ "warning: :call_routes entry {Mixpanel, :track, 2} matched no call"
    assert err =~ "warning: :call_routes entry {Ecto.Query, :*, :any} matched no call"
    assert err =~ "warning: :call_routes entry {Logger, [:debug, :info], :any} matched no call"

    assert err =~
             "warning: :call_routes entry {[Mixpanel, :segment], [:track, :page], 2} matched no call"

    assert err =~ "a piped receiver counts toward it"
  end

  test "a whole-module route over an unloadable module says what to configure instead" do
    schema = %Schema{
      unreadable_route_imports: [
        {[:MyApp, :Dsl], ["lib/a.ex", "lib/b.ex"]},
        {:my_dsl, ["lib/a.ex", "lib/b.ex", "lib/c.ex", "lib/d.ex", "lib/e.ex"]}
      ]
    }

    err = capture_io(:stderr, fn -> Diagnostics.surface(schema, Options.new([])) end)

    assert err =~
             "warning: the call route {MyApp.Dsl, :*, :any} does not reach the bare calls " <>
               "under `import MyApp.Dsl` in lib/a.ex, lib/b.ex — MyApp.Dsl could not be loaded"

    assert err =~ "Name the functions in :call_routes (`{MyApp.Dsl, [:name, …], <treatment>}`)"
    assert err =~ "under `import :my_dsl` in lib/a.ex, lib/b.ex, lib/c.ex and 2 more — "
  end

  test "naming one of the module's functions ends the warning, and brings no other" do
    whole = Mutare.CallRouting.Registry.resolve([{MyApp.Dsl, :*, :raw}])

    schema = %Schema{
      # The whole-module route still reaches nothing in this run, for the reason the user
      # was given; it is kept for runs where the module loads.
      ineffective_call_routes: [whole],
      unreadable_route_imports: [{[:MyApp, :Dsl], ["lib/a.ex"]}]
    }

    options = Options.new(call_routes: [{MyApp.Dsl, :*, :raw}, {MyApp.Dsl, [:field], :raw}])

    assert capture_io(:stderr, fn -> Diagnostics.surface(schema, options) end) == ""
  end

  test "a route that matched no call for that reason is explained once" do
    whole = [Mutare.CallRouting.Spec.new(MyApp.Dsl, :*, :any, :raw)]
    named = [Mutare.CallRouting.Spec.new(MyApp.Dsl, :field, 2, :raw)]

    schema = %Schema{
      ineffective_call_routes: [whole, named],
      unreadable_route_imports: [{[:MyApp, :Dsl], ["lib/a.ex"]}]
    }

    err = capture_io(:stderr, fn -> Diagnostics.surface(schema, Options.new([])) end)

    refute err =~ "{MyApp.Dsl, :*, :any} matched no call"
    assert err =~ "the call route {MyApp.Dsl, :*, :any} does not reach"
    assert err =~ "{MyApp.Dsl, :field, 2} matched no call"
  end

  test "an ineffective :argument_marks entry names the label too" do
    schema = %Schema{ineffective_argument_marks: [{MyApp.Cache, :put, 2, [1], :timeout}]}

    err = capture_io(:stderr, fn -> Diagnostics.surface(schema, Options.new([])) end)

    assert err =~ "warning: :argument_marks entry MyApp.Cache.put/2 (:timeout) matched no call"
  end

  test "nothing ineffective prints nothing, and --strict-ignores leaves config warnings alone" do
    assert capture_io(:stderr, fn -> Diagnostics.surface(%Schema{}, Options.new([])) end) == ""

    # Config entries are warning-only even under `--strict-ignores`, which is scoped to the
    # `# mutare:` comment namespace.
    schema = %Schema{
      ineffective_call_routes: [[Mutare.CallRouting.Spec.new(Mixpanel, :track, 2, :skip)]]
    }

    capture_io(:stderr, fn ->
      assert :ok = Diagnostics.surface(schema, Options.new(strict_ignores: true))
    end)
  end
end
