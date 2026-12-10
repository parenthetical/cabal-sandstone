#!/usr/bin/env bash
# Runs tests at the same time, each with a log of its own, and prints a
# line per test as it ends. The tests in the separate test store share
# one test daemon. Exits with 1 when a test failed.
#
# Usage: test/run-tests.sh [-j JOBS] [TEST...]
# TEST is a name such as two-packages. Without one, it runs every test
# but the measurements. JOBS is 4 unless given. The logs go to TEST_LOGS,
# or to a new directory that it prints.
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
jobs=4
if [ "${1:-}" = -j ]; then
  jobs=$2
  shift 2
fi

if [ $# -gt 0 ]; then
  tests=("$@")
else
  # The self-build takes longest, so it starts first.
  tests=(self-build)
  for file in "$repository"/test/*.sh; do
    name=$(basename "$file" .sh)
    case $name in
      lib | test-daemon | test-store | collect-test-store-garbage | build-fixture | run-tests | self-build | measure-* \
        | nix-timestamped-json-log | no-op-build-split) ;;
      *) tests+=("$name") ;;
    esac
  done
fi

# A test's usage line says whether it runs in the test store.
uses_test_store() {
  grep -q "^# Usage: test/test-store.sh test/$1.sh" "$repository/test/$1.sh"
}

logs=${TEST_LOGS:-$(mktemp -d /tmp/cabal-sandstone-test-logs.XXXX)}
mkdir -p "$logs"
echo "logs: $logs"

for name in "${tests[@]}"; do
  if uses_test_store "$name"; then
    source "$repository/test/test-daemon.sh"
    start_test_daemon > "$logs/test-daemon.log" 2>&1
    trap stop_test_daemon EXIT
    break
  fi
done

run_test() {
  local name=$1 start status=PASS
  start=$(date +%s)
  if uses_test_store "$name"; then
    in_test_store "$repository/test/$name.sh" > "$logs/$name.log" 2>&1 || status=FAIL
  else
    "$repository/test/$name.sh" > "$logs/$name.log" 2>&1 || status=FAIL
  fi
  echo "$status $name $(($(date +%s) - start))s" | tee -a "$logs/results"
}

for name in "${tests[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do
    wait -n || true
  done
  run_test "$name" &
done
wait

if grep -q '^FAIL' "$logs/results"; then
  echo "failed, with their logs in $logs:" >&2
  grep '^FAIL' "$logs/results" >&2
  exit 1
fi
