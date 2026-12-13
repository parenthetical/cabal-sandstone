#!/usr/bin/env bash
# Builds a library and an executable whose ghc-options name a GHC
# plugin of another package, and an executable with a module that names
# the plugin in an OPTIONS_GHC pragma and a module with ANN pragmas. One
# annotation is a value of another package, the other a value of a module
# of the executable.
#
# Usage: test/test-store.sh test/compile-time-code.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/compile-time-code" "$scratch/project"
for module in no-op-plugin/src/NoOp/Plugin.hs annotation-marker/src/Annotation/Marker.hs \
  consumer/src/CommandLinePlugin.hs consumer/app/Annotated.hs consumer/app/HomeMarker.hs \
  consumer/app/Main.hs consumer/app/PragmaPlugin.hs consumer/plugin-app/Main.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/first.log"
expect_compiled "$scratch/first.log" "Annotated Annotation.Marker CommandLinePlugin HomeMarker Main Main NoOp.Plugin PragmaPlugin "
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" consumer-0.1-inplace-consumer/bin/consumer)" "6"
expect_output "$(run_built "$project" consumer-0.1-inplace-command-line-plugin/bin/command-line-plugin)" "1"
