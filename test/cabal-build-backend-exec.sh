#!/usr/bin/env bash
# Runs GHC through cabal exec and through the GHC environment file that
# --write-ghc-environment-files writes, after the backend built a local
# library. Both name the package database that the backend makes from the
# build's result, so GHC finds the library. Needs the machine's daemon,
# like test/cabal-build-backend.sh.
#
# Usage: test/cabal-build-backend-exec.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal

cp -r "$repository/test/fixtures/simple-library" "$scratch/project"
# Change the sources so the build doesn't reuse units from earlier runs.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

(cd "$scratch/project" && "$cabal" build --write-ghc-environment-files=always) > "$scratch/build.log" 2>&1 || { cat "$scratch/build.log"; exit 1; }

(cd "$scratch/project" && "$cabal" exec -- ghc -e 'print A.a') > "$scratch/exec.log" 2>&1 || { cat "$scratch/exec.log"; exit 1; }
[ "$(tail -n 1 "$scratch/exec.log")" = 41 ] || { cat "$scratch/exec.log"; exit 1; }
echo "ok: cabal exec ghc finds the library that the backend built"

environment_file=$(find "$scratch/project" -maxdepth 1 -name '.ghc.environment.*' -print -quit)
[ -n "$environment_file" ] || { echo "FAIL: cabal didn't write a GHC environment file" >&2; exit 1; }
(cd "$scratch/project" && "$ghc/bin/ghc" -e 'print A.a') > "$scratch/environment.log" 2>&1 || { cat "$environment_file" "$scratch/environment.log"; exit 1; }
[ "$(tail -n 1 "$scratch/environment.log")" = 41 ] || { cat "$scratch/environment.log"; exit 1; }
echo "ok: GHC finds the library through the written environment file"
