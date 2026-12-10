#!/usr/bin/env bash
# Builds a project with the cabal fork and cabal-sandstone-build-backend,
# then checks cabal's commands on the result. cabal reads units through
# links into the store, so this needs the machine's daemon (Nix 2.36,
# builder-rpc-v0, ca-derivations, dynamic-derivations).
#
# Usage: test/cabal-build-backend.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal

cp -r "$repository/test/fixtures/two-packages" "$scratch/project"
# A test suite, for cabal test.
cat >> "$scratch/project/shapes/shapes.cabal" <<'EOF'

test-suite area
  type:             exitcode-stdio-1.0
  hs-source-dirs:   test
  main-is:          AreaTest.hs
  build-depends:    base, directory, shapes
  default-language: Haskell2010

benchmark area-bench
  type:             exitcode-stdio-1.0
  hs-source-dirs:   bench
  main-is:          AreaBench.hs
  build-depends:    base, directory, shapes
  default-language: Haskell2010
EOF
mkdir "$scratch/project/shapes/test"
cat > "$scratch/project/shapes/test/AreaTest.hs" <<'EOF'
-- | Area test documentation marker.
module Main (main) where

import Shapes (Shape (..))
import Shapes.Area (area)
import System.Directory (doesFileExist)
import System.Environment (getArgs)
import System.Exit (exitFailure)

testTarget :: String
testTarget = "test target"

main :: IO ()
main = do
  args <- getArgs
  inPackageDirectory <- doesFileExist "shapes.cabal"
  if args == ["area-option"] && inPackageDirectory && area (Rectangle 2 3) == 6
    then putStrLn "area is right"
    else exitFailure
EOF
mkdir "$scratch/project/shapes/bench"
cat > "$scratch/project/shapes/bench/AreaBench.hs" <<'EOF'
-- | Area benchmark documentation marker.
module Main (main) where

import Shapes (Shape (..))
import Shapes.Area (area)
import System.Directory (doesFileExist)
import System.Environment (getArgs)
import System.Exit (exitFailure)

benchmarkTarget :: String
benchmarkTarget = "benchmark target"

main :: IO ()
main = do
  args <- getArgs
  inPackageDirectory <- doesFileExist "shapes.cabal"
  if args == ["bench-option"] && inPackageDirectory && area (Rectangle 2 3) == 6
    then putStrLn "benchmark area is right"
    else exitFailure
EOF
# A comment in every module makes the sources differ from those of
# earlier runs, which the store keeps.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

run_cabal() {
  local directory=$1 log=$2
  shift 2
  (cd "$directory" && "$cabal" "$@") > "$log" 2>&1 || { cat "$log"; exit 1; }
  # ghc --make prints these when cabal compiles modules itself. GHCi prints
  # them too, with 'interpreted', or with 'nothing' under -fno-code.
  if grep '^\[[0-9]* of [0-9]*\] Compiling ' "$log" | grep -v -e 'interpreted' -e ', nothing )'; then
    echo "FAIL: cabal compiled modules itself" >&2
    exit 1
  fi
}

# Roots of exited cabal processes are removed, so one root is left after a
# command.
expect_one_command_result() {
  local project=$1 command_results
  command_results=$(find "$project/dist-newstyle/build-backend/command-results" -type l)
  if [ "$(wc -l <<<"$command_results")" != 1 ] \
    || [ "$(readlink "$command_results")" != "$(readlink "$project/dist-newstyle/build-backend/result")" ]; then
    echo "FAIL: expected one command's root at the latest result, found: $command_results" >&2
    exit 1
  fi
  echo "ok: one command's root keeps the latest result"
}

expect_backend_documentation() {
  local project=$1 relative_path=$2 marker=$3 documentation
  documentation=$(find -L "$project/dist-newstyle/build-backend/result" -type f -path "*/share/doc/html/$relative_path" -print -quit)
  if [ -z "$documentation" ] || ! grep -R -q -F "$marker" "$(dirname "$documentation")"; then
    echo "FAIL: the backend did not return $relative_path with '$marker' in its component directory" >&2
    exit 1
  fi
  echo "ok: the backend returned $relative_path"
}

