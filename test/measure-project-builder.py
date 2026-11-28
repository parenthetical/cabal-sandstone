"""Shows where a project derivation's time goes, from a build log whose
lines start with the time they arrived (measure-time-split.sh writes such
logs). The project derivation prints a line per unit after writing its
derivations, so the time between two lines is what the second unit took.

Usage: python3 -I test/measure-project-builder.py TIMESTAMPED_BUILD_LOG
"""
import re, statistics, sys

started = None
units = []
finished = None
for line in open(sys.argv[1], errors="replace"):
    match = re.match(r"(\d+\.\d+) (.*)$", line.rstrip("\n"))
    if not match:
        continue
    at, text = float(match[1]), match[2]
    if started is None and re.search(r"building '/nix/store/[a-z0-9]{32}-project\.drv\.drv'", text):
        started = at
    elif text.startswith("project.drv> unit "):
        units.append((at, text[len("project.drv> unit "):].split(":", 1)[0]))
    elif text.startswith("project.drv> project: "):
        finished = at
if started is None or not units:
    sys.exit("the log has no timestamped lines of a project derivation")

print(f"project derivation: {len(units)} units, first after {units[0][0] - started:.2f} s, "
      f"last after {units[-1][0] - started:.2f} s, done after {(finished or units[-1][0]) - started:.2f} s")
intervals = [(at - previous, unit) for (previous, _), (at, unit) in zip(units, units[1:])]
local = [duration for duration, unit in intervals if unit.endswith("-inplace") or "-inplace-" in unit]
others = [duration for duration, unit in intervals if not (unit.endswith("-inplace") or "-inplace-" in unit)]
for label, durations in [("local units", local), ("other units", others)]:
    if durations:
        print(f"  {label}: {len(durations)}, {sum(durations):.2f} s, median {statistics.median(durations):.3f} s")
print("the slowest units (seconds since the line before):")
for duration, unit in sorted(intervals, reverse=True)[:15]:
    print(f"  {duration:6.3f}  {unit}")
