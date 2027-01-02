"""Serial, alternating CLI measurements with per-artifact equality checks."""
from argparse import ArgumentParser
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import sys

p = ArgumentParser(description=__doc__)
p.add_argument("base")
p.add_argument("candidate")
p.add_argument("--runs", type=int, default=5)
p.add_argument("--only")
p.add_argument("--candidate-threads", type=int, help="set SLOPIFC_OBJ_THREADS for the second binary only")
args = p.parse_args()
if args.runs < 1:
    p.error("runs must be positive")

if args.candidate_threads is not None and args.candidate_threads < 1:
    p.error("candidate-threads must be positive")

results = {}
for i in range(args.runs):
    for build in ([0, 1] if not i % 2 else [1, 0]):
        cli = [args.base, args.candidate][build]
        command = [sys.executable, Path(__file__).with_name("audit.py"), cli]
        if args.only:
            command.extend(["--only", args.only, "--skip-grid"])
        env = os.environ.copy()
        if build and args.candidate_threads:
            env["SLOPIFC_OBJ_THREADS"] = str(args.candidate_threads)
        data = list(map(json.loads, subprocess.check_output(command, env=env).splitlines()))
        for row in data:
            results.setdefault((row["id"], row["format"]), [[], []])[build].append(row)
for key, groups in results.items():
    if any(len(group) != args.runs for group in groups):
        raise ValueError(("missing measurements", key))
    row = dict(groups[0][0])
    for metric in ["ms", "cpu_ms", "peak_rss", "peak_commit"]:
        row[metric] = [
            median(r[metric] for r in group) if row[metric] is not None else None
            for group in groups
        ]
    for group in groups:
        for sample in group:
            for field in ["hashes", "exit", "exported", "size"]:
                if row.get(field) != sample.get(field):
                    raise ValueError(("output changed", key, field))
    print(json.dumps(row, separators=(",", ":")))
