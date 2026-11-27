"""Counts, for each problem in PLAN.org's compatibility results, the
sample packages that fail on it and the Hackage candidates that it
blocks: the packages that fail on it and every candidate that depends on
one of them, directly or not.

It reads results.tsv and dependencies.tsv from the RESULTS-DIRECTORY of
build-sample.sh and choose-sample. A failure counts only when this file
assigns it to a problem; a new failure needs an entry below.

Usage: python3 -I test/compatibility/count-blocked-packages.py RESULTS-DIRECTORY
"""
import collections
import csv
import re
import sys

# The package whose unit failed, for failed derivations that don't name
# their package: a module's compile derivation.
PACKAGE_OF_COMPILE_DERIVATION = {
    "compile-Agda.TypeChecking.Rules.LHS.Unify.LeftInverse": "Agda",
    "compile-Data.Array.Nested.Types": "ox-arrays",
    "compile-Command.Rand": "raaz",
    "compile-cbits-imgui_impl_glut.cpp": "dear-imgui-impl-glut",
    "compile-cbits-imgui_impl_sdl2.cpp": "dear-imgui-impl-sdl2",
    "compile-GHC.Debugger.Session.Builtin": "haskell-debugger",
    "compile-Generics.Linear.Instances.Base": "linear-generics",
    "compile-GHC.CmmToAsm.Config": "ghc-lib",
    "compile-Language.Preprocessor.Cpphs.Position": "cpphs",
    "compile-Language.Preprocessor.Cpphs.HashDefine": "cpphs",
    "compile-TimeCompat": "cpphs",
    "compile-Moo.Prelude": "moo-nad",
    "compile-Paths_haskell_language_server": "haskell-language-server",
    "compile-Streamly.Internal.Data.Fold.Step": "streamly-core",
    "compile-Streamly.Internal.Data.Tuple.Strict": "streamly-core",
    "compile-Text.Pandoc.Definition": "pandoc-types",
    "compile-Text.Trifecta.Rendering": "trifecta",
    "compile-Vulkan.Core10.Buffer": "vulkan",
}

# PLAN.org's problem slug, and a part of the problem where its parts
# need different fixes, for each package that fails on it.
PROBLEM_OF_PACKAGE = {
    "ox-arrays": "problem-annotations: plugins",
    "postgresql-libpq-configure": "problem-extra-libraries: per-package rule",
    "haskell-debugger": "problem-splice-module-source",
    "FreeTypeGL": "problem-include-root",
    "sindre": "problem-include-root",
    "dear-imgui-impl-glut": "problem-include-root",
    "dear-imgui-impl-sdl2": "problem-include-root",
    "linear-generics": "problem-annotations: pragma scan",
    "pandoc-types": "problem-annotations: pragma scan",
    "trifecta": "problem-annotations: pragma scan",
    "streamly-core": "problem-annotations: ANN",
    "checked-literals": "problem-annotations: plugins",
    "atelier-core": "problem-annotations: plugins",
    "cpphs": "problem-main-module-path",
    "Agda": "problem-ghc-panic",
    "vulkan": "problem-ghc-panic",
    "ghc-lib": "problem-external-boot-imports",
    "dear-imgui-raw": "problem-skeleton-boot-files",
    "erebos-tester": "problem-stub-headers",
    "haskell-language-server": "problem-argument-length",
    "lsp-types": "problem-argument-length",
    "OpenGLRaw": "problem-argument-length",
    "raaz": "problem-backpack",
    "digest-sig": "problem-backpack",
    "hasktorch-signatures-types": "problem-backpack",
    "moo-nad": "problem-backpack",
    "X11": "problem-extra-libraries: per-package rule",
    "readline": "problem-extra-libraries: per-package rule",
    "pcap": "problem-extra-libraries: per-package rule",
    "load-font": "problem-extra-libraries: per-package rule",
    "evdev": "problem-include-root",
    "nix-paths": "problem-sandbox-programs",
    "hlibsass": "problem-sandbox-programs",
    "liquidhaskell": "problem-sandbox-programs",
    "simple-cairo": "problem-skeleton-boot-files",
    "cpython": "problem-sandbox-programs",
    "ymonad": "not examined",
}
# Packages whose extra-libraries names haskell.nix's map doesn't have:
# they resolve only as nixpkgs attributes, or nowhere.
NAMES_THAT_HASKELL_NIX_MAP_LACKS = [
    "curl", "hfann", "hmpfr", "hscurses", "lmdb", "pcre-light", "snappy", "snappy-c", "xmonad-utils",
    "wireform-columnar-core",
]
for package in NAMES_THAT_HASKELL_NIX_MAP_LACKS:
    PROBLEM_OF_PACKAGE[package] = "problem-extra-libraries: names that haskell.nix's map lacks"
