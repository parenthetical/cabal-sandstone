#!/usr/bin/env bash
# Builds .hsc and CPP modules that include headers of their
# dependencies, from install-includes and from a configure script's
# .buildinfo, which only the installed registrations name. The
# executable gets one of them through its library only.
#
# Usage: test/test-store.sh test/dependency-headers.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/dependency-headers" "$scratch/project"
for module in provider/src/Provider.hs configured-provider/src/ConfiguredProvider.hs \
    consumer/src/Consumer/HscAnswer.hsc consumer/src/Consumer/CppAnswers.hs consumer/app/Main.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done

build_logged "$scratch/project" "$scratch/build.log"
expect_compiled "$scratch/build.log" "ConfiguredProvider Consumer.CppAnswers Consumer.HscAnswer Main Provider "
expect_only_linking "$scratch/build.log"

project=$(tail -1 "$scratch/build.log")
expect_output "$(run_built "$project" consumer-0.1-inplace-consumer/bin/consumer)" "(42,42,7,42)"
