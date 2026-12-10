#!/usr/bin/env bash
# Builds a local library with ld and strip on PATH from a store path
# outside the compiler's closure, and a ghc on PATH that fails, as in a dev
# shell with another nixpkgs' toolchain. cabal plans with the backend's
# compiler and programs, so it runs neither. Needs the machine's daemon,
# like test/cabal-build-backend.sh.
#
# Usage: test/cabal-build-backend-ld-on-path.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)
binutils_outside_compiler=$(nix-build --no-out-link -E "
  let pkgs = (import $repository {}).pkgs; in
  pkgs.runCommand \"binutils-outside-compiler\" {} ''
    mkdir -p \$out/bin
    ln -s \${pkgs.binutils}/bin/ld \${pkgs.binutils}/bin/strip \$out/bin
  ''")
mkdir "$scratch/failing-ghc"
for compiler_tool in ghc ghc-pkg; do
  printf '#!/bin/sh\necho "the %s on PATH ran" >&2\nexit 1\n' "$compiler_tool" > "$scratch/failing-ghc/$compiler_tool"
  chmod +x "$scratch/failing-ghc/$compiler_tool"
done

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal
export PATH=$scratch/failing-ghc:$binutils_outside_compiler/bin:$PATH

cp -r "$repository/test/fixtures/simple-library" "$scratch/project"
mkdir "$scratch/project/test" "$scratch/project/bench"
cat >> "$scratch/project/simple-library.cabal" <<'EOF'

test-suite check-a
  type:             exitcode-stdio-1.0
  hs-source-dirs:   test
  main-is:          CheckA.hs
  build-depends:    base, simple-library
  default-language: Haskell2010

benchmark check-a-bench
  type:             exitcode-stdio-1.0
  hs-source-dirs:   bench
  main-is:          CheckABench.hs
  build-depends:    base, simple-library
  default-language: Haskell2010
EOF
cat > "$scratch/project/test/CheckA.hs" <<'EOF'
import A (a)
import System.Exit (exitFailure)
main :: IO ()
main = if a == 41 then putStrLn "test passed" else exitFailure
EOF
cat > "$scratch/project/bench/CheckABench.hs" <<'EOF'
import A (a)
import System.Exit (exitFailure)
main :: IO ()
main = if a == 41 then putStrLn "benchmark passed" else exitFailure
EOF
# The store keeps the units of earlier runs.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

(cd "$scratch/project" && "$cabal" build all) > "$scratch/build.log" 2>&1 || { cat "$scratch/build.log"; exit 1; }
echo "ok: cabal didn't run the ghc on PATH"
plan=$(project_derivation_variable "$scratch/build.log" plan)
if [ ! -f "$plan" ]; then
  echo "FAIL: the project derivation doesn't name the plan" >&2
  exit 1
fi
if grep -aq "$binutils_outside_compiler" "$plan"; then
  echo "FAIL: the plan names $binutils_outside_compiler" >&2
  exit 1
fi
echo "ok: the plan doesn't name the ld on PATH"
expect_compiled "$scratch/build.log" "A B Nested.C "

(cd "$scratch/project" && "$cabal" test check-a) > "$scratch/test.log" 2>&1 || { cat "$scratch/test.log"; exit 1; }
expect_no_host_configure "$scratch/test.log"
grep -q 'test passed' "$scratch/test.log" || { cat "$scratch/test.log"; exit 1; }
echo "ok: cabal test didn't run a compiler on PATH"

(cd "$scratch/project" && "$cabal" bench check-a-bench) > "$scratch/bench.log" 2>&1 || { cat "$scratch/bench.log"; exit 1; }
expect_no_host_configure "$scratch/bench.log"
grep -q 'benchmark passed' "$scratch/bench.log" || { cat "$scratch/bench.log"; exit 1; }
echo "ok: cabal bench didn't run a compiler on PATH"

printf ':quit\n' | (cd "$scratch/project" && "$cabal" repl) > "$scratch/repl.log" 2>&1 || { cat "$scratch/repl.log"; exit 1; }
expect_no_host_configure "$scratch/repl.log"
grep -q 'modules\? loaded' "$scratch/repl.log" || { cat "$scratch/repl.log"; exit 1; }
echo "ok: cabal repl didn't run a compiler on PATH"

(cd "$scratch/project" && "$cabal" haddock) > "$scratch/haddock.log" 2>&1 || { cat "$scratch/haddock.log"; exit 1; }
expect_no_host_configure "$scratch/haddock.log"
documentation=$(find -L "$scratch/project/dist-newstyle/build-backend/result" -type f -path '*/share/doc/html/simple-library/index.html' -print -quit)
[ -n "$documentation" ] || { echo "FAIL: the backend did not return the library's documentation" >&2; exit 1; }
echo "ok: cabal haddock didn't run a compiler on PATH"

# The host backend keeps its ordinary configure and REPL behavior in a
# separate project, with the real compiler ahead of the failing one.
cp -r "$repository/test/fixtures/simple-library" "$scratch/host-project"
printf ':quit\n' | (cd "$scratch/host-project" && PATH="$ghc/bin:$PATH" env -u CABAL_BUILD_BACKEND "$cabal" repl -w "$ghc/bin/ghc") > "$scratch/host-repl.log" 2>&1 || { cat "$scratch/host-repl.log"; exit 1; }
grep -q '^Configuring ' "$scratch/host-repl.log" || { cat "$scratch/host-repl.log"; exit 1; }
grep -q 'modules\? loaded' "$scratch/host-repl.log" || { cat "$scratch/host-repl.log"; exit 1; }
echo "ok: the host backend still configures and starts a REPL"

(cd "$scratch/host-project" && PATH="$ghc/bin:$PATH" env -u CABAL_BUILD_BACKEND "$cabal" haddock -w "$ghc/bin/ghc") > "$scratch/host-haddock.log" 2>&1 || { cat "$scratch/host-haddock.log"; exit 1; }
grep -q '^Configuring ' "$scratch/host-haddock.log" || { cat "$scratch/host-haddock.log"; exit 1; }
host_documentation=$(find "$scratch/host-project/dist-newstyle" -type f -path '*/doc/html/simple-library/index.html' -print -quit)
[ -n "$host_documentation" ] || { echo "FAIL: the host backend did not generate haddock" >&2; exit 1; }
echo "ok: the host backend still configures and generates haddock"
