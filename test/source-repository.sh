#!/usr/bin/env bash
# Builds an executable that depends on a package from a git repository,
# which cabal.project names as a source-repository-package and the lock
# file gives the hash of.
#
# Usage: test/test-store.sh test/source-repository.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/source-repository" "$scratch/project"

build_logged "$scratch/project" "$scratch/first.log"
expect_only_linking "$scratch/first.log"

# The repository's package has a test suite, which the project does not
# turn on.
if grep -q "split-tests" "$scratch/first.log"; then
  echo "FAIL: the test suite of the repository's package was built" >&2
  exit 1
fi
echo "ok: the test suite of the repository's package was not built"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" words-0.1-inplace-words/bin/words)" '["one","two","three"]'
