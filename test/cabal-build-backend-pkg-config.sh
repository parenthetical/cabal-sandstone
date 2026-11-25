#!/usr/bin/env bash
# Checks that cabal plans pkgconfig-depends from the build backend's
# pkg-config map, with a pkg-config on PATH that always fails. Needs the
# machine's daemon.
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

cp -r "$repository/test/fixtures/pkg-config-requires" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

run_cabal() {
  local log=$1
  shift
  (cd "$scratch/project" && "$cabal" "$@" -w "$ghc/bin/ghc") > "$log" 2>&1 || { cat "$log"; exit 1; }
}

run_cabal "$scratch/first.log" build all
run_cabal "$scratch/list-bin.log" list-bin gobject-type-name
expect_output "$("$(tail -n 1 "$scratch/list-bin.log")")" "gint"

run_cabal "$scratch/second.log" build all
if grep -q 'with the build backend' "$scratch/second.log"; then
  cat "$scratch/second.log"
  echo "FAIL: cabal ran the build backend again" >&2
  exit 1
fi
echo "ok: a second cabal build didn't run the build backend"
