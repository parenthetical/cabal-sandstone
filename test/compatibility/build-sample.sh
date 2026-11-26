#!/usr/bin/env bash
# Builds the next COUNT (default 50) packages of choose-sample's sample
# that RESULTS-DIRECTORY/results.tsv doesn't have yet, each as a
# dependency of a stub package, with the build backend and, if that
# fails, with plain cabal. When /nix/store has less than
# MINIMUM_FREE_GIGABYTES (default 40) free, it collects garbage, and
# stops if that isn't enough. Deleting a passing package's project drops
# its units' roots.
#
# Usage: test/compatibility/build-sample.sh RESULTS-DIRECTORY [COUNT]
set -euo pipefail

[ $# -ge 1 ] || { echo "Usage: test/compatibility/build-sample.sh RESULTS-DIRECTORY [COUNT]" >&2; exit 1; }
repository=$(cd "$(dirname "$0")/../.." && pwd)
results=$(mkdir -p "$1" && cd "$1" && pwd)
count=${2:-50}
minimum_free_gigabytes=${MINIMUM_FREE_GIGABYTES:-40}
package_timeout_seconds=${PACKAGE_TIMEOUT_SECONDS:-7200}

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

has_result() {
  awk -F '\t' -v name="$1" -v version="$2" '$1 == name && $2 == version { found = 1 } END { exit !found }' "$results/results.tsv"
}

backend_build() {
  (cd "$project" && CABAL_BUILD_BACKEND=$results/programs/tool/bin/cabal-sandstone-build-backend \
     run_logged "$1" "$cabal" build all -w "$ghc")
}

built=0
while IFS=$'\t' read -r name version reverse_dependencies _direct library executables _tested features _reason; do
  [ "$name" != name ] || continue
  [ "$built" -lt "$count" ] || break
  if has_result "$name" "$version"; then continue; fi
  if [ "$(free_gigabytes)" -lt "$minimum_free_gigabytes" ]; then
    echo "collecting garbage: the store's file system has less than $minimum_free_gigabytes GB free" >&2
    nix-store --gc < /dev/null >> "$results/garbage-collection.log" 2>&1
    if [ "$(free_gigabytes)" -lt "$minimum_free_gigabytes" ]; then
      echo "stopping: garbage collection left less than $minimum_free_gigabytes GB free" >&2
      break
    fi
  fi

  package=$name-$version
  project=$results/projects/$package
  logs=$results/logs/$package
  rm -rf "$project" "$logs"
  mkdir -p "$logs"
  write_project "$project" "$name" "$version" "$library" "$executables"
  echo "$package: checking the plan" >&2
  built=$((built + 1))

  outcome="" backend_failure_kind="" derivation="" plain_failure_kind="" seconds="" growth=""
  if ! (cd "$project" && PATH=$results/programs/pkg-config-with-every-module:$PATH \
          run_logged "$logs/plan-check.log" "$cabal" build all --dry-run --builddir=dist-plan-check -w "$ghc"); then
    outcome=no-plan
  else
    echo "$package: building with the backend" >&2
    used_before=$(used_mebibytes)
    start=$SECONDS
    if backend_build "$logs/backend.log"; then
      outcome=passed
    elif [ "$(backend_failure "$logs/backend.log")" = signal-9 ] && backend_build "$logs/backend-retry.log"; then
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
done < "$results/sample.tsv"
