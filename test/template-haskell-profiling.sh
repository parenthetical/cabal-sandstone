#!/usr/bin/env bash
# Builds the template-haskell fixture with profiling and runs it with
# +RTS -p, once with TemplateHaskell in the modules' pragmas only and once
# in the cabal file too.
#
# Usage: test/test-store.sh test/template-haskell-profiling.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

build_profiled() {
  local name=$1 project=$scratch/$1
  cp -r "$repository/test/fixtures/template-haskell" "$project"
  echo "profiling: True" >> "$project/cabal.project"
  for module in generator/src/Generator.hs consumer/app/Doubling.hs consumer/app/Main.hs \
    consumer/app/LowercasePragma.hs consumer/app/MultilinePragma.hs consumer/app/OptionsGhcPragma.hs; do
    echo "-- $scratch $name" >> "$project/$module"
  done
  if [ "$name" = extension-in-cabal-file ]; then
    sed -i 's/^  default-language: Haskell2010$/  default-language: Haskell2010\n  other-extensions: TemplateHaskell/' "$project/consumer/consumer.cabal"
  fi

  build_logged "$project" "$scratch/$name.log"
  expect_compiled "$scratch/$name.log" "Doubling Generator LowercasePragma Main MultilinePragma OptionsGhcPragma "
  expect_only_linking "$scratch/$name.log"

  local built
  built=$(tail -1 "$scratch/$name.log")
  mkdir -p "$scratch/$name-run"
  (
    cd "$scratch/$name-run"
    expect_output "$(run_built "$built" consumer-0.1-inplace-consumer/bin/consumer +RTS -p -RTS)" "$(printf '128\ncabal-version: 3.0\n[2,4,6]')"
  )
  if [ ! -s "$scratch/$name-run/consumer.prof" ]; then
    echo "FAIL: the executable didn't write consumer.prof ($name)" >&2
    exit 1
  fi
  echo "ok: the executable wrote consumer.prof ($name)"
}

build_profiled pragmas-only
build_profiled extension-in-cabal-file
