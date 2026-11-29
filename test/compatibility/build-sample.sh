#!/usr/bin/env bash
# Builds the next COUNT (default 50) packages of choose-sample's sample
# that RESULTS-DIRECTORY/results.tsv doesn't have yet, each as a
# dependency of a stub package, in batches of BATCH_SIZE (default 100).
# For each batch, cabal plans the packages (PACKAGE_JOBS, default 8, at a
# time) and the backend writes their project derivations, which one nix
# build builds together. Then each package is built with the backend
# again, which links the results, and with plain cabal if that fails.
# The batch build's signal 9 kills go to kills.tsv, its time and store
# growth to batches.tsv.
#
# Before each batch, when /nix/store has less than MINIMUM_FREE_GIGABYTES
# (default 40) free, it collects garbage, and stops if that isn't enough.
# Deleting a passing package's project drops its units' roots.
#
# Usage: test/compatibility/build-sample.sh RESULTS-DIRECTORY [COUNT]
set -euo pipefail

[ $# -ge 1 ] || { echo "Usage: test/compatibility/build-sample.sh RESULTS-DIRECTORY [COUNT]" >&2; exit 1; }
repository=$(cd "$(dirname "$0")/../.." && pwd)
results=$(mkdir -p "$1" && cd "$1" && pwd)
count=${2:-50}
minimum_free_gigabytes=${MINIMUM_FREE_GIGABYTES:-40}
package_timeout_seconds=${PACKAGE_TIMEOUT_SECONDS:-7200}
batch_timeout_seconds=${BATCH_TIMEOUT_SECONDS:-14400}
batch_size=${BATCH_SIZE:-100}
package_jobs=${PACKAGE_JOBS:-8}

# The index-state of a results directory stays the one it was made with,
# since its sample depends on it.
[ -e "$results/index-state" ] || echo 2026-11-26T00:00:00Z > "$results/index-state"
index_state=$(cat "$results/index-state")

# The links keep the programs alive through garbage collections.
mkdir -p "$results/programs"
nix-build "$repository/test/compatibility" -A tool -o "$results/programs/tool" > /dev/null
nix-build "$repository/test/compatibility" -A choose-sample -o "$results/programs/choose-sample" > /dev/null
nix-build "$repository" -A cabal-fork -o "$results/programs/cabal" > /dev/null
nix-build "$repository" -A testGhc -o "$results/programs/ghc" > /dev/null
cabal=$results/programs/cabal/bin/cabal
ghc=$results/programs/ghc/bin/ghc

# The variables of the user's own setup of the tool would override the
# wrapper's defaults, such as its pkg-config map.
unset CABAL_BUILD_BACKEND
for variable in $(compgen -e | grep '^CABAL_SANDSTONE_' || true); do unset "$variable"; done
export CABAL_DIR=$results/cabal-directory

if [ ! -e "$CABAL_DIR/packages/hackage.haskell.org/01-index.tar" ]; then
  "$cabal" update "hackage.haskell.org,$index_state"
fi

if [ ! -e "$results/sample.tsv" ]; then
  "$results/programs/ghc/bin/ghc-pkg" list --global --simple-output > "$results/global-packages"
  "$results/programs/choose-sample/bin/choose-sample" "$index_state" "$results/global-packages" "$results"
fi

if [ ! -e "$results/results.tsv" ]; then
  printf 'name\tversion\treverse-dependencies\tfeatures\toutcome\tbackend-failure\tfailed-derivation\tplain-failure\tseconds\tstore-growth-mib\n' \
    > "$results/results.tsv"
fi

# cabal can't parse an empty version, so it accepts any version.
mkdir -p "$results/programs/pkg-config-with-every-module"
cat > "$results/programs/pkg-config-with-every-module/pkg-config" <<SCRIPT
#!/bin/sh
case \$1 in
  --version) echo 0.29.2 ;;
  --list-all) cat '$results/pkg-config-modules' ;;
  --modversion) shift; for module in "\$@"; do echo; done ;;
  *) exit 1 ;;
