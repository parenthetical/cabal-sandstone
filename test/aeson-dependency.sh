#!/usr/bin/env bash
# Builds an executable that depends on aeson, and so on about forty
# packages from Hackage, some with C sources and headers, and runs it.
# The first run in a new test store compiles about 1500 modules.
#
# Usage: test/test-store.sh test/aeson-dependency.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/aeson-dependency" "$scratch/project"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" json-0.1-inplace-json/bin/json)" '[1,2,3]'
