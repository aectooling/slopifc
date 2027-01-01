"""Time slopifc, IfcOpenShell and web-ifc on the same IFC files. See ENGINES.md.

Each sample is a new process. Jobs take turns in a shuffled order that is the same on
every run. The corpus is fixed: of the 23 files in slivers.jsonl, ordered by size, every
third one ending with the largest. Inputs must match the SHA-256 recorded there.
"""
import argparse
import ctypes
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import re
import statistics
import subprocess
import sys
import tempfile
import time

import psutil

HERE = Path(__file__).resolve().parent
WARM = {"IFC2X3": "IFC 2.3.0.1 (IFC 2x3 TC1)", "IFC4X3": "IFC 4.3.2.0 (IFC 4.3 ADD2)", "IFC4": "IFC 4.0.2.1 (IFC 4 ADD2 TC1)"}
CURVES = ["--curve-chord-error-metres", "0.0005", "--curve-max-angle-radians", "0.35"]
SLOW_MS = 15000


def sha(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def corpus(args):
    pins = [json.loads(line) for line in (HERE / "slivers.jsonl").read_text(encoding="utf-8").splitlines()]
    found = []
    for pin in pins:
        path = next((p for p in (args.web / pin["model"], args.gni / pin["model"]) if p.is_file()), None)
        if path is None:
            raise SystemExit(f"missing {pin['model']}")
        found.append((path.stat().st_size, pin["model"], path, pin["sha256"]))
    found.sort()
    chosen = found if args.all else found[1::3]
    if args.models:
        chosen = [m for m in found if any(part in m[1] for part in args.models.split(","))]
    for _, name, path, pinned in chosen:
        if sha(path) != pinned:
            raise SystemExit(f"{name} changed since slivers.jsonl")
    return chosen


def warm_file(args, path):
    with open(path, "rb") as f:
        schema = re.search(rb"FILE_SCHEMA\s*\(\s*\(\s*'(\w+)", f.read(65536), re.I)[1].decode().upper()
    folder = next(v for k, v in WARM.items() if schema.startswith(k))
    return schema, next((args.bench / ".cache/corpora/buildingsmart-samples" / folder).rglob("Simple-Scene/Building-Architecture.ifc"))


def jobs(args):
    """(label, engine, job, threads, binary)"""
    found = []
    for name, (dll, cli) in args.builds.items():
        if dll:
            found += [(name, "slopifc", "open", 1, dll), (name, "slopifc", "products", 1, dll),
                      (name, "slopifc", "geometry", 1, dll), (name, "slopifc", "geometry", 8, dll)]
        if cli:
            found.append((name, "cli", "glb", 8, cli))
    if "ifcopenshell" in args.others:
        found += [("ifcopenshell", "ifcopenshell", "open", 1, "-"), ("ifcopenshell-lazy", "ifcopenshell-lazy", "open", 1, "-"),
                  ("ifcopenshell-lazy", "ifcopenshell-lazy", "products", 1, "-"),
                  ("ifcopenshell", "ifcopenshell", "geometry", 1, "-"), ("ifcopenshell", "ifcopenshell", "geometry", 8, "-"),
                  ("ifcopenshell", "ifcopenshell", "glb", 8, "-")]
    if "web-ifc" in args.others:
        found += [("web-ifc", "web-ifc", job, 1, "-") for job in ("open", "products", "geometry")]
    return [job for job in found if job[2] in args.jobs]


def peak_of(process):
    """Peak working set of a finished child, while Popen still holds its handle (Windows)."""
    class Counters(ctypes.Structure):
        _fields_ = [("cb", ctypes.c_uint32), ("faults", ctypes.c_uint32), ("peak", ctypes.c_size_t), ("rest", ctypes.c_size_t * 7)]
    c = Counters(cb=ctypes.sizeof(Counters))
    ok = ctypes.WinDLL("kernel32").K32GetProcessMemoryInfo(ctypes.c_void_p(int(process._handle)), ctypes.byref(c), c.cb)
    return c.peak if ok else None


def failure(code, stderr):
    # Drop traceback frames and paths from results intended for publication.
    last = stderr.strip().splitlines()
    detail = last[-1] if last else "no result record"
    detail = re.sub(r"(?:\b[A-Za-z]:[\\/]|(?<!\w)/)[^\"'\n]*", "<path>", detail)
    return {"error": f"exit {code}: {detail[-300:]}"}


def sample(args, job, path, warm, out):
    label, engine, what, threads, binary = job
    if engine == "cli":
        command = [binary, "convert", str(path), "-o", str(out), "--geometry-report", str(out.with_suffix(".json")), *CURVES]
    elif engine == "web-ifc":
        command = ["node", "--max-old-space-size=12000", str(HERE / "engines_web.mjs"), str(args.web_ifc), what, str(path), str(warm), str(out)]
    else:
        # The GLB job is a whole process, so it gets no warm-up inside.
        command = [args.python, "-I", str(HERE / "engines_worker.py"), engine, what, str(threads), str(path),
                   "-" if what == "glb" else str(warm), str(out), str(binary)]
    psutil.cpu_percent()
    start = time.perf_counter()
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=out.parent,
                          env=dict(os.environ, SLOPIFC_OBJ_THREADS="8", PYTHONUTF8="1")) as process:
        try:
            stdout, stderr = process.communicate(timeout=args.timeout)
        except subprocess.TimeoutExpired:
            for member in [*psutil.Process(process.pid).children(recursive=True), process]:
                member.kill()
            process.communicate()
            return {"error": f"timeout after {args.timeout} s"}
        wall = (time.perf_counter() - start) * 1e3
        peak = peak_of(process) if engine == "cli" else None
    text, tail = stdout.decode("utf-8", "replace"), stderr.decode("utf-8", "replace")
    if engine == "cli":
        drawn = re.search(r"exported: (\d+) of (\d+)", text + tail)
        if process.returncode or not drawn or not out.is_file():
            return failure(process.returncode, tail)
        result = {"ms": wall, "items": int(drawn[1]), "peak_bytes": peak}
    else:
        lines = [line for line in text.splitlines() if line.startswith("@@")]
        if process.returncode or not lines:
            return failure(process.returncode, tail)
        result = json.loads(lines[-1][2:])
    if what == "glb":
        result["inner_ms"], result["ms"] = result["ms"], wall
        result["output_bytes"] = out.stat().st_size
    return result


