#!/usr/bin/env bash
# Compiles vulkan 3.27 one-shot, a ghc -c per module in the order of ghc -M,
# without Nix: Cabal's flags from the backend's configure derivation, the
# dependencies from a package database such as plain cabal's store. With
# "backend-flags", also the flags the backend adds (-fobject-determinism
# -fno-write-if-self-recomp). WORK-DIRECTORY/reproduce.log gets the result.
#
# Usage: test/compatibility/reproduce-vulkan-one-shot.sh CONFIGURED TARBALL
#          PACKAGE-DB WORK-DIRECTORY [backend-flags]
# CONFIGURED is the output of the backend's configure derivation of
# vulkan 3.27, TARBALL vulkan-3.27.tar.gz, and PACKAGE-DB a package
# database with vulkan's dependencies built for the same GHC.
set -euo pipefail

configured=$1
tarball=$2
store_package_db=$3
work=$4
extra_flags=()
[ "${5:-}" != backend-flags ] || extra_flags=(-fobject-determinism -fno-write-if-self-recomp)

rm -rf "$work"
mkdir -p "$work"
tar -xzf "$tarball" -C "$work" --strip-components=1
cp -r --no-preserve=mode "$configured/dist" "$work/dist"

# Cabal's ghc --make command, split into the compiler, the flags and the
# modules, with the plain store's package database instead of the
# backend's per-dependency ones.
python3 -I - "$configured/haskell-module-commands" "$store_package_db" "$work" <<'PYTHON'
import ast, json, re, sys
commands_file, store_package_db, work = sys.argv[1:]
ghc, arguments = ast.literal_eval(open(commands_file).read().splitlines()[0])
flags, modules = [], []
skip_next = False
for index, argument in enumerate(arguments):
    if skip_next:
        skip_next = False
        continue
    if argument == "--make":
        continue
    if argument == "-package-db" and arguments[index + 1].startswith("sandstone-dependencies/"):
        skip_next = True
        continue
    if re.fullmatch(r"[A-Z][A-Za-z0-9_']*(\.[A-Z][A-Za-z0-9_']*)*", argument):
        modules.append(argument)
        continue
    flags.append(argument)
flags += ["-package-db", store_package_db]
json.dump({"ghc": ghc, "flags": flags, "modules": modules}, open(f"{work}/command.json", "w"))
PYTHON

ghc=$(jq -r .ghc "$work/command.json")
mapfile -t flags < <(jq -r '.flags[]' "$work/command.json")
mapfile -t modules < <(jq -r '.modules[]' "$work/command.json")
flags+=("${extra_flags[@]}")
echo "${#modules[@]} modules, flags: ${flags[*]}" > "$work/reproduce.log"

cd "$work"
"$ghc" -M -dep-makefile dependencies.mk "${flags[@]}" "${modules[@]}" >> reproduce.log 2>&1

# A rule per object file: ghc -c of its source, after the interfaces it
# reads. An .hi-boot comes from compiling the .hs-boot.
python3 -I - "$ghc" "$work" "${flags[@]}" <<'PYTHON' > rules.mk
import shlex, sys
ghc, work, *flags = sys.argv[1:]
sources, prerequisites = {}, {}
for line in open(f"{work}/dependencies.mk"):
    line = line.strip()
    if not line or line.startswith("#") or " : " not in line:
        continue
    target, prerequisite = line.split(" : ", 1)
    if not (target.endswith(".o") or target.endswith(".o-boot")):
        continue
    if prerequisite.endswith((".hs", ".lhs", ".hs-boot", ".lhs-boot", ".hsc")):
        sources[target] = prerequisite
    elif prerequisite.endswith(".hi"):
        prerequisites.setdefault(target, []).append(prerequisite[:-3] + ".o")
    elif prerequisite.endswith(".hi-boot"):
        prerequisites.setdefault(target, []).append(prerequisite[:-8] + ".o-boot")
command = " ".join(shlex.quote(part) for part in [ghc, "-c"] + flags)
print("all: " + " ".join(sources))
for target, source in sources.items():
    print(f"{target}: {source} " + " ".join(p for p in prerequisites.get(target, []) if p in sources))
    print(f"\t{command} {shlex.quote(source)}")
PYTHON

make -k -j16 -f rules.mk all >> reproduce.log 2>&1 || true
echo "failed modules: $(grep -c "Cannot continue after interface file error\|panic!" reproduce.log)" >> reproduce.log
