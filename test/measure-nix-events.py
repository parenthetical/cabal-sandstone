"""Prints a timeline of a log that test/nix-timestamped-json-log.sh wrote:
each nix call, each build's start and end, the gaps in which nix logged
nothing for more than GAP seconds (default 0.25), and how many "resolved
derivation" events came in each tenth of a second. Times are relative to
START, a Unix time, such as one taken right before cabal build.

Usage: python3 -I test/measure-nix-events.py LOG START [GAP]
"""
import collections, json, sys

log_path, start_time = sys.argv[1], float(sys.argv[2])
gap_threshold = float(sys.argv[3]) if len(sys.argv) > 3 else 0.25
build_activity_type = 105
build_waiting_activity_type = 111
build_log_line_result_type = 101

builds = {}
resolved_derivations_per_tenth = collections.Counter()
previous_time, previous_line = None, ""
for line in open(log_path, errors="replace"):
    time_text, _, rest = line.partition(" ")
    time = float(time_text) - start_time
    rest = rest.strip()
    if previous_time is not None and time - previous_time > gap_threshold:
        print(f"{previous_time:7.2f} gap of {time - previous_time:.2f} s after: {previous_line[:150]}")
    previous_time = time
    if not rest.startswith("@nix "):
        previous_line = rest
        print(f"{time:7.2f} {rest[:150]}")
        continue
    message = json.loads(rest[5:])
    if action_is_progress_report := message["action"] == "result" and message["type"] != build_log_line_result_type:
        continue
    previous_line = rest
    action = message["action"]
    if action == "start" and message["type"] == build_activity_type:
        builds[message["id"]] = message["text"]
        print(f"{time:7.2f} start {message['text']}")
    elif action == "start" and message["type"] == build_waiting_activity_type:
        resolved_derivations_per_tenth[round(time, 1)] += 1
    elif action == "stop" and message["id"] in builds:
        print(f"{time:7.2f} end   {builds.pop(message['id'])}")
    elif action == "msg":
        print(f"{time:7.2f} msg   {message['msg'][:150]}")
    elif action == "result" and message["type"] == build_log_line_result_type and message["id"] in builds:
        previous_line = f"log: {message['fields'][0]}"

print("resolved derivations per 0.1 s:")
for tenth, count in sorted(resolved_derivations_per_tenth.items()):
    print(f"{tenth:7.1f} {count}")
