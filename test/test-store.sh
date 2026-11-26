#!/usr/bin/env bash
# Runs a command with a Nix daemon for a separate test store. The
# command gets the daemon's socket in TEST_DAEMON_SOCKET and a `nix`
# that talks to that store in PATH.
#
# Usage: test/test-store.sh COMMAND [ARGUMENT...]
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
store_root=${TEST_STORE_ROOT:-/tmp/cabal-sandstone-test-store}
features='nix-command ca-derivations dynamic-derivations'

nix_package=$(nix-build "$repository" -A nix --no-out-link)
export PATH=$nix_package/bin:$PATH

# The machine's Nix configuration names settings that only its own
# daemon understands.
export NIX_CONF_DIR=$store_root/etc
export NIX_USER_CONF_FILES=
mkdir -p "$NIX_CONF_DIR"
# The daemon takes max-jobs from each client, and a client without a
# setting sends the default of 1, which builds one derivation at a time.
# The test store takes outputs from the machine's store, and the
# realisations of content-addressed derivations there aren't signed. The
# tool's executable is content-addressed, so nix-build needs the features
# to evaluate it.
printf 'max-jobs = 16\nrequire-sigs = false\nextra-experimental-features = %s\n' "$features" > "$NIX_CONF_DIR/nix.conf"

export TEST_STORE_ROOT=$store_root
export TEST_DAEMON_SOCKET=$store_root/nix/var/nix/daemon-socket/socket
mkdir -p "$(dirname "$TEST_DAEMON_SOCKET")"
rm -f "$TEST_DAEMON_SOCKET"

nix daemon \
  --store "$store_root" \
  --extra-experimental-features "$features" \
  --extra-system-features builder-rpc-v0 \
  --substituters 'daemon?trusted=1 https://cache.nixos.org' \
  &
daemon_process=$!
trap 'kill $daemon_process 2>/dev/null || true' EXIT

for _ in $(seq 100); do
  [ -S "$TEST_DAEMON_SOCKET" ] && break
  sleep 0.1
done
[ -S "$TEST_DAEMON_SOCKET" ] || { echo "the test daemon did not create $TEST_DAEMON_SOCKET" >&2; exit 1; }

"$@"
