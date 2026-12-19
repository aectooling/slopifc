"""Dump IFC files through the JSON and OBJ files that zigcconvert writes."""
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / "zig-out/bin" / ("zigcconvert.exe" if os.name == "nt" else "zigcconvert")
SCRATCH = ROOT / ".build/parity"
IDENTITY = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]


def convert(path, output):
    output.unlink(missing_ok=True)
    done = subprocess.run([CLI, "convert", path, "--output", output], capture_output=True, text=True, encoding="utf-8")
    if done.returncode:
        raise RuntimeError(f"zigcconvert {output.suffix} export of {path} returned {done.returncode}: {done.stderr}")
    return output.read_text(encoding="utf-8")


def geometry(obj):
    scale, vertices, instances = None, 0, []
    for line in obj.splitlines():
        kind, _, rest = line.partition(" ")
        if line.startswith("# length unit to metres:"):
            scale = float(line.rpartition(":")[2])
        elif kind == "o":  # IFCWALL_<product> or IFCWALL_<product>_<item>
            instances.append({"product": rest.split("_")[1], "reflected": False, "matrix": IDENTITY,
                              "positions": [], "triangles": []})
            first = vertices
        elif kind == "v":
            x, up, minus_y = (float(value) * scale for value in rest.split())  # OBJ is Y-up, in file units
            instances[-1]["positions"] += (x, -minus_y, up)
            vertices += 1
        elif kind == "f":
            instances[-1]["triangles"] += [int(corner.split("/")[0]) - 1 - first for corner in rest.split()]
    return {"model_origin": None, "world_from_model": IDENTITY, "instances": instances}


def dump(path):
    data = json.loads(convert(path, SCRATCH / "cli.json"))
    groups = data["groups"]
    return {
        "schema": data["metadata"]["schema"], "count": data["metadata"]["instanceCount"], "types": data["typeCounts"],
        "products": {str(row["id"]): {key: row[key] for key in ("type", "guid", "name")}
                     for group in ("sites", "buildings", "storeys", "elements") for row in groups[group]},
        "geometry": {"as-placed": geometry(convert(path, SCRATCH / "cli.obj"))}}


SCRATCH.mkdir(parents=True, exist_ok=True)
print(json.dumps([dump(path) for path in sys.argv[1:]]))
