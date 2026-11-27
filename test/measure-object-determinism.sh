#!/usr/bin/env bash
# Measures what -fobject-determinism costs GHC 9.14.1: clean builds of the
# Cabal repository's local packages with plain cabal, with and without the
# flag, optimised and unoptimised. GNU time gives the wall time and the CPU
# time of cabal and the ghc processes it waits for.
#
# Usage: BENCHMARK_ROOT=DIRECTORY [FIRST_RUN=N] test/measure-object-determinism.sh [RUNS]
# DIRECTORY holds a checkout of haskell/cabal in project/, with an
# index-state in project/cabal.project.local, and the CABAL_DIR in
# cabal-dir/ (after cabal update). Logs go to logs/object-determinism/,
# times to object-determinism-results.tsv.
# FIRST_RUN > 1 continues a measurement and skips the warm-up.
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
root=${BENCHMARK_ROOT:?set BENCHMARK_ROOT}
runs=${1:-3}
first_run=${FIRST_RUN:-1}
project=$root/project
logs=$root/logs/object-determinism
results=$root/object-determinism-results.tsv
mkdir -p "$logs"

cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
ghc=$(nix-build "$repository" -A testGhc --no-out-link)/bin/ghc
gnu_time=$(nix-build "$repository" -A pkgs.time --no-out-link)/bin/time
export CABAL_DIR=$root/cabal-dir
export CABAL_BUILD_BACKEND=

index_state=$(grep '^index-state:' "$project/cabal.project.local")
[ -f "$results" ] || printf 'run\tmode\tflag\twall seconds\tuser seconds\tsystem seconds\tmodules compiled\n' > "$results"

mode_flags() {
  case $1 in
    optimised) ;;
    unoptimised) echo --disable-optimisation --enable-executable-dynamic ;;
  esac
}

# hackage-security is built inplace, so it is rebuilt with the local
# packages and gets the same flags.
configure_flag() {
  local ghc_options=$1
  git -C "$project" checkout --quiet -- .
  rm -rf "$project/dist-newstyle"
  printf '%s\nprogram-options\n  ghc-options: %s\npackage hackage-security\n  ghc-options: %s\n' \
    "$index_state" "$ghc_options" "$ghc_options" > "$project/cabal.project.local"
}

build() {
  local mode=$1 log=$2 timing=$3
  # shellcheck disable=SC2046
  (cd "$project" && "$gnu_time" -f '%e\t%U\t%S' -o "$timing" \
    "$cabal" build all --enable-tests --enable-benchmarks -j -w "$ghc" $(mode_flags "$mode")) > "$log" 2>&1 \
    || { tail -30 "$log"; echo "FAILED: $log" >&2; exit 1; }
}

# The Hackage dependencies are in cabal's store already; this builds what
# a newer cabal or GHC changed there.
if [ "$first_run" = 1 ]; then
  for mode in optimised unoptimised; do
    configure_flag ""
    echo "warm-up: $mode"
    build "$mode" "$logs/warm-up-$mode.log" "$logs/warm-up-$mode.time"
  done
fi

for run in $(seq "$first_run" "$runs"); do
  for mode in optimised unoptimised; do
    for flag in without with; do
      case $flag in
        without) configure_flag "" ;;
        with) configure_flag "-fobject-determinism" ;;
      esac
      log=$logs/$run-$mode-$flag.log
      timing=$logs/$run-$mode-$flag.time
      build "$mode" "$log" "$timing"
      printf '%s\t%s\t%s\t%s\t%s\n' "$run" "$mode" "$flag" "$(cat "$timing")" \
        "$(grep -c '\] Compiling ' "$log" || true)" | tee -a "$results"
    done
  done
done
configure_flag ""