# The backend chooses the compiler, so cabal stops on -w.
if (cd "$scratch/project" && "$cabal" build all -w "$ghc/bin/ghc") > "$scratch/compiler-option.log" 2>&1; then
  echo "FAIL: cabal built with -w and a build backend" >&2
  exit 1
fi
if ! grep -q 'with-compiler (-w)' "$scratch/compiler-option.log"; then
  cat "$scratch/compiler-option.log"
  echo "FAIL: cabal didn't name -w when it stopped" >&2
  exit 1
fi
echo "ok: cabal stopped on -w"

run_cabal "$scratch/project" "$scratch/first.log" build all
expect_compiled "$scratch/first.log" "Main Report Report.Internal Shapes Shapes.Area "
if grep -q -- "-repl-call\.drv'" "$scratch/first.log"; then
  echo "FAIL: cabal build ran Setup repl" >&2
  exit 1
fi
echo "ok: cabal build didn't run Setup repl"
# The units are built per module, so their repls don't read a build tree.
for unit_output in "$scratch/project/dist-newstyle/build-backend/result/"*; do
  if [ -e "$unit_output/build" ]; then
    echo "FAIL: $unit_output has a build tree" >&2
    exit 1
  fi
done
echo "ok: the install outputs don't have a build tree"
built_report=$(readlink -f "$scratch/project/dist-newstyle/build-backend/result/report-0.1-inplace-report/bin/report")
if ! grep -q -F ":exe:report at $built_report" "$scratch/first.log"; then
  grep '^Built ' "$scratch/first.log" >&2 || true
  echo "FAIL: cabal build didn't print where exe:report is, $built_report" >&2
  exit 1
fi
echo "ok: cabal build printed where exe:report is"
expect_one_command_result "$scratch/project"
garbage_collector_roots=$(nix-store --gc --print-roots)
unit_links=$(find "$scratch/project/dist-newstyle/build-backend" -type l -lname '/nix/store/*')
[ -n "$unit_links" ] || { echo "FAIL: dist-newstyle has no links into the store" >&2; exit 1; }
for unit_link in $unit_links; do
  # Nix 2.36 puts the link in quotes.
  if ! grep -q -F -e "\"$unit_link\" -> " -e "$unit_link -> " <<<"$garbage_collector_roots"; then
    echo "FAIL: $unit_link isn't a garbage collector root" >&2
    exit 1
  fi
