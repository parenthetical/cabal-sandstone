#!/usr/bin/env bash
# Builds a project of two packages, where a library and an executable
# of the second package depend on the library of the first, and runs the
# executable. Then checks that an edit in the first package compiles
# only the edited module, that options for the second package don't
# rebuild the first, and that edits of a cabal file and of a stated
# extra source file compile only the modules whose flags change.
#
# Usage: test/test-store.sh test/two-packages.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"
for module in shapes/src/Shapes.hs shapes/src/Shapes/Area.hs report/src/Report.hs report/src/Report/Internal.hs report/app/Main.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/first.log"
expect_compiled "$scratch/first.log" "Main Report Report.Internal Shapes Shapes.Area "
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" report-0.1-inplace-report/bin/report)" "total area: 16"

echo "-- an edit that does not change the interface of Shapes.Area" >> "$scratch/project/shapes/src/Shapes/Area.hs"
build_logged "$scratch/project" "$scratch/edited.log"
expect_compiled "$scratch/edited.log" "Shapes.Area "

# Options for report change the plan, which the project derivation
# reads whole. shapes' derivations only take shapes' part of it, so they
# stay built.
printf 'package report\n  ghc-options: -Wno-unused-imports\n' >> "$scratch/project/cabal.project"
build_logged "$scratch/project" "$scratch/replanned.log"
expect_compiled "$scratch/replanned.log" "Main Report Report.Internal "
expect_not_built "$scratch/replanned.log" "shapes-0.1-inplace-configured.drv" "configuring shapes"
expect_not_built "$scratch/replanned.log" "shapes-0.1-inplace.drv.drv" "planning shapes"
expect_not_built "$scratch/replanned.log" "shapes-0.1-inplace.drv" "linking and installing shapes"

# A module gets the package's other files only when it has splices, so a
# new dependency in report.cabal compiles only the module whose flags
# change, and an edit of shapes' changelog compiles nothing.
sed -i 's/^  build-depends:    base, report$/  build-depends:    base, report, containers/' "$scratch/project/report/report.cabal"
build_logged "$scratch/project" "$scratch/cabal-file-edited.log"
expect_compiled "$scratch/cabal-file-edited.log" "Main "
echo "* An edit." >> "$scratch/project/shapes/CHANGELOG.md"
build_logged "$scratch/project" "$scratch/changelog-edited.log"
expect_compiled "$scratch/changelog-edited.log" ""
