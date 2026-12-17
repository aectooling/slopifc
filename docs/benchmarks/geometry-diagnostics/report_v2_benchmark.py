"""Compare prebuilt ReleaseFast drivers; never build during timed comparisons.

Each driver parses once, warms all three modes twice, then emits rotating
off/summary/detail128 rounds (--iterations). Alternate executable order between paired runs.
The native timer excludes parsing, hashing and disposal. Raw rows stay in the
chosen output directory; summary.json contains timing ranges and payload controls.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import statistics
import subprocess


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-driver", type=Path, required=True)
    parser.add_argument("--candidate-driver", type=Path, required=True)
    parser.add_argument("--arc", type=Path, required=True)
    parser.add_argument("--mapped", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--repetitions", type=int, default=5)
    parser.add_argument("--iterations", type=int, default=1, help="Timed rotating rounds per child after two warmups")
    parser.add_argument("--fixture", choices=("both", "mapped", "arc"), default="both")
    args = parser.parse_args()
    if args.iterations < 1 or args.repetitions < 1:
        parser.error("iterations and repetitions must be positive")
    args.output.mkdir(parents=True, exist_ok=True)
    drivers = {"v1": args.baseline_driver.resolve(), "v2": args.candidate_driver.resolve()}
    result = {
        "method": "Alternating executable order; each child parses once, warms each mode twice, then times rotating rounds; excludes parsing, hashing and disposal",
        "repetitions": args.repetitions,
        "iterations_per_child": args.iterations,
        "flags": "0x188",
        "drivers_sha256": {name: sha256(path) for name, path in drivers.items()},
        "fixtures": [],
    }
    fixtures = {"both": (args.mapped.resolve(), args.arc.resolve()), "mapped": (args.mapped.resolve(),), "arc": (args.arc.resolve(),)}[args.fixture]
    for fixture in fixtures:
        rows = {name: [] for name in drivers}
        hashes = set()
        for pair in range(args.repetitions):
            order = ("v1", "v2") if pair % 2 == 0 else ("v2", "v1")
            for name in order:
                completed = subprocess.run(
                    [str(drivers[name]), str(fixture), str(args.iterations)],
                    check=True, capture_output=True, text=True, encoding="utf-8", timeout=180,
                )
                parsed = [json.loads(line) for line in completed.stdout.splitlines() if line.strip()]
                assert len(parsed) == 3 * args.iterations, (fixture, name, completed.stdout)
                hashes.update(row["hash"] for row in parsed)
                rows[name].extend(parsed)
                raw = args.output / f"{fixture.stem}-{pair}-{name}.jsonl"
                raw.write_text(completed.stdout, encoding="utf-8")
                print(f"{fixture.name}: pair {pair + 1}/{args.repetitions} {name}", flush=True)
        assert len(hashes) == 1, (fixture, hashes)
        measurements = {}
        for name, entries in rows.items():
            modes = {}
            for mode in ("off", "summary", "detail128"):
                samples = [row["ns"] / 1e6 for row in entries if row["mode"] == mode]
                controls = {(row["instances"], row["geometries"], row["render_bytes"]) for row in entries if row["mode"] == mode}
                assert len(controls) == 1, (fixture, name, mode, controls)
                modes[mode] = {"median_ms": statistics.median(samples), "min_ms": min(samples), "max_ms": max(samples), "samples_ms": samples}
            off = modes["off"]["median_ms"]
            measurements[name] = {"modes": modes, "summary_overhead_percent": (modes["summary"]["median_ms"] / off - 1) * 100, "detail128_overhead_percent": (modes["detail128"]["median_ms"] / off - 1) * 100}
        result["fixtures"].append({"name": fixture.name, "sha256": sha256(fixture), "payload_wyhash64": hashes.pop(), "measurements": measurements})
        (args.output / "summary.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