def settle(args):
    """Wait, within reason, for other programs to leave the CPU alone. Returns the load just before the sample."""
    give_up = time.monotonic() + args.patience
    while (load := psutil.cpu_percent(interval=0.3)) > args.quiet and time.monotonic() < give_up:
        pass
    return load


def timed(args, work):
    for size, name, path, pinned in corpus(args):
        schema, warm = warm_file(args, path)
        todo, order = jobs(args), random.Random(20270101)
        samples, loads = {job: [] for job in todo}, []
        for job in todo:
            if job[1] == "cli":  # page the executable in
                sample(args, job, warm, warm, work / "m.glb")
        for _ in range(args.repeat):
            for job in order.sample(todo, len(todo)):
                done = samples[job]
                # A slow job stops at two samples, and any job at its first failure.
                if done and ("error" in done[-1] or (len(done) >= 2 and done[-1]["ms"] > SLOW_MS)):
                    continue
                loads.append(settle(args))
                out = work / "m.glb"
                out.unlink(missing_ok=True)
                done.append(sample(args, job, path, warm, out))
        for job in todo:
            label, engine, what, threads, _ = job
            row = {"model": name, "bytes": size, "sha256": pinned, "schema": schema, "label": label, "job": what, "threads": threads}
            good = [s for s in samples[job] if "error" not in s]
            if len(good) < len(samples[job]):
                row["error"] = samples[job][-1]["error"]
            else:
                ms = [s["ms"] for s in good]
                if len({(s["items"], s.get("triangles")) for s in good}) != 1:
                    row["error"] = "counts changed between samples"
                row.update({k: v for k, v in good[0].items() if k not in ("ms", "cpu_ms", "peak_bytes", "inner_ms")},
                           median_ms=round(statistics.median(ms), 2), min_ms=round(min(ms), 2), max_ms=round(max(ms), 2),
                           samples_ms=[round(x, 2) for x in ms], peak_bytes=max(s["peak_bytes"] for s in good))
                for key in ("cpu_ms", "inner_ms"):
                    if key in good[0] and engine != "cli":
                        row["median_" + key] = round(statistics.median(s[key] for s in good), 2)
            row["load_percent"] = {"median": statistics.median(loads), "max": max(loads)}
            emit(args, row)


def near(a, b):
    """ifc-bench's tolerances: curves are approximated differently, so bounds may move by 2% of the size."""
    size = [max(a[5 + i] - a[2 + i], b[5 + i] - b[2 + i]) for i in range(3)]
    bounds = all(abs(a[2 + i + k] - b[2 + i + k]) <= max(0.005, 0.02 * size[i]) for i in range(3) for k in (0, 3))
    return bounds, bounds and abs(a[1] - b[1]) <= max(1e-6, 0.03 * max(abs(a[1]), abs(b[1])))


