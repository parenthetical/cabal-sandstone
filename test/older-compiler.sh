#!/usr/bin/env bash
# Builds a project with GHC 9.10 through the build backend and through the
# cabal-sandstone command, and expects both to stop with an error that
# names the compiler. Like test/cabal-build-backend.sh, this needs the
# machine's daemon.
#
# Usage: test/older-compiler.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
older_ghc_derivation=$(nix-instantiate "$repository" -A pkgs.haskell.compiler.ghc9103)
older_ghc=$(nix-build "$repository" -A pkgs.haskell.compiler.ghc9103.out --no-out-link)
expected_error="cabal-sandstone needs GHC 9.14 or later, not ghc-9.10.3"

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"

expect_rejected() {
  local log=$1 description=$2
  if ! grep -q "$expected_error" "$log"; then
    cat "$log"
    echo "FAIL: $description didn't reject GHC 9.10.3" >&2
    exit 1
  fi
  echo "ok: $description rejected GHC 9.10.3"
}

if (cd "$scratch/project" &&
      CABAL_DIR=$scratch/cabal CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend \
      "$cabal" build all -w "$older_ghc/bin/ghc") > "$scratch/backend.log" 2>&1; then
  echo "FAIL: the build backend built with GHC 9.10.3" >&2
  exit 1
fi
expect_rejected "$scratch/backend.log" "the build backend"

if "$tool/bin/cabal-sandstone" --ghc "$older_ghc_derivation^out" --no-link "$scratch/project" \
    > "$scratch/command.log" 2>&1; then
  echo "FAIL: the cabal-sandstone command built with GHC 9.10.3" >&2
  exit 1
fi
expect_rejected "$scratch/command.log" "the cabal-sandstone command"
