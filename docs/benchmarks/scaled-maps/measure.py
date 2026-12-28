"""Run from the checkout with python -I docs/benchmarks/scaled-maps/measure.py."""
import math
from pathlib import Path
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "packages/python/src"))
import slopifc
from slopifc import Enumeration as E, Ref


def crown(tx, species):
    """Eight tiers of sixteen pointed leaves with two triangles per leaf."""
    points, faces = [], []
    for tier in range(8):
        for leaf in range(16):
            angle = math.tau * (leaf + tier * 0.5) / 16
            x, y = math.cos(angle), math.sin(angle)
            r, z = (1 + species / 40) * (1 - tier / 12), 2 + tier / 4
            i = len(points)
            points.extend([[0., 0., z], [x*r - y/8, y*r + x/8, z + 0.25],
                           [x*r + y/8, y*r - x/8, z + 0.25], [1.5*x*r, 1.5*y*r, z]])
            faces.extend([[i, i+2, i+1], [i+1, i+2, i+3]])
    return Ref(tx.add_triangle_meshes(points, faces, [0, len(points)], [0, len(faces)], [0]).row_ids[0])


def run(path, case, n):
    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    ids = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "L"}).created_ids.bootstrap
    with model.transaction() as tx:
        def new(kind, *args):
            return Ref(tx.create_typed(kind, args))

        origin = new("IfcCartesianPoint", [0., 0., 0.])
        axis = new("IfcAxis2Placement3D", origin, None, None)
        up = new("IfcDirection", [0., 0., 1.])
        sources = []
        for species in range(18 if case == "wood" else 1):
            if case == "wood":
                profile = new("IfcRectangleProfileDef", E("AREA"), None, None, 0.2, 0.2)
                items = [new("IfcExtrudedAreaSolid", profile, None, up, 4. + species/20), crown(tx, species)]
            elif case == "tetra":
                points = [[0., 0., 0.], [1., 0., 0.], [0., 1., 0.], [0., 0., 1.]]
                faces = [[0, 2, 1], [0, 1, 3], [1, 2, 3], [0, 3, 2]]
                items = [Ref(tx.add_triangle_meshes(points, faces, [0, 4], [0, 4], [1]).row_ids[0])]
            else:
                profile = new("IfcCircleProfileDef", E("AREA"), None, None, 0.05)
                items = [new("IfcExtrudedAreaSolid", profile, None, up, 1.)]
            kind = {"wood": "Model", "tetra": "Tessellation"}.get(case, "SweptSolid")
            body = new("IfcShapeRepresentation", Ref(ids.body_context), "Body", kind, items)
            sources.append(new("IfcRepresentationMap", axis, body))
        mapped = []
        for i in range(n):
            scale = 1 + 2 * i / n
            if case == "length":
                target = new("IfcCartesianTransformationOperator3DnonUniform", None, None, origin, 1., None, 1., scale)
            else:
                factor = {"equal": None, "tetra": 1.5, "wood": 0.85 + 0.3*i/n}.get(case, scale)
                target = new("IfcCartesianTransformationOperator3D", None, None, origin, factor, None)
            mapped.append(new("IfcMappedItem", sources[i % len(sources)], target).express_id)
        tx.add_products({"type_names": ["IfcMember"] * n, "containers": [ids.storey] * n,
                         "body_context": ids.body_context, "items": mapped, "item_offsets": list(range(n+1)),
                         "placements": [[float(i % 100), float(i // 100), 0.] for i in range(n)]})
    model.save(path)
    model.close()
    with slopifc.open(path) as saved:
        start = time.perf_counter()
        data = saved.prepare_geometry(slopifc.GeometryOptions())
        elapsed = time.perf_counter() - start
        assert len(data.instances) == n * (2 if case == "wood" else 1)
        points = int(data.geometries.vertex_counts.sum())
        indices = int(data.geometries.index_counts.sum())
        payload = (points * data.vertex_stride + indices) * 4
        print(f"{case:8} {len(data.instances):6} {len(data.geometries):6} {points:9} "
              f"{indices // 3:9} {payload:10} {elapsed * 1000:7.1f}", flush=True)


if __name__ == "__main__":
    print("case     copies meshes    points triangles      bytes      ms")
    with tempfile.TemporaryDirectory() as directory:
        for case, n in [("equal", 5000), ("size", 5000), ("length", 5000), ("tetra", 1000), ("wood", 3669)]:
            run(Path(directory) / f"{case}.ifc", case, n)
