"""Matched copied-Python geometry controls; run from an otherwise idle machine."""
import dataclasses
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys


def signature(value):
    import numpy as np
    digest = hashlib.sha256()

    def add(item):
        if dataclasses.is_dataclass(item):
            for field in dataclasses.fields(item):
                add(getattr(item, field.name))
        elif isinstance(item, np.ndarray):
            digest.update(str((item.dtype.str, item.shape)).encode())
            digest.update(item.tobytes())
        elif isinstance(item, tuple):
            for entry in item:
                add(entry)
        else:
            digest.update(str(item).encode())

    add(value)
    return digest.hexdigest()


if len(sys.argv) > 1:
    import time
    import slopifc
    from slopifc.geometry import GeometryOptions

    with slopifc.open(sys.argv[1]) as model:
        options = GeometryOptions(subtract_openings=False, coordinate_to_origin=False)
        selected = None
        if sys.argv[2] == "affected":
            selected = sorted({item.id for rel in model.by_type("IfcRelAssociatesMaterial")
                               if rel[5] is not None and rel[5].type.startswith("IFCMATERIALPROFILE")
                               for item in rel[4]})
            options = GeometryOptions(subtract_openings=False, coordinate_to_origin=False, express_ids=selected)
        warm = model.prepare_geometry(options)
        del warm
        start = time.perf_counter_ns()
        result = model.prepare_geometry(options)
        elapsed = (time.perf_counter_ns() - start) / 1e6
    row = dict(wall_ms=elapsed, signature=signature(result),
               entities=len(result.entities), instances=len(result.instances),
               geometries=len(result.geometries), materials=len(result.materials))
    if sys.argv[2] == "affected":
        row["selected_association_target_count"] = len(selected)
        # Material batching may change order. Compare per-instance world meshes
        # independently of that ordering and retain the actual display choices.
        geometry, material = [], []
        for index in range(len(result.instances)):
            mesh_index = int(result.instances.geometry_indices[index])
            key = (int(result.entities.express_ids[result.instances.entity_indices[index]]),
                   int(result.geometries.representation_item_ids[mesh_index]))
            geometry.append((*key, signature(result.instance_mesh(index))))
            mat = int(result.instances.material_indices[index])
            material.append((*key, result.materials.names[mat], result.materials.rgba[mat].tolist()))
        row["world_geometry_signature"] = signature(tuple(sorted(geometry)))
        row["material_assignments"] = sorted(material)
    print(json.dumps(row))
    raise SystemExit

base = Path(os.environ["SLOPIFC_BASE"]).resolve()
candidate = Path(os.environ["SLOPIFC_CAND"]).resolve()
samples = Path(os.environ["SLOPIFC_SAMPLES"])
output = Path(os.environ.get("SLOPIFC_OUTPUT", "profile-material-controls.json"))
repeats = int(os.environ.get("SLOPIFC_REPEATS", "9"))
sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
roots = {"base": base, "candidate": candidate}
report = {
    "compiler": "Zig 0.16.0", "mode": "ReleaseFast", "repeats": repeats,
    "timing": "Copied Python prepare_geometry; parse/import/hash excluded; one warmup per fresh child; alternating pairs; flags 0x188",
    "sources": {name: subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip() for name, root in roots.items()},
    "libraries": {name: {"sha256": sha(root / "zig-out/lib/_slopifc_core.dll"), "bytes": (root / "zig-out/lib/_slopifc_core.dll").stat().st_size} for name, root in roots.items()},
    "rows": [],
}
mapped = Path(os.environ.get("SLOPIFC_MAPPED", output.parent / "repeated-layer-materials.ifc"))
if "SLOPIFC_MAPPED" not in os.environ:
    source = (candidate / "src/slopifc/testing/geometry.ifc.txt").read_text()
    source = "\n".join(line for line in source.splitlines() if not line.startswith(("#100=", "#4294967396=", "#44=")))
    extra = ["#50=IFCMATERIAL('Green glass',$,$);", "#51=IFCMATERIALLAYER(#50,10.,$,$,$,$,$);",
             "#52=IFCMATERIALLAYERSET((#51),'Green glass',$);", "#53=IFCSTYLEDITEM($,(#43),$);",
             "#54=IFCSTYLEDREPRESENTATION($,$,$,(#53));", "#55=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#54),#50);"]
    for index in range(5000):
        first = 1000 + index * 5
        extra.extend([f"#{first}=IFCMAPPEDITEM(#13,#14);",
                      f"#{first+1}=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#{first}));",
                      f"#{first+2}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{first+1}));",
                      f"#{first+3}=IFCCOLUMN('c{index}',$,$,$,$,#22,#{first+2},$,.COLUMN.);",
                      f"#{first+4}=IFCRELASSOCIATESMATERIAL('r{index}',$,$,$,(#{first+3}),#52);"])
    mapped.parent.mkdir(parents=True, exist_ok=True)
    mapped.write_text(source.replace("ENDSEC;\nEND-ISO", "\n".join(extra) + "\nENDSEC;\nEND-ISO"))
