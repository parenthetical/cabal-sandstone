#!/usr/bin/env bash
# Builds an executable with pkgconfig-depends on zlib that calls a zlib
# function. zlib and pkg-config are system dependencies of the build.
#
# Usage: test/test-store.sh test/pkg-config.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

export TEST_SYSTEM_DEPENDENCIES="pkgs.pkg-config^out pkgs.zlib^dev"

cp -r "$repository/test/fixtures/pkg-config" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" zlib-version-0.1-inplace-zlib-version/bin/zlib-version)" "linked with zlib 1"
