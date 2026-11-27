#!/usr/bin/env bash
# Builds a library with C, C++, assembly and C-- sources, an executable
# that calls them, and an executable whose main-is is a C file. Each
# source gets a compile derivation of its own.
#
# Usage: test/test-store.sh test/extra-sources.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

cp -r "$repository/test/fixtures/extra-sources" "$scratch/project"
for module in src/ExtraSources.hs app/Report.hs app/Exported.hs; do
  echo "-- $scratch" >> "$scratch/project/$module"
done
for source in cbits/add.c cbits/multiply.cpp cbits/answer.S cbits/increment.cmm app/main.c; do
  echo "/* $scratch */" >> "$scratch/project/$source"
done

all_sources="app-main.c cbits-add.c cbits-answer.S cbits-increment.cmm cbits-multiply.cpp "

build_logged "$scratch/project" "$scratch/first.log"
expect_compiled "$scratch/first.log" "Exported ExtraSources Main $all_sources"
expect_only_linking "$scratch/first.log"

project=$(tail -1 "$scratch/first.log")
expect_output "$(run_built "$project" extra-sources-0.1-inplace-extra-sources-report/bin/extra-sources-report)" \
  "$(printf 'C: 5\nC++: 42\nassembly: 17\nCmm: 100')"
expect_output "$(run_built "$project" extra-sources-0.1-inplace-c-main/bin/c-main)" "C main: 50"

# Every source gets the package's skeleton, which has the sources'
# contents, so an edit of one source compiles all of them again, and no
# module.
sed -i 's/return a + b + EXTRA_SOURCES_OFFSET;/return a + b + 1 + EXTRA_SOURCES_OFFSET;/' "$scratch/project/cbits/add.c"
build_logged "$scratch/project" "$scratch/edit.log"
expect_compiled "$scratch/edit.log" "$all_sources"

project=$(tail -1 "$scratch/edit.log")
expect_output "$(run_built "$project" extra-sources-0.1-inplace-extra-sources-report/bin/extra-sources-report)" \
  "$(printf 'C: 6\nC++: 42\nassembly: 17\nCmm: 100')"
expect_output "$(run_built "$project" extra-sources-0.1-inplace-c-main/bin/c-main)" "C main: 60"
