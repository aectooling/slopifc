"""Replay the f32 transforms of every simplified placement. Requires NumPy."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import sys
import tempfile

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "corpus"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "2027-01-01"))
import corpus
from slivers import read_glb, replay


def losses(data, node):
    doc, array = data
    primitive, = doc["meshes"][node["mesh"]]["primitives"]
    transform = np.asarray(node["matrix"], np.float32).reshape(4, 4)[:, :3]
    positions = array(primitive["attributes"]["POSITION"])
    triangles = array(primitive["indices"]).reshape(-1, 3)
    expected, actual = replay(positions, triangles, transform)
    if not (np.isfinite(actual).all() and np.isfinite(expected).all()):
        raise ValueError("non-finite position or normal")
    valid = (expected != 0).any(axis=1)
    zero = valid & (actual == 0).all(axis=1)
    inverted = valid & ~zero & ((actual * expected).sum(axis=1) <= 0)
    return np.array([len(triangles), (~valid).sum(), zero.sum(), inverted.sum()])


def run(exe, model, source):
    with tempfile.TemporaryDirectory() as tmp:
        cwd = Path(tmp)
        docs = []
        for mode in ([], ["--mesh-preview"]):
            cmd = [exe, "convert", source, "-o", "m.glb", "--geometry-report", "report.json", *mode]
            result = corpus.launch(cmd, cwd)
            if result["exit"] != 0:
                raise ValueError((model["id"], result["exit"]))
            docs.append(read_glb(cwd / "m.glb"))
        stats = np.zeros((2, 4), np.int64)
        more = []
        preview = docs[1][0]
        for node in preview["nodes"]:
            if "mesh" not in node:
                continue
            mesh = preview["meshes"][node["mesh"]]
            if not mesh.get("extras", {}).get("slopifcMeshPreview"):
                continue
            before, after = (losses(item, node) for item in docs)
            stats += np.stack([before, after])
            if (after[1:] > before[1:]).any():
                more.append([node["extras"]["ifcExpressId"], node["mesh"], before.tolist(), after.tolist()])
        return dict(id=model["id"], totals=stats.tolist(), increases=more)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("preview", type=Path, help="mesh_preview.py JSON lines for this executable")
    parser.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    parser.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    changed = {r["id"] for r in map(json.loads, args.preview.read_text().splitlines()) if r.get("meshes")}
    models = [m for m in corpus.load_manifest() if m["id"] in changed]
    failed = False
    with ThreadPoolExecutor(args.jobs) as pool:
        for row in pool.map(lambda x: run(args.exe.resolve(), *x), corpus.resolve(models, args)):
            print(json.dumps(row), flush=True)
            failed |= bool(row["increases"])
    if failed:
        sys.exit("At least one placement gained flat or inverted triangles.")
