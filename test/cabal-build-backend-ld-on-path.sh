#!/usr/bin/env bash
# Builds a local library with ld and strip on PATH from a store path
# outside the compiler's closure, as in a dev shell with another nixpkgs'
# C toolchain. Needs the machine's daemon, like test/cabal-build-backend.sh.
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

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal
export PATH=$binutils_outside_compiler/bin:$PATH

cp -r "$repository/test/fixtures/simple-library" "$scratch/project"
# The store keeps the units of earlier runs.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

build_succeeded=true
(cd "$scratch/project" && "$cabal" build all -w "$ghc/bin/ghc") > "$scratch/build.log" 2>&1 || build_succeeded=false
if ! grep -aq "$binutils_outside_compiler/bin/ld" "$scratch/project/dist-newstyle/tmp/build-backend-plan"; then
  cat "$scratch/build.log"
  echo "FAIL: the plan doesn't name $binutils_outside_compiler/bin/ld" >&2
  exit 1
fi
echo "ok: the plan names the ld on PATH"
$build_succeeded || { cat "$scratch/build.log"; exit 1; }
expect_compiled "$scratch/build.log" "A B Nested.C "
