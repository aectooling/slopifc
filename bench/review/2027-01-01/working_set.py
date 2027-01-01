"""Separate Windows peak working set probe for the large architecture model."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

import psutil


def measure(exe, work, name, fmt):
    args = ["parse", name]
    if fmt != "parse":
        args = ["convert", name, "-o", f"m.{fmt}"]
    if fmt in ("obj", "glb"):
        args.extend(["--geometry-report", "report.json", "--diagnostic-capacity", "100000"])

    # Sample the OS high-water mark, not instantaneous resident memory.
    peak = 0
    with subprocess.Popen([exe, *args], cwd=work, env=dict(os.environ, SLOPIFC_OBJ_THREADS="8"),
                          stdout=subprocess.DEVNULL) as proc:
        process = psutil.Process(proc.pid)
        while proc.poll() is None:
            try:
                peak = max(peak, process.memory_info().peak_wset)
                proc.wait(timeout=0.005)
            except subprocess.TimeoutExpired:
                continue
            except psutil.NoSuchProcess:
                break
        if proc.wait() or not peak:
            raise RuntimeError(f"Could not measure {exe.name} {fmt}")
    for path in work.iterdir():
        if path.name != name:
            path.unlink()
    return peak


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("model", type=Path)
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("the peak_wset field requires Windows")
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        shutil.copyfile(args.model, work / args.model.name)
        for fmt in ("parse", "json", "obj", "glb"):
            samples = {"before": [], "after": []}
            for i in range(3):
                for key in (["after", "before"] if i % 2 else ["before", "after"]):
                    exe = getattr(args, key).resolve()
                    samples[key].append(measure(exe, work, args.model.name, fmt))
            print(json.dumps({"model": args.model.name, "format": fmt, "peak_bytes": samples}), flush=True)


if __name__ == "__main__":
    main()
