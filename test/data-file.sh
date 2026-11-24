#!/usr/bin/env bash
# Builds an executable that reads a data file of its package at run
# time. Cabal generates the module that finds the file, with the
# install prefix in it.
#
# Usage: test/test-store.sh test/data-file.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/data-file" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" motd-0.1-inplace-motd/bin/motd)" "from the data file"
