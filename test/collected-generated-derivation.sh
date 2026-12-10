#!/usr/bin/env bash
# Checks that the build backend builds a project again after garbage
# collection deleted the derivations that its builders generated. Nix's
# build trace still names them, and a build of the project derivation fails
# with "path '….drv' is not valid" until they're built one level deep. Needs
# the machine's daemon, like test/cabal-build-backend.sh.
#
# Usage: test/collected-generated-derivation.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal
nix_features='nix-command ca-derivations dynamic-derivations'

cp -r "$repository/test/fixtures/simple-library" "$scratch/project"
# Makes the generated derivations this run's own, so deleting them doesn't
# touch another project's.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

run_cabal() {
  local log=$1
  shift
  (cd "$scratch/project" && "$cabal" "$@") > "$log" 2>&1 || { cat "$log"; exit 1; }
}

run_cabal "$scratch/first.log" build all
project_derivation=$(sed -n 's|^building \(/nix/store/[^^]*\)\^out\^out$|\1|p' "$scratch/first.log")

# The project derivation's output and every derivation generated from it,
# recursively. A generator's name ends in .drv.drv, and its output can be a
# dynamic input or, once resolved, a plain one.
generated_derivations() {
  print_generated_derivations "$(nix --extra-experimental-features "$nix_features" build --no-link --print-out-paths "$project_derivation^out")" | sort -u
}

print_generated_derivations() {
  local derivation=$1 generator
  echo "$derivation"
  for generator in $(generators_named_by "$derivation"); do
    print_generated_derivations "$(nix --extra-experimental-features "$nix_features" build --no-link --print-out-paths "/nix/store/$generator^out")"
    generators_named_by "/nix/store/$generator" | while read -r nested_generator; do
      print_generated_derivations "$(nix --extra-experimental-features "$nix_features" build --no-link --print-out-paths "/nix/store/$nested_generator^out")"
    done
  done
}

generators_named_by() {
  nix --extra-experimental-features "$nix_features" derivation show "$1" \
    | { grep -oE '"[a-z0-9]{32}-[^"]*\.drv\.drv":\{' || true; } \
    | sed 's/^"\([^"]*\)".*/\1/' \
    | sort -u
}

delete_generated_derivations() {
  local derivations
  derivations=$(generated_derivations)
  if [ "$(echo "$derivations" | wc -l)" -lt 2 ]; then
    echo "FAIL: expected the project derivation and a unit derivation, found: $derivations" >&2
    exit 1
  fi
  if ! grep -q -- '-extra-sources\.drv$' <<<"$derivations"; then
    echo "FAIL: expected an extra sources derivation's index, found: $derivations" >&2
    exit 1
  fi
  # nix-store refuses to delete a path that is still referenced, and the
  # resolved derivations that take an index, from this run or earlier ones,
  # reference it.
  # shellcheck disable=SC2086
  nix-store --delete $(nix-store --query --referrers-closure $derivations) > "$scratch/delete.log" 2>&1 \
    || { cat "$scratch/delete.log"; exit 1; }
}

expect_rebuilt_generated_derivations() {
  local log=$1 output_style=$2
  if ! grep -q "Building the generated derivations again" "$log"; then
    cat "$log"
    echo "FAIL: with $output_style output, the backend didn't build the deleted derivations again" >&2
    exit 1
  fi
  echo "ok: with $output_style output, the backend built the deleted derivations again"
}

delete_generated_derivations
run_cabal "$scratch/logs.log" build all
expect_rebuilt_generated_derivations "$scratch/logs.log" logs
expect_compiled "$scratch/logs.log" ""

delete_generated_derivations
CABAL_SANDSTONE_OUTPUT=units run_cabal "$scratch/units.log" build all
expect_rebuilt_generated_derivations "$scratch/units.log" units