HARNESS_MAP_NOT_CLOSED = "problem-harness: map not closed under Requires"
# The resolver of a pkg-config module fails when haskell.nix's map lacks a
# required module or names a package without the module's .pc file.
HASKELL_NIX_MAP_GAPS = "pkg-config: gaps in haskell.nix's map"

UNIT_NAME = re.compile(r"^(.+?)-[0-9]+(?:\.[0-9]+)*-")


def failing_package(result):
    derivation = result["failed-derivation"]
    if derivation.startswith("compile-"):
        return PACKAGE_OF_COMPILE_DERIVATION.get(derivation)
    if derivation.startswith("pkg-config-") or derivation == "-":
        return result["name"]
    match = UNIT_NAME.match(derivation)
    return match.group(1) if match else None


def problem_of(result, package):
    if result["backend-failure"] == "pkg-config-map" and result["failed-derivation"].startswith("pkg-config-"):
        return HARNESS_MAP_NOT_CLOSED
    if result["backend-failure"] == "pkg-config-resolver":
        return HASKELL_NIX_MAP_GAPS
    return PROBLEM_OF_PACKAGE.get(package)


def read_table(path):
    with open(path, newline="") as table:
        return list(csv.DictReader(table, delimiter="\t"))


def main(results_directory):
    results = read_table(f"{results_directory}/results.tsv")
    dependents = collections.defaultdict(set)
    candidates = set()
    for candidate in read_table(f"{results_directory}/dependencies.tsv"):
        candidates.add(candidate["name"])
        if candidate["dependencies"] != "-":
            for dependency in candidate["dependencies"].split(","):
                dependents[dependency].add(candidate["name"])

    failing_packages = collections.defaultdict(set)
    sample_packages = collections.defaultdict(list)
    sample_packages_plain_cabal_fails_too = collections.defaultdict(list)
    unclassified = []
    for result in results:
        if result["outcome"] not in ("backend-fails", "plain-cabal-fails", "missing-library", "missing-program"):
            continue
        package = failing_package(result)
        problem = problem_of(result, package)
        if problem is None:
            if result["outcome"] == "backend-fails":
                unclassified.append(result["name"])
            continue
        failing_packages[problem].add(package)
        if result["outcome"] == "backend-fails":
            sample_packages[problem].append(result["name"])
        else:
            sample_packages_plain_cabal_fails_too[problem].append(result["name"])

    def blocked_candidates(packages):
        blocked = set()
        pending = [package for package in packages if package in candidates]
        while pending:
            package = pending.pop()
            if package in blocked:
                continue
            blocked.add(package)
            pending.extend(dependents[package] - blocked)
        return blocked

    rows = []
    for problem, packages in failing_packages.items():
        rows.append((len(blocked_candidates(packages)), problem, sorted(packages)))
    rows.sort(key=lambda row: (-row[0], row[1]))
    print("candidates blocked\tsample: plain cabal builds\tsample: plain cabal fails too\tproblem\tfailing packages")
    for blocked, problem, packages in rows:
        print(f"{blocked}\t{len(sample_packages[problem])}\t{len(sample_packages_plain_cabal_fails_too[problem])}\t{problem}\t{','.join(packages)}")
    print(f"\ncandidates: {len(candidates)}; all problems together block {len(blocked_candidates(set().union(*failing_packages.values())))}")
    print(f"unclassified backend failures: {unclassified}")


main(sys.argv[1])
