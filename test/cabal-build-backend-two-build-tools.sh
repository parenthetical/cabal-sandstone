#!/usr/bin/env bash
# Builds an executable whose build-tool-depends names two executables of
# another package, one named after the package, and checks that cabal
# says where each one was built. Needs the machine's daemon, like
# test/cabal-build-backend.sh.
#
# Usage: test/cabal-build-backend-two-build-tools.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal

cp -r "$repository/test/fixtures/two-build-tools" "$scratch/project"
# Change the sources so the build doesn't reuse units from earlier runs.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

(cd "$scratch/project" && "$cabal" build all) > "$scratch/build.log" 2>&1 || { cat "$scratch/build.log"; exit 1; }
for executable in tools tools-version user; do
  grep -q "^Built .*:exe:$executable at .*/bin/$executable\$" "$scratch/build.log" \
    || { cat "$scratch/build.log"; echo "FAIL: cabal didn't say where $executable was built" >&2; exit 1; }
done
echo "ok: cabal named each executable's own unit"