esac
SCRIPT
chmod +x "$results/programs/pkg-config-with-every-module/pkg-config"

free_gigabytes() { df -B1G --output=avail /nix/store | tail -n 1 | tr -d ' '; }
used_mebibytes() { df -B1M --output=used /nix/store | tail -n 1 | tr -d ' '; }

write_project() {
  local project=$1 name=$2 version=$3 library=$4 executables=$5 tools="" executable
  mkdir -p "$project/src"
  printf 'packages: .\nindex-state: %s\n' "$index_state" > "$project/cabal.project"
  echo 'module Stub where' > "$project/src/Stub.hs"
  for executable in ${executables//,/ }; do
    [ "$executable" = - ] || tools+="${tools:+, }$name:$executable ==$version"
  done
  {
    printf 'cabal-version: 3.0\nname: compatibility-stub\nversion: 0\nbuild-type: Simple\n\n'
    printf 'library\n  default-language: Haskell2010\n  hs-source-dirs: src\n  exposed-modules: Stub\n'
    if [ "$library" = yes ]; then
      printf '  build-depends: base, %s ==%s\n' "$name" "$version"
    else
      printf '  build-depends: base\n'
    fi
    [ -z "$tools" ] || printf '  build-tool-depends: %s\n' "$tools"
  } > "$project/compatibility-stub.cabal"
}

# The name of the first derivation in the log whose builder failed, as
# opposed to those that failed because a dependency did.
failed_derivation() {
  awk '
    match($0, /Cannot build .\/nix\/store\/[a-z0-9]+-[^\x27]+\.drv/) {
      candidate = substr($0, RSTART + 58, RLENGTH - 62)
      next
    }
    candidate != "" && /Reason: builder failed/ { print candidate; exit }
    { candidate = "" }
  ' "$1"
}

# Cabal's configure checks the headers and C libraries of a unit. The
# linker names Haskell libraries -lHS....
missing_c_library() {
  grep -q -e 'Missing (or bad) C librar' -e 'Missing (or bad) header file' "$1" \
    || grep 'cannot find -l' "$1" | grep -q -v 'cannot find -lHS'
}

# Such as LLVM's opt for a package that compiles with -fllvm.
missing_program() {
  grep -q -e 'could not execute: ' -e 'is required but it could not be found' -e "Couldn't figure out LLVM version" "$1"
}

backend_failure() {
  local log=$1 derivation
  derivation=$(failed_derivation "$log")
  if grep -q '^harness: timed out' "$log"; then echo timeout
  elif grep -q 'signal 9' "$log"; then echo signal-9
  elif grep -q "the pkg-config map doesn't have\|not found in the pkg-config database" "$log"; then echo pkg-config-map
  elif missing_c_library "$log"; then echo extra-libraries
  else
    case $derivation in
      "") if grep -q 'Could not resolve dependencies' "$log"; then echo plan; else echo unknown; fi ;;
      compile-*) echo compile ;;
      *-configured) if grep -q 'configure: error' "$log"; then echo configure-script; else echo configure; fi ;;
      *-registration) echo planned-registration ;;
      *-package-db) echo package-database ;;
      pkg-config-*.drv) echo pkg-config-resolver ;;
      project.drv) echo project ;;
      *.drv) echo unit-plan ;;
      *-source | *-skeleton | *.tar.gz) echo source ;;
      compiler-description) echo compiler-description ;;
      # A unit built whole compiles its modules in its install derivation.
      *) if grep -q "^$derivation> .*\] Compiling " "$log"; then echo whole-unit; else echo install; fi ;;
    esac
  fi
}

plain_failure() {
  local log=$1
  if grep -q '^harness: timed out' "$log"; then echo timeout
  elif grep -q 'not found in the pkg-config database' "$log" || missing_c_library "$log"; then
    echo missing-library
  elif missing_program "$log"; then echo missing-program
  elif grep -q 'Could not resolve dependencies' "$log"; then echo plan
  else echo build
  fi
}

