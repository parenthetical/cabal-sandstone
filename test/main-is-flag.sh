#!/usr/bin/env bash
# Builds an executable whose main module is set with -main-is Hello.
#
# Usage: test/test-store.sh test/main-is-flag.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/main-is-flag" "$scratch/project"
for module in Hello.hs Greeting.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"
expect_compiled "$scratch/build.log" "Greeting Hello "
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" greeting-0.1-inplace-greeting/bin/greeting)" "from Hello.main"
