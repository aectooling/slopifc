"""Independent triangulation of selected advanced solids with IfcOpenShell."""
import argparse
from collections import Counter
import json
from pathlib import Path
import tempfile

import ifcopenshell
import ifcopenshell.geom
import numpy as np

from recovery import check, correct, digest


SOLIDS = {
    "ISSUE_159_kleine_Wohnung_R22.ifc": [151459, 155146, 160849, 164868, 172368, 207997],
    "FM_ARC_DigitalHub.ifc": [117939, 118516, 130735, 170814, 171347, 172762, 173295],
}


def inspect(settings, item):
    mesh = ifcopenshell.geom.create_shape(settings, item)
    vertices = np.asarray(mesh.verts).reshape((-1, 3))
    triangles = np.asarray(mesh.faces).reshape((-1, 3))
    check(len(triangles) and np.isfinite(vertices).all(), (item.id(), "invalid mesh"))
    check(triangles.min() >= 0 and triangles.max() < len(vertices), "index range")
    edges = Counter()
    for a, b, c in triangles.tolist():
        edges.update(((a, b), (b, c), (c, a)))
    unpaired = sum(1 for (a, b), n in edges.items() if n != edges[b, a])
    return {"triangles": len(triangles), "unbalanced_directions": unpaired}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--web", type=Path, required=True)
    args = parser.parse_args()
    settings = ifcopenshell.geom.settings()
    settings.set("weld-vertices", True)
    settings.set("mesher-linear-deflection", 0.00001)
    settings.set("mesher-angular-deflection", 0.1)
    manifest = Path(__file__).with_name("geometry.jsonl")
    sources = {r["model"]: r["sha256"] for r in map(json.loads, manifest.read_bytes().splitlines())}
    for name, solids in SOLIDS.items():
        source = args.web / name
        check(digest(source) == sources[name], (name, "unexpected input"))
        with tempfile.TemporaryDirectory() as tmp:
            fixed = Path(tmp) / name
            correct(args.exe.resolve(), source, fixed)
            row = dict(model=name, version=ifcopenshell.version, repaired_sha256=digest(fixed))
            for key, path in (("original", source), ("corrected", fixed)):
                model = ifcopenshell.open(str(path))
                row[key] = {i: inspect(settings, model.by_id(i)) for i in solids}
                del model
            print(json.dumps(row), flush=True)


if __name__ == "__main__":
    main()
