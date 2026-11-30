#!/usr/bin/env bash
# Times a no-op `nix build` and splits one run at the client's
# BuildPathsWithResults (op 46) and QueryRealisation (op 43) writes.
# strace traces only writes, so it doesn't slow the client down much.
#
# Usage: test/no-op-build-split.sh NIX_PACKAGE STORE_ROOT DAEMON_SOCKET INSTALLABLE
set -uo pipefail

nix_package=$1 store_root=$2 daemon_socket=$3 installable=$4
store="unix://$daemon_socket?root=$store_root"
trace_file=$(mktemp)
trap 'rm -f "$trace_file"' EXIT
export NIX_CONF_DIR="$store_root/etc" NIX_USER_CONF_FILES=

"$nix_package/bin/nix" build --no-link --print-out-paths --store "$store" "$installable" 2>/dev/null
echo "exit status $?"
for _ in 1 2 3 4 5; do
  /usr/bin/env time -f "%e s" "$nix_package/bin/nix" build --no-link --store "$store" "$installable" 2>&1 | grep ' s$'
done

strace -f --seccomp-bpf -ttt -e trace=execve,write -e signal=none -s 8 -o "$trace_file" \
  "$nix_package/bin/nix" build --no-link --store "$store" "$installable" 2>/dev/null

# A worker op is the first 8-byte word of a request: 46 is '.', 43 is '+'.
build_request='write([0-9]*, "\.\\0\\0\\0\\0\\0\\0\\0"'
realisation_request='write([0-9]*, "+\\0\\0\\0\\0\\0\\0\\0"'
time_of_first() { grep -m1 "$1" "$trace_file" | awk '{print $2}'; }
time_of_last() { grep "$1" "$trace_file" | tail -1 | awk '{print $2}'; }
perl -e '
  my ($start, $build, $first_query, $last_query, $end, $query_count) = @ARGV;
  printf "client before build %.3f s, daemon build %.3f s, client walk %.3f s over %d QueryRealisation, after %.3f s, total %.3f s\n",
    $build - $start, $first_query - $build, $last_query - $first_query, $query_count,
    $end - $last_query, $end - $start' \
  "$(head -1 "$trace_file" | awk '{print $2}')" \
  "$(time_of_first "$build_request")" \
  "$(time_of_first "$realisation_request")" \
  "$(time_of_last "$realisation_request")" \
  "$(tail -1 "$trace_file" | awk '{print $2}')" \
  "$(grep -c "$realisation_request" "$trace_file")"
