#!/usr/bin/env bash
# Builds a library whose .hsc module has a boot file, in an import cycle.
#
# Usage: test/test-store.sh test/preprocessed-boot-file.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/preprocessed-boot-file" "$scratch/project"
for module in src/Cycle/Node.hsc src/Cycle/Node.hs-boot src/Cycle/Edge.hs app/Main.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" cycle-0.1-inplace-cycle/bin/cycle)" "(4,1)"
