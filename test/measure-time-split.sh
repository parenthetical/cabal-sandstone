#!/usr/bin/env bash
# Measures a clean -O0 build of the Cabal repository's local packages with
# cabal-sandstone and with plain cabal: the build's time, its CPU time by
# process (measure-cpu-split.py), and for the backend the phases of a
# sample of compile derivations (measure-compile-phases.py, skipped when
# BENCHMARK_SAMPLES is 0) and the critical path of the derivations that it
# built (measure-critical-path.py) and the project derivation's progress
# (measure-project-builder.py). Each line of a build's log starts with the
# time it arrived. A warm-up build
# first builds the dependencies; the measured build gets a ghc option of
# its own, so only the local packages build.
#
# Usage: BENCHMARK_ROOT=DIRECTORY [BENCHMARK_SAMPLES=30]
#        [BENCHMARK_TOOLS="sandstone cabal"] test/measure-time-split.sh
# DIRECTORY is set up as for measure-cabal-project.sh. The logs and reports
# go to logs/time-split-TIMESTAMP-*.
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
# This script reads Nix's "building '…'" lines from the build's log.
export CABAL_SANDSTONE_OUTPUT=logs
root=${BENCHMARK_ROOT:?set BENCHMARK_ROOT}
samples=${BENCHMARK_SAMPLES:-30}
project=$root/project
logs=$root/logs
mkdir -p "$logs"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)/bin/ghc
export CABAL_DIR=$root/cabal-dir
index_state=$(grep '^index-state:' "$project/cabal.project.local")
prefix=$logs/time-split-$(date +%Y%m%dT%H%M%S)

build() {
  local backend="" compiler_flags=()
  case $1 in
    sandstone) backend=$tool/bin/cabal-sandstone-build-backend ;;
    cabal) compiler_flags=(-w "$ghc") ;;
  esac
  (cd "$project" && CABAL_BUILD_BACKEND=$backend \
    "$cabal" build all --enable-tests --enable-benchmarks -j "${compiler_flags[@]}" \
    --disable-optimisation --enable-executable-dynamic) 2>&1 | timestamp_lines
}

# Each line with the time it arrived, in seconds since the epoch.
timestamp_lines() {
  local line
  while IFS= read -r line; do
    printf '%s %s\n' "$EPOCHREALTIME" "$line"
  done
}

# A new ghc option for the units that cabal builds inplace.
start_clean() {
  rm -rf "$project/dist-newstyle"
  printf '%s\nprogram-options\n  ghc-options: -DBENCHMARK_RUN=%s\npackage hackage-security\n  ghc-options: -DBENCHMARK_RUN=%s\n' \
    "$index_state" "$1" "$1" > "$project/cabal.project.local"
}

for tool_name in ${BENCHMARK_TOOLS-sandstone cabal}; do
  start_clean "warm-up-$(date +%s%N)"
  echo "warm-up: $tool_name"
  build "$tool_name" > "$prefix-warm-up-$tool_name.log" 2>&1 \
    || { tail -50 "$prefix-warm-up-$tool_name.log"; exit 1; }

  start_clean "$(date +%s%N)"
  stop_file=$prefix-$tool_name.stop
  python3 -I "$repository/test/measure-cpu-split.py" 3600 0.5 "$stop_file" > "$prefix-cpu-$tool_name.txt" &
  sampler=$!
  start=${EPOCHREALTIME/./}
  if ! build "$tool_name" > "$prefix-build-$tool_name.log" 2>&1; then
    touch "$stop_file"
    wait "$sampler"
    tail -50 "$prefix-build-$tool_name.log"
    exit 1
  fi
  end=${EPOCHREALTIME/./}
  echo "$start $end" > "$prefix-window-$tool_name.txt"
  touch "$stop_file"
  wait "$sampler"
  rm -f "$stop_file"
  tenths=$(( (end - start) / 100000 ))
  echo "$tool_name: clean build in $((tenths / 10)).$((tenths % 10)) s" | tee -a "$prefix-summary.txt"
  cat "$prefix-cpu-$tool_name.txt" | tee -a "$prefix-summary.txt"
done

case " ${BENCHMARK_TOOLS-sandstone cabal} " in
  *" sandstone "*)
    read -r start end < "$prefix-window-sandstone.txt"
    python3 -I "$repository/test/measure-critical-path.py" "${start:0:-6}.${start: -6}" "${end:0:-6}.${end: -6}" \
      | tee "$prefix-critical-path.txt"
    python3 -I "$repository/test/measure-project-builder.py" "$prefix-build-sandstone.log" \
      | tee "$prefix-project-builder.txt"
    if [ "$samples" -gt 0 ]; then
      python3 -I "$repository/test/measure-compile-phases.py" "$prefix-build-sandstone.log" "$samples" \
        | tee "$prefix-phases.txt"
    fi
    ;;
esac
git -C "$project" checkout --quiet -- cabal.project.local 2>/dev/null || printf '%s\n' "$index_state" > "$project/cabal.project.local"
