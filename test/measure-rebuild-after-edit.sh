#!/usr/bin/env bash
# Measures a rebuild after an edit that changes a module's interface,
# using this checkout's backend and cabal fork, since the backend protocol
# changes with the fork.
#
# Usage: test/measure-rebuild-after-edit.sh PACKAGE_DIRECTORY MODULE_FILE INSTALL_DERIVATION_NAME
# For example: test/measure-rebuild-after-edit.sh ~/mywork/reflex/reflex_2026-10-10-many-improvements
#   src/Reflex/Spider/Internal.hs reflex-0.10.0.0-inplace
# MODULE_FILE is relative to PACKAGE_DIRECTORY. The copy, the logs and
# the trace go to BENCHMARK_ROOT, or to a new directory that it prints.
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
# The Nix wrapper sends Nix's log to NIX_TIMING_LOG instead of to the
# backend, so the units output would have nothing to read.
export CABAL_SANDSTONE_OUTPUT=logs
package_directory=$1 module_file=$2 install_derivation_name=$3
results_directory=${BENCHMARK_ROOT:-$(mktemp -d /tmp/cabal-sandstone-rebuild-after-edit.XXXX)}
mkdir -p "$results_directory"
echo "results: $results_directory"

backend=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal_fork=$(nix-build "$repository" -A cabal-fork --no-out-link)
export CABAL_BUILD_BACKEND=$backend/bin/cabal-sandstone-build-backend
cabal() { "$cabal_fork/bin/cabal" "$@"; }
echo "backend: $CABAL_BUILD_BACKEND"
echo "cabal: $cabal_fork/bin/cabal"

package_copy=$results_directory/package
rm -rf "$package_copy"
mkdir -p "$package_copy"
git -C "$package_directory" ls-files -z | (cd "$package_directory" && xargs -0 cp --parents -t "$package_copy")

timestamp_lines() {
  perl -MTime::HiRes=time -ne 'BEGIN{$|=1} printf "%.3f %s", time, $_'
}

cd "$package_copy"
cabal build 2>&1 | timestamp_lines > "$results_directory/warm-up.log"
echo "warm-up build done"

printf '\nmeasureRebuildAfterEdit :: Int\nmeasureRebuildAfterEdit = 1\n' >> "$module_file"
mkdir -p "$results_directory/nix-wrapper"
ln -sf "$repository/test/nix-timestamped-json-log.sh" "$results_directory/nix-wrapper/nix"
export NIX_TIMING_LOG=$results_directory/nix-json.log
rm -f "$NIX_TIMING_LOG"
start=$(date +%s.%N)
echo "$start" > "$results_directory/start"
PATH=$results_directory/nix-wrapper:$PATH cabal build 2>&1 | timestamp_lines > "$results_directory/rebuild.log"
end=$(date +%s.%N)
echo "rebuild: $(awk "BEGIN { print $end - $start }") s"

python3 -I "$repository/test/measure-nix-events.py" "$NIX_TIMING_LOG" "$start" > "$results_directory/events.txt"

resolved_install_derivation=$(grep -o "resolved derivation: '[^']*-$install_derivation_name\.drv' -> '[^']*'" "$NIX_TIMING_LOG" \
  | tail -1 | sed "s/.* -> '\([^']*\)'/\1/")
if [ -z "$resolved_install_derivation" ]; then
  echo "the log doesn't have the resolved install derivation of $install_derivation_name" >&2
  exit 1
fi
echo "resolved install derivation: $resolved_install_derivation"
rm -rf "$results_directory/install-trace"
python3 -I "$repository/test/trace-builder-outside-sandbox.py" "$resolved_install_derivation" "$results_directory/install-trace" \
  | tee "$results_directory/install-trace.txt"
