#!/usr/bin/env bash
# Builds a fixture package with cabal-sandstone in the test store.
#
# Usage: test/test-store.sh test/build-fixture.sh FIXTURE_DIRECTORY
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
fixture=$1
features='nix-command ca-derivations dynamic-derivations'

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link --store daemon)
ghc_derivation=$(nix-instantiate "$repository" -A testGhc --store daemon)

package_index=$(nix-instantiate "$repository" -A testPackageIndex --store daemon)

# cabal-sandstone names these in the derivations it writes, so they
# have to be in the test store first.
nix copy --extra-experimental-features "$features" --from daemon --to "$TEST_STORE_ROOT" --no-check-sigs "$tool" "$ghc_derivation" "$package_index"

"$tool/bin/cabal-sandstone" \
  --ghc "$ghc_derivation^out" \
  --package-index "$package_index^out" \
  --daemon-socket "$TEST_DAEMON_SOCKET" \
  --store "unix://$TEST_DAEMON_SOCKET?root=$TEST_STORE_ROOT" \
  --no-link \
  "$fixture"