# The commands' standard input is not the sample that the loop reads.
run_logged() {
  local log=$1 status=0
  shift
  timeout --kill-after=60 "$package_timeout_seconds" "$@" < /dev/null > "$log" 2>&1 || status=$?
  if [ "$status" = 124 ] || [ "$status" = 137 ]; then
    echo "harness: timed out after $package_timeout_seconds seconds" >> "$log"
  fi
  return "$status"
}

backend_build() {
  local project=$1 log=$2
  (cd "$project" && CABAL_BUILD_BACKEND=$results/programs/tool/bin/cabal-sandstone-build-backend \
     run_logged "$log" "$cabal" build all)
}

killed_derivations() {
  awk '
    match($0, /Cannot build .\/nix\/store\/[a-z0-9]+-[^\x27]+\.drv/) {
      candidate = substr($0, RSTART + 58, RLENGTH - 62)
      next
    }
    candidate != "" && /signal 9/ { print candidate }
    { candidate = "" }
  ' "$1" | sort -u
}

# The sample's lines of the packages that results.tsv doesn't have.
pending_packages() {
  awk -F '\t' '
    NR == FNR { if (FNR > 1) recorded[$1 "\t" $2] = 1; next }
    FNR > 1 && !(($1 "\t" $2) in recorded)
  ' "$results/results.tsv" "$results/sample.tsv"
}

# Writes the package's project, checks its plan, and has the backend
# write the project derivation for the batch's nix build.
prepare_package() {
  local name=$1 version=$2 library=$3 executables=$4
  local project=$results/projects/$name-$version logs=$results/logs/$name-$version
  rm -rf "$project" "$logs"
  mkdir -p "$logs"
  write_project "$project" "$name" "$version" "$library" "$executables"
  if (cd "$project" && PATH=$results/programs/pkg-config-with-every-module:$PATH \
        run_logged "$logs/plan-check.log" "$cabal" build all --dry-run --builddir=dist-plan-check -w "$ghc"); then
    (cd "$project" && CABAL_BUILD_BACKEND=$results/programs/tool/bin/cabal-sandstone-build-backend \
       CABAL_SANDSTONE_PROJECT_DERIVATION_FILE=$logs/project-derivation \
       run_logged "$logs/project-derivation.log" "$cabal" build all) || true
  else
    touch "$logs/no-plan"
  fi
}

# Builds the package with the backend after the batch's nix build, which
# also retries what a kill stopped there, and writes its result line.
finish_package() {
  local name=$1 version=$2 reverse_dependencies=$3 features=$4
  local package=$name-$version
  local project=$results/projects/$name-$version logs=$results/logs/$name-$version
  local outcome="" backend_failure_kind="" derivation="" plain_failure_kind="" seconds="" growth=""
  local used_before start backend_log
  if [ -e "$logs/no-plan" ]; then
    outcome=no-plan
  else
    used_before=$(used_mebibytes)
    start=$SECONDS
    if backend_build "$project" "$logs/backend.log"; then
      outcome=passed
    elif [ "$(backend_failure "$logs/backend.log")" = signal-9 ] && backend_build "$project" "$logs/backend-retry.log"; then
      outcome=passed-after-signal-9
    fi
    seconds=$((SECONDS - start))
    growth=$(($(used_mebibytes) - used_before))

    if [ -z "$outcome" ]; then
      backend_log=$logs/backend.log
      [ ! -e "$logs/backend-retry.log" ] || backend_log=$logs/backend-retry.log
      backend_failure_kind=$(backend_failure "$backend_log")
      derivation=$(failed_derivation "$backend_log")
      echo "$package: the backend failed ($backend_failure_kind), building with plain cabal" >&2
      if (cd "$project" && run_logged "$logs/plain.log" \
            nix-shell "$repository/test/compatibility" -A plainCabalShell \
              --argstr pkgConfigModulesFile "$results/pkg-config-modules" \
              --run "$(printf '%q ' "$cabal" build all --builddir=dist-plain -w "$ghc")"); then
        outcome=backend-fails
      else
        plain_failure_kind=$(plain_failure "$logs/plain.log")
        # A library or program that the harness doesn't have says nothing
        # about the compiler.
        case $plain_failure_kind in
          missing-library | missing-program) outcome=$plain_failure_kind ;;
          *) outcome=plain-cabal-fails ;;
        esac
      fi
    fi
  fi

  echo "$package: $outcome${backend_failure_kind:+ ($backend_failure_kind)}" >&2
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$version" "$reverse_dependencies" "$features" \
    "$outcome" "${backend_failure_kind:--}" "${derivation:--}" "${plain_failure_kind:--}" "${seconds:--}" "${growth:--}" >> "$results/results.tsv"
  case $outcome in
    passed | passed-after-signal-9 | no-plan) rm -rf "$project" ;;
  esac
}

