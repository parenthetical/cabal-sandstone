#!/usr/bin/env bash
# Measures what an upgrade of cabal-sandstone costs: a build of the Cabal
# repository in a fresh checkout (dist-newstyle deleted) with the tool that
# built everything, then the same build with a new build of the tool that
# differs by a comment. Every build of the tool gives the executable that
# builder derivations name a new store path, so the second build reruns
# the dependencies' builder derivations.
#
# Usage: BENCHMARK_ROOT=DIRECTORY [MEASUREMENT_NAME=NAME]
#        [TOOL_EDIT=comment|unit-plan] test/measure-tool-upgrade.sh [RUNS]
# DIRECTORY holds a checkout of haskell/cabal in project/, with an
# index-state in project/cabal.project.local, and the CABAL_DIR in
# cabal-dir/ (after cabal update). Logs go to logs/NAME/, times to
# NAME-results.tsv, and the copy of this repository to tool-source/.
# TOOL_EDIT=unit-plan changes an error message in unitPlanBuilder instead of
# a comment, which changes the code of the unit plan builder only.
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
# This script reads Nix's "building '…'" lines from the build's log.
export CABAL_SANDSTONE_OUTPUT=logs
root=${BENCHMARK_ROOT:?set BENCHMARK_ROOT}
runs=${1:-3}
project=$root/project
name=${MEASUREMENT_NAME:-tool-upgrade}
logs=$root/logs/$name
results=$root/$name-results.tsv
tool_source=$root/tool-source
mkdir -p "$logs"

cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal
export CABAL_DIR=$root/cabal-dir

# A copy of the repository whose tool gets a comment of its own per version.
rm -rf "$tool_source"
cp -r "$repository" "$tool_source"
rm -rf "$tool_source/dist-newstyle"
tool_edit=${TOOL_EDIT:-comment}
case $tool_edit in
  comment) edited_module=$tool_source/cabal-sandstone/src/CabalSandstone/Tools.hs ;;
  unit-plan) edited_module=$tool_source/cabal-sandstone/src/CabalSandstone/UnitPlan.hs ;;
esac
cp "$edited_module" "$edited_module.original"

tool_version() {
  local version=$1
  cp "$edited_module.original" "$edited_module"
  case $tool_edit in
    comment) echo "-- tool version $version" >> "$edited_module" ;;
    unit-plan) sed -i "s/\"not a compiler call: \"/\"not a compiler call (tool version $version): \"/" "$edited_module"
               grep -q "tool version $version" "$edited_module" ;;
  esac
  nix-build "$tool_source" -A cabal-sandstone --no-out-link 2> "$logs/tool-$version.log"
}

index_state=$(grep '^index-state:' "$project/cabal.project.local")
git -C "$project" checkout --quiet -- .
printf '%s\n' "$index_state" > "$project/cabal.project.local"

[ -f "$results" ] || printf 'run\tbuild\tseconds\tderivations built\tcompile\tunit plan\tconfigure\tinstall\tmodule tree\tother\n' > "$results"

# Prints the seconds, then the derivations built by kind.
fresh_checkout_build() {
  local tool=$1 log=$2 start end
  rm -rf "$project/dist-newstyle"
  start=${EPOCHREALTIME/./}
  (cd "$project" && CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend \
    "$cabal" build all --enable-tests --enable-benchmarks -j) > "$log" 2>&1 \
    || { tail -30 "$log"; echo "FAILED: $log" >&2; exit 1; }
  end=${EPOCHREALTIME/./}
  local tenths=$(( (end - start) / 100000 ))
  printf '%d.%d\t' $((tenths / 10)) $((tenths % 10))
  python3 - "$log" <<'EOF'
import re, sys
names = re.findall(r"^building '/nix/store/[a-z0-9]{32}-([^']*)\.drv'", open(sys.argv[1]).read(), re.M)
kinds = {"compile": 0, "unit plan": 0, "configure": 0, "install": 0, "module tree": 0, "other": 0}
for name in names:
    if name == "project.drv":
        kinds["other"] += 1
    elif name.startswith("compile-"):
        kinds["compile"] += 1
    elif name.endswith(".drv"):
        kinds["unit plan"] += 1
    elif name.endswith("-configured"):
        kinds["configure"] += 1
    elif name.endswith("-modules"):
        kinds["module tree"] += 1
    elif re.search(r"-(inplace(-[^ ]*)?|[0-9a-f]{64})$", name):
        kinds["install"] += 1
    else:
        kinds["other"] += 1
print("\t".join([str(len(names))] + [str(count) for count in kinds.values()]))
EOF
}

# Compiles get killed with signal 9 now and then under heavy load, and a
# rerun continues where the last one stopped.
echo "warm-up with tool version 0"
tool=$(tool_version 0)
for attempt in 1 2 3; do
  if (fresh_checkout_build "$tool" "$logs/warm-up-$attempt.log" > /dev/null); then break; fi
  [ "$attempt" = 3 ] && exit 1
done

for run in $(seq "$runs"); do
  printf '%s\tsame tool\t%s\n' "$run" "$(fresh_checkout_build "$tool" "$logs/$run-same-tool.log")" | tee -a "$results"
  tool=$(tool_version "$run")
  printf '%s\tnew tool\t%s\n' "$run" "$(fresh_checkout_build "$tool" "$logs/$run-new-tool.log")" | tee -a "$results"
done
rm -rf "$project/dist-newstyle"
