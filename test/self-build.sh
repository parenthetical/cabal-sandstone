#!/usr/bin/env bash
# Builds cabal-sandstone with itself, then uses the result as the backend
# of a build of test/fixtures/two-packages. Needs the machine's daemon, and
# a Hackage index in the user's cabal directory that reaches the
# index-state of cabal.project.
#
# Usage: test/self-build.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)

(cd "$repository" && CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend \
  "$cabal" build exe:cabal-sandstone -w "$ghc/bin/ghc") > "$scratch/self-build.log" 2>&1 \
  || { tail -50 "$scratch/self-build.log"; exit 1; }
if grep '\] Compiling ' "$scratch/self-build.log" | grep -v 'interpreted'; then
  echo "FAIL: cabal compiled modules itself" >&2
  exit 1
fi
built=$(cd "$repository" && CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend \
  "$cabal" list-bin exe:cabal-sandstone -w "$ghc/bin/ghc")
echo "ok: the tool built itself: $built"

# The wrapper's variables name the programs that builder derivations run.
backend=$scratch/cabal-sandstone-build-backend
{
  echo '#!/bin/sh'
  grep '^export CABAL_SANDSTONE_' "$tool/bin/cabal-sandstone-build-backend"
  echo "exec $built build-backend \"\$@\""
} > "$backend"
chmod +x "$backend"

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;
(cd "$scratch/project" && CABAL_DIR=$scratch/cabal CABAL_BUILD_BACKEND=$backend \
  "$cabal" build all -w "$ghc/bin/ghc") > "$scratch/project.log" 2>&1 \
  || { cat "$scratch/project.log"; exit 1; }
expect_compiled "$scratch/project.log" "Main Report Shapes Shapes.Area "
report=$(cd "$scratch/project" && CABAL_DIR=$scratch/cabal CABAL_BUILD_BACKEND=$backend \
  "$cabal" list-bin report -w "$ghc/bin/ghc")
expect_output "$("$report")" "total area: 16"
