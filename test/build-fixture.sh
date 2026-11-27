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
# TEST_PKG_CONFIG_MAP, when set, is the .drv of another map.
pkg_config_map=${TEST_PKG_CONFIG_MAP:-$(nix-instantiate "$repository" -A testPkgConfigMap --store daemon)}
library_map=$(nix-instantiate "$repository" -A testLibraryMap --store daemon)

# TEST_SYSTEM_DEPENDENCIES names attributes of the Nix file with their
# outputs, such as "pkgs.zlib^dev".
system_dependency_arguments=()
system_dependency_derivations=()
for system_dependency in ${TEST_SYSTEM_DEPENDENCIES:-}; do
  derivation=$(nix-instantiate "$repository" -A "${system_dependency%^*}" --store daemon)
  # nix-instantiate names a derivation's other outputs after an exclamation mark.
  derivation=${derivation%!*}
  system_dependency_derivations+=("$derivation")
  system_dependency_arguments+=(--system-dependency "$derivation^${system_dependency#*^}")
done

# cabal-sandstone names these in the derivations it writes, so they
# have to be in the test store first.
nix copy --extra-experimental-features "$features" --from daemon --to "$TEST_STORE_ROOT" --no-check-sigs "$tool" "$ghc_derivation" "$package_index" "$pkg_config_map" "$library_map" "${system_dependency_derivations[@]}"

"$tool/bin/cabal-sandstone" \
  --ghc "$ghc_derivation^out" \
  --package-index "$package_index^out" \
  --pkg-config-map "$pkg_config_map^out" \
  --library-map "$library_map^out" \
  "${system_dependency_arguments[@]}" \
  --daemon-socket "$TEST_DAEMON_SOCKET" \
  --store "unix://$TEST_DAEMON_SOCKET?root=$TEST_STORE_ROOT" \
  --no-link \
  "$fixture"