[ -e "$results/kills.tsv" ] || printf 'batch\tderivation\n' > "$results/kills.tsv"
[ -e "$results/batches.tsv" ] || printf 'batch\tpackages\tproject-derivations\tseconds\tstore-growth-mib\n' > "$results/batches.tsv"
mapfile -t pending < <(pending_packages | head -n "$count")

for ((batch_start = 0; batch_start < ${#pending[@]}; batch_start += batch_size)); do
  batch=("${pending[@]:batch_start:batch_size}")
  if [ "$(free_gigabytes)" -lt "$minimum_free_gigabytes" ]; then
    echo "collecting garbage: the store's file system has less than $minimum_free_gigabytes GB free" >&2
    nix-store --gc < /dev/null >> "$results/garbage-collection.log" 2>&1
    if [ "$(free_gigabytes)" -lt "$minimum_free_gigabytes" ]; then
      echo "stopping: garbage collection left less than $minimum_free_gigabytes GB free" >&2
      break
    fi
  fi
  batch_name=$(date +%Y%m%dT%H%M%S)
  batch_directory=$results/batches/$batch_name
  mkdir -p "$batch_directory"

  echo "batch $batch_name: planning ${#batch[@]} packages" >&2
  for line in "${batch[@]}"; do
    IFS=$'\t' read -r name version _reverse_dependencies _direct_reverse_dependencies library executables _rest <<< "$line"
    prepare_package "$name" "$version" "$library" "$executables" &
    while [ "$(jobs -rp | wc -l)" -ge "$package_jobs" ]; do wait -n || true; done
  done
  wait

  installables=()
  for line in "${batch[@]}"; do
    IFS=$'\t' read -r name version _rest <<< "$line"
    project_derivation_file=$results/logs/$name-$version/project-derivation
    [ ! -e "$project_derivation_file" ] || installables+=("$(cat "$project_derivation_file")")
  done
  echo "batch $batch_name: building ${#installables[@]} project derivations" >&2
  used_before=$(used_mebibytes)
  start=$SECONDS
  if [ "${#installables[@]}" -gt 0 ]; then
    # The out-links keep what the batch built until its packages link it.
    timeout --kill-after=60 "$batch_timeout_seconds" \
      nix --extra-experimental-features 'nix-command ca-derivations dynamic-derivations' \
        build --keep-going --out-link "$batch_directory/result" "${installables[@]}" \
        < /dev/null > "$batch_directory/build.log" 2>&1 || true
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$batch_name" "${#batch[@]}" "${#installables[@]}" \
    "$((SECONDS - start))" "$(($(used_mebibytes) - used_before))" >> "$results/batches.tsv"
  if [ -e "$batch_directory/build.log" ]; then
    killed_derivations "$batch_directory/build.log" | sed "s/^/$batch_name\t/" >> "$results/kills.tsv"
  fi

  for line in "${batch[@]}"; do
    IFS=$'\t' read -r name version reverse_dependencies _direct_reverse_dependencies _library _executables _tested features _reason <<< "$line"
    finish_package "$name" "$version" "$reverse_dependencies" "$features" &
    while [ "$(jobs -rp | wc -l)" -ge "$package_jobs" ]; do wait -n || true; done
  done
  wait
  rm -f "$batch_directory"/result*
done
