#!/usr/bin/env bash
# Builds an executable that depends on network, a package from Hackage
# with build-type Configure, .hsc modules and C sources, and checks that
# network gets a unit plan, which compiles its modules in derivations of
# their own.
#
# Usage: test/test-store.sh test/configure-package-dependency.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/configure-package-dependency" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
# A unit plan's output is a derivation, hence .drv.drv; a unit built whole
# has an install derivation instead. The comment appended to Main.hs makes
# the project derivation, which prints these, run on every run.
if grep -q "> unit network-[^:]*: /nix/store/[a-z0-9]*-network-[^ ]*\.drv\.drv$" "$scratch/first.log"; then
  echo "ok: network has a unit plan"
else
  grep "> unit network" "$scratch/first.log" >&2 || true
  echo "FAIL: network has no unit plan" >&2
  exit 1
fi
expect_only_linking "$scratch/first.log"

# A file in the configured output that differs on every run, like
# config.log, makes every rerun of the configure derivation recompile all
# of network.
store="unix://$TEST_DAEMON_SOCKET?root=$TEST_STORE_ROOT"
features='nix-command ca-derivations dynamic-derivations'
plan=$(grep -o "> unit network-[^:]*: /nix/store/[^ ]*\.drv\.drv$" "$scratch/first.log" | sed 's/.*: //')
configure=/nix/store/$(nix --extra-experimental-features "$features" --store "$store" derivation show "$plan" \
  | grep -o '[a-z0-9]\{32\}-network-[^"/]*-configured\.drv' | head -1)
configured=$TEST_STORE_ROOT$(nix --extra-experimental-features "$features" --store "$store" \
  build --no-link --print-out-paths "$configure^out")
for file in config.log config.status; do
  if [ -e "$configured/dist/build/$file" ]; then
    echo "FAIL: network's configure derivation keeps $file" >&2
    exit 1
  fi
done
echo "ok: network's configure derivation drops config.log and config.status"
