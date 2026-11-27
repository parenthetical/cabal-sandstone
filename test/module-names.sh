#!/usr/bin/env bash
# Builds an executable with a module whose name isn't ASCII and one whose
# name has an apostrophe.
#
# Usage: test/test-store.sh test/module-names.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/module-names" "$scratch/project"
for module in Main.hs Ärger.hs "Helper'.hs"; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"
expect_compiled "$scratch/build.log" "-rger Helper- Main "
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" greeting-0.1-inplace-greeting/bin/greeting)" "$(printf "from Ärger\nfrom Helper'")"