done
echo "ok: the units' links are garbage collector roots"
report=$(cd "$scratch/project" && "$cabal" list-bin report)
case $report in
  /nix/store/*) echo "ok: list-bin names the backend's output" ;;
  *) echo "FAIL: list-bin printed $report" >&2; exit 1 ;;
esac
# A unit's derivations don't depend on the command's other targets.
if [ "$report" != "$built_report" ]; then
  echo "FAIL: list-bin built exe:report again, as $report instead of $built_report" >&2
  exit 1
fi
echo "ok: list-bin returned the exe:report that cabal build all built"
expect_output "$("$report")" "total area: 16"

run_cabal "$scratch/project" "$scratch/run.log" run report
expect_output "$(tail -n 1 "$scratch/run.log")" "total area: 16"

run_cabal "$scratch/project" "$scratch/second.log" build all
expect_nix_built_nothing "$scratch/second.log"
expect_compiled "$scratch/second.log" ""

cat > "$scratch/backend" <<'EOF'
#!/bin/sh
exec "$ABSOLUTE_BUILD_BACKEND" "$@"
EOF
chmod +x "$scratch/backend"
(
  export CABAL_BUILD_BACKEND=../../backend
  export ABSOLUTE_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
  run_cabal "$scratch/project/shapes" "$scratch/relative-backend.log" build all
)
expect_compiled "$scratch/relative-backend.log" ""
echo "ok: a relative backend path works across the subprocess working directories"

cat > "$scratch/project/haddock.css" <<'EOF'
.backend-haddock-css-marker { color: red; }
EOF
haddock_targets=(lib:report exe:report test:area bench:area-bench)
run_cabal "$scratch/project" "$scratch/haddock.log" haddock "${haddock_targets[@]}" --haddock-html --haddock-hoogle --haddock-css="$scratch/project/haddock.css"
expect_no_host_configure "$scratch/haddock.log"
expect_backend_documentation "$scratch/project" report/index.html "Report library documentation marker."
expect_backend_documentation "$scratch/project" report/report/index.html "Report executable documentation marker."
expect_backend_documentation "$scratch/project" shapes/area/index.html "Area test documentation marker."
expect_backend_documentation "$scratch/project" shapes/area-bench/index.html "Area benchmark documentation marker."
hoogle=$(find -L "$scratch/project/dist-newstyle/build-backend/result" -type f -path '*/share/doc/html/report/report.txt' -print -quit)
[ -n "$hoogle" ] || { echo "FAIL: --haddock-hoogle did not produce report.txt" >&2; exit 1; }
css=$(find -L "$scratch/project/dist-newstyle/build-backend/result" -type f -name '*.css' -exec grep -l -F '.backend-haddock-css-marker' {} +)
[ -n "$css" ] || { echo "FAIL: --haddock-css did not use the requested stylesheet" >&2; exit 1; }
echo "ok: haddock flags changed the backend's documentation"
run_cabal "$scratch/project" "$scratch/second-haddock.log" haddock "${haddock_targets[@]}" --haddock-html --haddock-hoogle --haddock-css="$scratch/project/haddock.css"
expect_no_host_configure "$scratch/second-haddock.log"
expect_nix_built_nothing "$scratch/second-haddock.log"

run_cabal "$scratch/project" "$scratch/sublibrary-haddock.log" haddock lib:report-internals
expect_no_host_configure "$scratch/sublibrary-haddock.log"
expect_backend_documentation "$scratch/project" report/report-internals/index.html "Report internal library documentation marker."

run_cabal "$scratch/project" "$scratch/for-hackage.log" haddock lib:report exe:report --haddock-for-hackage
expect_no_host_configure "$scratch/for-hackage.log"
documentation_tarball="$scratch/project/dist-newstyle/report-0.1-docs.tar.gz"
[ -f "$documentation_tarball" ] || { echo "FAIL: the for-hackage tarball is missing" >&2; exit 1; }
tarball_contents=$(tar -tzf "$documentation_tarball")
grep -q '^report-0.1-docs/Report.html$' <<<"$tarball_contents" || { printf '%s\n' "$tarball_contents"; exit 1; }
grep -q '^report-0.1-docs/report/Main.html$' <<<"$tarball_contents" || { printf '%s\n' "$tarball_contents"; exit 1; }
echo "ok: the for-hackage tarball contains the library and executable documentation"

run_cabal "$scratch/project" "$scratch/output-haddock.log" haddock lib:report --haddock-output-dir="$scratch/custom-docs"
expect_no_host_configure "$scratch/output-haddock.log"
[ -f "$scratch/custom-docs/report/index.html" ] || { echo "FAIL: the custom documentation directory lacks report/index.html" >&2; exit 1; }
grep -R -q -F "Report library documentation marker." "$scratch/custom-docs/report" || { echo "FAIL: the custom documentation directory has the wrong HTML" >&2; exit 1; }
echo "ok: cabal materialized documentation in the requested output directory"

