#!/usr/bin/env bash
# Builds an executable that depends on a package from Hackage, which
# cabal's solver chooses from the package index, and runs it.
#
# Usage: test/test-store.sh test/hackage-dependency.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/hackage-dependency" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" words-0.1-inplace-words/bin/words)" '["one","two","three"]'

echo "-- an edit of the executable" >> "$scratch/project/app/Main.hs"
build_logged "$scratch/project" "$scratch/edited.log"
expect_compiled "$scratch/edited.log" "Main "
