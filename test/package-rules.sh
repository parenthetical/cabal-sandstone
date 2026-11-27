#!/usr/bin/env bash
# Builds an executable that uses postgresql-libpq and X11 from Hackage.
# Their configure scripts need what haskell.nix's per-package rules give
# them: pg_config on the PATH, and Xinerama and Xss, which X11's cabal
# file doesn't name.
#
# Usage: test/test-store.sh test/package-rules.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/package-rules" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/build.log"
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" libpq-and-x11-0.1-inplace-libpq-and-x11/bin/libpq-and-x11)" "(True,True,True,97)"
