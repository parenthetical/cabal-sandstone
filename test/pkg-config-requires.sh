#!/usr/bin/env bash
# Builds an executable with pkgconfig-depends on gobject-2.0 that calls a
# GObject function through its header. gobject-2.0.pc requires glib-2.0,
# which the test map has as an addition, and libffi privately;
# glib-2.0.pc privately requires libpcre2-8 and sysprof-capture-4. The
# package's other executable has no pkgconfig-depends and doesn't get the
# resolvers.
#
# Usage: test/test-store.sh test/pkg-config-requires.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/pkg-config-requires" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" gobject-type-name-0.1-inplace-gobject-type-name/bin/gobject-type-name)" "gint"
expect_output "$(run_built "$project" gobject-type-name-0.1-inplace-hello/bin/hello)" "hello"

# The project derivation prints the plan derivation of each unit.
unit_plan() {
  grep -o "unit $1: /nix/store/[^ ]*" "$scratch/first.log" | head -1 | sed 's/.*: //'
}
gobject_plan=$(unit_plan gobject-type-name-0.1-inplace-gobject-type-name)
hello_plan=$(unit_plan gobject-type-name-0.1-inplace-hello)
if ! grep -q 'pkg-config-gobject-2.0.drv' "$TEST_STORE_ROOT$gobject_plan"; then
  echo "FAIL: the plan of gobject-type-name doesn't have the resolver of gobject-2.0 as input" >&2
  exit 1
fi
if grep -q 'pkg-config' "$TEST_STORE_ROOT$hello_plan"; then
  echo "FAIL: the plan of hello has pkg-config inputs" >&2
  exit 1
fi
echo "ok: only the unit with pkgconfig-depends has the resolver as input"
