"""Isolate the 148 polygonal sets from the base audit and check their net areas.

This extractor is specific to the normalized, one-record-per-line IFC inputs in
the pinned comparison. It is not a STEP reader. Requires NumPy and Shapely 2.
"""
import argparse
import json
from pathlib import Path
import re
import sys
import tempfile

import numpy as np
from shapely.geometry import Polygon
from shapely.validation import explain_validity

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "corpus"))
import corpus


HEADER = """ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#90=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#94),#92);
#91=IFCSIUNIT(*,.LENGTHUNIT.,{unit},.METRE.);
#92=IFCUNITASSIGNMENT((#91));
#93=IFCAXIS2PLACEMENT3D(#95,$,$);
#94=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#93,$);
#95=IFCCARTESIANPOINT((0.,0.,0.));
#96=IFCLOCALPLACEMENT($,#93);
#10=IFCSHAPEREPRESENTATION(#94,'Body','Tessellation',(#{item}));
#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));
#20=IFCBUILDINGELEMENTPROXY('0000000000000000000002',$,'X',$,$,#96,#11,$,$);
"""


def area(points):
    p = points - points[:1]
    return np.linalg.norm(np.cross(p, np.roll(p, -1, axis=0)).sum(axis=0)) / 2


def measure(exe, records, item, unit, directory, check_rings):
    scale = {".MILLI.": 0.001, ".CENTI.": 0.01, ".DECI.": 0.1, "$": 1}[unit]
    coords, *faces = map(int, re.findall(r"#(\d+)", records[item][3]))
    if min([item, coords, *faces]) <= 96 or records[item][2] != "IFCPOLYGONALFACESET":
        raise ValueError("unexpected set or collision with wrapper")
    points = np.array([[float(v) for v in p.split(",")] for p in
                       re.findall(r"\(([-\d.E+,\s]+)\)", records[coords][3])])
    target, rejected = 0, {}
    for face in faces:
        loops = [points[np.asarray(list(map(int, t.split(",")))) - 1]
                 for t in re.findall(r"\(([\d,\s]+)\)", records[face][3])]
        # The base report only names the set. Independently check all faces
        # of a flagged set before excluding any invalid source loops.
        if check_rings:
            outer = loops[0]
            _, _, axes = np.linalg.svd(outer - outer.mean(axis=0), full_matrices=False)
            projected = [(v - outer[:1]) @ axes[:2].T for v in loops]
            polygon = Polygon(projected[0], projected[1:])
            if not polygon.is_valid:
                rejected[face] = explain_validity(polygon)
                continue
        target += area(loops[0]) - sum(area(hole) for hole in loops[1:])
    target *= scale ** 2
    body = "\n".join(records[i][0] for i in sorted({item, coords, *faces}))
    source = directory / "set.ifc"
    source.write_text(HEADER.format(unit=unit, item=item) + body + "\nENDSEC;\nEND-ISO-10303-21;\n", "latin1")
    export = corpus.invoke(exe, source, "glb", directory)
    if export["exit"] != 0:
        raise ValueError(f"cannot export #{item}")
    ids, table = corpus.products(directory / "m.glb")
    if list(ids) != [20] or not target > 0:
        raise ValueError(f"unexpected mesh or empty area for #{item}")
    actual = table[0][corpus.COLUMNS.index("area")]
    return dict(face_set=item, source_m2=target, mesh_m2=actual,
                relative_error=abs(actual - target) / target, excluded=rejected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("base", "candidate", "base_repaired"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--corpora", type=Path, required=True)
    parser.add_argument("--gni", type=Path, required=True)
    args = parser.parse_args()
    head, rows = corpus.read_audit(args.base_repaired)
    if not head.get("repaired") or head["exe_sha256"] != corpus.sha256(args.base):
        parser.error("need the matching base executable and repaired audit with --reports")
    checked, rejected, failures = 0, set(), []
    for model, path in corpus.resolve(corpus.load_manifest(), args):
        key = model["id"]
        report = args.base_repaired / "reports" / (key + ".json")
        if not rows[key].get("report"):
            continue
        diagnostics = json.loads(report.read_bytes())["records"]
        ids = {int(r["sub_id"]) for r in diagnostics
               if r["reason"] == "dropped_topology" and r["detail"] in ("triangulation_failed", "classification_limit")}
        if not ids:
            continue
        crossing = {r["sub_id"] for r in diagnostics if r["detail"] == "self_intersecting_loop"}
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp)
            repaired, errors = corpus.repair(args.base.resolve(), path, cwd)
            if errors or repaired["first"]["sha256"] != rows[key]["repaired_sha256"]:
                raise ValueError(f"{key} no longer matches the base audit")
            text = (cwd / "first.ifc").read_text("latin1")
            records = {int(m[1]): m for m in re.finditer(r"^#(\d+)\s*=\s*(IFC\w+)\s*\((.*?)\)\s*;", text, re.M | re.S)}
            unit = re.search(r"IFCSIUNIT\(\*,\.LENGTHUNIT\.,([^,]+),\.METRE\.\)", text)[1]
            for item in sorted(ids):
                row = measure(args.candidate.resolve(), records, item, unit, cwd, str(item) in crossing)
                checked += 1
                rejected.update((key, i) for i in row["excluded"])
                if not row["relative_error"] <= 1e-5:
                    failures.append((key, item))
                print(json.dumps(dict(id=key, **row), allow_nan=False), flush=True)
    if checked != 148 or rejected != {("gni-2025-55", 114901), ("gni-2025-55", 115111)} or failures:
        sys.exit(f"{checked} sets, rejected faces {rejected}, area failures {failures}")


if __name__ == "__main__":
    main()
