#!/usr/bin/env bash
# Runs the next nix on PATH with --log-format internal-json and appends its
# stderr to $NIX_TIMING_LOG, each line prefixed with the Unix time. Called
# through a symlink named nix, so that the backend's nix calls go through it:
#
#   mkdir -p /tmp/nix-wrapper
#   ln -sf "$PWD/test/nix-timestamped-json-log.sh" /tmp/nix-wrapper/nix
#   NIX_TIMING_LOG=/tmp/nix.log PATH=/tmp/nix-wrapper:$PATH cabal build
#
# test/measure-nix-events.py reads the log.
set -u
wrapper_directory=$(cd "$(dirname "$0")" && pwd)
path_without_wrapper=$(tr ':' '\n' <<<"$PATH" | grep -vxF "$wrapper_directory" | paste -sd:)
real_nix=$(PATH=$path_without_wrapper command -v nix)
echo "$(date +%s.%N) EXEC nix $*" >>"$NIX_TIMING_LOG"
"$real_nix" --log-format internal-json -v "$@" \
  2> >(perl -MTime::HiRes=time -ne 'BEGIN{$|=1} printf "%.3f %s", time, $_' >>"$NIX_TIMING_LOG")
nix_status=$?
wait
echo "$(date +%s.%N) EXIT $nix_status" >>"$NIX_TIMING_LOG"
exit $nix_status
