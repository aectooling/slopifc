"""Check cross-platform byte parity using the same relative IFC source name."""
from pathlib import Path
import argparse
import hashlib
import json
import subprocess
import tempfile

source = Path(__file__).resolve().parents[3] / "src/slopifc/testing/geometry.ifc.txt"


def run(exe):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "columns.ifc").write_bytes(source.read_bytes())
        outputs = ["export.ifc", "export.json", "export.glb", "export.obj", "export.step", "export.dxf",
                   "faces.dxf", "tessellated.stp"]
        for name in outputs:
            opts = []
            if name == "faces.dxf":
                opts = ["--dxf-geometry", "faces", "--dxf-units", "m", "--dxf-layers", "product"]
            if name == "tessellated.stp":
                opts = ["--step-mode", "tessellated"]
            subprocess.run([exe, "convert", "columns.ifc", "-o", name, *opts],
                           cwd=root, check=True, stdout=subprocess.DEVNULL)
        return {name: hashlib.sha256((root / name).read_bytes()).hexdigest()
                for name in outputs + ["export.mtl"]}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    args = parser.parse_args()
    print(json.dumps(run(args.exe.resolve())))
