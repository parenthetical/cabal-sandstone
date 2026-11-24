#!/usr/bin/env bash
# Builds a project of two packages, where a library and an executable
# of the second package depend on the library of the first, and runs the
# executable. Then reports what an edit in the first package compiles.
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

project=$(tail -1 "$scratch/first.log")
output=$(nix --extra-experimental-features 'nix-command ca-derivations dynamic-derivations' \
  --store "$TEST_STORE_ROOT" shell "$project" -c "$project/report-0.1-inplace-report/bin/report")
if [ "$output" != "total area: 16" ]; then
  echo "FAIL: the executable printed '$output'" >&2
  exit 1
fi
echo "ok: the executable printed '$output'"

echo "-- an edit that does not change the interface of Shapes.Area" >> "$scratch/project/shapes/src/Shapes/Area.hs"
build_logged "$scratch/project" "$scratch/edited.log"
# The modules of report depend on the installed shapes library, whose
# interface files change with every edit, so they are compiled again.
echo "after an edit that does not change the interface of Shapes.Area: compiled '$(compiled_modules "$scratch/edited.log")'"
