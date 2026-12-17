#!/usr/bin/env python3
"""Reproducible parse/OBJ CLI probe; stdlib only, macOS/Linux RSS support."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CASES = [
    "parse:samples/2025_BIMfundamentals/model_190.ifc",
    "parse:samples/2025_BIMfundamentals/model_20.ifc",
    "parse:samples/2026_BIMprojects/model_1_arc.ifc",
    "obj:samples/2025_BIMfundamentals/model_190.ifc",
    "obj:samples/2025_BIMfundamentals/model_109.ifc",
    "obj:samples/2025_BIMfundamentals/model_93.ifc",
]


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def capture(command: list[str], cwd: Path) -> str:
    return subprocess.check_output(command, cwd=cwd, text=True).strip()


def cpu_name(system: str, repo: Path) -> str:
    if system == "Darwin":
        return capture(["sysctl", "-n", "machdep.cpu.brand_string"], repo)
    for line in Path("/proc/cpuinfo").read_text().splitlines():
        if line.startswith(("model name", "Hardware")) and ":" in line:
            return line.split(":", 1)[1].strip()
    return platform.processor() or platform.machine()


def parse_summary(stdout: str) -> dict:
    schema = re.search(r"^schema: (.+)$", stdout, re.MULTILINE)
    instances = re.search(r"^instances: (\d+)$", stdout, re.MULTILINE)
    if not schema or not instances or int(instances[1]) == 0:
        raise ValueError("parse command returned no populated model summary")
    return {"schema": schema[1], "instances": int(instances[1])}


def output_summary(path: Path) -> dict:
    counts = {"objects": 0, "vertices": 0, "faces": 0}
    keys = {b"o ": "objects", b"v ": "vertices", b"f ": "faces"}
    with path.open("rb") as stream:
        for line in stream:
            key = keys.get(line[:2])
            if key:
                counts[key] += 1
    if not counts["vertices"] or not counts["faces"]:
        raise ValueError("OBJ contains no usable geometry")
    return {"bytes": path.stat().st_size, **counts}


def run(command: list[str], output: Path | None, timeout: float,
        poll_ms: float, env: dict[str, str], cwd: Path) -> dict:
    # Fresh output paths prevent a previous run from satisfying first-byte checks.
    if output is not None and output.exists():
        raise ValueError(f"output already exists: {output}")
    first_ns: list[int] = []
    stop = threading.Event()

    def observe() -> None:
        while not stop.is_set():
            try:
                if output is not None and output.stat().st_size:
                    first_ns.append(time.perf_counter_ns())
                    return
            except FileNotFoundError:
                pass
            stop.wait(poll_ms / 1000)

    watcher = threading.Thread(target=observe) if output is not None else None
    started = time.perf_counter_ns()
    if watcher:
        watcher.start()
    try:
        with subprocess.Popen(command, cwd=cwd, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, start_new_session=True) as proc:
            try:
                stdout, stderr = proc.communicate(timeout=timeout)
            except BaseException:
                # /usr/bin/time launches a child: killing only the wrapper
                # would leave an export running after a timeout or interrupt.
                try:
                    if os.name == "nt":
                        subprocess.run(["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    else:
                        os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.communicate()
                raise
        ended = time.perf_counter_ns()
    finally:
        stop.set()
        if watcher:
            watcher.join()
    record = {
        "command": command, "returncode": proc.returncode,
        "wall_ms": (ended - started) / 1e6,
        "stdout": stdout.decode("utf-8", errors="replace"),
        "stderr": stderr.decode("utf-8", errors="replace"),
    }
    if proc.returncode:
        raise ValueError(f"command failed: {json.dumps(record)}")
    if output is not None:
        record["output"] = output_summary(output)
        # A short export may finish between polls. Its completion time is an
        # upper bound; do not present it as a directly observed write time.
        record["first_output_ms_upper_bound"] = (
            min(first_ns[0], ended) - started if first_ns else ended - started
        ) / 1e6
        record["first_output_observation"] = "poll" if first_ns and first_ns[0] <= ended else "at_exit"
    return record


def rss_bytes(raw: str, system: str) -> int:
    pattern = (r"^\s*(\d+)\s+maximum resident set size\s*$" if system == "Darwin"
               else r"^\s*Maximum resident set size \(kbytes\):\s*(\d+)\s*$")
    match = re.search(pattern, raw, re.MULTILINE)
    if not match:
        raise ValueError("could not parse /usr/bin/time maximum RSS")
    return int(match[1]) * (1 if system == "Darwin" else 1024)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=ROOT, help="checkout containing the built CLI")
    parser.add_argument("--fixture-root", type=Path, default=ROOT, help="root for case paths; can be another checkout")
    parser.add_argument("--case", action="append", help="parse:PATH or obj:PATH (repeatable)")
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--warmup", type=int, default=1, help="untimed runs for EACH case")
    parser.add_argument("--threads", type=int, default=4, help="SLOPIFC_OBJ_THREADS")
    parser.add_argument("--timeout", type=float, default=300)
    parser.add_argument("--poll-ms", type=float, default=1)
    parser.add_argument("--build-command", required=True, help="actual build command, caller supplied provenance")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if min(args.repeat, args.threads) < 1 or args.warmup < 0 or not (0 < args.timeout < float("inf")) or not (0 < args.poll_ms < float("inf")):
        parser.error("repeat/threads/timeout/poll-ms must be positive and finite; warmup >= 0")
    system = platform.system()
    if system not in {"Darwin", "Linux"}:
        parser.error("RSS collection requires macOS or Linux /usr/bin/time")
    repo, fixtures = args.repo.resolve(), args.fixture_root.resolve()
    binary = repo / "zig-out/bin/zigcconvert"
    env = {**os.environ, "SLOPIFC_OBJ_THREADS": str(args.threads), "LC_ALL": "C"}
    cases = []
    for case in args.case or DEFAULT_CASES:
        mode, sep, rel = case.partition(":")
        if mode not in {"parse", "obj"} or not sep or not rel:
            parser.error(f"invalid case: {case}")
        path = (fixtures / rel).resolve()
        with path.open("rb") as stream:
            if stream.read(80).startswith(b"version https://git-lfs.github.com/spec/v1"):
                parser.error(f"materialize the selected LFS fixture first: {path}")
        cases.append((mode, path, {"path": rel, "resolved_path": str(path),
                                  "bytes": path.stat().st_size, "sha256": sha256(path)}))
    payload = {
        "schema_version": 1, "benchmark": "cli.audit_reference",
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "provenance": {
            "repo": str(repo), "commit": capture(["git", "rev-parse", "HEAD"], repo),
            "git_status": capture(["git", "status", "--porcelain"], repo),
            "binary": str(binary), "binary_sha256": sha256(binary),
            "build_command_caller_supplied": args.build_command,
            "harness_sha256": sha256(Path(__file__)),
            "platform": platform.platform(), "machine": platform.machine(),
            "cpu": cpu_name(system, repo),
            "logical_cpus": os.cpu_count(), "python": sys.version,
            "zig": capture(["zig", "version"], repo),
            "environment_overrides": {key: env[key] for key in ("SLOPIFC_OBJ_THREADS", "LC_ALL")},
        },
        "config": {"repeat": args.repeat, "warmup_per_case": args.warmup,
                   "timeout_seconds": args.timeout, "poll_ms": args.poll_ms,
                   "wall_boundary": "before subprocess launch through exit/output capture; includes input reads, parse, export and child cleanup",
                   "first_output_boundary": "same start to first observed nonempty OBJ file; upper bound including CLI buffering, polling and scheduling",
                   "rss_boundary": "separate /usr/bin/time run of CLI; maximum child RSS in bytes; raw stderr retained",
                   "stdout_stderr": "captured pipes; output validation and temporary-file deletion outside timers"},
        "rows": [],
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    try:
        for case_index, (mode, fixture, identity) in enumerate(cases):
            row = {"mode": mode, "fixture": identity, "warmups": [], "runs": []}
            payload["rows"].append(row)
            with tempfile.TemporaryDirectory(prefix="slopifc-reference-") as temp:
                directory = Path(temp)

                def execute(index: int, memory: bool = False) -> dict:
                    folder = directory / str(index)
                    folder.mkdir()
                    output = folder / "model.obj" if mode == "obj" else None
                    cmd = [str(binary), "parse", str(fixture)] if output is None else [
                        str(binary), "convert", str(fixture), "--output", str(output)]
                    if memory:
                        cmd = ["/usr/bin/time", "-lp" if system == "Darwin" else "-v", *cmd]
                    result = run(cmd, output, args.timeout, args.poll_ms, env, repo)
                    if mode == "parse":
                        result["model"] = parse_summary(result["stdout"])
                    if memory:
                        result["maximum_rss_bytes"] = rss_bytes(result["stderr"], system)
                    return result

                for index in range(args.warmup):
                    row["warmups"].append(execute(index))
                for index in range(args.repeat):
                    row["runs"].append(execute(args.warmup + index))
                row["rss_run"] = execute(args.warmup + args.repeat, memory=True)
                if mode == "parse":
                    models = [r["model"] for r in row["warmups"] + row["runs"] + [row["rss_run"]]]
                    if any(model != models[0] for model in models):
                        raise ValueError("parsed model summaries differ across runs")
                if mode == "obj":
                    summaries = [r["output"] for r in row["warmups"] + row["runs"] + [row["rss_run"]]]
                    # OBJ comments contain adaptive cache statistics, which may
                    # vary with scheduling. Compare geometry counts, not bytes.
                    fingerprints = [{k: s[k] for k in ("objects", "vertices", "faces")} for s in summaries]
                    if any(value != fingerprints[0] for value in fingerprints):
                        raise ValueError("OBJ geometry counts differ across runs")
                    row["median_first_output_ms_upper_bound"] = statistics.median(r["first_output_ms_upper_bound"] for r in row["runs"])
                row["median_wall_ms"] = statistics.median(r["wall_ms"] for r in row["runs"])
                row["ok"] = True
                print(f"{case_index + 1}/{len(cases)} {mode} {identity['path']}: {row['median_wall_ms']:.3f} ms", flush=True)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        payload["error"] = str(error)
    finally:
        args.out.write_text(json.dumps(payload, indent=2) + "\n")
    if "error" in payload:
        print(payload["error"], file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
