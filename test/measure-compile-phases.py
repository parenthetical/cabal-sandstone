"""Splits the time of a sample of a build log's compile derivations into
phases (linking or copying inputs, ghc, copying outputs). It times each
one rebuilt in the sandbox, its script outside the sandbox with a
timestamp per command, and its ghc command with -ddump-timings. The
script outside the sandbox gets the inputs' outputs in place of their
placeholders, as Nix resolves a content-addressed derivation. The
outputs' deriver doesn't do: an identical output keeps the first
derivation that made it.

Usage: python3 -I test/measure-compile-phases.py BUILD_LOG [SAMPLES]
"""
import collections, hashlib, json, os, re, statistics, subprocess, sys, tempfile, time

log_path = sys.argv[1]
sample_count = int(sys.argv[2]) if len(sys.argv) > 2 else 30
nix = ["nix", "--extra-experimental-features", "nix-command ca-derivations dynamic-derivations"]

compile_derivations = re.findall(r"(/nix/store/[a-z0-9]{32}-compile-[^ ']*\.drv)", open(log_path, errors="replace").read())
compile_derivations = list(dict.fromkeys(compile_derivations))
if not compile_derivations:
    sys.exit(f"{log_path} names no compile derivation")
step = max(1, len(compile_derivations) // sample_count)


sample = compile_derivations[::step][:sample_count]


def nix32(digest):
    """Nix's base 32 encoding of a hash."""
    alphabet = "0123456789abcdfghijklmnpqrsvwxyz"
    length = (len(digest) * 8 - 1) // 5 + 1
    characters = []
    for index in range(length - 1, -1, -1):
        byte, bit = divmod(index * 5, 8)
        value = digest[byte] >> bit
        if byte + 1 < len(digest):
            value |= digest[byte + 1] << (8 - bit)
        characters.append(alphabet[value & 0x1f])
    return "".join(characters)


def input_placeholder(derivation_path, output_name):
    """The placeholder of a content-addressed input's output
    (DownstreamPlaceholder::unknownCaOutput in Nix)."""
    name = os.path.basename(derivation_path)[33:-len(".drv")]
    output_path_name = name if output_name == "out" else f"{name}-{output_name}"
    clear_text = f"nix-upstream-output:{os.path.basename(derivation_path)[:32]}:{output_path_name}"
    return "/" + nix32(hashlib.sha256(clear_text.encode()).digest())


def built_output(derivation_path, output_name):
    return subprocess.run(nix + ["build", "--no-link", "--print-out-paths", f"{derivation_path}^{output_name}"], check=True, capture_output=True, text=True).stdout.strip()


def resolve(derivation_json):
    """The derivation with its inputs' outputs in place of their placeholders."""
    replacements = {}
    input_derivations = derivation_json.get("inputDrvs") or derivation_json.get("inputs", {}).get("drvs", {})
    for input_name, input_spec in input_derivations.items():
        input_path = input_name if input_name.startswith("/") else "/nix/store/" + input_name
        outputs = input_spec["outputs"] if isinstance(input_spec, dict) else input_spec
        for output_name in outputs:
            replacements[input_placeholder(input_path, output_name)] = built_output(input_path, output_name)
    def substitute(text):
        for placeholder, path in replacements.items():
            text = text.replace(placeholder, path)
        return text
    resolved = dict(derivation_json)
    resolved["env"] = {key: substitute(value) for key, value in derivation_json["env"].items()}
    resolved["args"] = [substitute(argument) for argument in derivation_json["args"]]
    resolved["builder"] = substitute(derivation_json["builder"])
    return resolved


def show_derivation(path):
    derivation_by_path = json.loads(subprocess.run(nix + ["derivation", "show", path], check=True, capture_output=True, text=True).stdout)
    derivation_by_path = derivation_by_path.get("derivations", derivation_by_path)
    return next(iter(derivation_by_path.values()))


def phase_of(command):
    if "/bin/lndir " in command or command.startswith("ln ") or command.startswith("cp -rs "):
        return "link inputs"
    if command.startswith("cp -rT") or command.startswith("cp -r "):
        return "copy inputs"
    if "/bin/ghc " in command:
        return "ghc"
    if command.startswith("cp ") and ('$object' in command or "/object/" in command or "/interface/" in command):
        return "copy outputs"
    if command.startswith("cp "):
        return "copy source"
    return "other"


def run_script(derivation_json):
    """The script's phases in seconds, and its ghc command line."""
    work = tempfile.mkdtemp(prefix="compile-phases.")
    env = dict(derivation_json["env"])
    for output in derivation_json["outputs"]:
        env[output] = os.path.join(work, "outputs", output)
    env.update({"HOME": "/homeless-shelter", "TMPDIR": work, "NIX_BUILD_TOP": work})
    builder, arguments = derivation_json["builder"], list(derivation_json["args"])
    arguments[1] = "PS4='+ $EPOCHREALTIME '; set -x; " + arguments[1]
    started = time.time()
    finished = subprocess.run([builder] + arguments, cwd=work, env=env, capture_output=True, text=True)
    ended = time.time()
    if finished.returncode != 0:
        raise RuntimeError(finished.stderr[-2000:])
    traced = [(float(match[1]), match[2]) for match in re.finditer(r"^\++ (\d+\.\d+) (.*)$", finished.stderr, re.M)]
    phases = collections.Counter()
    ghc_command = None
    for (timestamp, command), next_timestamp in zip(traced, [t for t, _ in traced[1:]] + [ended]):
        phase = phase_of(command)
        phases[phase] += next_timestamp - timestamp
        if phase == "ghc" and ghc_command is None:
            ghc_command = command
    phases["script total"] = ended - started
    return phases, ghc_command, work


def ghc_timings(command, work, script):
    """GHC's own phase times for the command, in seconds."""
    directory = re.search(r"cd ('[^']*'|\S+)", script)
    cwd = os.path.join(work, directory[1].strip("'")) if directory else work
    finished = subprocess.run(["bash", "-c", command + " -ddump-timings"], cwd=cwd, capture_output=True, text=True)
    timings = collections.Counter()
    for match in re.finditer(r"^([A-Za-z/ ]+?)(?: \[[^\]]*\])?: alloc=\d+ time=([\d.]+)", finished.stdout + finished.stderr, re.M):
        timings[match[1].strip()] += float(match[2]) / 1000
    return timings


phases_per_derivation = []
for path in sample:
    derivation_json = resolve(show_derivation(path))
    started = time.time()
    checked = subprocess.run(["nix-store", "--realise", "--check", path], capture_output=True, text=True)
    sandboxed = time.time() - started if checked.returncode == 0 else float("nan")
    phases, ghc_command, work = run_script(derivation_json)
    timings = ghc_timings(ghc_command, work, derivation_json["args"][1]) if ghc_command else collections.Counter()
    phases["in sandbox"] = sandboxed
    phases["ghc's phases"] = sum(timings.values())
    phases["ghc renamer/typechecker"] = timings.get("Renamer/typechecker", 0.0)
    phases_per_derivation.append(phases)
    name = re.sub(r"^/nix/store/[a-z0-9]*-", "", path)
    print(f"{name}: " + "  ".join(f"{key} {value:.3f}" for key, value in sorted(phases.items())), flush=True)
    subprocess.run(["rm", "-rf", work])

print(f"\n{len(phases_per_derivation)} of {len(compile_derivations)} compile derivations, seconds (median, mean):")
for key in sorted({key for phases in phases_per_derivation for key in phases}):
    values = [phases.get(key, 0.0) for phases in phases_per_derivation if phases.get(key, 0.0) == phases.get(key, 0.0)]
    if values:
        print(f"  {key:26s} {statistics.median(values):7.3f} {statistics.mean(values):7.3f}")
