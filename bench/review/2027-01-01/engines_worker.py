"""One engines.py sample: slopifc's C ABI or IfcOpenShell, in a fresh process.

python -I engines_worker.py ENGINE JOB THREADS FILE WARM OUT DLL
The warm-up file runs the same job first, untimed. The last line of stdout is the result.
"""
import ctypes
from ctypes import POINTER, byref, c_char_p, c_double, c_uint32, c_uint64, c_uint8, c_void_p
import json
from pathlib import Path
import sys
import time

import numpy as np
import psutil

CHORD, ANGLE = 0.0005, 0.35  # metres and radians, for every engine that takes them


class Shapes:
    """Triangles, surface area and bounds per product, in world metres with Z up."""

    def __init__(self):
        self.rows = {}

    def add(self, product, vertices, triangles):
        if not len(triangles):
            return
        v = np.asarray(vertices, "f8")
        used = v[np.unique(triangles)]
        row = self.rows.setdefault(product, dict(n=0, area=0.0, lo=used.min(0), hi=used.max(0)))
        a, b, c = v[triangles].transpose(1, 0, 2)
        row["area"] += float(np.linalg.norm(np.cross(b - a, c - a), axis=1).sum() / 2)
        row["n"] += len(triangles)
        row["lo"], row["hi"] = np.minimum(row["lo"], used.min(0)), np.maximum(row["hi"], used.max(0))

    def write(self, path):
        Path(path).write_text(json.dumps({str(k): [r["n"], r["area"], *r["lo"].tolist(), *r["hi"].tolist()]
                                          for k, r in self.rows.items()}), encoding="utf-8")
        return {"items": len(self.rows), "triangles": sum(r["n"] for r in self.rows.values())}


def slopifc(job, threads, out, dll):
    """Layouts from include/slopifc_native.h and include/slopifc_geometry.h, geometry ABI 2."""
    lib = ctypes.CDLL(dll)
    lib.slopifc_native_last_error.restype = c_char_p
    lib.slopifc_geometry_descriptor.restype = c_void_p
    lib.slopifc_geometry_descriptor.argtypes = [c_void_p]
    if lib.slopifc_geometry_abi_version() != 2:
        raise RuntimeError("the worker only knows geometry ABI 2")

    class Span(ctypes.Structure):
        _fields_ = [("ptr", c_void_p), ("len", c_uint64)]

        def array(self, dtype):
            return np.frombuffer(ctypes.string_at(self.ptr, self.len * np.dtype(dtype).itemsize), dtype)

        def text(self):
            return ctypes.string_at(self.ptr, self.len).decode()

    head = [("abi", c_uint32), ("size", c_uint32), ("reserved", c_uint64)]

    class Entity(ctypes.Structure):
        _fields_ = [*head, ("id", c_uint64), ("type_id", c_uint32), ("attributes", c_uint32), ("type", Span), ("guid", Span)]

    class Value(ctypes.Structure):
        _fields_ = [*head, ("kind", c_uint8), ("pad", c_uint8 * 7), ("children", c_uint64), ("integer", c_uint64),
                    ("real", c_double), ("text", Span), ("ref", c_uint64), ("binary", Span), ("bits", c_uint64)]

    class Quality(ctypes.Structure):
        _fields_ = [("abi", c_uint32), ("size", c_uint32), ("chord", c_double), ("angle", c_double),
                    ("segments", c_uint32), ("reserved", c_uint32)]

    class Options(ctypes.Structure):
        _fields_ = [(n, c_uint32) for n in ("abi", "size", "flags", "workers", "instancing", "mode")] + [
            ("capacity", c_uint64), ("selected", c_uint32), ("reserved", c_uint32), ("ids", c_void_p),
            ("id_count", c_uint64), ("quality", POINTER(Quality))]

    spans = ("v_start v_count i_start i_count bounds item_ids g material owner matrix flags b_g b_m b_start b_count "
             "b_flags rgba name_data name_start ids types origin world model_bounds v_chunks i_chunks v_chunk i_chunk").split()

    class Scene(ctypes.Structure):
        _fields_ = [(n, c_uint32) for n in "abi size features stride geometries instances batches materials entities r0".split()
                    ] + [(n, Span) for n in spans] + [(n, c_uint64) for n in ("with_body", "emitted", "left_out")]

    assert ctypes.sizeof(Scene) == 512 and ctypes.sizeof(Options) == 64 and ctypes.sizeof(Quality) == 32

    def check(status):
        if status:
            raise RuntimeError(f"status {status}: {(lib.slopifc_native_last_error() or b'').decode()}")

    def opened(raw):
        model = c_void_p()
        check(lib.slopifc_native_open_bytes(raw, c_uint64(len(raw)), byref(model)))
        return model

    def products(model):
        count, name = c_uint64(), b"IFCPRODUCT"
        query = lambda ids, n: check(lib.slopifc_native_query_type(
            model, name, c_uint64(len(name)), 1, ids, c_uint64(n), byref(count)))
        query(None, 0)
        n = count.value
        if not n:
            return []
        ids, rows, value, path = (c_uint64 * n)(), (Entity * n)(), Value(), (c_uint64 * 1)(2)
        query(ids, n)
        check(lib.slopifc_native_metadata(model, ids, count, rows, count))
        found = []
        for row in rows:
            check(lib.slopifc_native_value(model, c_uint64(row.id), path, c_uint64(1), byref(value)))
            found.append((row.type.text(), row.guid.text(), value.text.text() if value.kind else None))
        return found

    def prepared(model):
        scene, report = c_void_p(), c_void_p()
        quality = Quality(1, 32, CHORD, ANGLE, 4096, 0)
        # Building scope, openings cut, moved near the origin, bounds and normals.
        options = Options(1, 64, 0x08 | 0x20 | 0x40 | 0x80 | 0x100, threads, 0, 0, 0, 0, 0, None, 0, ctypes.pointer(quality))
        check(lib.slopifc_native_geometry_prepare(model, byref(options), None, byref(scene), byref(report)))
        return Scene.from_address(lib.slopifc_geometry_descriptor(scene))

    def count(result):
        if job == "products":
            return {"items": len(result)}
        if job == "open":
            n = c_uint64()
            check(lib.slopifc_native_count(result, byref(n)))
            return {"items": n.value}
        per = result.i_count.array("u4")[result.g.array("u4")]
        drawn = np.unique(result.owner.array("u4")[per > 0])
        return {"items": len(drawn), "triangles": int(per.sum(dtype="u8")) // 3,
                "with_body": result.with_body, "left_out": result.left_out}

    def shapes(s):
        v = [Span.from_buffer_copy(c).array("f4").reshape(-1, s.stride)[:, :3].astype("f8") for c in s.v_chunks.array("V16")]
        t = [Span.from_buffer_copy(c).array("u4") for c in s.i_chunks.array("V16")]
        u = {n: getattr(s, n).array("u4") for n in "v_start v_count i_start i_count v_chunk i_chunk".split()}
        ids, world = s.ids.array("u8"), s.world.array("f8").reshape(4, 4).T
        result = Shapes()
        for g, owner, m in zip(s.g.array("u4"), s.owner.array("u4"),
                                      s.matrix.array("f4").reshape(-1, 4, 4).transpose(0, 2, 1).astype("f8")):
            a, b = int(u["v_start"][g]), int(u["i_start"][g])
            tri = t[u["i_chunk"][g]][b:b + int(u["i_count"][g])].reshape(-1, 3).astype("i8") - a
            placed = world @ m
            points = v[u["v_chunk"][g]][a:a + int(u["v_count"][g])] @ placed[:3, :3].T + placed[:3, 3]
            result.add(int(ids[owner]), points, tri)
        return result.write(out)

    read = lambda path: Path(path).read_bytes()
    if job == "check":
        return read, lambda raw: prepared(opened(raw)), shapes
    step = {"open": lambda model: model, "products": products, "geometry": prepared}[job]
    return read, lambda raw: step(opened(raw)), count


