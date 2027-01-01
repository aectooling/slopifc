"""Compare two slopifc CLIs on local copies of the public IFC corpora.

Use Python 3.11 or newer. See REAL-MODELS.md for dataset revisions.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import tempfile
import time


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def run(exe, source, fmt, work, env, *, report=True):
    if fmt == "parse":
        args = ["parse", source.name]
    else:
        args = ["convert", source.name, "-o", f"m.{fmt}"]
    geometry = fmt in ("obj", "glb")
    if geometry and report:
        args.extend(["--geometry-report", "report.json", "--diagnostic-capacity", "100000"])

    start = time.perf_counter_ns()
    proc = subprocess.run([exe, *args], cwd=work, env=env, capture_output=True, timeout=180)
    ms = round((time.perf_counter_ns() - start) / 1e6, 3)
    signature = {
        "exit": proc.returncode,
        "stdout": hashlib.sha256(proc.stdout).hexdigest(),
        "stderr": hashlib.sha256(proc.stderr).hexdigest(),
        "files": {},
    }
    for path in sorted(work.iterdir()):
        if path == source:
            continue
        signature["files"][path.name] = [path.stat().st_size, digest(path)]
        if path.name == "report.json":
            data = json.loads(path.read_bytes())
            if data["truncated"] or data["stored_count"] != data["observed_count"]:
                raise RuntimeError(f"Truncated diagnostics on {source.name} {fmt}")
            signature["diagnostics"] = data["stored_count"]
            signature["products"] = data["counts"]["products"]
        path.unlink()
    if proc.returncode in (0, 3) and fmt != "parse" and f"m.{fmt}" not in signature["files"]:
        raise RuntimeError(f"No {fmt} output for {source.name}")
    if geometry and report and "products" not in signature:
        raise RuntimeError(f"Missing {fmt} report for {source.name}")
    incomplete = geometry and not report and proc.returncode == 3 and b"IncompleteGeometry" in proc.stderr
    if proc.returncode and not incomplete and not (
        source.name == "ifcbridge-model01.ifc" and fmt == "glb"
        and proc.returncode == 5 and b"UnsupportedSchema" in proc.stderr
    ):
        raise RuntimeError(f"{exe.name} failed on {source.name} {fmt}: {proc.stderr[:250]!r}")
    return ms, signature


def compare(args, source, fmt, work, index):
    env = dict(os.environ, SLOPIFC_OBJ_THREADS=str(args.threads))
    programs = {"before": args.before.resolve(), "after": args.after.resolve()}
    samples = {key: [] for key in programs}
    reference = None
    for iteration in range(args.repeat + 1):
        order = list(programs)
        if (iteration + index) % 2:
            order.reverse()
        for key in order:
            ms, signature = run(programs[key], source, fmt, work, env)
            if reference is None:
                reference = signature
            elif signature != reference:
                raise RuntimeError(
                    f"Output mismatch on {source.name} {fmt} {key} pass {iteration}\n"
                    f"Expected {reference}\nGot {signature}"
                )
            if iteration:
                samples[key].append(ms)
    result = {"format": fmt, "thread_limit": args.threads if fmt in ("json", "obj") else None,
              **reference}
    if reference["exit"] == 0:
        result.update({
            "samples_ms": samples,
            "median_ms": {key: round(statistics.median(values), 4) for key, values in samples.items()},
        })

    # Separately check the default CLI (including its partial-geometry status),
    # serial execution and, optionally, the original main branch.
    if args.main:
        programs["main"] = args.main.resolve()
        _, main = run(programs["main"], source, fmt, work, env)
        if main != reference:
            raise RuntimeError(f"Main differs on {source.name} {fmt}: {main} vs {reference}")
    if fmt in ("obj", "json") and args.threads != 1:
        single = dict(env, SLOPIFC_OBJ_THREADS="1")
        _, serial = run(programs["after"], source, fmt, work, single)
        if serial != reference:
            raise RuntimeError(f"Single worker differs on {source.name} {fmt}: {serial} vs {reference}")
    if fmt in ("obj", "glb"):
        plain = None
        for exe in programs.values():
            _, signature = run(exe, source, fmt, work, env, report=False)
            if plain is not None and plain != signature:
                raise RuntimeError(f"Default CLI differs on {source.name} {fmt}: {plain} vs {signature}")
            plain = signature
        result["default"] = plain
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--main", type=Path, help="additional untimed reference CLI")
    parser.add_argument("--web", type=Path, required=True, help="web-ifc tests/ifcfiles/public")
    parser.add_argument("--gni", type=Path, required=True, help="directory containing both ARC files")
    parser.add_argument("--repeat", type=int, default=6)
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--models", nargs="+", help="optional subset of input basenames")
    parser.add_argument("--formats", nargs="+", choices=["parse", "json", "obj", "glb"],
                        default=["parse", "json", "obj", "glb"])
    args = parser.parse_args()
    if args.repeat < 2 or args.repeat % 2 or args.threads < 1:
        parser.error("repeat must be positive and even, threads must be positive")
    if not args.web.is_dir() or not args.gni.is_dir():
        parser.error("both corpus directories must exist")
    inputs = [p for p in args.web.glob("*.ifc") if p.stat().st_size > 1_000_000]
    inputs.extend(args.gni / f"model_{i}_arc.ifc" for i in (1, 2))
    if args.models:
        inputs = [p for p in inputs if p.name in args.models]
        if set(args.models) != {p.name for p in inputs}:
            parser.error("unrecognized input name")
    elif len(inputs) != 23:
        parser.error("expected 21 web-ifc files and two GNI models, check corpus revision")
    for i, original in enumerate(sorted(inputs, key=lambda p: (p.stat().st_size, p.name))):
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            # Keep input and output names identical across runs and machines.
            source = work / original.name
            shutil.copyfile(original, source)
            identity = {"model": source.name, "bytes": source.stat().st_size, "sha256": digest(source)}
            for j, fmt in enumerate(args.formats):
                result = compare(args, source, fmt, work, i + j)
                print(json.dumps({**identity, **result}), flush=True)


if __name__ == "__main__":
    main()
