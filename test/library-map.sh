#!/usr/bin/env bash
# Builds a library with extra-libraries: sodium and executables that
# depend on it without naming sodium, so the library's compile needs
# sodium.h and the executables link only through the library's
# registration. One executable includes sodium.h through the library's
# planned registration, so an edit of the library that leaves its
# interface alone doesn't compile that executable again.
#
# Usage: test/test-store.sh test/library-map.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/library-map" "$scratch/project"
for module in app/Main.hs public-key-size/Main.hs src/SodiumVersion.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" sodium-version-0.1-inplace-print-sodium-version/bin/print-sodium-version)" "linked with libsodium 1"
expect_output "$(run_built "$project" sodium-version-0.1-inplace-print-public-key-size/bin/print-public-key-size)" \
  "libsodium public keys have 32 bytes"

sed -i 's/^sodiumLabel = "libsodium"$/sodiumLabel = "Edited libsodium"/' "$scratch/project/src/SodiumVersion.hs"
build_logged "$scratch/project" "$scratch/edited.log"
expect_compiled "$scratch/edited.log" "SodiumVersion "
project=$(tail -1 "$scratch/edited.log")
expect_output "$(run_built "$project" sodium-version-0.1-inplace-print-public-key-size/bin/print-public-key-size)" \
  "Edited libsodium public keys have 32 bytes"