mkdir "$scratch/browser-bin"
cat > "$scratch/browser-bin/xdg-open" <<'EOF'
#!/bin/sh
printf '%s\n' "$1" > "$BROWSER_RECORD"
EOF
chmod +x "$scratch/browser-bin/xdg-open"
PATH="$scratch/browser-bin:$PATH" BROWSER_RECORD="$scratch/browser-index" run_cabal "$scratch/project" "$scratch/open-haddock.log" haddock exe:report --open
expect_no_host_configure "$scratch/open-haddock.log"
browser_index=$(cat "$scratch/browser-index")
# cabal gets the build's result as the store path that the result link
# names, not the link.
build_result=$(readlink "$scratch/project/dist-newstyle/build-backend/result")
case "$browser_index" in
  "$build_result/"*"/share/doc/html/report/report/index.html") ;;
  *) echo "FAIL: cabal opened $browser_index instead of the executable's returned index" >&2; exit 1 ;;
esac
[ -f "$browser_index" ] || { echo "FAIL: the returned browser index does not exist" >&2; exit 1; }
echo "ok: cabal opened the executable's returned documentation"

cat > "$scratch/test-wrapper" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$TEST_WRAPPER_RECORD"
exec "$@"
EOF
chmod +x "$scratch/test-wrapper"
export TEST_WRAPPER_RECORD=$scratch/test-wrapper-args
run_cabal "$scratch/project" "$scratch/test.log" test area --test-option=area-option --test-wrapper="$scratch/test-wrapper" --test-show-details=always
expect_compiled "$scratch/test.log" "Main "
expect_no_host_configure "$scratch/test.log"
if ! grep -q "1 of 1 test suites (1 of 1 test cases) passed" "$scratch/test.log" || ! grep -q "area is right" "$scratch/test.log"; then
  cat "$scratch/test.log"
  echo "FAIL: cabal test did not pass the test suite with its output" >&2
  exit 1
