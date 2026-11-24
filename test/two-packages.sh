#!/usr/bin/env bash
# Builds a project of two packages, where a library and an executable
# of the second package depend on the library of the first, and runs the
# executable. Then checks that an edit in the first package compiles
# only the edited module.
#
# Usage: test/test-store.sh test/two-packages.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"
for module in shapes/src/Shapes.hs shapes/src/Shapes/Area.hs report/src/Report.hs report/app/Main.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/first.log"
expect_compiled "$scratch/first.log" "Main Report Shapes Shapes.Area "
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" report-0.1-inplace-report/bin/report)" "total area: 16"

echo "-- an edit that does not change the interface of Shapes.Area" >> "$scratch/project/shapes/src/Shapes/Area.hs"
build_logged "$scratch/project" "$scratch/edited.log"
expect_compiled "$scratch/edited.log" "Shapes.Area "
