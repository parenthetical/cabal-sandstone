#!/usr/bin/env bash
# Builds an executable whose main module is in the package directory,
# the first of its two source directories, as in cpphs. Cabal names the
# main module ./Main.hs in its ghc arguments, and ghc -M names it Main.hs.
#
# Usage: test/test-store.sh test/main-module-in-package-directory.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/main-module-in-package-directory" "$scratch/project"
for module in Main.hs src/Greeting.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"
expect_compiled "$scratch/build.log" "Greeting Main "
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" greeting-0.1-inplace-greeting/bin/greeting)" "hello from the package directory"
