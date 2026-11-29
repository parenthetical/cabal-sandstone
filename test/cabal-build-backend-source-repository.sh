#!/usr/bin/env bash
# Builds an executable that depends on a source-repository-package with
# the cabal fork and cabal-sandstone-build-backend. The repository's
# package is in the build's result next to the executable. The
# repository's own executable isn't built, but plan.json names it in the
# result. Needs the machine's daemon, as test/cabal-build-backend.sh does.
#
# Usage: test/cabal-build-backend-source-repository.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal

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

executable greet
  hs-source-dirs:   app
  main-is:          Greet.hs
  build-depends:    base, greeting
  default-language: Haskell2010
EOF
mkdir "$scratch/greeting/app"
cat > "$scratch/greeting/app/Greet.hs" <<'EOF'
import Greeting (greet)

main :: IO ()
main = putStrLn (greet "you")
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

(cd "$scratch/project" && "$cabal" build all) > "$scratch/first.log" 2>&1 || { cat "$scratch/first.log"; exit 1; }
expect_compiled "$scratch/first.log" "Greeting Main "
greeting_unit=$(cd "$scratch/project/dist-newstyle/build-backend/result/" && ls -d greeting-0.1-*)
if ! ls "$scratch/project/dist-newstyle/build-backend/result/$greeting_unit/package.conf.d/" | grep -q "^$greeting_unit"; then
  echo "FAIL: the result's $greeting_unit doesn't have its package database entry" >&2
  exit 1
fi
echo "ok: the build's result has $greeting_unit with its package database entry"
greet_bin_file="$scratch/project/dist-newstyle/build-backend/result/greeting-0.1-e-greet-[0-9a-f]*/bin/greet"
if ! grep -q "\"bin-file\":\"$greet_bin_file\"" "$scratch/project/dist-newstyle/cache/plan.json"; then
  echo "FAIL: plan.json doesn't name greet in the build's result, but:" >&2
  grep -o '"bin-file":"[^"]*"' "$scratch/project/dist-newstyle/cache/plan.json" >&2
  exit 1
fi
echo "ok: plan.json names greet in the build's result"
expect_output "$(cd "$scratch/project" && "$cabal" run hello -v0)" "hello, world"

# The result of a build has every unit of the plan, so an edit to the
# executable gives the backend both units, and Nix builds only the
# executable again.
echo "-- an edit" >> "$scratch/project/app/Main.hs"
(cd "$scratch/project" && "$cabal" build all) > "$scratch/edited.log" 2>&1 || { cat "$scratch/edited.log"; exit 1; }
requested=$(project_derivation_variable "$scratch/edited.log" units | sed 's/\\n/ /g')
for unit in "$greeting_unit" hello-0.1-inplace-hello; do
  case " $requested " in
    *" $unit "*) ;;
    *) echo "FAIL: cabal asked the backend for '$requested'" >&2; exit 1 ;;
  esac
done
echo "ok: the result has both units"
expect_compiled "$scratch/edited.log" "Main "
