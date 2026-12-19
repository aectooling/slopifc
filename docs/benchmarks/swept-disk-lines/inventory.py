"""Record actual coverage; run with PYTHONPATH pointing at the built candidate."""
import collections
import hashlib
import json
import os
import sys
from pathlib import Path

import slopifc
from slopifc.geometry import GeometryOptions

rows = []
for argument in sys.argv[1:]:
    path = Path(argument).resolve()
    with slopifc.open(path) as model:
        result = model.prepare_geometry(GeometryOptions(
            subtract_openings=False, coordinate_to_origin=False, diagnostics="best_effort", diagnostic_capacity=30000,
        ))
        report = result.report
        assert report is not None and not report["truncated"]
        reasons = collections.defaultdict(collections.Counter)
        for record in report["records"]:
            item_id = int(record["item_id"])
            if item_id:
                try:
                    item_type = model.by_id(item_id).type
                except KeyError:
                    item_type = "<missing>"
                reasons[record["reason"]][item_type] += 1
        row = {
            "fixture": str(path),
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            "flags": "0x188", "capacity": 30000,
            "observed_count": report["observed_count"],
            "stored_count": report["stored_count"], "truncated": report["truncated"],
            "counts": report["counts"], "reason_item_types": dict(reasons),
            "entities": len(result.entities), "geometries": len(result.geometries),
            "instances": len(result.instances),
            "vertices": sum(len(chunk) for chunk in result.vertex_chunks),
            "triangles": sum(len(chunk) for chunk in result.index_chunks) // 3,
        }
        rows.append(row)
        print(json.dumps({"fixture": path.name, "counts": row["counts"], "reason_item_types": row["reason_item_types"]}), flush=True)

Path(os.environ.get("SLOPIFC_INVENTORY", "target-inventory.json")).write_text(
    json.dumps({"method": "Native/Python best_effort, building scope, no opening subtraction, full diagnostic records; no timing claim", "rows": rows}, indent=2) + "\n",
    encoding="utf-8",
)
