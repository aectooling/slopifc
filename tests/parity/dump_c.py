"""Dump IFC files through the public C ABI (slopifc_native, via ctypes)."""
import ctypes as c
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LIBRARY = ROOT / "zig-out" / {"win32": "bin/slopifc_native.dll", "darwin": "lib/libslopifc_native.dylib"}.get(
    sys.platform, "lib/libslopifc_native.so")
BUILDING, SUBTRACT_OPENINGS, TO_ORIGIN, BOUNDS, NORMALS = 0x08, 0x20, 0x40, 0x80, 0x100
PREFIX = [("abi_version", c.c_uint32), ("descriptor_size", c.c_uint32), ("reserved", c.c_uint64)]


class Text(c.Structure):
    _fields_ = PREFIX + [("ptr", c.c_void_p), ("len", c.c_uint64)]


class Entity(c.Structure):
    _fields_ = PREFIX + [("id", c.c_uint64), ("type_id", c.c_uint32), ("attribute_count", c.c_uint32),
                         ("type_ptr", c.c_void_p), ("type_len", c.c_uint64),
                         ("guid_ptr", c.c_void_p), ("guid_len", c.c_uint64)]


class TypeCount(c.Structure):
    _fields_ = PREFIX + [("count", c.c_uint64), ("type_id", c.c_uint32), ("reserved_type", c.c_uint32),
                         ("name_ptr", c.c_void_p), ("name_len", c.c_uint64)]


class Value(c.Structure):
    _fields_ = PREFIX + [("kind", c.c_uint8), ("reserved_kind", c.c_uint8 * 7), ("child_count", c.c_uint64),
                         ("integer", c.c_int64), ("real", c.c_double), ("text_ptr", c.c_void_p),
                         ("text_len", c.c_uint64), ("ref_id", c.c_uint64), ("binary_ptr", c.c_void_p),
                         ("binary_len", c.c_uint64), ("bit_length", c.c_uint64)]


class Span(c.Structure):
    _fields_ = [("ptr", c.c_void_p), ("len", c.c_uint64)]

    def read(self, kind):
        return (kind * self.len).from_address(self.ptr) if self.len else ()


class Descriptor(c.Structure):  # SlopIfcRenderDescriptor
    _fields_ = [(name, c.c_uint32) for name in (
        "abi_version", "descriptor_size", "feature_flags", "vertex_stride", "geometry_count", "instance_count",
        "batch_count", "material_count", "entity_count", "reserved0")] + [(name, Span) for name in (
            "geometry_vertex_offsets", "geometry_vertex_counts", "geometry_index_offsets", "geometry_index_counts",
            "geometry_bounds", "geometry_representation_item_ids", "instance_geometry_indices",
            "instance_material_indices", "instance_entity_indices", "instance_matrices", "instance_flags",
            "batch_geometry_indices", "batch_material_indices", "batch_instance_offsets", "batch_instance_counts",
            "batch_flags", "material_rgba", "material_name_data", "material_name_offsets", "entity_express_ids",
            "entity_type_ids", "model_origin", "world_from_model", "model_bounds", "vertex_chunks", "index_chunks",
            "geometry_vertex_chunk_indices", "geometry_index_chunk_indices")]


lib = c.CDLL(str(LIBRARY))
lib.slopifc_native_last_error.restype = c.c_char_p
lib.slopifc_geometry_descriptor.restype = c.POINTER(Descriptor)


def call(name, *args):
    status = getattr(lib, name)(*args)
    if status:
        raise RuntimeError(f"{name} returned {status}: {lib.slopifc_native_last_error()}")


def text(ptr, length):
    return c.string_at(ptr, length).decode() if ptr else None


def attribute(handle, entity_id, index):
    value = Value()
    call("slopifc_native_value", handle, c.c_uint64(entity_id), (c.c_uint64 * 1)(index), c.c_uint64(1), c.byref(value))
    return text(value.text_ptr, value.text_len) if value.kind == 4 else None  # 4: string


