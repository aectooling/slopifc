"""Compare non-default text exports across builds and worker counts."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from compare import corpus


MODES = [
    ("dxf", ["--dxf-layers", "product", "--dxf-colors", "none", "--dxf-units", "mm"]),
    ("dxf", ["--dxf-geometry", "faces", "--dxf-layers", "single"]),
    ("dxf", ["--dxf-colors", "layer", "--geometry-mode", "strict"]),
    ("obj", []),
    ("obj", ["--geometry-mode", "strict"]),
    ("step", ["--step-mode", "tessellated"]),
    ("step", ["--step-mode", "brep"]),
]


def export(root, exe, path, fmt, options, threads):
    out = root / ("export." + fmt)
    report = root / "geometry.json"
    files = [out, report]
    if fmt == "obj":
        files.append(out.with_suffix(".mtl"))
    sentinel = b"previous export"
    for f in files:
        f.write_bytes(sentinel)
    result = subprocess.run(
        [exe, "convert", path, "-o", out, "--geometry-report", report,
         "--diagnostic-capacity", "32768", *options],
        env={**os.environ, "SLOPIFC_OBJ_THREADS": str(threads)},
        cwd=root, capture_output=True, timeout=120,
    )
    if result.returncode:
        refused = ("strict" in options and result.returncode == 3) or ("brep" in options and result.returncode == 4)
        if not refused or out.read_bytes() != sentinel:
            raise RuntimeError((path, fmt, options, result.stderr[-500:]))
    elif any(f.stat().st_size <= len(sentinel) for f in files):
        raise RuntimeError((path, fmt, options, "missing output"))
    return result.returncode, [corpus.sha256(f) for f in files]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    parser.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    args = parser.parse_args()
    models = corpus.load_manifest("^(web-office-a-20110811|web-schependomlaan|gni-2025-5)$")
    with tempfile.TemporaryDirectory() as tmp:
        for model, src in corpus.resolve(models, args):
            if corpus.sha256(src) != model["sha256"]:
                raise ValueError(model["id"])
            for fmt, opts in MODES:
                expected = export(Path(tmp), args.reference.resolve(), src.resolve(), fmt, opts, 1)
                for count in (1, 8):
                    actual = export(Path(tmp), args.candidate.resolve(), src.resolve(), fmt, opts, count)
                    if expected != actual:
                        raise ValueError((model["id"], fmt, opts, count, expected, actual))
                print(model["id"], fmt, *opts, "matched exit", expected[0], flush=True)
