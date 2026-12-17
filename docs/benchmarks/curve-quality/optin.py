"""Run the compiled core driver sequentially; coordinate an idle host first."""
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess

root = Path(os.environ["SLOPIFC_CAND"])
output = Path(os.environ["SLOPIFC_OUTPUT"])
output.mkdir(parents=True, exist_ok=True)
driver = root / ".work/quality_benchmark.exe"
mapped = Path(os.environ["SLOPIFC_MAPPED"])
text = mapped.read_text()
rectangle = "#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,400.,600.);"
assert text.count(rectangle) == 1
circles = root / ".work/mapped-circles.ifc"
circles.write_text(text.replace(rectangle, "#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,1000.);"))
fixtures = [Path(os.environ["SLOPIFC_SAMPLES"]) / f"model_{i}.ifc" for i in (190, 109, 93)] + [mapped, circles]
sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
result = {
    "source": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip(),
    "driver_sha256": sha(driver),
    "method": "Zig 0.16 ReleaseFast; one parsed file; two warmup rounds then 21 rounds rotating default/10mm/1mm; all modes use summary diagnostics; build excludes parse/hash/disposal; flags 0x188; no concurrent builds or benchmarks",
    "quality": {"default": None, "10mm": {"chord_error_metres": 0.01, "max_angle_radians": 0.5, "max_segments": 4096}, "1mm": {"chord_error_metres": 0.001, "max_angle_radians": 0.5, "max_segments": 4096}},
    "rows": [],
}
for fixture in fixtures:
    proc = subprocess.run([str(driver), str(fixture), "21", "0x188"], cwd=root, text=True, capture_output=True, timeout=240, check=True)
    samples = [json.loads(line) for line in proc.stdout.splitlines()]
    modes = {name: [row for row in samples if row["mode"] == name] for name in result["quality"]}
    for name, values in modes.items():
        assert len(values) == 21
        assert len({(v.get("hash"), v.get("error"), json.dumps(v["coverage"], sort_keys=True)) for v in values}) == 1, (fixture, name)
    medians = {name: statistics.median(row["ns"] / 1e6 for row in values) for name, values in modes.items()}
    result["rows"].append({"fixture": str(fixture), "fixture_sha256": sha(fixture), "medians_ms": medians, "samples": samples})
    (output / "optin.json").write_text(json.dumps(result, indent=2))
    print(fixture.name, medians, {name: values[0].get("error", "ok") for name, values in modes.items()}, flush=True)
