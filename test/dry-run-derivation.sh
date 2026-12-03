#!/usr/bin/env bash
# Builds a project through a hand-written dynamic derivation that runs
# `cabal-sandstone --dry-run` (test/dry-run-derivation.nix, the README's
# example). Its output is the derivation that writes the project's
# derivations, so the project is its ^out^out^out.
#
# Usage: test/test-store.sh test/dry-run-derivation.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/main-is-flag" "$scratch/project"
for module in Hello.hs Greeting.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

features='nix-command ca-derivations dynamic-derivations'
store="unix://$TEST_DAEMON_SOCKET?root=$TEST_STORE_ROOT"
# The client reads the store directory itself, which a new test store
# doesn't have yet.
mkdir -p "$TEST_STORE_ROOT/nix/store"

derivation=$(nix-instantiate --extra-experimental-features "$features" --store "$store" \
  "$repository/test/dry-run-derivation.nix" \
  --arg repository "$repository" --arg project "$scratch/project")
# nix build takes two levels of ^out at most: the first build gives the
# derivation that links the project's units, the second builds it.
links=$(nix build --extra-experimental-features "$features" --store "$store" \
  -L --no-link --print-out-paths "$derivation^out^out")
project=$(nix build --extra-experimental-features "$features" --store "$store" \
  -L --no-link --print-out-paths "$links^out")

expect_output "$(run_built "$project" greeting-0.1-inplace-greeting/bin/greeting)" "from Hello.main"
