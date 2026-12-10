#!/usr/bin/env bash
# Builds a library whose package has a test suite without its main-is
# file. Stock cabal builds the library, since it doesn't look at the
# sources of a component that it doesn't build.
#
# Usage: test/test-store.sh test/missing-test-source.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/simple-library" "$scratch/project"
cat >> "$scratch/project/simple-library.cabal" <<'EOF'

test-suite missing
  type:             exitcode-stdio-1.0
  hs-source-dirs:   test
  main-is:          Missing.hs
  build-depends:    base
  default-language: Haskell2010
EOF
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

build_logged "$scratch/project" "$scratch/build.log"
expect_compiled "$scratch/build.log" "A B Nested.C "
