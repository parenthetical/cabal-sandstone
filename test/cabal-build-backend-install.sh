#!/usr/bin/env bash
# Installs an executable with cabal-sandstone-build-backend outside a project.
# The installed symlink is a garbage collector root, so it remains executable
# after its source and temporary project are gone. Also checks overwrite,
# copying, program affixes and the early rejection of --lib.
#
# Usage: test/cabal-build-backend-install.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source "$repository/test/lib.sh"

tool=$(nix-build "$repository" -A cabal-sandstone --no-out-link)
cabal=$(nix-build "$repository" -A cabal-fork --no-out-link)/bin/cabal

export CABAL_BUILD_BACKEND=$tool/bin/cabal-sandstone-build-backend
export CABAL_DIR=$scratch/cabal

mkdir "$scratch/failing-ghc"
printf '#!/bin/sh\necho "the ghc on PATH ran" >&2\nexit 1\n' > "$scratch/failing-ghc/ghc"
chmod +x "$scratch/failing-ghc/ghc"
export PATH=$scratch/failing-ghc:$PATH

cp -r "$repository/test/fixtures/main-is-flag" "$scratch/greeting-0.1"
find "$scratch/greeting-0.1" -name '*.hs' -exec sh -c 'echo "-- $1" >> "$2"' _ "$scratch" {} \;
mkdir "$scratch/outside" "$scratch/bin"

install_executable() {
  (cd "$scratch/greeting-0.1" && "$cabal" install --ignore-project --installdir="$scratch/bin" "$@")
}

run_install() {
  local log=$1
  shift
  install_executable "$@" > "$log" 2>&1 || { cat "$log"; exit 1; }
}

run_install "$scratch/install.log"
expect_output "$("$scratch/bin/greeting")" "from Hello.main"
first_store_executable=$(readlink "$scratch/bin/greeting")
case $first_store_executable in
  /nix/store/*/bin/greeting) ;;
  *) echo "FAIL: the installed executable links to $first_store_executable" >&2; exit 1 ;;
esac
nix-store --gc --print-roots | grep -F "$scratch/bin/greeting"
echo "ok: the installed symlink is a garbage collector root"

printf '\n-- %s\n' "$scratch" >> "$scratch/greeting-0.1/Greeting.hs"
sed -i 's/from Hello.main/after reinstall/' "$scratch/greeting-0.1/Greeting.hs"
if install_executable > "$scratch/overwrite-rejected.log" 2>&1; then
  echo "FAIL: installation overwrote the old executable without permission" >&2
  exit 1
fi
grep -q 'already exists' "$scratch/overwrite-rejected.log"
run_install "$scratch/overwrite.log" --overwrite-policy=always
expect_output "$("$scratch/bin/greeting")" "after reinstall"
second_store_executable=$(readlink "$scratch/bin/greeting")
if [ "$first_store_executable" = "$second_store_executable" ]; then
  echo "FAIL: reinstalling retained the old store executable" >&2
  exit 1
fi
nix-store --gc --print-roots | grep -F "$scratch/bin/greeting"
echo "ok: overwrite replaced the executable and its root"

rm -rf "$scratch/greeting-0.1"
expect_output "$("$scratch/bin/greeting")" "after reinstall"
echo "ok: the installed executable runs after its source is removed"

# Copying keeps Cabal's install method and applies the public program affixes.
# The backend roots the store closure separately because the copy isn't a link.
cp -r "$repository/test/fixtures/main-is-flag" "$scratch/greeting-0.1"
sed -i 's/from Hello.main/after reinstall/' "$scratch/greeting-0.1/Greeting.hs"
run_install "$scratch/copy.log" --install-method=copy --program-prefix=copied- --program-suffix=-exe
copied_executable=$scratch/bin/copied-greeting-exe
if [ -L "$copied_executable" ]; then
  echo "FAIL: --install-method=copy produced a symlink" >&2
  exit 1
fi
expect_output "$("$copied_executable")" "after reinstall"
copy_root=$scratch/bin/.cabal-sandstone/copied-greeting-exe
if [ ! -L "$copy_root" ]; then
  echo "FAIL: the copied executable has no persistent root" >&2
  exit 1
fi
nix-store --gc --print-roots | grep -F "$copy_root"
echo "ok: the copied executable has a separate garbage collector root"

if (cd "$scratch/outside" && "$cabal" install --lib greeting) > "$scratch/lib.log" 2>&1; then
  echo "FAIL: cabal install --lib succeeded with Sandstone" >&2
  exit 1
fi
grep -q "doesn't support cabal install --lib" "$scratch/lib.log"
if grep -q 'the ghc on PATH ran' "$scratch/lib.log" "$scratch/install.log"; then
  echo "FAIL: cabal ran the host ghc" >&2
  exit 1
fi
echo "ok: --lib fails before host compiler discovery"

(cd "$scratch/outside" && "$cabal" path) > "$scratch/path.log" 2>&1 || { cat "$scratch/path.log"; exit 1; }
echo "ok: the global command context selects the backend"

cat > "$scratch/Script.hs" <<'EOF'
#!/usr/bin/env cabal
{- cabal:
build-depends: base
-}
main = putStrLn "script backend"
EOF
(cd "$scratch/outside" && "$cabal" run "$scratch/Script.hs") > "$scratch/script.log" 2>&1 || { cat "$scratch/script.log"; exit 1; }
expect_output "$(tail -n 1 "$scratch/script.log")" "script backend"
