#!/usr/bin/env bash
# Builds an executable that uses postgresql-libpq, X11 and gnutls from
# Hackage. They need what haskell.nix's per-package rules give them, which
# their cabal files don't name: postgresql-libpq-configure's configure
# script runs pg_config, X11's needs Xinerama and Xss, and Cabal runs c2hs
# on gnutls's .chs module, which takes GNUTLS_DIG_SHA1 (3) from gnutls's
# header.
#
# Usage: test/test-store.sh test/package-rules.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/package-rules" "$scratch/project"
echo "-- $scratch" >> "$scratch/project/app/Main.hs"

build_logged "$scratch/project" "$scratch/build.log"
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" package-rules-0.1-inplace-package-rules/bin/package-rules)" "(True,True,True,97,3)"