fixtures = [(samples / "model_190.ifc", "unchanged"),
            (mapped, "unchanged"),
            (samples / "model_21.ifc", "affected")]
# Reuse the existing mapped control, changing only its representative material
# selector and keeping 1,000 products. The source fixture is never modified.
synthetic = output.parent / "mapped-profile-materials.ifc"
synthetic.parent.mkdir(parents=True, exist_ok=True)
lines = fixtures[1][0].read_text().splitlines()
lines = [line for line in lines if not (match := re.match(r"#(\d+)=", line)) or int(match[1]) < 6000]
text = "\n".join(lines).replace(
    "#51=IFCMATERIALLAYER(#50,10.,$,$,$,$,$);",
    "#51=IFCMATERIALPROFILE('Profile',$,#50,#10,$,$);").replace(
    "#52=IFCMATERIALLAYERSET((#51),'Green glass',$);",
    "#52=IFCMATERIALPROFILESET('Profiles',$,(#51),$);")
assert "IFCMATERIALPROFILESET" in text
synthetic.write_text(text + "\n")
fixtures.append((synthetic, "affected"))
if os.environ.get("SLOPIFC_SYNTHETIC_ONLY"):
    report = json.loads(output.read_text())
    fixtures = fixtures[-1:]
for fixture, kind in fixtures:
    values = {name: [] for name in roots}
    assignments = {}
    for pair in range(repeats):
        for name in (list(roots) if pair % 2 == 0 else list(reversed(roots))):
            env = dict(os.environ, PYTHONPATH=str(roots[name] / "packages/python/src"))
            value = json.loads(subprocess.check_output([sys.executable, __file__, str(fixture), kind], env=env, text=True, timeout=120))
            if kind == "affected":
                records = value.pop("material_assignments")
                if name in assignments:
                    assert records == assignments[name]
                assignments[name] = records
            values[name].append(value)
    comparison = "signature" if kind == "unchanged" else "world_geometry_signature"
    assert len({entry[comparison] for rows in values.values() for entry in rows}) == 1
    median = {name: statistics.median(row["wall_ms"] for row in rows) for name, rows in values.items()}
    row = {"fixture": str(fixture), "fixture_sha256": sha(fixture), "kind": kind,
           "samples": values, "medians_ms": median,
           "delta_percent": (median["candidate"] / median["base"] - 1) * 100}
    if assignments:
        before, after = assignments["base"], assignments["candidate"]
        assert [item[:2] for item in before] == [item[:2] for item in after]
        row["changed_material_instances"] = sum(a != b for a, b in zip(before, after))
        row["display_choices"] = {name: dict(Counter(json.dumps(item[2:]) for item in records))
                                  for name, records in assignments.items()}
        row["display_assignments_sha256"] = {name: hashlib.sha256(json.dumps(records).encode()).hexdigest()
                                             for name, records in assignments.items()}
    report["rows"].append(row)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(report, indent=2) + "\n")
    print(fixture.name, median, row["delta_percent"], row.get("changed_material_instances", 0), flush=True)
