"""Dump IFC files through the Python binding. Geometry needs NumPy, as the binding does."""
import hashlib
import json
import struct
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


def digest(lines):
    return hashlib.sha256("\n".join(lines).encode("utf-8", "surrogatepass")).hexdigest()[:16]


def write(value):
    """A value as text; README.md describes the form."""
    if value is None:
        return "$"
    if isinstance(value, bool):
        return "T" if value else "F"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        return "r" + struct.pack(">d", value).hex()
    if isinstance(value, str):
        return "'" + value
    if isinstance(value, list):
        return "(" + ",".join(map(write, value)) + ")"
    if isinstance(value, slopifc.TypedValue):
        return value.type_name + "(" + ",".join(map(write, value.values)) + ")"
    if isinstance(value, dict):
        fields = [write(item) for key, item in value.items() if key != "properties" and item is not None]
        members = sorted(f"{name}={write(item)}" for name, item in value.get("properties", {}).items())
        return "{" + ",".join(fields + members) + "}"
    raise TypeError(value)


def properties(model):
    return {str(product): digest(sorted(f"{name}/{key}={write(value)}" for name, held in sets.items() for key, value in held.items()))
            for product, sets in model.psets().items()}


def columns(model):
    ids = [int(i) for name in ("IfcProduct", "IfcProperty") for i in model.fast_by_type_ids(name)]
    table = model.table(ids, ["type", "Name", "ObjectPlacement", "NominalValue", "EnumerationValues", 0])
    return {str(name): digest(map(write, values)) for name, values in table.items() if name != "id"}


def dump(path):
    with slopifc.open(path) as model:
        return {
            "schema": model.schema, "count": len(model), "types": Counter(e.type for e in model),
            "products": {str(e.id): {"type": e.type, "guid": e.GlobalId, "name": e.Name}
                         for e in model.by_type("IfcProduct")},
            "properties": properties(model), "columns": columns(model),
            "geometry": {
                "default": geometry(model),
                "as-placed": geometry(model, slopifc.GeometryOptions(coordinate_to_origin=False)),
                "to-origin": geometry(model, slopifc.GeometryOptions(coordinate_to_origin=True))}}


print(json.dumps([dump(path) for path in sys.argv[1:]]))
