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

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" address-0.1-inplace-address/bin/address)" "127.0.0.1:80"
