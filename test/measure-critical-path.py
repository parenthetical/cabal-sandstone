"""Finds the critical path of the derivations that Nix built between START
and END (seconds since the epoch). A build's log is created when it starts
and closed when it ends, so the log's birth and modification times are the
build's start and end. From the build that ended last, the path steps back
to the build that ended last before it started, preferring among those
within half a second one that the derivation names as an input, since
derivations that Nix didn't build leave no log. A gap is the time between
a build's start and the previous build's end: Nix scheduling and the
sandbox's setup.

Usage: python3 -I test/measure-critical-path.py START END [LOG_DIRECTORY]
"""
import collections, os, re, subprocess, sys

window_start, window_end = float(sys.argv[1]), float(sys.argv[2])
log_directory = sys.argv[3] if len(sys.argv) > 3 else "/nix/var/log/nix/drvs"

candidates = []
for prefix in os.scandir(log_directory):
    for entry in os.scandir(prefix.path):
        if entry.stat().st_mtime >= window_start:
            candidates.append(entry.path)

Build = collections.namedtuple("Build", "name derivation start end")
builds = []
for chunk_start in range(0, len(candidates), 500):
    stat_lines = subprocess.run(["stat", "-c", "%.9W %.9Y %n"] + candidates[chunk_start:chunk_start + 500],
                                check=True, capture_output=True, text=True).stdout.splitlines()
    for line in stat_lines:
        birth, modification, path = line.split(" ", 2)
        start, end = float(birth), float(modification)
        if start < window_start or end > window_end:
            continue
        directory, file_name = os.path.split(path)
        derivation_name = os.path.basename(directory) + file_name[:-len(".bz2")]
        name = derivation_name[33:-len(".drv")]
        builds.append(Build(name, "/nix/store/" + derivation_name, start, end))
if not builds:
    sys.exit("no builds in the window")


def kind(name):
    if name.startswith("compile-"):
        return "compile"
    if name.endswith(".drv"):
        return "unit plan"
    for suffix, kind_name in [("-configured", "configure"), ("-registration", "planned registration"),
                              ("-modules", "module tree"), ("-sources", "source tree"),
                              ("-skeleton", "skeleton")]:
        if name.endswith(suffix):
            return kind_name
    if name.startswith("cabal-sandstone-"):
        return "tool builder"
    if name.startswith("pkg-config-"):
        return "pkg-config resolver"
    if name == "project":
        return "project"
    return "install"


names_in_derivation = {}


def input_names(build):
    """The names of the store objects that the derivation's file names, with
    and without their output's suffix."""
    if build.derivation not in names_in_derivation:
        try:
            text = open(build.derivation, errors="replace").read()
        except OSError:
            text = ""
        found = set()
        for name in re.findall(r"/nix/store/[a-z0-9]{32}-([^\"/ ]+)", text):
            found.add(name)
            found.add(name.rsplit("-", 1)[0])
        names_in_derivation[build.derivation] = found
    return names_in_derivation[build.derivation]


by_end = sorted(builds, key=lambda build: build.end)
tolerance = 0.005
path = [by_end[-1]]
while True:
    current = path[-1]
    earlier = [build for build in by_end if build.end <= current.start + tolerance and build is not current]
    if not earlier:
        break
    near = [build for build in earlier if build.end >= earlier[-1].end - 0.5]
    named_inputs = [build for build in near if build.name in input_names(current)]
    path.append(named_inputs[-1] if named_inputs else earlier[-1])
path.reverse()

first_start = min(build.start for build in builds)
print(f"{len(builds)} builds from {first_start - window_start:.1f} s to {by_end[-1].end - window_start:.1f} s after the start")
print(f"critical path: {len(path)} builds, {path[-1].end - path[0].start:.1f} s from its first start to its last end\n")
print("  offset  build    gap  kind                  name")
totals = collections.defaultdict(lambda: [0, 0.0, 0.0])
previous_end = None
for build in path:
    gap = build.start - previous_end if previous_end is not None else 0.0
    totals[kind(build.name)][0] += 1
    totals[kind(build.name)][1] += build.end - build.start
    totals[kind(build.name)][2] += max(gap, 0.0)
    print(f"  {build.start - window_start:6.1f} {build.end - build.start:6.2f} {gap:6.2f}  {kind(build.name):20s}  {build.name[:90]}")
    previous_end = build.end

print("\non the critical path, by kind (builds, time in builds, gaps before them):")
for kind_name, (count, building, gaps) in sorted(totals.items(), key=lambda item: -(item[1][1] + item[1][2])):
    print(f"  {kind_name:20s} {count:4d} {building:7.1f} s {gaps:6.1f} s")
print(f"  before the first build {path[0].start - window_start:.1f} s, after the last {window_end - path[-1].end:.1f} s")

print("\nall builds in the window, by kind (builds, total time, median time):")
by_kind = collections.defaultdict(list)
for build in builds:
    by_kind[kind(build.name)].append(build.end - build.start)
for kind_name, durations in sorted(by_kind.items(), key=lambda item: -sum(item[1])):
    durations.sort()
    print(f"  {kind_name:20s} {len(durations):5d} {sum(durations):8.1f} s {durations[len(durations) // 2]:6.2f} s")

latencies = []
for build in builds:
    if kind(build.name) != "compile":
        continue
    inputs = [other for other in builds if other.end <= build.start + tolerance and other.name in input_names(build)]
    if inputs:
        latencies.append(build.start - max(other.end for other in inputs))
if latencies:
    latencies.sort()
    print(f"\ncompile derivations that started after a built input ended: {len(latencies)}; seconds from the last input's end to the start:")
    print(f"  median {latencies[len(latencies) // 2]:.2f}, mean {sum(latencies) / len(latencies):.2f}, 90th percentile {latencies[len(latencies) * 9 // 10]:.2f}, max {latencies[-1]:.2f}")
