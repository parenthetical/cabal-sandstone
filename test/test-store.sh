#!/usr/bin/env bash
# Runs a command with a Nix daemon for a separate test store. The
# command gets the daemon's socket in TEST_DAEMON_SOCKET and a `nix`
# that talks to that store in PATH. When TEST_DAEMON_SOCKET is set
# already, a daemon for the store runs (test/run-tests.sh starts one for
# all the tests it runs), and the command uses that one.
#
# Usage: test/test-store.sh COMMAND [ARGUMENT...]
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
source "$repository/test/test-daemon.sh"

if [ -n "${TEST_DAEMON_SOCKET:-}" ]; then
  in_test_store "$@"
  exit
fi
start_test_daemon
trap stop_test_daemon EXIT
in_test_store "$@"
