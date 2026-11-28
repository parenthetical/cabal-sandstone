"""Splits the machine's CPU time over SECONDS into user and kernel time,
for the whole machine, for the Nix daemon's cgroup (the daemon and every
build), and by process name, from /proc and the cgroup's cpu.stat.
Processes are sampled every INTERVAL seconds (default 0.5), so short-lived
ones are undercounted. It stops early when STOP_FILE exists.

Usage: python3 -I test/measure-cpu-split.py SECONDS [INTERVAL] [STOP_FILE]
"""
import collections, os, re, sys, time

duration = float(sys.argv[1])
ticks = os.sysconf("SC_CLK_TCK")
cgroup = "/sys/fs/cgroup/system.slice/nix-daemon.service/cpu.stat"

def machine():
    fields = open("/proc/stat").readline().split()[1:]
    return dict(zip(["user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal"], map(int, fields[:8])))

def cgroup_stat():
    return {line.split()[0]: int(line.split()[1]) for line in open(cgroup)}

def processes():
    found = {}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            text = open(f"/proc/{pid}/stat").read()
        except OSError:
            continue
        comm = text[text.index("(") + 1:text.rindex(")")]
        rest = text[text.rindex(")") + 2:].split()
        utime, stime, starttime = int(rest[11]), int(rest[12]), int(rest[19])
        found[int(pid)] = (comm, utime, stime, starttime)
    return found

def group(comm):
    comm = re.sub(r"^kworker/.*", "kworker", comm)
    comm = re.sub(r"[-/:]?\d+$", "", comm)
    return comm

boot_ticks_now = lambda: float(open("/proc/uptime").read().split()[0]) * ticks
machine_before, cgroup_before = machine(), cgroup_stat()
start_ticks = boot_ticks_now()
first, last = {}, {}
for pid, value in processes().items():
    first[pid] = value
    last[pid] = value
stop_file = sys.argv[3] if len(sys.argv) > 3 else None
started = time.time()
end = started + duration
while time.time() < end and not (stop_file and os.path.exists(stop_file)):
    time.sleep(float(sys.argv[2]) if len(sys.argv) > 2 else 0.5)
    for pid, value in processes().items():
        if pid in last and last[pid][3] != value[3]:
            continue  # a reused pid
        if pid not in first:
            # started during the interval: count from zero
            first[pid] = (value[0], 0, 0, value[3]) if value[3] >= start_ticks else value
        last[pid] = value
machine_after, cgroup_after = machine(), cgroup_stat()
duration = time.time() - started

delta = {key: machine_after[key] - machine_before[key] for key in machine_before}
total = sum(delta.values())
print(f"machine, percent of all CPU time over {duration:.0f} s:")
print("  " + "  ".join(f"{key} {100 * value / total:.1f}" for key, value in delta.items()))
busy = total - delta["idle"] - delta["iowait"]
print(f"  busy {busy / ticks / duration:.1f} cores, of which system+irq+softirq {100 * (delta['system'] + delta['irq'] + delta['softirq']) / busy:.1f}%")
user_usec = cgroup_after["user_usec"] - cgroup_before["user_usec"]
system_usec = cgroup_after["system_usec"] - cgroup_before["system_usec"]
daemon_usec = user_usec + system_usec
if daemon_usec:
    print(f"nix-daemon.service (daemon and all builds, exited ones included): {daemon_usec / 1e6 / duration:.1f} cores, {daemon_usec / 1e6:.0f} CPU seconds, system {100 * system_usec / daemon_usec:.1f}%")

by_group = collections.defaultdict(lambda: [0, 0, 0])
for pid, (comm, utime, stime, _) in last.items():
    _, utime0, stime0, _ = first[pid]
    entry = by_group[group(comm)]
    entry[0] += utime - utime0
    entry[1] += stime - stime0
    entry[2] += 1
sampled = sum(u + s for u, s, _ in by_group.values())
print(f"sampled processes: {sampled / ticks / duration:.1f} cores (short-lived ones are undercounted)")
print("by process name, sorted by CPU time (CPU seconds, system share of the name's time, processes):")
for name, (u, s, n) in sorted(by_group.items(), key=lambda item: -(item[1][0] + item[1][1]))[:16]:
    if u + s == 0:
        continue
    print(f"  {name:28s} user {u / ticks:7.1f}  system {s / ticks:7.1f}  ({100 * s / (u + s):4.1f}% system)  {n}")
