#!/usr/bin/env bash
# Builds an executable with pkgconfig-depends on gobject-2.0 that calls a
# GObject function through its header. gobject-2.0.pc requires glib-2.0,
# and libffi privately, which gobject-2.0's own outputs have;
# glib-2.0.pc privately requires libpcre2-8 and sysprof-capture-4, which
# come from their own resolvers. The package's other executable has no
# pkgconfig-depends and doesn't get the resolvers.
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
  local log=$1 unit=$2
  grep -o "unit $unit: /nix/store/[^ ]*" "$log" | head -1 | sed 's/.*: //'
}
gobject_resolver() {
  grep -o '/nix/store/[a-z0-9]*-pkg-config-gobject-2.0.drv.drv' "$TEST_STORE_ROOT$1" | head -1
}
gobject_plan=$(unit_plan "$scratch/first.log" gobject-type-name-0.1-inplace-gobject-type-name)
hello_plan=$(unit_plan "$scratch/first.log" gobject-type-name-0.1-inplace-hello)
if ! grep -q 'pkg-config-gobject-2.0.drv' "$TEST_STORE_ROOT$gobject_plan"; then
  echo "FAIL: the plan of gobject-type-name doesn't have the resolver of gobject-2.0 as input" >&2
  exit 1
fi
if grep -q 'pkg-config' "$TEST_STORE_ROOT$hello_plan"; then
  echo "FAIL: the plan of hello has pkg-config inputs" >&2
  exit 1
fi
echo "ok: only the unit with pkgconfig-depends has the resolver as input"

# A map with one more module gives the units new resolvers, but their
# outputs stay the same, so nothing is configured, compiled or linked
# again.
changed_map=$(nix-instantiate "$repository/test/pkg-config-map-with-addition.nix" --store daemon)
TEST_PKG_CONFIG_MAP=$changed_map build_logged "$scratch/project" "$scratch/changed-map.log"
# An earlier run of the test can have built the new resolver already, so
# the check compares the derivations instead of looking for a build.
changed_map_gobject_plan=$(unit_plan "$scratch/changed-map.log" gobject-type-name-0.1-inplace-gobject-type-name)
if [ -z "$changed_map_gobject_plan" ]; then
  echo "FAIL: the log of the build with the changed map doesn't name the plan of gobject-type-name" >&2
  exit 1
fi
if [ "$(gobject_resolver "$gobject_plan")" = "$(gobject_resolver "$changed_map_gobject_plan")" ]; then
  echo "FAIL: the build with the changed map has the same resolver of gobject-2.0" >&2
  exit 1
fi
echo "ok: the changed map gives gobject-2.0 a new resolver"
expect_compiled "$scratch/changed-map.log" ""
expect_not_built "$scratch/changed-map.log" "-configured.drv" "configuring a unit"
expect_not_built "$scratch/changed-map.log" "-inplace-gobject-type-name.drv.drv" "planning gobject-type-name"
expect_not_built "$scratch/changed-map.log" "-inplace-gobject-type-name.drv" "linking and installing gobject-type-name"
