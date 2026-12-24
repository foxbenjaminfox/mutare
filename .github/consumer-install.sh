#!/usr/bin/env bash
# Run with bash .github/consumer-install.sh. Requires Hex and network access.
set -euo pipefail

MUTARE_SOURCE="$(cd "$(dirname "$0")/.." && pwd -P)"
export MUTARE_SOURCE
export MIX_ENV=dev
unset MIX_EXS MIX_DEPS_PATH MIX_BUILD_PATH MIX_BUILD_ROOT MIX_LOCKFILE
consumer=$(mktemp -d)
trap 'rm -rf "$consumer"' EXIT
cd "$consumer"

# Resolve before adding Mutare, as in an app that already uses Igniter.
# Keep both regressions in range even if Hex would otherwise pick older versions.
cat > mix.exs <<'EX'
defmodule Consumer.MixProject do
  use Mix.Project

  def project, do: [app: :consumer, version: "0.1.0", deps: deps()]

  defp deps do
    [
      {:igniter, "~> 0.8 and >= 0.8.6", only: [:dev, :test]},
      {:sourceror, "~> 1.13"}
    ]
  end
end
EX

mkdir lib
cat > lib/consumer.ex <<'EX'
defmodule Consumer do
  def add(x, y), do: x + y
end
EX

mix deps.get
mix igniter.install "mutare@path:$MUTARE_SOURCE" --yes
mix deps.get --check-locked

# Reload the written project in a fresh VM. Check values, independent of formatting.
mix run --no-start -e '
  [{:mutare, opts}] = for {:mutare, _} = dep <- Mix.Project.config()[:deps], do: dep
  true = Path.expand(Keyword.fetch!(opts, :path)) == System.fetch_env!("MUTARE_SOURCE")
  [:dev, :test] = Enum.sort(Keyword.fetch!(opts, :only))
  false = Keyword.fetch!(opts, :runtime)
  {[], _} = Code.eval_file(".mutare.exs")
'

# An empty scan also exits successfully.
mix mutare --dry-run --max-mutants 1 | tee scan.log
grep -Eq '^lib/consumer[.]ex[[:space:]]+[(]1[)]' scan.log
