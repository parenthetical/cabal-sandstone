# Shared by test/test-store.sh and test/run-tests.sh: a Nix daemon for a
# separate test store, and the environment of the commands that use it.
# Expects $repository.

test_store_root=${TEST_STORE_ROOT:-/tmp/cabal-sandstone-test-store}
test_daemon_socket=$test_store_root/nix/var/nix/daemon-socket/socket
test_nix_package=$(nix-build "$repository" -A nix --no-out-link)
test_daemon_features='nix-command ca-derivations dynamic-derivations'

# Runs a command with the test store in TEST_STORE_ROOT, the daemon's
# socket in TEST_DAEMON_SOCKET and a `nix` that reads the test store's
# settings, since the machine's configuration names settings that only its
# own daemon understands. That `nix` still uses the machine's store unless
# a command passes --store: the tests build the tool there and copy it to
# the test store.
in_test_store() {
  env PATH="$test_nix_package/bin:$PATH" \
    NIX_CONF_DIR="$test_store_root/etc" NIX_USER_CONF_FILES= \
    TEST_STORE_ROOT="$test_store_root" TEST_DAEMON_SOCKET="$test_daemon_socket" \
    "$@"
}

# Starts the daemon and sets test_daemon_process. It isn't a job of the
# shell, so `jobs` and `wait` don't count it.
start_test_daemon() {
  mkdir -p "$test_store_root/etc" "$(dirname "$test_daemon_socket")"
  # The daemon takes max-jobs from each client, and a client without a
  # setting sends the default of 1, which builds one derivation at a time.
  # The test store takes outputs from the machine's store, and the
  # realisations of content-addressed derivations there aren't signed. The
  # tool's executable is content-addressed, so nix-build needs the features
  # to evaluate it.
  printf 'max-jobs = 16\nrequire-sigs = false\nextra-experimental-features = %s\n' "$test_daemon_features" \
    > "$test_store_root/etc/nix.conf"
  rm -f "$test_daemon_socket"
  # Not in_test_store: bash runs a function in the background in a
  # subshell, so $! would be the subshell's process, and killing it would
  # leave the daemon running. env execs nix.
  env PATH="$test_nix_package/bin:$PATH" NIX_CONF_DIR="$test_store_root/etc" NIX_USER_CONF_FILES= \
    nix daemon \
    --store "$test_store_root" \
    --extra-experimental-features "$test_daemon_features" \
    --extra-system-features builder-rpc-v0 \
    --substituters 'daemon?trusted=1 https://cache.nixos.org' \
    &
  test_daemon_process=$!
  disown "$test_daemon_process"
  for _ in $(seq 100); do
    [ -S "$test_daemon_socket" ] && return 0
    sleep 0.1
  done
  echo "the test daemon did not create $test_daemon_socket" >&2
  return 1
}

stop_test_daemon() {
  kill "$test_daemon_process" 2>/dev/null || true
}
