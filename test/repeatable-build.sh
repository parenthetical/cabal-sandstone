#!/usr/bin/env bash
# Checks that a build of the same package from another directory does
# not compile a module again, and that an edit to one module compiles
# only the modules that it can affect.
#
# Usage: test/test-store.sh test/repeatable-build.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/simple-library" "$scratch/first"
cp -r "$repository/test/fixtures/simple-library" "$scratch/second"

# A comment makes these sources differ from those of earlier runs, so
# that the first build compiles every module.
for copy in first second; do
  for module in A B Nested/C; do
    echo "-- $scratch" >> "$scratch/$copy/src/$module.hs"
  done
done

build_logged "$scratch/first" "$scratch/first.log"
expect_compiled "$scratch/first.log" "A B Nested.C "
expect_only_linking "$scratch/first.log"

build_logged "$scratch/second" "$scratch/second.log"
expect_compiled "$scratch/second.log" ""

echo "-- an edit that does not change the interface of A" >> "$scratch/second/src/A.hs"
build_logged "$scratch/second" "$scratch/edited.log"
expect_compiled "$scratch/edited.log" "A "
# The edit leaves A's object as it was, and neither configuring nor
# linking reads the module's source.
expect_not_built "$scratch/edited.log" "-registration.drv" "writing the unit's planned package entry"
expect_not_built "$scratch/edited.log" "-configured.drv" "configuring the unit"
expect_not_built "$scratch/edited.log" "-inplace.drv" "linking and installing the unit"

# A type signature that inference gives anyway changes the order in which
# ghc numbers its internal names, and with them A's object, unless
# compiled with -fobject-determinism.
sed -i 's/^  where$/  where\n    area :: Shape -> Double/' "$scratch/second/src/A.hs"
build_logged "$scratch/second" "$scratch/signature.log"
expect_compiled "$scratch/signature.log" "A "
expect_not_built "$scratch/signature.log" "-inplace.drv" "linking and installing the unit"

echo "-- an edit that does not change the interface of Nested.C" >> "$scratch/second/src/Nested/C.hs"
build_logged "$scratch/second" "$scratch/dependency-edited.log"
expect_compiled "$scratch/dependency-edited.log" "Nested.C "

sed -i 's/^c = 20$/c = 21/' "$scratch/second/src/Nested/C.hs"
build_logged "$scratch/second" "$scratch/changed.log"
echo "after a change to the value of Nested.C.c: compiled '$(compiled_modules "$scratch/changed.log")'"
