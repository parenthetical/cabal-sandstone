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

compiled_modules() {
  grep -o "building '/nix/store/[a-z0-9]*-compile-[^']*" "$1" | sed 's/.*-compile-//; s/\.drv$//' | sort | tr '\n' ' ' || true
}

expect_compiled() {
  local log=$1 expected=$2 actual
  actual=$(compiled_modules "$log")
  if [ "$actual" != "$expected" ]; then
    echo "FAIL: expected to compile '$expected', compiled '$actual'" >&2
    exit 1
  fi
  echo "ok: compiled '$actual'"
}

cp -r "$repository/test/fixtures/simple-library" "$scratch/first"
cp -r "$repository/test/fixtures/simple-library" "$scratch/second"

# A comment makes these sources differ from those of earlier runs, so
# that the first build compiles every module.
for copy in first second; do
  for module in A B Nested/C; do
    echo "-- $scratch" >> "$scratch/$copy/src/$module.hs"
  done
done

"$repository/test/build-fixture.sh" "$scratch/first" > "$scratch/first.log" 2>&1 || { cat "$scratch/first.log"; exit 1; }
expect_compiled "$scratch/first.log" "A B Nested.C "

"$repository/test/build-fixture.sh" "$scratch/second" > "$scratch/second.log" 2>&1 || { cat "$scratch/second.log"; exit 1; }
expect_compiled "$scratch/second.log" ""

echo "-- an edit that does not change the interface of A" >> "$scratch/second/src/A.hs"
"$repository/test/build-fixture.sh" "$scratch/second" > "$scratch/edited.log" 2>&1 || { cat "$scratch/edited.log"; exit 1; }
expect_compiled "$scratch/edited.log" "A "

sed -i 's/^c = 20$/c = 21/' "$scratch/second/src/Nested/C.hs"
"$repository/test/build-fixture.sh" "$scratch/second" > "$scratch/changed.log" 2>&1 || { cat "$scratch/changed.log"; exit 1; }
echo "after a change to the value of Nested.C.c: compiled '$(compiled_modules "$scratch/changed.log")'"
