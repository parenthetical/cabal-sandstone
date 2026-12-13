#!/usr/bin/env bash
# Builds an executable whose main module has two splices: one runs code
# of a library of another package, the other code of a module of the
# executable itself. Three more modules have splices, and turn on
# TemplateHaskell with a lowercase pragma, a pragma over two lines and
# OPTIONS_GHC. A third splice in the main module finds the package's
# .cabal file from its own canonicalized source path, as file-embed's
# makeRelativeToProject does.
#
# Usage: test/test-store.sh test/template-haskell.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/template-haskell" "$scratch/project"
for module in generator/src/Generator.hs consumer/app/Doubling.hs consumer/app/Main.hs \
  consumer/app/LowercasePragma.hs consumer/app/MultilinePragma.hs consumer/app/OptionsGhcPragma.hs \
  consumer/app/PackageDirectory.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/first.log"
expect_compiled "$scratch/first.log" "Doubling Generator LowercasePragma Main MultilinePragma OptionsGhcPragma PackageDirectory "
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" consumer-0.1-inplace-consumer/bin/consumer)" "$(printf '128\ncabal-version: 3.0\n[2,4,6]\nconsumer.cabal')"
