#!/usr/bin/env bash
# Builds an executable that depends on a source-repository-package with
# the cabal fork and cabal-sandstone-build-backend. cabal installs the
# repository's package, so the backend links it in the project's store
# and cabal registers it there. Needs the machine's daemon, as
# test/cabal-build-backend.sh does.
#
# Usage: test/cabal-build-backend-source-repository.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone-option-2 --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork-option-2 --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal

mkdir -p "$scratch/greeting/src"
cat > "$scratch/greeting/greeting.cabal" <<'EOF'
cabal-version: 3.0
name:          greeting
version:       0.1
build-type:    Simple

library
  hs-source-dirs:   src
  exposed-modules:  Greeting
  build-depends:    base
  default-language: Haskell2010
EOF
cat > "$scratch/greeting/src/Greeting.hs" <<EOF
module Greeting (greet) where

greet :: String -> String
greet name = "hello, " ++ name

-- $scratch
EOF
git -C "$scratch/greeting" init --quiet
git -C "$scratch/greeting" add .
git -C "$scratch/greeting" -c user.name=test -c user.email=test@example.org commit --quiet -m greeting
tag=$(git -C "$scratch/greeting" rev-parse HEAD)

mkdir -p "$scratch/project/app"
cat > "$scratch/project/cabal.project" <<EOF
packages: .

source-repository-package
  type: git
  location: file://$scratch/greeting
  tag: $tag
EOF
cat > "$scratch/project/hello.cabal" <<'EOF'
cabal-version: 3.0
name:          hello
version:       0.1
build-type:    Simple

executable hello
  hs-source-dirs:   app
  main-is:          Main.hs
  build-depends:    base, greeting
  default-language: Haskell2010
EOF
cat > "$scratch/project/app/Main.hs" <<EOF
import Greeting (greet)

main :: IO ()
main = putStrLn (greet "world")

-- $scratch
EOF

(cd "$scratch/project" && "$cabal" build all -w "$ghc/bin/ghc") > "$scratch/first.log" 2>&1 || { cat "$scratch/first.log"; exit 1; }
expect_compiled "$scratch/first.log" "Greeting Main "
greeting_unit=$(cd "$scratch/project/dist-newstyle/build-backend/store/ghc-"* && ls -d greeting-0.1-*)
echo "ok: the backend linked $greeting_unit in the project's store"
if ! grep -rq "$greeting_unit" "$scratch/project/dist-newstyle/build-backend/store/"ghc-*/package.db; then
  echo "FAIL: cabal didn't register $greeting_unit in the project's store" >&2
  exit 1
fi
echo "ok: cabal registered $greeting_unit in the project's store"
expect_output "$(cd "$scratch/project" && "$cabal" run hello -v0 -w "$ghc/bin/ghc")" "hello, world"

# The repository's package is installed, so the next build doesn't ask the
# backend for it.
echo "-- an edit" >> "$scratch/project/app/Main.hs"
(cd "$scratch/project" && "$cabal" build all -w "$ghc/bin/ghc") > "$scratch/edited.log" 2>&1 || { cat "$scratch/edited.log"; exit 1; }
requested=$(cut -f 1 "$scratch/project/dist-newstyle/tmp/build-backend-units")
if [ "$requested" != "hello-0.1-inplace-hello" ]; then
  echo "FAIL: cabal asked the backend for '$requested'" >&2
  exit 1
fi
echo "ok: cabal asked the backend for the executable only"
expect_compiled "$scratch/edited.log" "Main "
