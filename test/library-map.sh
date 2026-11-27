#!/usr/bin/env bash
# Builds a library with extra-libraries: sodium and an executable that
# depends on it without naming sodium, so the library's compile needs
# sodium.h and the executable links only through the library's
# registration.
#
# Usage: test/test-store.sh test/library-map.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/library-map" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/build.log"
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" sodium-version-0.1-inplace-print-sodium-version/bin/print-sodium-version)" "linked with libsodium 1"
