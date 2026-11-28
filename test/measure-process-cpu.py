"""Reports the wall time and the CPU time of each process whose command line
contains PATTERN, by reading /proc every INTERVAL seconds (default 0.02)
until STOP_FILE exists. The CPU time counts from the first sample, or from
the process's start if it started during sampling, so up to one interval
is missing.

Usage: python3 -I test/measure-process-cpu.py PATTERN STOP_FILE [INTERVAL]
"""
import os, sys, time

pattern, stop_file = sys.argv[1].encode(), sys.argv[2]
interval = float(sys.argv[3]) if len(sys.argv) > 3 else 0.02
ticks_per_second = os.sysconf("SC_CLK_TCK")
boot_ticks = lambda: float(open("/proc/uptime").read().split()[0]) * ticks_per_second
sampling_started = boot_ticks()
first, last = {}, {}
while not os.path.exists(stop_file):
    now = time.time()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as cmdline_file:
                cmdline = cmdline_file.read()
            if pattern not in cmdline or b"measure-process-cpu" in cmdline:
                continue
            with open(f"/proc/{pid}/stat") as stat_file:
                fields = stat_file.read().rsplit(")", 1)[1].split()
        except OSError:
            continue
        cpu = (int(fields[11]) / ticks_per_second, int(fields[12]) / ticks_per_second)
        program = cmdline.replace(b"\0", b" ").decode(errors="replace")[:120]
        if pid not in first:
            started_during_sampling = int(fields[19]) >= sampling_started
            first[pid] = (now, (0.0, 0.0) if started_during_sampling else cpu)
        last[pid] = (now, cpu, program)
    time.sleep(interval)

for pid, (first_seen, first_cpu) in sorted(first.items(), key=lambda item: item[1][0]):
    last_seen, last_cpu, program = last[pid]
    user, system = last_cpu[0] - first_cpu[0], last_cpu[1] - first_cpu[1]
    if user + system > 0:
        print(f"pid {pid}: seen for {last_seen - first_seen:.2f} s, user {user:.2f} s, system {system:.2f} s  {program}")