def ifcopenshell(job, threads, out, lazy):
    import ifcopenshell as ios
    import ifcopenshell.geom as geom

    def iterate(model, world=False):
        settings = geom.settings()
        settings.set("mesher-linear-deflection", CHORD)
        settings.set("mesher-angular-deflection", ANGLE)
        settings.set("use-world-coords", world)
        iterator = geom.iterator(settings, model, threads, exclude=["IfcOpeningElement", "IfcSpace"])

        def each():
            if iterator.initialize():
                yield iterator.get()
                while iterator.next():
                    yield iterator.get()
        return settings, each()

    def products(model):
        return [(e.is_a(), e.GlobalId, e.Name) for e in model.by_type("IfcProduct")]

    def geometry(model):
        found, size = set(), 0
        for shape in iterate(model)[1]:
            shape.geometry.verts_buffer, shape.geometry.normals_buffer
            faces = len(shape.geometry.faces_buffer) // 12
            size += faces
            if faces:
                found.add(shape.id)
        return {"items": len(found), "triangles": size}

    def glb(model):
        settings, found = iterate(model)
        target = geom.serializers.glb(out, settings)
        target.setFile(model)
        target.writeHeader()
        n = 0
        for shape in found:
            target.write(shape)
            n += 1
        target.finalize()
        return {"items": n}

    def shapes(model):
        result = Shapes()
        for s in iterate(model, True)[1]:
            g = s.geometry
            result.add(s.id, np.frombuffer(g.verts_buffer, "f8").reshape(-1, 3),
                       np.frombuffer(g.faces_buffer, "i4").reshape(-1, 3))
        return result.write(out)

    step = {"open": lambda m: m, "products": products, "geometry": geometry, "glb": glb, "check": shapes}[job]
    count = lambda r: r if isinstance(r, dict) else {"items": len(r) if job == "products" else sum(1 for _ in r)}
    return str, lambda path: step(ios.open(path, lazy=lazy)), count


def main():
    engine, job, threads, file, warm, out, dll = sys.argv[1:]
    read, work, count = (slopifc(job, int(threads), out, dll) if engine == "slopifc"
                         else ifcopenshell(job, int(threads), out, engine.endswith("lazy")))
    if job != "check" and warm != "-":
        count(work(read(warm)))
    source = read(file)
    cpu, start = time.process_time(), time.perf_counter()
    result = work(source)
    ms, cpu = (time.perf_counter() - start) * 1e3, (time.process_time() - cpu) * 1e3
    # IfcOpenShell can leave debug text without a newline in front of this line.
    print("\n@@" + json.dumps({"ms": ms, "cpu_ms": cpu, **count(result), "peak_bytes": psutil.Process().memory_info().peak_wset}), flush=True)


main()
