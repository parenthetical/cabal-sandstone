#!/usr/bin/env bash
# Builds through the backend with a native compiler environment exposed only
# through target-prefixed executable names. Its split package is visible only
# through the compiler wrappers' package database, so resolving the wrappers
# to the underlying compiler makes the build fail. This tests cross-compiler
# naming and compiler-wrapper preservation without claiming a wasm build.
#
# Usage: test/prefixed-compiler.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc_derivation=$(nix-instantiate "$repository" -A testPrefixedGhc)

cp -r "$repository/test/fixtures/hackage-dependency" "$scratch/project"
export CABAL_DIR=$scratch/cabal
export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_SANDSTONE_GHC="$ghc_derivation^out"

(cd "$scratch/project" && "$cabal" build all) > "$scratch/build.log" 2>&1 || { cat "$scratch/build.log"; exit 1; }
expect_compiled "$scratch/build.log" "Main "
built_words=$(readlink -f "$scratch/project/dist-newstyle/build-backend/result/words-0.1-inplace-words/bin/words")
expect_output "$("$built_words")" '["one","two","three"]'
echo "ok: target-prefixed compiler wrappers built and linked the package"
