#!/usr/bin/env bash
# Measures cabal build and cabal-sandstone on the Cabal repository itself,
# in the cases of simonmar/cabal-buck2's comparison with Buck2: a clean
# build of the local packages, then a rebuild after adding a constructor to
# Language.Haskell.Extension.KnownExtension, each with optimisation and with
# -O0 and dynamic executables. The Hackage dependencies are built before
# the first measured build, in cabal's store and in the Nix store.
#
# Deleting dist-newstyle doesn't make a clean build for the backend, since
# the Nix store keeps every compile output. Each run sets a ghc option of its
# own instead, for the local packages and for hackage-security, which cabal
# builds inplace because it depends on Cabal-syntax. That changes their
# derivations and leaves the other dependencies' derivations as they are. The
# edit adds a constructor of its own for the same reason.
#
# Usage: BENCHMARK_ROOT=DIRECTORY [BENCHMARK_RUNS=3] [BENCHMARK_FIRST_RUN=1]
#        [BENCHMARK_WARM_UP_TOOLS="cabal sandstone"] test/measure-cabal-project.sh
# DIRECTORY holds a checkout of haskell/cabal in project/, the CABAL_DIR in
# cabal-dir/ (after cabal update) and an index-state in
# project/cabal.project.local. Logs go to logs/, times to results.tsv.
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
# This script reads Nix's "building '…'" lines from the build's log.
export CABAL_SANDSTONE_OUTPUT=logs
root=${BENCHMARK_ROOT:?set BENCHMARK_ROOT}
runs=${BENCHMARK_RUNS:-3}
project=$root/project
logs=$root/logs
results=$root/results.tsv
edited_module=Cabal-syntax/src/Language/Haskell/Extension.hs
mkdir -p "$logs"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)/bin/ghc
export CABAL_DIR=$root/cabal-dir

index_state=$(grep '^index-state:' "$project/cabal.project.local")
[ -f "$results" ] || printf 'run\tmode\ttool\tcase\tseconds\tmodules compiled\n' > "$results"

mode_flags() {
  case $1 in
    optimised) ;;
    unoptimised) echo --disable-optimisation --enable-executable-dynamic ;;
  esac
}

backend_of() {
  case $1 in
    cabal) echo "" ;;
    sandstone) echo "$tool/bin/cabal-sandstone-build-backend" ;;
  esac
}

# The backend chooses the compiler itself and rejects -w.
compiler_flags() {
  case $1 in
    cabal) echo -w "$ghc" ;;
    sandstone) ;;
  esac
}

build() {
  local tool_name=$1 mode=$2
  # shellcheck disable=SC2046
  (cd "$project" && CABAL_BUILD_BACKEND=$(backend_of "$tool_name") \
    "$cabal" build all --enable-tests --enable-benchmarks -j $(compiler_flags "$tool_name") $(mode_flags "$mode"))
}

# ghc --make prints a line per module for cabal; Nix prints a line per
# compile derivation that it builds for the backend.
modules_compiled() {
  case $1 in
    cabal) grep -c '\] Compiling ' "$2" || true ;;
    sandstone) grep -c "building '/nix/store/[a-z0-9]*-compile-" "$2" || true ;;
  esac
}

timed_build() {
  local run=$1 mode=$2 tool_name=$3 case_name=$4
  local log=$logs/$run-$mode-$tool_name-$case_name.log start end
  start=${EPOCHREALTIME/./}
  build "$tool_name" "$mode" > "$log" 2>&1 || { tail -50 "$log"; echo "FAILED: $log" >&2; exit 1; }
  end=${EPOCHREALTIME/./}
  local tenths=$(( (end - start) / 100000 ))
  printf '%s\t%s\t%s\t%s\t%d.%d\t%s\n' "$run" "$mode" "$tool_name" "$case_name" \
    $((tenths / 10)) $((tenths % 10)) \
    "$(modules_compiled "$tool_name" "$log")" | tee -a "$results"
}

# A new ghc option for the units that cabal builds inplace, and the
# unedited module.
start_clean() {
  local run_id=$1
  git -C "$project" checkout --quiet -- "$edited_module"
  rm -rf "$project/dist-newstyle"
  printf '%s\nprogram-options\n  ghc-options: -DBENCHMARK_RUN=%s\npackage hackage-security\n  ghc-options: -DBENCHMARK_RUN=%s\n' \
    "$index_state" "$run_id" "$run_id" > "$project/cabal.project.local"
}

add_extension() {
  local run_id=$1
  sed -i "s/^    Modifiers\$/    Modifiers\n  | BenchmarkExtension$run_id/" "$project/$edited_module"
  grep -q "BenchmarkExtension$run_id" "$project/$edited_module"
}

# The backend's builder derivations name the tool's executable, so a new
# build of the tool needs a warm-up even when cabal's store is full.
for mode in optimised unoptimised; do
  for tool_name in ${BENCHMARK_WARM_UP_TOOLS-cabal sandstone}; do
    start_clean "warm-up-$mode-$tool_name"
    echo "warm-up: $mode $tool_name"
    build "$tool_name" "$mode" > "$logs/warm-up-$mode-$tool_name.log" 2>&1 \
      || { tail -50 "$logs/warm-up-$mode-$tool_name.log"; exit 1; }
  done
done

for run in $(seq "${BENCHMARK_FIRST_RUN:-1}" "$runs"); do
  for mode in optimised unoptimised; do
    for tool_name in cabal sandstone; do
      run_id=$(date +%s%N)
      start_clean "$run_id"
      timed_build "$run" "$mode" "$tool_name" clean
      add_extension "$run_id"
      timed_build "$run" "$mode" "$tool_name" edit
    done
  done
done
git -C "$project" checkout --quiet -- "$edited_module"