fi
mapfile -t wrapper_args < "$scratch/test-wrapper-args"
case ${wrapper_args[0]} in
  /nix/store/*/bin/area) echo "ok: the test wrapper got the backend's executable" ;;
  *) echo "FAIL: the test wrapper got ${wrapper_args[0]}" >&2; exit 1 ;;
esac
if [ "${wrapper_args[1]}" != area-option ]; then
  echo "FAIL: the test wrapper didn't get --test-option" >&2
  exit 1
fi
echo "ok: cabal test ran the selected test with its wrapper and option"
if (cd "$scratch/project" && "$cabal" test area --test-option=wrong) > "$scratch/failed-test.log" 2>&1; then
  echo "FAIL: a failing test returned success" >&2
  exit 1
fi
if ! grep -q 'Test suite area: FAIL' "$scratch/failed-test.log" || ! grep -q '0 of 1 test suites (0 of 1 test cases) passed' "$scratch/failed-test.log"; then
  cat "$scratch/failed-test.log"
  echo "FAIL: cabal didn't summarize the failing test" >&2
  exit 1
fi
echo "ok: a failing test returned failure"

mkdir -p "$scratch/project/detailed/test"
echo '  detailed' >> "$scratch/project/cabal.project"
cat > "$scratch/project/detailed/Setup.hs" <<'EOF'
import Distribution.Simple (defaultMain)
main :: IO ()
main = defaultMain
EOF
cat > "$scratch/project/detailed/detailed-tests.cabal" <<'EOF'
cabal-version: 3.0
name:          detailed-tests
version:       0.1
build-type:    Custom

custom-setup
  setup-depends: base, Cabal

test-suite properties
  type:             detailed-0.9
  hs-source-dirs:   test
  test-module:      PropertiesTest
  build-depends:    base, Cabal
  default-language: Haskell2010

executable detailed-repl
  hs-source-dirs:   app
  main-is:          Main.hs
  build-depends:    base
  default-language: Haskell2010
EOF
mkdir "$scratch/project/detailed/app"
cat > "$scratch/project/detailed/app/Main.hs" <<'EOF'
-- | Detailed executable documentation marker.
module Main (main) where

main :: IO ()
main = putStrLn "detailed repl"
EOF
cat > "$scratch/project/detailed/test/PropertiesTest.hs" <<'EOF'
module PropertiesTest (tests) where

import Distribution.TestSuite

tests :: IO [Test]
tests = pure [Test TestInstance
  { run = pure (Finished Pass)
  , name = "property"
  , tags = []
  , options = []
  , setOption = \_ _ -> Left "no options"
  }]
EOF
(cd "$scratch/project" && "$cabal" test properties) > "$scratch/detailed-test.log" 2>&1 || { cat "$scratch/detailed-test.log"; exit 1; }
expect_compiled "$scratch/detailed-test.log" ""
expect_no_host_configure "$scratch/detailed-test.log"
if ! grep -q "1 of 1 test suites (1 of 1 test cases) passed" "$scratch/detailed-test.log"; then
  cat "$scratch/detailed-test.log"
  echo "FAIL: cabal test did not pass the detailed-0.9 suite" >&2
  exit 1
fi
echo "ok: cabal test ran the detailed-0.9 suite"

[ -f "$scratch/project/detailed/dist/.cabal-restored-build-tree" ] || { echo "FAIL: cabal test did not mark the source dist it created" >&2; exit 1; }
printf 'main\n:quit\n' | run_cabal "$scratch/project" "$scratch/detailed-repl.log" repl detailed-tests:exe:detailed-repl
expect_no_host_configure "$scratch/detailed-repl.log"
expect_in_log() {
  local log=$1 expected=$2 description=$3
  if ! grep -q "$expected" "$log"; then
    cat "$log"
    echo "FAIL: $description" >&2
    exit 1
  fi
  echo "ok: $description"
}
expect_in_log "$scratch/detailed-repl.log" 'ghci> detailed repl' "cabal repl used an older custom Setup's raw configuration and dist tree"

rm -rf "$scratch/project/detailed/dist"
mkdir -p "$scratch/project/detailed/dist"
printf 'keep\n' > "$scratch/project/detailed/dist/user-file"
if printf 'main\n:quit\n' | (cd "$scratch/project" && "$cabal" repl detailed-tests:exe:detailed-repl) > "$scratch/existing-dist.log" 2>&1; then
  echo "FAIL: cabal repl replaced an existing source dist directory" >&2
  exit 1
fi
if ! grep -q 'Refusing to replace' "$scratch/existing-dist.log" || [ "$(cat "$scratch/project/detailed/dist/user-file")" != keep ]; then
  cat "$scratch/existing-dist.log"
  echo "FAIL: cabal repl did not preserve an unowned source dist directory" >&2
  exit 1
fi
rm "$scratch/project/detailed/dist/user-file"
rmdir "$scratch/project/detailed/dist"
echo "ok: cabal repl preserves an existing source dist directory"
run_cabal "$scratch/project" "$scratch/custom-haddock.log" haddock detailed-tests:exe:detailed-repl
expect_no_host_configure "$scratch/custom-haddock.log"
expect_backend_documentation "$scratch/project" detailed-tests/detailed-repl/index.html "Detailed executable documentation marker."

run_cabal "$scratch/project" "$scratch/bench.log" bench area-bench --benchmark-option=bench-option
expect_compiled "$scratch/bench.log" "Main "
expect_no_host_configure "$scratch/bench.log"
if ! grep -q "Benchmark area-bench: FINISH" "$scratch/bench.log" || ! grep -q "benchmark area is right" "$scratch/bench.log"; then
  cat "$scratch/bench.log"
  echo "FAIL: cabal bench did not pass the benchmark with its option" >&2
  exit 1
fi
echo "ok: cabal bench ran the benchmark with its option"
if (cd "$scratch/project" && "$cabal" bench area-bench --benchmark-option=wrong) > "$scratch/failed-bench.log" 2>&1; then
  echo "FAIL: a failing benchmark returned success" >&2
  exit 1
fi
if ! grep -q 'Benchmark area-bench: ERROR' "$scratch/failed-bench.log"; then
  cat "$scratch/failed-bench.log"
  echo "FAIL: cabal didn't report the benchmark's exit status" >&2
  exit 1
fi
echo "ok: a failing benchmark returned failure"

printf 'putStrLn testTarget\n:quit\n' | run_cabal "$scratch/project" "$scratch/test-repl.log" repl test:area
expect_no_host_configure "$scratch/test-repl.log"
expect_in_log "$scratch/test-repl.log" 'ghci> test target' "cabal repl selected the test suite"
printf 'putStrLn benchmarkTarget\n:quit\n' | run_cabal "$scratch/project" "$scratch/bench-repl.log" repl bench:area-bench
expect_no_host_configure "$scratch/bench-repl.log"
expect_in_log "$scratch/bench-repl.log" 'ghci> benchmark target' "cabal repl selected the benchmark"

printf ':quit\n' | run_cabal "$scratch/project" "$scratch/library-repl.log" repl lib:report
expect_no_host_configure "$scratch/library-repl.log"
expect_in_log "$scratch/library-repl.log" "modules\? loaded" "cabal repl loaded report's library"
printf ':quit\n' | run_cabal "$scratch/project" "$scratch/repl.log" repl exe:report
expect_no_host_configure "$scratch/repl.log"
expect_in_log "$scratch/repl.log" "modules\? loaded" "cabal repl loaded report's executable and internal library"
printf ':quit\n' | run_cabal "$scratch/project" "$scratch/second-repl.log" repl exe:report
expect_no_host_configure "$scratch/second-repl.log"
expect_nix_built_nothing "$scratch/second-repl.log"

# Programs that cabal runs get the backend's programs first, then cabal's
# own PATH: a repl wrapper starts with #!/usr/bin/env bash, and an editor's
# wrapper may use programs from the user's environment. The wrapper below
# records PATH and where ghc resolves.
cat > "$scratch/repl-wrapper" <<'EOF'
#!/usr/bin/env bash
echo "$PATH" > "${0%/*}/repl-path"
command -v ghc > "${0%/*}/repl-ghc"
EOF
chmod +x "$scratch/repl-wrapper"
run_cabal "$scratch/project" "$scratch/repl-wrapper.log" repl exe:report --with-repl "$scratch/repl-wrapper"
expect_no_host_configure "$scratch/repl-wrapper.log"
case ":$(cat "$scratch/repl-path"):" in
  *":$PATH:"*) echo "ok: the repl program got cabal's PATH after the backend's" ;;
  *) echo "FAIL: the repl program got PATH '$(cat "$scratch/repl-path")'" >&2; exit 1 ;;
esac
expected_ghc=$(nix-store --realise "$ghc" 2>/dev/null | head -n 1)/bin/ghc
if [ "$(cat "$scratch/repl-ghc")" = "$expected_ghc" ]; then
  echo "ok: ghc resolves to the backend's compiler"
else
  echo "FAIL: ghc resolves to '$(cat "$scratch/repl-ghc")', expected '$expected_ghc'" >&2
  exit 1
fi

echo "-- an edit that does not change the interface of Shapes.Area" >> "$scratch/project/shapes/src/Shapes/Area.hs"
run_cabal "$scratch/project" "$scratch/edited.log" build all
expect_compiled "$scratch/edited.log" "Shapes.Area "
expect_output "$("$report")" "total area: 16"

# A second checkout of the same sources builds nothing: the plan that
# cabal gives the backend has paths relative to the project's directory,
# so the project derivation is the same.
cp -r "$scratch/project" "$scratch/checkout"
rm -rf "$scratch/checkout/dist-newstyle"
run_cabal "$scratch/checkout" "$scratch/checkout.log" build all
expect_compiled "$scratch/checkout.log" ""
expect_not_built "$scratch/checkout.log" "-inplace.drv" "linking and installing a library"
expect_not_built "$scratch/checkout.log" "-inplace-report.drv" "linking and installing the executable"
expect_not_built "$scratch/checkout.log" "-inplace.drv.drv" "a library's unit plan"
expect_not_built "$scratch/checkout.log" "project.drv.drv" "the project derivation"
expect_output "$(cd "$scratch/checkout" && "$cabal" run report -v0)" "total area: 16"

# The directory of a package at the project root is the checkout itself,
# whose name differs between checkouts. A second checkout of such a
# package builds nothing either.
cp -r "$repository/test/fixtures/simple-library" "$scratch/root-package"
find "$scratch/root-package" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;
run_cabal "$scratch/root-package" "$scratch/root-package.log" build all
expect_compiled "$scratch/root-package.log" "A B Nested.C "
cp -r "$scratch/root-package" "$scratch/root-package-checkout"
rm -rf "$scratch/root-package-checkout/dist-newstyle"
run_cabal "$scratch/root-package-checkout" "$scratch/root-package-checkout.log" build all
expect_compiled "$scratch/root-package-checkout.log" ""
expect_not_built "$scratch/root-package-checkout.log" "-inplace.drv.drv" "the library's unit plan"
expect_not_built "$scratch/root-package-checkout.log" "project.drv.drv" "the project derivation"

# Cabal compiles the modules of a dynamic executable with -osuf dyn_o and
# -hisuf dyn_hi.
run_cabal "$scratch/project" "$scratch/dynamic.log" build all --enable-executable-dynamic
expect_compiled "$scratch/dynamic.log" "Main "
expect_one_command_result "$scratch/project"
dynamic_report=$(cd "$scratch/project" && "$cabal" list-bin report --enable-executable-dynamic)
expect_output "$("$dynamic_report")" "total area: 16"
if ! ldd "$dynamic_report" | grep -q 'libHS'; then
  echo "FAIL: $dynamic_report isn't linked against Haskell shared libraries" >&2
  exit 1
fi
echo "ok: the dynamic executable is linked against Haskell shared libraries"

# cabal repl runs the GHCi call that the unit's configure derivation wrote,
# with the generated source and the C object from the store.
mkdir -p "$scratch/repl-artifacts/src" "$scratch/repl-artifacts/cbits" "$scratch/repl-artifacts/test"
cat > "$scratch/repl-artifacts/repl-artifacts.cabal" <<'EOF'
cabal-version: 3.0
name:          repl-artifacts
version:       0.1
build-type:    Simple
extra-source-files: cbits/answer.h

library
  hs-source-dirs:   src
  exposed-modules:  Generated, Plain
  build-depends:    base
  c-sources:        cbits/answer.c
  include-dirs:     cbits
  default-language: Haskell2010

test-suite answer-test
  type:             exitcode-stdio-1.0
  hs-source-dirs:   test
  main-is:          AnswerTest.hs
  build-depends:    base, repl-artifacts
  default-language: Haskell2010
EOF
cat > "$scratch/repl-artifacts/src/Generated.hsc" <<'EOF'
{-# LANGUAGE ForeignFunctionInterface #-}
module Generated (generatedAnswer) where

#include "answer.h"

foreign import ccall unsafe "repl_answer" c_answer :: IO Int

generatedAnswer :: IO Int
generatedAnswer = c_answer
EOF
cat > "$scratch/repl-artifacts/src/Plain.hs" <<'EOF'
module Plain (plainAnswer) where

plainAnswer :: Int
plainAnswer = 41
EOF
cat > "$scratch/repl-artifacts/test/AnswerTest.hs" <<'EOF'
module Main (main) where

import Generated (generatedAnswer)

main :: IO ()
main = generatedAnswer >>= print
EOF
cat > "$scratch/repl-artifacts/cbits/answer.h" <<'EOF'
#define REPL_ANSWER 42
EOF
cat > "$scratch/repl-artifacts/cbits/answer.c" <<'EOF'
#include "answer.h"

int repl_answer(void) {
  return REPL_ANSWER;
}
EOF
echo "-- $scratch" >> "$scratch/repl-artifacts/src/Generated.hsc"
echo "-- $scratch" >> "$scratch/repl-artifacts/src/Plain.hs"
echo "// $scratch" >> "$scratch/repl-artifacts/cbits/answer.c"

# The first repl builds the configure and extra source derivations, not
# the library's compiles or its install derivation.
printf 'import Generated\ngeneratedAnswer >>= print\n:quit\n' | run_cabal "$scratch/repl-artifacts" "$scratch/repl-artifacts.log" repl
expect_no_host_configure "$scratch/repl-artifacts.log"
expect_in_log "$scratch/repl-artifacts.log" 'ghci> 42' "cabal repl used the generated source and C object"
expect_compiled "$scratch/repl-artifacts.log" "cbits-answer.c "
if grep -q "^building '/nix/store/[a-z0-9]*-repl-artifacts-0.1-inplace\.drv'" "$scratch/repl-artifacts.log"; then
  echo "FAIL: the repl built the library's install derivation" >&2
  exit 1
fi
echo "ok: the repl didn't build the library's install derivation"

# Nothing is copied into the unit's dist directory, and GHCi interprets
# the modules without writing there.
copied_files=$(find "$scratch/repl-artifacts/dist-newstyle/build" -type f 2>/dev/null || true)
if [ -n "$copied_files" ]; then
  echo "FAIL: the repl wrote files to dist-newstyle/build: $copied_files" >&2
  exit 1
fi
echo "ok: the repl didn't write files to dist-newstyle/build"

# A module edit changes the package's source, so the project derivation
# runs again, but the configure and extra source derivations stay.
sed -i 's/plainAnswer = 41/plainAnswer = 43/' "$scratch/repl-artifacts/src/Plain.hs"
printf 'import Plain\nplainAnswer\n:quit\n' | run_cabal "$scratch/repl-artifacts" "$scratch/repl-artifacts-edit.log" repl
expect_in_log "$scratch/repl-artifacts-edit.log" 'ghci> 43' "cabal repl loaded the edited module"
built_after_edit=$(grep -o "^building '/nix/store/[^']*'" "$scratch/repl-artifacts-edit.log" | grep -v -- "-project\.drv\.drv'" || true)
if [ -n "$built_after_edit" ]; then
  echo "FAIL: after a module edit, the repl built: $built_after_edit" >&2
  exit 1
fi
echo "ok: after a module edit, the repl built only the project derivation"

# ghcid passes -fno-code.
printf ':quit\n' | run_cabal "$scratch/repl-artifacts" "$scratch/repl-artifacts-no-code.log" repl --repl-options=-fno-code
expect_in_log "$scratch/repl-artifacts-no-code.log" "modules\? loaded" "cabal repl loaded the library with -fno-code"

# A multi-repl session loads the library and the test suite that depends
# on it as home units.
printf ':type generatedAnswer\n:quit\n' | run_cabal "$scratch/repl-artifacts" "$scratch/repl-artifacts-multi.log" repl --enable-multi-repl lib:repl-artifacts test:answer-test
expect_in_log "$scratch/repl-artifacts-multi.log" 'Compiling Generated .*interpreted' "the multi-repl interpreted the library's module"
expect_in_log "$scratch/repl-artifacts-multi.log" 'ghci> generatedAnswer :: IO Int' "the multi-repl loaded the test suite with the library"

# A build tool of another package stays available to GHCi's preprocessor.
cp -r "$repository/test/fixtures/build-tool" "$scratch/repl-build-tool"
run_cabal "$scratch/repl-build-tool" "$scratch/repl-build-tool-build.log" build all
printf 'main\n:quit\n' | run_cabal "$scratch/repl-build-tool" "$scratch/repl-build-tool.log" repl greeting
expect_no_host_configure "$scratch/repl-build-tool.log"
expect_in_log "$scratch/repl-build-tool.log" 'ghci> hello, stamped' "cabal repl ran the build-tool-depends preprocessor"
