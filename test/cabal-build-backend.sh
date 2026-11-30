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
# A comment in every module makes the sources differ from those of
# earlier runs, which the store keeps.
find "$scratch/project" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;

run_cabal() {
  local directory=$1 log=$2
  shift 2
  (cd "$directory" && "$cabal" "$@") > "$log" 2>&1 || { cat "$log"; exit 1; }
  # ghc --make prints these when cabal compiles modules itself.
  if grep '\] Compiling ' "$log" | grep -v 'interpreted'; then
    echo "FAIL: cabal compiled modules itself" >&2
    exit 1
  fi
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
expect_compiled "$scratch/first.log" "Main Report Shapes Shapes.Area "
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
expect_output "$("$report")" "total area: 16"

run_cabal "$scratch/project" "$scratch/run.log" run report
expect_output "$(tail -n 1 "$scratch/run.log")" "total area: 16"

run_cabal "$scratch/project" "$scratch/second.log" build all
expect_nix_built_nothing "$scratch/second.log"
expect_compiled "$scratch/second.log" ""

run_cabal "$scratch/project" "$scratch/test.log" test shapes
expect_compiled "$scratch/test.log" "Main "
if ! grep -q "1 of 1 test suites (1 of 1 test cases) passed" "$scratch/test.log"; then
  cat "$scratch/test.log"
  echo "FAIL: cabal test did not pass the test suite" >&2
  exit 1
fi
echo "ok: cabal test ran the test suite"

(cd "$scratch/project" && echo ':quit' | "$cabal" repl report) > "$scratch/repl.log" 2>&1 || { cat "$scratch/repl.log"; exit 1; }
if ! grep -q "modules\? loaded" "$scratch/repl.log"; then
  cat "$scratch/repl.log"
  echo "FAIL: cabal repl didn't load the library" >&2
  exit 1
fi
echo "ok: cabal repl loaded report's library against the backend's shapes"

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
run_cabal "$scratch/project" "$scratch/repl-wrapper.log" repl report --with-repl "$scratch/repl-wrapper"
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
dynamic_report=$(cd "$scratch/project" && "$cabal" list-bin report --enable-executable-dynamic)
expect_output "$("$dynamic_report")" "total area: 16"
if ! ldd "$dynamic_report" | grep -q 'libHS'; then
  echo "FAIL: $dynamic_report isn't linked against Haskell shared libraries" >&2
  exit 1
fi
echo "ok: the dynamic executable is linked against Haskell shared libraries"
