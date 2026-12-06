#!/usr/bin/env bash
# Builds a project through the README's example of a hand-written dynamic
# derivation that runs `cabal-sandstone --dry-run`, taken from the README
# as it is written there. Its output is the derivation that writes the
# project's derivations, so the project is its ^out^out^out.
#
# Usage: test/test-store.sh test/dry-run-derivation.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

# The example builds ./my-project.
cp -r "$repository/test/fixtures/main-is-flag" "$scratch/my-project"
for module in Hello.hs Greeting.hs; do
  echo "-- $scratch" >> "$scratch/my-project/$module"
done

# The code block after the README's marker, with the names that it leaves
# to the reader taken from the repository's test settings. Its compiler,
# nixpkgs' ghc9141, is the tests' one.
example=$(sed -n '/^<!-- test\/dry-run-derivation.sh builds the code block below. -->$/,/^```$/p' "$repository/README.md" \
  | sed '1,2d;$d')
if [ -z "$example" ]; then
  echo "FAIL: the README has no code block after the marker" >&2
  exit 1
fi
cat > "$scratch/project.nix" <<EOF
{ repository }:
let
  inherit (import repository { }) pkgs cabal-sandstone;
  allCabalHashes = (import repository { }).testPackageIndex;
  pkgConfigMap = (import repository { }).testPkgConfigMap;
  libraryMap = (import repository { }).testLibraryMap;
in
$example
EOF

features='nix-command ca-derivations dynamic-derivations'
store="unix://$TEST_DAEMON_SOCKET?root=$TEST_STORE_ROOT"
# The client reads the store directory itself, which a new test store
# doesn't have yet.
mkdir -p "$TEST_STORE_ROOT/nix/store"

derivation=$(nix-instantiate --extra-experimental-features "$features" --store "$store" \
  "$scratch/project.nix" --arg repository "$repository")
# nix build takes two levels of ^out at most: the first build gives the
# derivation that links the project's units, the second builds it.
links=$(nix build --extra-experimental-features "$features" --store "$store" \
  -L --no-link --print-out-paths "$derivation^out^out")
project=$(nix build --extra-experimental-features "$features" --store "$store" \
  -L --no-link --print-out-paths "$links^out")

expect_output "$(run_built "$project" greeting-0.1-inplace-greeting/bin/greeting)" "from Hello.main"
