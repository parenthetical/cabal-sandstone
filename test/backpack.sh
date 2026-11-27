#!/usr/bin/env bash
# Builds an executable that fills the signature of an indefinite library
# with a module of another library, as Backpack's mix-in linking does.
#
# Usage: test/test-store.sh test/backpack.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/backpack" "$scratch/project"
for module in name-signature/Name.hsig greeting/Greeting.hs english-name/Name.hs app/Main.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" backpack-0.1-inplace-greet/bin/greet)" "hello, world"
