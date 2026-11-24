# Shared by the test scripts: which modules a build compiled, read from
# the log of test/build-fixture.sh.

compiled_modules() {
  grep -o "building '/nix/store/[a-z0-9]*-compile-[^']*" "$1" | sed 's/.*-compile-//; s/\.drv$//' | sort | tr '\n' ' ' || true
}

expect_compiled() {
  local log=$1 expected=$2 actual
  actual=$(compiled_modules "$log")
  if [ "$actual" != "$expected" ]; then
    echo "FAIL: expected to compile '$expected', compiled '$actual'" >&2
    exit 1
  fi
  echo "ok: compiled '$actual'"
}

build_logged() {
  local project=$1 log=$2
  "$repository/test/build-fixture.sh" "$project" > "$log" 2>&1 || { cat "$log"; exit 1; }
}

# The install derivations link the compiled modules. A "Compiling" line
# for anything but Setup.hs means ghc rejected a module's interface and
# recompiled it. A package's Paths module is compiled again: Cabal
# generates it with the install prefix, which only the install
# derivation has.
expect_only_linking() {
  local log=$1 recompiled
  recompiled=$(grep '\] Compiling ' "$log" | grep -v 'Setup\.l\?hs\|NormalizeInterface\.hs\|autogen/Paths_' || true)
  if [ -n "$recompiled" ]; then
    echo "FAIL: an install derivation compiled modules again:" >&2
    echo "$recompiled" >&2
    exit 1
  fi
  echo "ok: the install derivations only linked"
}

# Runs an executable of a built project inside the test store.
run_built() {
  local project=$1 executable=$2
  nix --extra-experimental-features 'nix-command ca-derivations dynamic-derivations' \
    --store "$TEST_STORE_ROOT" shell "$project" -c "$project/$executable"
}

expect_output() {
  local actual=$1 expected=$2
  if [ "$actual" != "$expected" ]; then
    echo "FAIL: the executable printed '$actual', expected '$expected'" >&2
    exit 1
  fi
  echo "ok: the executable printed '$actual'"
}
