#!/usr/bin/env bash
# Checks that cabal configures units on the host for their tests and
# repl with the include and lib directories of their extra-libraries,
# which the build backend's library-name map provides. Needs the
# machine's daemon.
#
# Usage: test/cabal-build-backend-library-map.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal
export LIBRARY_PATH= C_INCLUDE_PATH=

cp -r "$repository/test/fixtures/library-map" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/src/SodiumVersion.hs"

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

run_cabal "$scratch/build.log" build all
run_cabal "$scratch/list-bin.log" list-bin print-sodium-version
expect_output "$("$(tail -n 1 "$scratch/list-bin.log")")" "linked with libsodium 1"

# cabal configures the suite on the host to run it, and the suite has
# extra-libraries of its own.
run_cabal "$scratch/test.log" test own-library
expect_in_log "$scratch/test.log" "Test suite own-library: PASS" "cabal test passed own-library"

# cabal configures a repl target on the host. The library has
# extra-libraries of its own; the executable gets libsodium through the
# library.
cat > "$scratch/repl-input" <<'REPL'
import SodiumVersion
fmap (takeWhile (/= '.')) sodiumVersion >>= putStrLn
:quit
REPL
for target in sodium-version print-sodium-version; do
  (cd "$scratch/project" && "$cabal" repl "$target" -w "$ghc/bin/ghc" < "$scratch/repl-input") > "$scratch/repl-$target.log" 2>&1 \
    || { cat "$scratch/repl-$target.log"; exit 1; }
  expect_in_log "$scratch/repl-$target.log" "ghci> 1" "cabal repl $target called into libsodium"
done
