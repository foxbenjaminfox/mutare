defmodule Mutare.SelectorTest do
  # Not async: the harness :persistent_term key and environment variable are VM-wide.
  use ExUnit.Case, async: false

  alias Mutare.Coverage.Recorder
  alias Mutare.Selector

  # This suite necessarily pokes the *harness* key directly (it tests the bootstrap
  # and `default_key/0`), so it must leave that slot — and the env vars — exactly as
  # it found them. Otherwise, when this very suite runs under dogfooding, it would
  # clobber the real mutant-under-test and manufacture false survivors (the bug
  # Option A exists to kill). Save and restore, never blindly reset.
  setup do
    saved_override = System.get_env(Selector.override_env())
    saved_selector = System.get_env(Selector.env_var())
    saved_namespace = System.get_env(Selector.namespace_env())
    # Set in this VM when the suite is itself the coverage probe's.
    saved_coverage = System.get_env(Recorder.env_var())
    saved_active = :persistent_term.get(Selector.default_key(), Selector.baseline())
    System.delete_env(Selector.namespace_env())
    System.delete_env(Recorder.env_var())

    on_exit(fn ->
      restore_env(Selector.override_env(), saved_override)
      restore_env(Selector.env_var(), saved_selector)
      restore_env(Selector.namespace_env(), saved_namespace)
      restore_env(Recorder.env_var(), saved_coverage)

      :persistent_term.put(Selector.default_key(), saved_active)
    end)
  end

  defp restore_env(var, nil), do: System.delete_env(var)
  defp restore_env(var, value), do: System.put_env(var, value)

  test "defaults" do
    # `default_key/0` is the env-independent harness key; `key/0` equals it unless
    # the override is set (which it is when this suite runs under dogfooding).
    assert Selector.default_key() == :mutare_active
    assert Selector.env_var() == "MUTARE_ACTIVE_MUTANT"
    assert Selector.baseline() == 0
  end

  test "key/0 is the default key unless MUTARE_SELECTOR_KEY overrides it" do
    System.delete_env(Selector.override_env())
    assert Selector.key() == Selector.default_key()

    System.put_env(Selector.override_env(), "mutare_active__suite")
    assert Selector.key() == :mutare_active__suite

    # Blank is treated as unset (the bootstrap's own empty-string rule).
    System.put_env(Selector.override_env(), "")
    assert Selector.key() == Selector.default_key()
  end

  test "put/1 and active/0 round-trip on the runtime key" do
    Selector.put(7)
    assert Selector.active() == 7
    assert :persistent_term.get(Selector.key()) == 7
  end

  test "put/1 rejects a negative id (guard floor is 0, not -1)" do
    # A mutant relaxing `id >= 0` to `id >= -1`, forcing the guard to `true`, or
    # weakening `and` to `or` would accept a negative id — a mutant id is never
    # negative, so the guard is a real precondition.
    assert_raise FunctionClauseError, fn -> Selector.put(-1) end
  end

  test "put/1 rejects a non-integer id (the is_integer half of the guard)" do
    # Kills a mutant weakening `is_integer(id) and id >= 0` to an `or` (a float is
    # >= 0 so `or` would admit it) or forcing the whole guard to `true`.
    for id <- [1.5, :not_an_id] do
      assert_raise FunctionClauseError, fn -> Selector.put(id) end
    end
  end

  test "under a suite-key override, put/1 leaves the harness key untouched (self-hosting)" do
    # The Option-A invariant: when the suite-under-test runs in a sandbox (the
    # override names a private key), its own `put/1` lands there — never on the
    # harness's `default_key/0`, the slot holding the mutant under test. Without
    # this, a test calling `put/1` would deactivate the active mutant mid-run and
    # register a false survivor (see `Mutare.Selector`'s moduledoc / NOTES).
    harness_before = :persistent_term.get(Selector.default_key(), :unset)
    System.put_env(Selector.override_env(), Selector.suite_key())

    Selector.put(7)

    assert Selector.active() == 7
    assert :persistent_term.get(String.to_existing_atom(Selector.suite_key())) == 7
    # The harness slot is exactly as it was — no clobber.
    assert :persistent_term.get(Selector.default_key(), :unset) == harness_before
  end

  test "bootstrap AST reads the env var into the harness (default) key slot" do
    System.put_env(Selector.env_var(), "42")
    :persistent_term.erase(Selector.default_key())
    Code.eval_quoted(Selector.bootstrap_ast())
    # The bootstrap always targets the harness key — that's the slot the real
    # metamutant reads — regardless of any suite-key override.
    assert :persistent_term.get(Selector.default_key()) == 42
  end

  test "bootstrap AST falls back to the idle baseline when unset or empty" do
    System.delete_env(Selector.env_var())
    :persistent_term.erase(Selector.default_key())
    Code.eval_quoted(Selector.bootstrap_ast())
    assert :persistent_term.get(Selector.default_key()) == Selector.idle_baseline()

    System.put_env(Selector.env_var(), "")
    :persistent_term.erase(Selector.default_key())
    Code.eval_quoted(Selector.bootstrap_ast())
    assert :persistent_term.get(Selector.default_key()) == Selector.idle_baseline()
  end

  test "active/0 reads both stored baselines as the public baseline id" do
    # Leave the harness selection in force while active/0 itself is under test.
    key = Mutare.Test.isolate_selector()
    on_exit(fn -> :persistent_term.erase(key) end)

    for stored <- [Selector.idle_baseline(), Selector.baseline()] do
      :persistent_term.put(key, stored)
      assert Selector.active() === Selector.baseline()
      assert :ok = Selector.put(Selector.active())
    end
  end

  test "the bootstrap stores the recording baseline only where the probe's variable is set" do
    boot = fn ->
      :persistent_term.erase(Selector.default_key())
      Code.eval_quoted(Selector.bootstrap_ast())
      :persistent_term.get(Selector.default_key())
    end

    # The two baselines are ordered below every mutant id (`Mutare.Transform.CleanRegion`).
    assert Selector.idle_baseline() < Selector.baseline()
    assert Selector.baseline() < 1

    for unmutated <- [nil, "", "0"] do
      restore_env(Selector.env_var(), unmutated)

      System.put_env(Recorder.env_var(), "/tmp/dump")
      assert boot.() == Selector.baseline()

      # Cleared as `Invocation.environment/2` clears it for a run that is not the probe.
      System.put_env(Recorder.env_var(), "")
      assert boot.() == Selector.idle_baseline()

      System.delete_env(Recorder.env_var())
      assert boot.() == Selector.idle_baseline()
    end

    # A selected mutant is stored as it is, probe or not.
    System.put_env(Selector.env_var(), "7")
    assert boot.() == 7
    System.put_env(Recorder.env_var(), "/tmp/dump")
    assert boot.() == 7
    System.put_env(Selector.namespace_env(), "lib/a.ex")
    assert boot.() == {:"lib/a.ex", 7}
  end

  test "repeated bootstrap preserves selection after the environment changes" do
    :persistent_term.erase(Selector.default_key())
    System.put_env(Selector.env_var(), "7")
    System.put_env(Selector.namespace_env(), "lib/a.ex")
    Code.eval_quoted(Selector.bootstrap_ast())
    System.put_env(Selector.env_var(), "8")
    System.put_env(Selector.namespace_env(), "lib/b.ex")
    Code.eval_quoted(Selector.bootstrap_ast())
    assert :persistent_term.get(Selector.default_key()) == {:"lib/a.ex", 7}
  end

  test "sandbox renders the canonical bootstrap AST" do
    rendered = Macro.to_string(Selector.bootstrap_ast())

    assert Mutare.Sandbox.bootstrap() =~ rendered
  end

  test "bootstrap selects a file and clears the previous file across fresh runs" do
    System.put_env(Selector.env_var(), "7")
    System.put_env(Selector.namespace_env(), "lib/a.ex")
    :persistent_term.erase(Selector.default_key())
    Code.eval_quoted(Selector.bootstrap_ast())
    assert :persistent_term.get(Selector.default_key()) == {:"lib/a.ex", 7}

    System.put_env(Selector.namespace_env(), "lib/b.ex")
    :persistent_term.erase(Selector.default_key())
    Code.eval_quoted(Selector.bootstrap_ast())
    assert :persistent_term.get(Selector.default_key()) == {:"lib/b.ex", 7}
    :persistent_term.erase(Selector.default_key())
    Code.eval_quoted(Selector.bootstrap_ast())
    assert :persistent_term.get(Selector.default_key()) == {:"lib/b.ex", 7}

    System.put_env(Selector.env_var(), "0")
    :persistent_term.erase(Selector.default_key())
    Code.eval_quoted(Selector.bootstrap_ast())
    assert :persistent_term.get(Selector.default_key()) == Selector.idle_baseline()
  end

  test "the bootstrap and put/1 store one form, which active/0 reads back as the string" do
    long = String.duplicate("deeply/nested/", 20) <> "file.ex"
    assert byte_size(long) > 255

    for namespace <- ["lib/a.ex", long] do
      System.put_env(Selector.env_var(), "7")
      System.put_env(Selector.namespace_env(), namespace)
      :persistent_term.erase(Selector.default_key())
      Code.eval_quoted(Selector.bootstrap_ast())
      booted = :persistent_term.get(Selector.default_key())

      Selector.put({namespace, 7})
      assert :persistent_term.get(Selector.key()) == booted
      assert booted == {Selector.namespace_key(namespace), 7}
      assert Selector.active() == {namespace, 7}
    end

    Selector.put(Selector.baseline())
    assert Selector.namespace_key("lib/a.ex") == :"lib/a.ex"
    assert Selector.namespace_key(long) == long
  end

  test "integer invocations clear an inherited namespace and namespaces are reserved" do
    assert Selector.environment(0) == [{Selector.env_var(), "0"}, {Selector.namespace_env(), nil}]

    assert Selector.environment({"apps/core/lib/a.ex", 3}) ==
             [{Selector.env_var(), "3"}, {Selector.namespace_env(), "apps/core/lib/a.ex"}]

    assert Selector.namespace_env() in Mutare.Sandbox.Command.Invocation.reserved_env_names()
  end

  test "namespaced selection also respects the suite key override" do
    harness = :persistent_term.get(Selector.default_key(), :unset)
    System.put_env(Selector.override_env(), Selector.suite_key())

    Selector.with_selection({"namespace_isolation.ex", 2}, fn ->
      assert Selector.active() == {"namespace_isolation.ex", 2}
      assert :persistent_term.get(Selector.default_key(), :unset) == harness
    end)
  end
end
