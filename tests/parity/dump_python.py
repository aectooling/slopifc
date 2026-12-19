"""Dump IFC files through the Python binding. Geometry needs NumPy, as the binding does."""
import json
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "packages/python/src"))
import slopifc  # noqa: E402


def geometry(model, *options):
    g = model.prepare_geometry(*options)
    instances = []
    for i in range(len(g.instances)):
        mesh = g.mesh(g.instances.geometry_indices[i])
        instances.append({
            "product": str(g.entities.express_ids[g.instances.entity_indices[i]]),
            "reflected": bool(g.instances.flags[i] & 1),
            "matrix": g.instances.matrices[i].T.ravel().tolist(),  # row-major in NumPy, column-major in the dump
            "positions": mesh.vertices.ravel().tolist(), "triangles": mesh.triangles.ravel().tolist()})
    return {"model_origin": g.model_origin.tolist(), "world_from_model": g.world_from_model.T.ravel().tolist(),
            "instances": instances}


def dump(path):
    with slopifc.open(path) as model:
        return {
            "schema": model.schema, "count": len(model), "types": Counter(e.type for e in model),
            "products": {str(e.id): {"type": e.type, "guid": e.GlobalId, "name": e.Name}
                         for e in model.by_type("IfcProduct")},
            "geometry": {
                "default": geometry(model),
                "as-placed": geometry(model, slopifc.GeometryOptions(coordinate_to_origin=False)),
                "to-origin": geometry(model, slopifc.GeometryOptions(coordinate_to_origin=True))}}


print(json.dumps([dump(path) for path in sys.argv[1:]]))
