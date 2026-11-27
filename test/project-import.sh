#!/usr/bin/env bash
# Builds a project whose cabal.project imports another file, which sets
# a flag for the package.
#
# Usage: test/test-store.sh test/project-import.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/project-import" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/Main.hs"

build_logged "$scratch/project" "$scratch/build.log"
expect_compiled "$scratch/build.log" "Main "

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" greeting-0.1-inplace-greeting/bin/greeting)" "built with the imported project file"
