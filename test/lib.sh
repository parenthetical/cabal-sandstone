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
