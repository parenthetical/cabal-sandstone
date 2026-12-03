# Shared by the test scripts: which modules a build compiled, read from
# the log of test/build-fixture.sh.

# The tests read Nix's "building '…'" lines, which the backend prints with
# CABAL_SANDSTONE_OUTPUT=logs.
export CABAL_SANDSTONE_OUTPUT=logs

compiled_modules() {
  grep -o "building '/nix/store/[a-z0-9]*-compile-[^']*" "$1" | sed 's/.*-compile-//; s/\.drv$//' | LC_ALL=C sort | tr '\n' ' ' || true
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

expect_no_host_configure() {
  if grep -q '^Configuring ' "$1"; then
    cat "$1"
    echo "FAIL: cabal configured a unit on the host" >&2
    exit 1
  fi
  echo "ok: cabal didn't configure a unit on the host"
}

# Fails when the log shows a build of a derivation whose name ends in the
# given suffix.
expect_not_built() {
  local log=$1 name_suffix=$2 description=$3
  if grep -q "building '/nix/store/[a-z0-9]*-[^']*$name_suffix'" "$log"; then
    echo "FAIL: $description ran" >&2
    exit 1
  fi
  echo "ok: $description didn't run"
}

build_logged() {
  local project=$1 log=$2
  "$repository/test/build-fixture.sh" "$project" > "$log" 2>&1 || { cat "$log"; exit 1; }
}

# The install derivations link the compiled modules. A "Compiling" line
# from a builder (Nix prefixes those with the derivation name) for
# anything but Setup.hs means ghc rejected a module's interface and
# recompiled it.
expect_only_linking() {
  local log=$1 recompiled
  recompiled=$(grep '^[^ ]*> .*\] Compiling ' "$log" | grep -v 'Setup\.l\?hs' || true)
  if [ -n "$recompiled" ]; then
    echo "FAIL: an install derivation compiled modules again:" >&2
    echo "$recompiled" >&2
    exit 1
  fi
  echo "ok: the install derivations only linked"
}

# Runs an executable of a built project inside the test store, with the
# arguments after the executable.
run_built() {
  local project=$1 executable=$2
  nix --extra-experimental-features 'nix-command ca-derivations dynamic-derivations' \
    --store "$TEST_STORE_ROOT" shell "$project" -c "$project/$executable" "${@:3}"
}

expect_output() {
  local actual=$1 expected=$2
  if [ "$actual" != "$expected" ]; then
    echo "FAIL: the executable printed '$actual', expected '$expected'" >&2
    exit 1
  fi
  echo "ok: the executable printed '$actual'"
}

# Prints the variable NAME of the project derivation that the build backend
# built in the machine's store, from the backend's log LOG. Several units in
# the units variable come out separated by a literal \n.
project_derivation_variable() {
  local log=$1 name=$2 project_derivation
  project_derivation=$(sed -n 's|^building \(/nix/store/[^^]*\)\^out\^out$|\1|p' "$log")
  nix --extra-experimental-features 'nix-command ca-derivations dynamic-derivations' \
    derivation show "$project_derivation" \
    | grep -o "\"$name\":\"[^\"]*\"" | sed "s/^\"$name\":\"//; s/\"\$//"
}

# Fails when the log LOG of a build with the build backend shows that Nix
# built a derivation. cabal runs the backend on every build, so only Nix's
# log shows whether anything was built.
expect_nix_built_nothing() {
  if grep -q "^building '/nix/store/" "$1"; then
    cat "$1"
    echo "FAIL: Nix built derivations" >&2
    exit 1
  fi
  echo "ok: Nix built nothing"
}
