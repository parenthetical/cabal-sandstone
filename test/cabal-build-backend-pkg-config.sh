#!/usr/bin/env bash
# Checks that cabal plans pkgconfig-depends from the build backend's
# pkg-config map, and configures units on the host for their tests,
# benchmarks and repl with the backend's environment, with a pkg-config
# on PATH that always fails. Needs the machine's daemon.
#
# Usage: test/cabal-build-backend-pkg-config.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone-option-2 --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork-option-2 --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal
export PKG_CONFIG_PATH=
mkdir "$scratch/bin"
printf '#!/bin/sh\nexit 1\n' > "$scratch/bin/pkg-config"
chmod +x "$scratch/bin/pkg-config"
export PATH=$scratch/bin:$PATH

cp -r "$repository/test/fixtures/pkg-config-library" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/src/GObjectNames.hs"

run_cabal() {
  local log=$1
  shift
  (cd "$scratch/project" && "$cabal" "$@" -w "$ghc/bin/ghc") > "$log" 2>&1 || { cat "$log"; exit 1; }
}

expect_in_log() {
  local log=$1 expected=$2 description=$3
  if ! grep -q "$expected" "$log"; then
    cat "$log"
    echo "FAIL: $description" >&2
    exit 1
  fi
  echo "ok: $description"
}

run_cabal "$scratch/first.log" build all
run_cabal "$scratch/list-bin.log" list-bin print-type-name
expect_output "$("$(tail -n 1 "$scratch/list-bin.log")")" "gint"

run_cabal "$scratch/second.log" build all
if grep -q 'with the build backend' "$scratch/second.log"; then
  cat "$scratch/second.log"
  echo "FAIL: cabal ran the build backend again" >&2
  exit 1
fi
echo "ok: a second cabal build didn't run the build backend"

# cabal configures the suites on the host to run them. own-pkg-config
# and the benchmark have pkgconfig-depends of their own.
run_cabal "$scratch/test.log" test all
for suite in through-library own-pkg-config; do
  expect_in_log "$scratch/test.log" "Test suite $suite: PASS" "cabal test passed $suite"
done
run_cabal "$scratch/bench.log" bench own-pkg-config-bench
expect_in_log "$scratch/bench.log" "benchmark: gint" "cabal bench ran the benchmark"

# cabal configures a repl target on the host. The library has
# pkgconfig-depends of its own; the executable gets gobject-2.0 through
# the library.
printf 'import GObjectNames\ntypeName 24 >>= putStrLn\n:quit\n' > "$scratch/repl-input"
for target in gobject-names print-type-name; do
  (cd "$scratch/project" && "$cabal" repl "$target" -w "$ghc/bin/ghc" < "$scratch/repl-input") > "$scratch/repl-$target.log" 2>&1 \
    || { cat "$scratch/repl-$target.log"; exit 1; }
  expect_in_log "$scratch/repl-$target.log" "ghci> gint" "cabal repl $target called into gobject"
done
