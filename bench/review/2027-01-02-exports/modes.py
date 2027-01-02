"""Check requested DXF and STEP modes and destination preservation on real models."""
from argparse import ArgumentParser
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from audit import corpus

modes = [
    ("dxf", []),
    ("dxf", ["--dxf-colors", "none", "--dxf-layers", "single"]),
    ("dxf", ["--dxf-geometry", "faces", "--dxf-layers", "product", "--dxf-units", "mm"]),
    ("step", []),
    ("step", ["--step-mode", "tessellated"]),
    ("step", ["--step-mode", "brep"]),
]


def probe(exe, source, root):
    sizes = []
    exported = None
    for fmt, opts in modes:
        dest = root / ("existing." + fmt)
        report = root / "report.json"
        report.unlink(missing_ok=True)
        dest.write_bytes(b"original")
        result = subprocess.run([exe, "convert", source, "-o", dest, "--geometry-report", report, *opts],
                                capture_output=True)
        if result.returncode:
            assert "brep" in opts and result.returncode in (3, 4), (source, opts, result.stderr)
            assert dest.read_bytes() == b"original"
            sizes.append(None)
            continue
        count = json.loads(report.read_bytes())["counts"]["exported_products"]
        if exported is None:
            exported = count
        assert count == exported and count > 0
        if "tessellated" in opts:
            assert b"TRIANGULATED_SURFACE_SET" in dest.read_bytes()
        sizes.append(dest.stat().st_size)
    return dict(exported=exported, sizes=sizes)


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    parser.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    args = parser.parse_args()
    models = corpus.load_manifest("^(web-schependomlaan|web-office-a-20110811|gni-2025-(5|18|115))$")
    with TemporaryDirectory() as tmp:
        for model, path in corpus.resolve(models, args):
            assert corpus.sha256(path) == model["sha256"]
            print(json.dumps(dict(id=model["id"], **probe(args.exe.resolve(), path.resolve(), Path(tmp)))))
