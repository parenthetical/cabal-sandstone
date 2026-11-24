#!/usr/bin/env bash
# Builds an executable whose main module is run through a preprocessor
# that another package of the project provides as a build tool.
#
# Usage: test/test-store.sh test/build-tool.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/build-tool" "$scratch/project"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" greeting-0.1-inplace-greeting/bin/greeting)" "hello, stamped"
