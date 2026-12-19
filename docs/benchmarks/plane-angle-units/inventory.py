"""Inspect rendered revolutions; run once per built Python package, not as a timer."""
import hashlib
import json
from pathlib import Path
import sys

import slopifc
from slopifc.geometry import GeometryOptions

path = Path(sys.argv[1]).resolve()
with slopifc.open(path) as model:
    solids = {item.id: item[3] for item in model.by_type("IfcRevolvedAreaSolid", include_subtypes=False)}
    result = model.prepare_geometry(GeometryOptions(subtract_openings=False, coordinate_to_origin=False, diagnostics="best_effort"))
    rendered = []
    for index, item_id in enumerate(result.geometries.representation_item_ids):
        if int(item_id) not in solids:
            continue
        mesh = result.mesh(index)
        rendered.append({
            "item_id": int(item_id), "source_angle": solids[int(item_id)],
            "vertices": len(mesh.vertices), "triangles": len(mesh.triangles),
            "local_min": mesh.vertices.min(axis=0).tolist(),
            "local_max": mesh.vertices.max(axis=0).tolist(),
        })
    row = {
        "fixture": str(path), "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        "method": "Native/Python best_effort, flags 0x188, summary only; no timing claim",
        "declared_revolutions": len(solids), "rendered_revolutions": rendered,
        "counts": result.report["counts"],
        "geometry_count": len(result.geometries), "instance_count": len(result.instances),
    }
Path(sys.argv[2]).write_text(json.dumps(row, indent=2) + "\n")
print(json.dumps({"declared": len(solids), "rendered": len(rendered),
                  "revolution_triangles": sum(item["triangles"] for item in rendered)}))
