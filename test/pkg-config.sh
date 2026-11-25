#!/usr/bin/env bash
# Builds an executable with pkgconfig-depends on zlib that calls a zlib
# function. zlib and pkg-config come from the test's pkg-config map.
#
# Usage: test/test-store.sh test/pkg-config.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/pkg-config" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" zlib-version-0.1-inplace-zlib-version/bin/zlib-version)" "linked with zlib 1"

# The relocated map's zlib entry names its .pc file's directory with a
# subpath, which the resolver has to use.
relocated_map=$(nix-instantiate "$repository/test/pkg-config-map-relocated-zlib.nix" --store daemon)
TEST_PKG_CONFIG_MAP=$relocated_map build_logged "$scratch/project" "$scratch/relocated.log"
project=$(tail -1 "$scratch/relocated.log")
expect_output "$(run_built "$project" zlib-version-0.1-inplace-zlib-version/bin/zlib-version)" "linked with zlib 1"
