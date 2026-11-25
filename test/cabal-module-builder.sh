#!/usr/bin/env bash
# Builds a project with option 1's cabal fork, which compiles the Haskell modules
# of each unit through cabal-sandstone-module-builder, runs its executable
# and its test suite with cabal, and checks that an edit compiles only the
# edited module again.
#
# Usage: test/test-store.sh test/cabal-module-builder.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"
features='nix-command ca-derivations'

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link --store daemon)
cabal=$(nix-build "$repository" -A cabal-fork-option-1 --no-out-link --store daemon)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link --store daemon)
# cabal runs the compiler on the host, and the compile derivations run the
# same store path in the test store.
nix copy --extra-experimental-features "$features" --from daemon --to "$TEST_STORE_ROOT" --no-check-sigs "$tool" "$ghc"

export CABAL_HASKELL_MODULE_BUILDER=$tool/bin/cabal-sandstone-module-builder
export CABAL_SANDSTONE_DAEMON_SOCKET=$TEST_DAEMON_SOCKET
export CABAL_SANDSTONE_STORE_ROOT=$TEST_STORE_ROOT
export CABAL_DIR=$scratch/cabal

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"
# A comment makes the sources differ from those of earlier runs.
echo "-- $scratch" >> "$scratch/project/shapes/src/Shapes/Area.hs"
# A test suite, for cabal test.
cat >> "$scratch/project/shapes/shapes.cabal" <<'EOF'

test-suite area
  type:             exitcode-stdio-1.0
  hs-source-dirs:   test
  main-is:          AreaTest.hs
  build-depends:    base, shapes
  default-language: Haskell2010
EOF
mkdir "$scratch/project/shapes/test"
cat > "$scratch/project/shapes/test/AreaTest.hs" <<'EOF'
import Shapes (Shape (..))
import Shapes.Area (area)
import System.Exit (exitFailure)

main :: IO ()
main = if area (Rectangle 2 3) == 6 then putStrLn "area is right" else exitFailure
EOF

cabal_build() {
  (cd "$scratch/project" && "$cabal" build all -w "$ghc/bin/ghc") > "$1" 2>&1 || { cat "$1"; exit 1; }
  # ghc --make prints these when cabal compiles modules itself.
  if grep '\] Compiling ' "$1"; then
    echo "FAIL: cabal compiled modules itself" >&2
    exit 1
  fi
}

cabal_build "$scratch/first.log"
expect_compiled "$scratch/first.log" "Main Report Shapes Shapes.Area "
report=$(cd "$scratch/project" && "$cabal" list-bin report -w "$ghc/bin/ghc")
expect_output "$("$report")" "total area: 16"

(cd "$scratch/project" && "$cabal" test shapes -w "$ghc/bin/ghc") > "$scratch/test.log" 2>&1 || { cat "$scratch/test.log"; exit 1; }
expect_compiled "$scratch/test.log" "Main "
if ! grep -q "1 of 1 test suites (1 of 1 test cases) passed" "$scratch/test.log"; then
  cat "$scratch/test.log"
  echo "FAIL: cabal test did not pass the test suite" >&2
  exit 1
fi
echo "ok: cabal test ran the test suite"

echo "-- an edit that does not change the interface of Shapes.Area" >> "$scratch/project/shapes/src/Shapes/Area.hs"
cabal_build "$scratch/edited.log"
expect_compiled "$scratch/edited.log" "Shapes.Area "
expect_output "$("$report")" "total area: 16"
