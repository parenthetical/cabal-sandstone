#!/usr/bin/env bash
# Builds a package with build-type Configure and without a Setup.hs. Its
# configure script uses the shell tools of autoconf scripts to define a CPP
# macro that the executable prints.
#
# Usage: test/test-store.sh test/configure-build-type.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/configure-build-type" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/configured/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" configured-0.1-inplace-configured/bin/configured)" "42"
