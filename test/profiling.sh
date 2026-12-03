#!/usr/bin/env bash
# Builds a project of two packages with profiling, for which Cabal calls
# ghc a second time for each component, and runs the executable with the
# profiler on.
#
# Usage: test/test-store.sh test/profiling.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"
echo "profiling: True" >> "$scratch/project/cabal.project"
for module in shapes/src/Shapes.hs shapes/src/Shapes/Area.hs report/src/Report.hs report/src/Report/Internal.hs report/app/Main.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"
expect_compiled "$scratch/build.log" "Main Report Report.Internal Shapes Shapes.Area "
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
cd "$scratch"
expect_output "$(run_built "$project" report-0.1-inplace-report/bin/report +RTS -p -RTS)" "total area: 16"
if [ ! -s "$scratch/report.prof" ]; then
  echo "FAIL: the executable didn't write report.prof" >&2
  exit 1
fi
echo "ok: the executable wrote report.prof"