def check(args, work):
    """Untimed: which products each engine draws, and whether their shapes agree."""
    for size, name, path, pinned in corpus(args):
        _, warm = warm_file(args, path)
        names = [("slopifc:" + k, ("", "slopifc", "check", 8, dll)) for k, (dll, _) in args.builds.items() if dll]
        names += [(k, ("", k, "check", 8, "-")) for k in args.others]
        found, row = {}, {"model": name, "sha256": pinned, "engines": {}}
        for index, (label, job) in enumerate(names):
            out = work / f"{index}.json"
            result = sample(args, job, path, warm, out)
            row["engines"][label] = {k: result[k] for k in ("items", "triangles", "error") if k in result}
            if "error" not in result:
                found[label] = json.loads(out.read_bytes())
        row["any_engine"] = len(set().union(*found.values()))
        row["pairs"] = {}
        labels = list(found)
        for i, a in enumerate(labels):
            for b in labels[i + 1:]:
                both = found[a].keys() & found[b].keys()
                same = [near(found[a][k], found[b][k]) for k in both]
                row["pairs"][f"{a} / {b}"] = {"both": len(both), "only_first": len(found[a].keys() - both), "only_second": len(found[b].keys() - both),
                                              "bounds_agree": sum(x for x, _ in same), "bounds_and_area_agree": sum(y for _, y in same)}
        emit(args, row)


def emit(args, row):
    with args.out.open("a", encoding="utf-8", newline="\n") as f:
        f.write(json.dumps(row) + "\n")
    print(json.dumps({k: v for k, v in row.items() if k not in ("sha256", "samples_ms")}), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", action="append", default=[], metavar="NAME=DLL,CLI",
                        help="slopifc_native.dll and slopifc.exe; either may be empty; repeat to interleave builds")
    parser.add_argument("--others", default="ifcopenshell,web-ifc", help="comma-separated, or '' for slopifc only")
    parser.add_argument("--jobs", default="open,products,geometry,glb")
    parser.add_argument("--web", type=Path, required=True)
    parser.add_argument("--gni", type=Path, required=True)
    parser.add_argument("--bench", type=Path, required=True, help="ifc-bench checkout after `uv sync` and `bench fetch`")
    parser.add_argument("--models", help="comma-separated parts of file names")
    parser.add_argument("--all", action="store_true", help="all 23 files")
    parser.add_argument("--repeat", type=int, default=5)
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--quiet", type=float, default=25, help="start a sample only below this CPU load, in percent")
    parser.add_argument("--patience", type=float, default=10, help="seconds to wait for that before sampling anyway")
    parser.add_argument("--check", action="store_true", help="compare shapes instead of timing")
    parser.add_argument("--out", type=Path, required=True, help="JSON Lines file; must not exist")
    args = parser.parse_args()
    args.out = args.out.resolve()
    if args.out.exists():
        parser.error(f"{args.out} exists")
    args.builds = {}
    for text in args.build:
        name, files = text.split("=", 1)
        args.builds[name] = [str(Path(p).resolve(strict=True)) if p else "" for p in files.split(",")]
    args.others, args.jobs = [x for x in args.others.split(",") if x], args.jobs.split(",")
    args.python = str(args.bench / ".venv/Scripts/python.exe")
    args.web_ifc = (args.bench / "adapters/node/node_modules/web-ifc").resolve()
    version = lambda *command: subprocess.run(command, capture_output=True, text=True).stdout.strip()
    emit(args, {
        "created": datetime.now(timezone.utc).isoformat(timespec="seconds"), "repeat": args.repeat, "check": args.check,
        "os": platform.platform(), "cpu": platform.processor(), "logical_cpus": os.cpu_count(),
        "ifcopenshell": version(args.python, "-I", "-c", "import ifcopenshell; print(ifcopenshell.version)"),
        "web-ifc": json.loads((args.web_ifc / "package.json").read_bytes())["version"],
        "node": version("node", "--version"), "python": version(args.python, "--version"),
        "builds": {k: [sha(p) if p else None for p in v] for k, v in args.builds.items()}})
    with tempfile.TemporaryDirectory(dir=args.out.parent) as folder:
        (check if args.check else timed)(args, Path(folder))


if __name__ == "__main__":
    main()
