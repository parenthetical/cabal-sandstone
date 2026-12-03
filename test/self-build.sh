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

# A build directory of its own, so that ghcid's cabal repl in the
# repository and other runs of this test don't share it.
builddir=$scratch/dist-newstyle
(cd "$repository" && CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend \
  "$cabal" build cabal-sandstone:exes --builddir="$builddir") > "$scratch/self-build.log" 2>&1 \
  || { tail -50 "$scratch/self-build.log"; exit 1; }
if grep '\] Compiling ' "$scratch/self-build.log" | grep -v 'interpreted'; then
  echo "FAIL: cabal compiled modules itself" >&2
  exit 1
fi
built_executable() {
  (cd "$repository" && CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend \
    "$cabal" list-bin "exe:$1" --builddir="$builddir")
}
built=$(built_executable cabal-sandstone)
echo "ok: the tool built itself: $built"

# The wrapper's variables name the programs that derivations run: the
# tools, and a builder executable per kind, whose store objects come from
# this build instead.
backend=$scratch/cabal-sandstone-build-backend
{
  echo '#!/bin/sh'
  grep '^export CABAL_SANDSTONE_' "$tool/bin/cabal-sandstone-build-backend" | grep -v '_BUILDER='
  for variable in $(grep -o '^export CABAL_SANDSTONE_[A-Z_]*_BUILDER' "$tool/bin/cabal-sandstone-build-backend" | sed 's/^export //'); do
    kind=$(echo "$variable" | sed 's/^CABAL_SANDSTONE_//; s/_BUILDER$//' | tr 'A-Z_' 'a-z-')
    executable=$(readlink -f "$(built_executable "cabal-sandstone-$kind")")
    echo "export $variable=$(echo "$executable" | cut -d/ -f1-4)"
  done
  echo "exec $built build-backend \"\$@\""
} > "$backend"
chmod +x "$backend"

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;
(cd "$scratch/project" && CABAL_DIR=$scratch/cabal CABAL_BUILD_BACKEND=$backend \
  "$cabal" build all) > "$scratch/project.log" 2>&1 \
  || { cat "$scratch/project.log"; exit 1; }
expect_compiled "$scratch/project.log" "Main Report Report.Internal Shapes Shapes.Area "
report=$(cd "$scratch/project" && CABAL_DIR=$scratch/cabal CABAL_BUILD_BACKEND=$backend \
  "$cabal" list-bin report)
expect_output "$("$report")" "total area: 16"
