#!/usr/bin/env bash
# Builds a library with 800 modules and an executable with 7,000
# ghc-options, whose derivations' scripts would be longer than the
# 128 KiB that Linux allows one argument. The C source of the second
# executable doesn't get the long flags: gcc passes them to cc1 in one
# environment variable, which has the same limit.
#
# Usage: test/test-store.sh test/argument-length.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

project=$scratch/project
mkdir -p "$project/src/Many" "$project/long-flags" "$project/answer"
module_count=800
flag_count=7000

modules=$(seq -f 'Many.M%04g' 1 "$module_count")
for module in $modules; do
  echo "module $module where" > "$project/src/${module//.//}.hs"
done
flags=$(seq -f '-DLONG_FLAG_%04g' 1 "$flag_count" | tr '\n' ' ')

cat > "$project/many-arguments.cabal" <<CABAL
cabal-version: 3.0
name:          many-arguments
version:       0.1
build-type:    Simple

library
  hs-source-dirs:   src
  exposed-modules:  $(echo $modules | sed 's/ /, /g')
  build-depends:    base
  default-language: Haskell2010

executable long-flags
  hs-source-dirs:   long-flags
  main-is:          Main.hs
  ghc-options:      $flags
  build-depends:    base, many-arguments
  default-language: Haskell2010

executable answer
  hs-source-dirs:   answer
  main-is:          Main.hs
  c-sources:        answer/answer.c
  cc-options:       -DANSWER=42
  build-depends:    base
  default-language: Haskell2010
CABAL

# Without CPP, which runs gcc and so has gcc's limit.
cat > "$project/long-flags/Main.hs" <<HASKELL
module Main (main) where

import Many.M0001 ()

main :: IO ()
main = putStrLn "compiled with $flag_count flags"
-- $scratch
HASKELL

cat > "$project/answer/Main.hs" <<'HASKELL'
{-# LANGUAGE ForeignFunctionInterface #-}
module Main (main) where

foreign import ccall "answer" answer :: IO Int

main :: IO ()
main = answer >>= print
HASKELL

echo 'int answer(void) { return ANSWER; }' > "$project/answer/answer.c"

build_logged "$project" "$scratch/build.log"
expect_only_linking "$scratch/build.log"

built_project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$built_project" many-arguments-0.1-inplace-long-flags/bin/long-flags)" "compiled with $flag_count flags"
expect_output "$(run_built "$built_project" many-arguments-0.1-inplace-answer/bin/answer)" "42"
