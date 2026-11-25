#!/usr/bin/env bash
# Builds an executable that reads data files of its package at run
# time. Cabal generates the module that finds the files, with the
# install prefix in it. One data file ends in .hs, like happy's templates,
# and has to keep its contents in the package's skeleton.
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
expect_output "$(run_built "$project" motd-0.1-inplace-motd/bin/motd)" "from the data file
-- a data file that ends in .hs"
