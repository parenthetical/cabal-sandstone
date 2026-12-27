#!/usr/bin/env bash
# The package file list is a set of paths for Cabal, so directory
# enumeration order must not change its store object or setup-config.
# Build two identical packages in opposite creation orders and check the
# actual package-skeleton builder's output.
#
# Usage: test/package-skeleton.sh
set -euo pipefail

repository=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

tool=$(nix-build "$repository" -A builderExecutables.package-skeleton --no-out-link)

make_source() {
  local directory=$1 entry
  shift
  mkdir -p "$directory"
  for entry in "$@"; do
    if [ "$entry" = app.cabal ]; then
      cat > "$directory/$entry" <<'EOF'
cabal-version: 3.0
name: app
version: 0.1.0.0
build-type: Simple
EOF
    else
      mkdir -p "$(dirname "$directory/$entry")"
      : > "$directory/$entry"
    fi
  done
}

make_source "$scratch/first-source" z.hs src/Z.hs app.cabal src/A.hs a.hs
make_source "$scratch/second-source" a.hs src/A.hs app.cabal src/Z.hs z.hs

for package in first second; do
  env \
    "source=$scratch/$package-source" \
    "out=$scratch/$package-skeleton" \
    "package-files=$scratch/$package-package-files" \
    "$tool/bin/cabal-sandstone-package-skeleton"
done

cat > "$scratch/expected-package-files" <<'EOF'
a.hs
app.cabal
src/A.hs
src/Z.hs
z.hs
EOF

cmp "$scratch/expected-package-files" "$scratch/first-package-files"
cmp "$scratch/first-package-files" "$scratch/second-package-files"
diff -r "$scratch/first-skeleton" "$scratch/second-skeleton"
echo "ok: package file lists and skeletons are independent of creation order"
