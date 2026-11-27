"""Walks Requires and Requires.private from the given modules the way the
resolvers do (cabal-sandstone/src/CabalSandstone/PkgConfigMap.hs), over a
pkg-config map, and prints each required module that neither the outputs
of the module that names it nor the map have. It builds the outputs it
reads, with the nix command on PATH.

Usage: python3 -I test/compatibility/missing-pkg-config-modules.py MAP-FILE MODULE...
MAP-FILE is a built pkg-config map, such as nix-build -A testPkgConfigMap.
"""
import json, os, subprocess, sys

map_file, *start_modules = sys.argv[1:]
pkg_config_map = json.load(open(map_file))
modules = pkg_config_map["modules"]

def built(deriving_path):
    return subprocess.run(["nix", "build", "--no-link", "--print-out-paths", deriving_path],
                          check=True, capture_output=True, text=True).stdout.strip()

pkgconf = os.path.join(built(pkg_config_map["pkgConfig"]), "bin/pkg-config")
missing = {}
resolved = set()

def resolve(module_name, chain):
    if module_name in resolved:
        return
    resolved.add(module_name)
    entry = modules[module_name]
    outputs = [built(path) for path in entry["derivingPaths"]]
    subpath = entry.get("subpath")
    directories = [os.path.join(o, subpath) for o in outputs] if subpath else \
        [os.path.join(o, d) for o in outputs for d in ("lib/pkgconfig", "share/pkgconfig")]
    def pc_file(name):
        for directory in directories:
            candidate = os.path.join(directory, name + ".pc")
            if os.path.exists(candidate):
                return candidate
    visited, pending = set(), [module_name]
    while pending:
        name = pending.pop(0)
        if name in visited:
            continue
        visited.add(name)
        found = pc_file(name)
        if found:
            output = subprocess.run([pkgconf, "--print-requires", "--print-requires-private", found],
                                    check=True, capture_output=True, text=True).stdout
            pending += [line.split()[0] for line in output.splitlines() if line.strip()]
        elif name in modules:
            resolve(name, chain + [name])
        else:
            missing.setdefault(name, set()).add(" -> ".join(chain + [name]) if name != module_name else module_name)

for module_name in start_modules:
    if module_name not in modules:
        print(f"not in the map: {module_name}")
        continue
    resolve(module_name, [module_name])
for name, chains in sorted(missing.items()):
    print(f"{name}: required through {sorted(chains)[0]}")