def products(handle):
    count, name = c.c_uint64(), b"IFCPRODUCT"
    query = ("slopifc_native_query_type", handle, name, c.c_uint64(len(name)), c.c_uint32(1))
    call(*query, None, c.c_uint64(0), c.byref(count))
    ids = (c.c_uint64 * count.value)()
    if count.value:
        call(*query, ids, count, c.byref(count))
    result = {}
    for entity_id in ids:
        row = Entity()
        call("slopifc_native_entity", handle, c.c_uint64(entity_id), c.byref(row))
        result[str(row.id)] = {"type": text(row.type_ptr, row.type_len), "guid": text(row.guid_ptr, row.guid_len),
                               "name": attribute(handle, entity_id, 2)}
    return result


def geometry(handle, flags):
    prepared = c.c_void_p()
    call("slopifc_native_geometry_prepare", handle, c.c_uint32(flags), None, c.byref(prepared))
    try:
        d = lib.slopifc_geometry_descriptor(prepared).contents
        assert (d.abi_version, d.descriptor_size) == (1, c.sizeof(Descriptor))
        u32 = {name: getattr(d, name).read(c.c_uint32) for name, kind in Descriptor._fields_ if kind is Span}
        vertex_chunks = [chunk.read(c.c_float) for chunk in d.vertex_chunks.read(Span)]
        index_chunks = [chunk.read(c.c_uint32) for chunk in d.index_chunks.read(Span)]
        ids, instance_flags = d.entity_express_ids.read(c.c_uint64), d.instance_flags.read(c.c_uint8)
        matrices, stride = d.instance_matrices.read(c.c_float), d.vertex_stride
        instances = []
        for i in range(d.instance_count):
            g = u32["instance_geometry_indices"][i]
            first, count = u32["geometry_vertex_offsets"][g], u32["geometry_vertex_counts"][g]
            start, length = u32["geometry_index_offsets"][g], u32["geometry_index_counts"][g]
            vertices = vertex_chunks[u32["geometry_vertex_chunk_indices"][g]]
            indices = index_chunks[u32["geometry_index_chunk_indices"][g]]
            instances.append({
                "product": str(ids[u32["instance_entity_indices"][i]]), "reflected": bool(instance_flags[i] & 1),
                "matrix": matrices[16 * i:16 * i + 16],
                "positions": [x for v in range(first, first + count) for x in vertices[v * stride:v * stride + 3]],
                "triangles": [index - first for index in indices[start:start + length]]})
        return {"model_origin": list(d.model_origin.read(c.c_double)),
                "world_from_model": list(d.world_from_model.read(c.c_double)), "instances": instances}
    finally:
        lib.slopifc_geometry_close(prepared)


def dump(path):
    raw, handle = os.fsencode(path), c.c_void_p()
    call("slopifc_native_open_path", raw, c.c_uint64(len(raw)), c.byref(handle))
    try:
        schema, count, kinds = Text(), c.c_uint64(), c.c_uint64()
        call("slopifc_native_schema", handle, c.byref(schema))
        call("slopifc_native_count", handle, c.byref(count))
        call("slopifc_native_type_counts", handle, None, c.c_uint64(0), c.byref(kinds))
        types = (TypeCount * kinds.value)()
        call("slopifc_native_type_counts", handle, types, kinds, c.byref(kinds))
        flags = BUILDING | SUBTRACT_OPENINGS | BOUNDS | NORMALS
        return {"schema": text(schema.ptr, schema.len), "count": count.value,
                "types": {text(t.name_ptr, t.name_len): t.count for t in types}, "products": products(handle),
                "geometry": {"as-placed": geometry(handle, flags), "to-origin": geometry(handle, flags | TO_ORIGIN)}}
    finally:
        lib.slopifc_native_close(handle)


print(json.dumps([dump(path) for path in sys.argv[1:]]))
