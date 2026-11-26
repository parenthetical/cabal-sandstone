#!/usr/bin/env bash
# Checks that with CABAL_SANDSTONE_PROJECT_DERIVATION_FILE the build
# backend writes the project derivation's deriving path to the file and
# builds nothing, and that building that path builds the units that cabal
# then finds. Needs the machine's daemon, like test/cabal-build-backend.sh.
#
# Usage: test/cabal-build-backend-project-derivation.sh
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

cp -r "$repository/test/fixtures/simple-library" "$scratch/project"
# The store keeps the units of earlier runs.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

if (cd "$scratch/project" && CABAL_SANDSTONE_PROJECT_DERIVATION_FILE=$scratch/project-derivation \
      "$cabal" build all -w "$ghc/bin/ghc") > "$scratch/write.log" 2>&1; then
  cat "$scratch/write.log"
  echo "FAIL: cabal build succeeded without the units" >&2
  exit 1
fi
expect_compiled "$scratch/write.log" ""
project_derivation=$(cat "$scratch/project-derivation")
case $project_derivation in
  /nix/store/*-project.drv.drv^out^out) echo "ok: the file names the project derivation" ;;
  *) cat "$scratch/write.log"; echo "FAIL: the file has '$project_derivation'" >&2; exit 1 ;;
esac

nix --extra-experimental-features 'nix-command ca-derivations dynamic-derivations' \
  build -L --no-link "$project_derivation" > "$scratch/nix-build.log" 2>&1 || { cat "$scratch/nix-build.log"; exit 1; }
expect_compiled "$scratch/nix-build.log" "A B Nested.C "

(cd "$scratch/project" && "$cabal" build all -w "$ghc/bin/ghc") > "$scratch/build.log" 2>&1 || { cat "$scratch/build.log"; exit 1; }
expect_compiled "$scratch/build.log" ""
echo "ok: cabal build found the units that nix build built"
