#!/usr/bin/env bash
# Deletes the paths of the test store that nothing keeps alive. It names
# the test store with --store, since the `nix` of test/test-store.sh uses
# the machine's store otherwise.
#
# Usage: test/collect-test-store-garbage.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
source "$repository/test/test-daemon.sh"

case "$(realpath -m "$test_store_root")" in
  /|/nix|/nix/*)
    echo "refusing to collect $test_store_root, which isn't a test store" >&2
    exit 1
    ;;
esac
if [ ! -d "$test_store_root/nix/store" ]; then
  echo "$test_store_root doesn't have a store" >&2
  exit 1
fi

echo "collecting the garbage of the store in $test_store_root"
in_test_store nix --extra-experimental-features nix-command --store "$test_store_root" store gc
