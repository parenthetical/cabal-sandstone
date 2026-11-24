#!/usr/bin/env bash
# Builds a package with build-type Custom whose Setup.hs imports a
# module of another package of the project, named in setup-depends.
# The package's Setup.hs builds it whole: its modules do not get
# compile derivations.
#
# Usage: test/test-store.sh test/custom-setup.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/custom-setup" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/greeter/app/Main.hs"

build_logged "$scratch/project" "$scratch/first.log"
if compiled_modules "$scratch/first.log" | grep -qw Main; then
  echo "FAIL: a module of the package with a custom Setup.hs got a compile derivation" >&2
  exit 1
fi
echo "ok: the package with a custom Setup.hs was built whole"

if ! grep -q "the custom setup of greeter runs" "$scratch/first.log"; then
  echo "FAIL: the package's own Setup.hs did not run" >&2
  exit 1
fi
echo "ok: the package's own Setup.hs ran"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" greeter-0.1-inplace/bin/greeter)" "hello from a custom build"
