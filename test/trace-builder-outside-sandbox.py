"""Runs a resolved derivation's builder outside the sandbox under strace,
in a new directory, and prints the programs it started: how many times,
and the time from the first start to the last end. Its outputs go to that
directory instead of the store. Take the resolved derivation from a "resolved
derivation" line of test/nix-timestamped-json-log.sh's log, since only it
names the inputs' outputs.

Usage: python3 -I test/trace-builder-outside-sandbox.py DERIVATION DIRECTORY
"""
import collections, json, os, re, shutil, subprocess, sys

derivation_path, directory = sys.argv[1], os.path.abspath(sys.argv[2])
nix = ["nix", "--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"]
shown = json.loads(subprocess.run(nix + ["derivation", "show", derivation_path], capture_output=True, check=True).stdout)
derivation = next(iter(shown.get("derivations", shown).values()))

build_directory = os.path.join(directory, "build")
os.makedirs(build_directory)
environment = dict(derivation["env"])
for output_name in derivation["outputs"]:
    environment[output_name] = os.path.join(directory, "outputs", output_name)
environment.update(HOME="/homeless-shelter", NIX_BUILD_TOP=build_directory,
                   TMPDIR=build_directory, TMP=build_directory, TEMP=build_directory)
trace_path = os.path.join(directory, "strace.log")
builder_run = subprocess.run([shutil.which("strace"), "-f", "-tt", "-o", trace_path, derivation["builder"]] + derivation["args"],
                        cwd=build_directory, env=environment)
print(f"builder exited with {builder_run.returncode}; trace in {trace_path}")

line_pattern = re.compile(r"(\d+) (\d+):(\d+):([\d.]+) (.*)")
exec_pattern = re.compile(r'execve\("([^"]+)"')
program_of_pid, exec_time_of_pid = {}, {}
first_start, last_end = {}, {}
process_count, process_seconds = collections.Counter(), collections.Counter()
trace_start = None
for line in open(trace_path):
    match = line_pattern.match(line)
    if not match:
        continue
    pid, rest = match[1], match[5]
    seconds = int(match[2]) * 3600 + int(match[3]) * 60 + float(match[4])
    trace_start = seconds if trace_start is None else trace_start
    seconds -= trace_start
    exec_match = exec_pattern.search(rest)
    if exec_match and "= -1 " not in rest:
        program_of_pid[pid] = os.path.basename(exec_match[1])
        exec_time_of_pid.setdefault(pid, seconds)
    if rest.startswith("+++ exited") and pid in program_of_pid:
        program = program_of_pid[pid]
        process_count[program] += 1
        process_seconds[program] += seconds - exec_time_of_pid[pid]
        first_start.setdefault(program, exec_time_of_pid[pid])
        last_end[program] = seconds
print("first start, last end, processes, their summed time, program")
for program in sorted(first_start, key=first_start.get):
    print(f"{first_start[program]:7.3f} {last_end[program]:7.3f} {process_count[program]:4} {process_seconds[program]:7.3f} s  {program}")
