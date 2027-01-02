"""Count geometry allocations in a disposable, instrumented native build."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "corpus"))
import corpus

MODELS = (
    "^(web-(ifcbridge-model01|issue-034-housez|issue-126-model|office-a-20110811|"
    "schependomlaan|viadotto-acerno|s-office-integrated-design-archi)|gni-2025-(115|5|18))$"
)


def replace_once(path, old, new):
    source = path.read_text(encoding="utf-8")
    if source.count(old) != 1:
        raise ValueError(f"Expected a single probe insertion point in {path}")
    path.write_bytes(source.replace(old, new).encode())


def build(checkout, root):
    for name in ["codegen", "include", "src", "testdata", "shared", "tests"]:
        shutil.copytree(checkout / name, root / name)
    for name in ["build.zig", "build.zig.zon"]:
        shutil.copy2(checkout / name, root / name)
    src = root / "src" / "slopifc"
    shutil.copy2(HERE / "allocation_probe.zig", src / "geom")
    replace_once(
        src / "geom" / "preparation_context.zig",
        "        std.heap.c_allocator;",
        '        @import("allocation_probe.zig").allocator;',
    )
    replace_once(
        src / "conversion.zig",
        "    return writeWithGlb(",
        '    defer @import("geom/allocation_probe.zig").report();\n    return writeWithGlb(',
    )
    subprocess.run(["zig", "build", "--prefix", "out"], cwd=root, check=True, stdout=sys.stderr)
    return root / "out" / "bin" / ("slopifc.exe" if os.name == "nt" else "slopifc")


def measure(exe, path, name, fmt, folder):
    output = folder / ("export." + fmt)
    report = folder / "geometry.json"
    args = [exe, "convert", path, "-o", output, "--geometry-report", report, "--diagnostic-capacity", "32768"]
    result = subprocess.run(
        args, cwd=folder, env={**os.environ, "SLOPIFC_OBJ_THREADS": "1"}, capture_output=True, timeout=240
    )
    matches = re.findall(rb"ALLOC (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)", result.stderr)
    if result.returncode or len(matches) != 1:
        raise RuntimeError((name, fmt, result.returncode, result.stderr[-520:]))
    allocs, frees, growths, total, peak, live = map(int, matches[0])
    if allocs != frees or live:
        raise ValueError((name, fmt, allocs, frees, live))
    files = [output] + ([output.with_suffix(".mtl")] if fmt == "obj" else []) + [report]
    row = dict(id=name, format=fmt, allocs=allocs, frees=frees, growths=growths, total=total,
               peak=peak, live=live, hashes=[corpus.sha256(f) for f in files])
    print(json.dumps(row, separators=(",", ":")), flush=True)
    for file in files:
        file.unlink()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--checkout", type=Path, help="source tree to copy and instrument")
    source.add_argument("--exe", type=Path, help="existing instrumented executable")
    parser.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    parser.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    parser.add_argument("--only", default=MODELS)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        exe = args.exe.resolve(strict=True) if args.exe else build(args.checkout, root)
        for model, path in corpus.resolve(corpus.load_manifest(args.only), args):
            if corpus.sha256(path) != model["sha256"]:
                raise ValueError(model["id"])
            for fmt in ("obj", "dxf", "step"):
                measure(exe, path.resolve(), model["id"], fmt, root)
