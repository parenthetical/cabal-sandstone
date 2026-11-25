#!/usr/bin/env bash
# Builds a package without --ghc, --package-index and --pkg-config-map,
# with the defaults that the cabal-sandstone package's wrapper sets.
#
# Usage: test/test-store.sh test/default-compiler.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
features='nix-command ca-derivations dynamic-derivations'

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link --store daemon)
# The tool's closure has the .drv files of its default compiler,
# package index and pkg-config map.
nix copy --extra-experimental-features "$features" --from daemon --to "$TEST_STORE_ROOT" --no-check-sigs "$tool"

cp -r "$repository/test/fixtures/hackage-dependency" "$scratch/project"
"$tool/bin/cabal-sandstone" \
  --daemon-socket "$TEST_DAEMON_SOCKET" \
  --store "unix://$TEST_DAEMON_SOCKET?root=$TEST_STORE_ROOT" \
  --no-link \
  "$scratch/project" > "$scratch/build.log" 2>&1 || { cat "$scratch/build.log"; exit 1; }
echo "ok: built with the wrapper's default compiler and package index"
