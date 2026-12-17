"""IfcOpenShell author and independent verifier for the ifc-bench write jobs."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
import sys
from time import perf_counter

import ifcopenshell

SPEC = json.loads(Path(__file__).with_name("write-spec.json").read_text(encoding="utf-8"))
MESH_VERTICES = 502
MESH_TRIANGLES = 1000


def record(**fields):
    print(json.dumps(fields, separators=(",", ":")), flush=True)


def memory():
    if sys.platform == "win32":
        import ctypes

        class Counters(ctypes.Structure):
            _fields_ = [
                ("size", ctypes.c_uint32), ("faults", ctypes.c_uint32),
                *((name, ctypes.c_size_t) for name in (
                    "peak_ws", "ws", "peak_paged", "paged", "peak_nonpaged",
                    "nonpaged", "pagefile", "peak_pagefile", "private",
                )),
            ]

        kernel = ctypes.WinDLL("kernel32")
        kernel.GetCurrentProcess.restype = ctypes.c_void_p
        counters = Counters()
        counters.size = ctypes.sizeof(Counters)
        if kernel.K32GetProcessMemoryInfo(
            ctypes.c_void_p(kernel.GetCurrentProcess()), ctypes.byref(counters), counters.size
        ):
            return {"peakWorkingSet": counters.peak_ws, "workingSet": counters.ws,
                    "privateBytes": counters.private, "peakCommit": counters.peak_pagefile}
    else:
        import resource
        return {"peakWorkingSet": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss *
                (1 if sys.platform == "darwin" else 1024)}
    return {}


def guid(index):
    return f"{index:022d}"


def xyz(index):
    return (float(index % 400), float(index // 400), 0.0)


def extrusion(index):
    return 2.0 + index % 16 / 8, 1.0, 3.0 + index % 8 / 4


def round32(number):
    return struct.unpack("<f", struct.pack("<f", number))[0]


def mesh(index, width):
    cast = round32 if width == "f32" else float
    origin = index / 16
    scale = 1 / 12345
    points = []
    triangles = []
    for i in range(500):
        step = i % 125
        x, y = [(step, 0), (125, step), (125 - step, 125), (0, 125 - step)][i // 125]
        points.append((cast(origin + x * scale), cast(y * scale), 0.0))
        successor = (i + 1) % 500
        triangles.extend([(500, i, successor), (501, successor, i)])
    x = cast(origin + 125 * scale / 2)
    y = cast(125 * scale / 2)
    points.extend([(x, y, 1.0), (x, y, -1.0)])
    return points, triangles


def write(job):
    start = perf_counter()
    input_ms = 0
    model = ifcopenshell.open(job["input"])
    open_ms = (perf_counter() - start) * 1000
    largest = 0

    def add(kind, *values):
        nonlocal largest
        entity = model.create_entity(kind, *values)
        largest = max(entity.id(), largest)
        return entity
    owner, frame, body, storey_placement, storey = (model.by_id(id_) for id_ in (5, 12, 14, 21, 22))
    legacy = job["schema"] == "IFC2X3"
    operations = job["operation"]
    count = job["count"]
    first_id = max(entity.id() for entity in model) + 1
    members = []

    def point(coordinates):
        return add("IfcCartesianPoint", list(map(float, coordinates)))

    def shape(items, kind):
        return add("IfcShapeRepresentation", body, "Body", kind, items)

    def product(i, items, kind):
        axis = add("IfcAxis2Placement3D", point(xyz(i)), None, None)
        local = add("IfcLocalPlacement", storey_placement, axis)
        definition = add("IfcProductDefinitionShape", None, None, [shape(items, kind)])
        obj = add("IfcBuildingElementProxy", guid(30_000_000 + i), owner, f"Product {i}",
                  None, None, local, definition, None, "ELEMENT" if legacy else "NOTDEFINED")
        members.append(obj)

    def make_solid(i):
        w, h, depth = extrusion(i)
        position = add("IfcAxis2Placement2D", point((0, 0)), None) if legacy else None
        profile = add("IfcRectangleProfileDef", "AREA", None, position, w, h)
        z = add("IfcDirection", [0.0, 0.0, 1.0])
        return add("IfcExtrudedAreaSolid", profile, frame, z, depth)

    def brep(points, triangles):
        vertices = list(map(point, points))
        faces = []
        for triangle in triangles:
            loop = add("IfcPolyLoop", [vertices[i] for i in triangle])
            faces.append(add("IfcFace", [add("IfcFaceOuterBound", loop, True)]))
        return add("IfcFacetedBrep", add("IfcClosedShell", faces))

    author = perf_counter()
    if operations == "rename":
        for i in range(count):
            model.by_id(100 + i).Name = f"Renamed {i}"
    elif operations == "pset":
        values = [
            add("IfcPropertySingleValue", name, None, add(kind, value), None)
            for name, kind, value in SPEC["properties"]
        ]
        pset = add("IfcPropertySet", guid(40_000_000), owner, SPEC["psetName"], None, values)
        add("IfcRelDefinesByProperties", guid(40_000_001), owner, None, None,
            [model.by_id(100 + i) for i in range(count)], pset)
    elif operations == "mesh":
        for i in range(count):
            input_start = perf_counter()
            points, triangles = mesh(i, job["width"])
            input_ms += (perf_counter() - input_start) * 1000
            if legacy:
                item = brep(points, triangles)
            else:
                vertices = add("IfcCartesianPointList3D", points)
                item = add("IfcTriangulatedFaceSet", vertices, None, True,
                           [tuple(k + 1 for k in face) for face in triangles], None)
            product(i, [item], "Brep" if legacy else "Tessellation")
    elif operations == "extrusion":
        for i in range(count):
            product(i, [make_solid(i)], "SweptSolid")
    elif operations == "mapped":
        mapping = add("IfcRepresentationMap", frame, shape([make_solid(0)], "SweptSolid"))
        per = SPEC["mappedPerProduct"]
        for first in range(0, count, per):
            items = []
            for i in range(first, min(first + per, count)):
                transform = add("IfcCartesianTransformationOperator3D", None, None, point((i / 16, 0, 0)), 1.0, None)
                items.append(add("IfcMappedItem", mapping, transform))
            product(first // per, items, "MappedRepresentation")
    elif operations == "brep":
        product(0, [brep(SPEC["tetraPoints"], SPEC["tetraFaces"])], "Brep")
    if members:
        add("IfcRelContainedInSpatialStructure", guid(50_000_000), owner, None, None, members, storey)
    author_ms = (perf_counter() - author) * 1000 - input_ms
    largest = max(largest, first_id - 1)
    record(phase="authored", engineVersion=ifcopenshell.version, inputMs=input_ms,
           openMs=open_ms, authorAndCommitMs=author_ms, instrumentedCommitMs=None,
           ranges=[{"firstID": first_id, "recordCount": largest - first_id + 1}],
           host=memory())
    save = perf_counter()
    model.write(job["output"])
    elapsed = (perf_counter() - save) * 1000
    size = Path(job["output"]).stat().st_size
    record(phase="saved", engineVersion=ifcopenshell.version, saveMs=elapsed, bytes=size,
           bytesPerSecond=size / elapsed * 1000, firstChunkMs=None, outputMode="file",
           wallMs=(perf_counter() - start) * 1000, host=memory())


def ensure(condition, detail):
    if not condition:
        raise ValueError(str(detail))


def verify(job):
    open_start = perf_counter()
    model = ifcopenshell.open(job["output"])
    opened = perf_counter()
    ensure(model.schema == job["schema"], ("schema", model.schema))
    operation = job["operation"]
    count = job["count"]
    semantic = hashlib.sha256()
    coordinates = hashlib.sha256()
    triangles = 0
    instances = 0
    map_id = None

    def put(value):
        semantic.update(json.dumps(value, separators=(",", ":")).encode() + b"\n")

    def check_point(actual, expected, width):
        cast = round32 if width == "f32" else float
        normalized = tuple(cast(n) for n in actual)
        ensure(len(normalized) == len(expected) and all(
            a == b if width == "f32" else math.isclose(a, b, rel_tol=0, abs_tol=2e-12)
            for a, b in zip(normalized, expected)
        ), ("coordinates", actual, expected, width))
        packed = struct.pack("<" + ("f" if width == "f32" else "d") * len(normalized), *normalized)
        coordinates.update(packed)
        return packed

    def check_brep(item, expected_points, expected_faces, width):
        ensure(item.is_a("IfcFacetedBrep") and item.Outer.is_a("IfcClosedShell"), item.is_a())
        faces = item.Outer.CfsFaces
        ensure(len(faces) == len(expected_faces), ("face count", len(faces)))
        unique = {}
        for face, expected in zip(faces, expected_faces):
            ensure(len(face.Bounds) == 1, ("bounds", face.id()))
            bound, = face.Bounds
            ensure(bound.is_a("IfcFaceOuterBound") and bound.Bound.is_a("IfcPolyLoop") and bound.Orientation, bound.id())
            loop = bound.Bound.Polygon
            ensure(len(loop) == 3, ("polyloop", len(loop)))
            for vertex, index in zip(loop, expected):
                vertex_id = vertex.id()
                previous = unique.get(index)
                if previous is None:
                    unique[index] = vertex_id, check_point(vertex.Coordinates, expected_points[index], width)
                else:
                    expected_id, packed = previous
                    ensure(vertex_id == expected_id, ("vertex reuse", vertex_id, expected_id))
                    coordinates.update(packed)
        ensure(len(unique) == len(expected_points) == len({id_ for id_, _ in unique.values()}), "vertex topology")

    proxies = model.by_type("IfcBuildingElementProxy")
    if operation in ("rename", "pset"):
        ensure(len(proxies) == SPEC["editProducts"], len(proxies))
        for index in range(len(proxies)):
            expected = f"Renamed {index}" if operation == "rename" and index < count else f"Fixture {index}"
            entity = model.by_id(100 + index)
            ensure(entity.Name == expected, (entity.id(), entity.Name, expected))
            put((entity.id(), entity.Name))
        sets = model.by_type("IfcPropertySet")
        links = model.by_type("IfcRelDefinesByProperties")
        if operation == "rename":
            ensure(not sets and not links, "unexpected property sets")
        else:
            ensure(len(sets) == len(links) == 1, ("shared pset count", len(sets), len(links)))
            pset, = sets
            link, = links
            ensure(pset.Name == SPEC["psetName"] and link.RelatingPropertyDefinition == pset, pset)
            actual = sorted((prop.Name, prop.NominalValue.is_a(), prop.NominalValue.wrappedValue)
                            for prop in pset.HasProperties)
            ensure(actual == sorted(map(tuple, SPEC["properties"])), actual)
            related = sorted(entity.id() for entity in link.RelatedObjects)
            ensure(related == list(range(100, 100 + count)), "incorrect pset membership")
            put((pset.Name, actual, related, pset.OwnerHistory.id(), link.OwnerHistory.id()))
    else:
        expected_products = math.ceil(count / SPEC["mappedPerProduct"]) if operation == "mapped" else count
        ensure(len(proxies) == expected_products, ("product count", len(proxies), expected_products))
        containments = model.by_type("IfcRelContainedInSpatialStructure")
        held = []
        for link in containments:
            ensure(link.RelatingStructure.id() == 22, ("container", link.id()))
            held.extend(entity.id() for entity in link.RelatedElements)
        ensure(sorted(held) == sorted(entity.id() for entity in proxies), "containment membership")
        for parent, child in [(16, 18), (18, 20), (20, 22)]:
            rel = [relationship for relationship in model.by_type("IfcRelAggregates")
                   if relationship.RelatingObject.id() == parent]
            ensure(len(rel) == 1 and [entity.id() for entity in rel[0].RelatedObjects] == [child], ("hierarchy", parent, child))
            put((parent, child))
        by_name = {entity.Name: entity for entity in proxies}
        for index in range(expected_products):
            name = f"Product {index}"
            ensure(name in by_name, name)
            entity = by_name[name]
            placement = entity.ObjectPlacement
            ensure(placement.PlacementRelTo.id() == 21, ("placement parent", name))
            check_point(placement.RelativePlacement.Location.Coordinates, xyz(index), "f64")
            representation, = entity.Representation.Representations
            ensure(representation.ContextOfItems.id() == 14, ("body context", name))
            items = representation.Items
            put((name, xyz(index), 22, len(items)))
            if operation == "mapped":
                for item in items:
                    ensure(item.is_a("IfcMappedItem"), item.is_a())
                    source = item.MappingSource
                    if map_id is None:
                        map_id = source.id()
                    ensure(source.id() == map_id, "representation map was not reused")
                    target = item.MappingTarget
                    ensure(target.Scale in (None, 1.0), target.Scale)
                    check_point(target.LocalOrigin.Coordinates, (instances / 16, 0.0, 0.0), "f64")
                    put((instances, instances / 16))
                    instances += 1
                continue
            item, = items
            if operation == "extrusion":
                ensure(item.is_a("IfcExtrudedAreaSolid"), item.is_a())
                profile = item.SweptArea
                ensure(profile.is_a("IfcRectangleProfileDef"), profile.is_a())
                actual = (profile.XDim, profile.YDim, item.Depth)
                ensure(actual == extrusion(index), actual)
                ensure(tuple(item.ExtrudedDirection.DirectionRatios) == (0, 0, 1), "extrusion direction")
                put(actual)
            else:
                width = job.get("width") or "f64"
                if operation == "brep":
                    points, faces = SPEC["tetraPoints"], SPEC["tetraFaces"]
                else:
                    points, faces = mesh(index, width)
                if item.is_a("IfcTriangulatedFaceSet"):
                    ensure(job["schema"] == "IFC4" and item.Closed, "closed IFC4 mesh")
                    actual_points = item.Coordinates.CoordList
                    ensure(len(actual_points) == MESH_VERTICES, len(actual_points))
                    for actual, expected in zip(actual_points, points):
                        check_point(actual, expected, width)
                    actual_faces = [tuple(n - 1 for n in face) for face in item.CoordIndex]
                    ensure(actual_faces == faces, ("winding", index))
                else:
                    ensure(operation == "brep" or job["schema"] == "IFC2X3", ("mesh representation", item.is_a()))
                    check_brep(item, points, faces, width)
                triangles += len(faces)
                put((points, faces))
        if operation == "mapped":
            ensure(instances == count and len(model.by_type("IfcRepresentationMap")) == 1, ("instances/map count", instances))
        if operation == "mesh":
            ensure(triangles == MESH_TRIANGLES * count, ("triangles", triangles))

    verified = perf_counter()
    with open(job["output"], "rb") as output:
        output_hash = hashlib.file_digest(output, "sha256").hexdigest()
    record(phase="verified", engineVersion=ifcopenshell.version, schema=model.schema,
           openMs=(opened - open_start) * 1000, verifyMs=(verified - opened) * 1000,
           fileHashMs=(perf_counter() - verified) * 1000, fileSha256=output_hash,
           semanticSha256=semantic.hexdigest(), coordinateSha256=coordinates.hexdigest(),
           products=len(proxies), triangles=triangles, instances=instances, mapID=map_id,
           host=memory())


def expected_mesh_coordinates(job):
    """Hash the input columns in the same schema-specific scan order as verify."""
    ensure(job["operation"] == "mesh", "expected digest is for mesh jobs")
    digest = hashlib.sha256()
    coordinate = struct.Struct("<fff" if job["width"] == "f32" else "<ddd")
    placements = struct.Struct("<ddd")
    for index in range(job["count"]):
        points, faces = mesh(index, job["width"])
        digest.update(placements.pack(*xyz(index)))
        packed = [coordinate.pack(*point) for point in points]
        if job["schema"] == "IFC2X3":
            for face in faces:
                for vertex in face:
                    digest.update(packed[vertex])
        else:
            digest.update(b"".join(packed))
    record(phase="expected_mesh_coordinates", schema=job["schema"], width=job["width"],
           count=job["count"], coordinateSha256=digest.hexdigest())



def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["write", "verify", "expected"])
    parser.add_argument("job", type=Path)
    args = parser.parse_args()
    job = json.loads(args.job.read_text(encoding="utf-8"))
    try:
        {"write": write, "verify": verify, "expected": expected_mesh_coordinates}[args.mode](job)
    except Exception as error:
        record(phase="error", engineVersion=ifcopenshell.version, attempt=args.mode,
               error=type(error).__name__, message=str(error), host=memory())
        raise


if __name__ == "__main__":
    main()
