"""Samples the CPU time of every process every 0.05 s, and sums it per
process over windows of a build. Unlike test/measure-process-cpu.py it
doesn't select processes, so it shows the Nix daemon's workers (named
exe), which run as root, next to the builders. A process that starts and
ends between two samples doesn't show up.

Usage:
  python3 -I test/measure-cpu-windows.py sample SAMPLES STOP_FILE
  python3 -I test/measure-cpu-windows.py summarize SAMPLES START [WINDOW]

sample runs until STOP_FILE exists. summarize prints the four busiest
processes of each WINDOW seconds (default 0.25) from START, a Unix time.
"""
import collections, os, sys, time


def sample(samples_path, stop_file):
    ticks_per_second = os.sysconf("SC_CLK_TCK")
    sampling_started_ticks = float(open("/proc/uptime").read().split()[0]) * ticks_per_second
    previous_ticks = {}
    with open(samples_path, "w") as samples:
        while not os.path.exists(stop_file):
            now = time.time()
            for pid in os.listdir("/proc"):
                if not pid.isdigit():
                    continue
                try:
                    stat_text = open(f"/proc/{pid}/stat").read()
                except OSError:
                    continue
                command_end = stat_text.rindex(")")
                command = stat_text[stat_text.index("(") + 1:command_end]
                fields = stat_text[command_end + 2:].split()
                state, parent_pid = fields[0], fields[1]
                cpu_ticks = int(fields[11]) + int(fields[12])
                started_ticks = int(fields[19])
                if pid in previous_ticks:
                    new_ticks = cpu_ticks - previous_ticks[pid]
                elif started_ticks > sampling_started_ticks:
                    new_ticks = cpu_ticks
                else:
                    new_ticks = 0
                previous_ticks[pid] = cpu_ticks
                if new_ticks > 0 or state in ("R", "D"):
                    samples.write(f"{now:.3f} {pid} {parent_pid} {state} {new_ticks / ticks_per_second:.2f} {command}\n")
            time.sleep(0.05)


def summarize(samples_path, start_time, window_seconds):
    cpu_per_window = collections.defaultdict(collections.Counter)
    for line in open(samples_path):
        sample_time, pid, parent_pid, state, cpu_seconds, command = line.rstrip("\n").split(" ", 5)
        window = int((float(sample_time) - start_time) // window_seconds)
        if window >= 0:
            cpu_per_window[window][f"{command}[{pid}, parent {parent_pid}]"] += float(cpu_seconds)
    for window in sorted(cpu_per_window):
        busiest = [f"{name}={seconds:.2f}" for name, seconds in cpu_per_window[window].most_common(4) if seconds > 0.02]
        print(f"{window * window_seconds:7.2f} " + "  ".join(busiest))


if sys.argv[1] == "sample":
    sample(sys.argv[2], sys.argv[3])
elif sys.argv[1] == "summarize":
    summarize(sys.argv[2], float(sys.argv[3]), float(sys.argv[4]) if len(sys.argv) > 4 else 0.25)
else:
    sys.exit(__doc__)
