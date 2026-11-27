#!/usr/bin/env bash
# Builds an executable with pkgconfig-depends on a module whose .pc file
# names its requirement through a variable, in a Requires line that ends
# in a comment. The resolver has to expand the variable and skip the
# comment, as pkg-config does.
#
# Usage: test/test-store.sh test/pkg-config-requires-syntax.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/pkg-config-requires-syntax" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

requires_syntax_map=$(nix-instantiate "$repository/test/pkg-config-map-with-requires-syntax.nix" --store daemon)
TEST_PKG_CONFIG_MAP=$requires_syntax_map build_logged "$scratch/project" "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" requires-syntax-0.1-inplace-requires-syntax/bin/requires-syntax)" "configured"
