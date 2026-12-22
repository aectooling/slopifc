"""Dump IFC files through the public C ABI (slopifc_native, via ctypes)."""
import ctypes as c
import hashlib
import json
import os
import struct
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
            "geometry_vertex_chunk_indices", "geometry_index_chunk_indices")] + [(name, c.c_uint64) for name in (
            "products_with_body", "products_emitted", "products_left_out")]


class GeometryOptions(c.Structure):  # SlopIfcGeometryOptions
    _fields_ = [(name, c.c_uint32) for name in (
        "abi_version", "descriptor_size", "flags", "workers", "instancing", "mode")] + [
        ("diagnostic_capacity", c.c_uint64), ("selected", c.c_uint32), ("reserved", c.c_uint32),
        ("express_ids", c.c_void_p), ("express_id_count", c.c_uint64), ("curve_quality", c.c_void_p)]


class TableText(c.Structure):
    _fields_ = [("offset", c.c_uint32), ("length", c.c_uint32)]


def row(name, *fields):
    return type(name, (c.Structure,), {"_fields_": list(fields)})


def u32s(*names):
    return [(name, c.c_uint32) for name in names]


TableValue = row("TableValue", ("payload", c.c_uint64), ("text", TableText), *u32s("measure", "kind"))
TableProduct = row("TableProduct", ("id", c.c_uint64), *u32s("first_assignment", "assignment_count"))
TableAssignment = row("TableAssignment", ("relationship_id", c.c_uint64), ("type_id", c.c_uint64), *u32s("product", "set"))
TableSet = row("TableSet", ("id", c.c_uint64), ("name", TableText), *u32s("type", "kind", "first_member", "member_count"))
TableProperty = row("TableProperty", ("id", c.c_uint64), ("name", TableText), *u32s(
    "type", "kind", "first_value", "value_count", "first_member", "member_count", "unit", "defined_unit"))
TableUnit = row("TableUnit", ("id", c.c_uint64), ("unit_type", TableText), ("prefix", TableText), ("name", TableText),
                *u32s("type", "reserved"))
TableColumn = row("TableColumn", ("name", c.c_char_p), *u32s("name_length", "index"))
DATA = [("values", Span), ("symbols", Span), ("text", Span), ("skipped", c.c_uint64)]  # a pointer and a count each
PropertyTable = row("PropertyTable", *DATA, *((name, Span) for name in (
    "products", "assignments", "sets", "members", "properties", "units")))
ColumnTable = row("ColumnTable", *DATA, ("entity_count", c.c_uint64), ("column_count", c.c_uint64))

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


def ids_of(handle, name):
    count = c.c_uint64()
    query = ("slopifc_native_query_type", handle, name, c.c_uint64(len(name)), c.c_uint32(1))
    call(*query, None, c.c_uint64(0), c.byref(count))
    ids = (c.c_uint64 * count.value)()
    if count.value:
        call(*query, ids, count, c.byref(count))
    return list(ids)


def products(handle):
    result = {}
    for entity_id in ids_of(handle, b"IFCPRODUCT"):
        row = Entity()
        call("slopifc_native_entity", handle, c.c_uint64(entity_id), c.byref(row))
        result[str(row.id)] = {"type": text(row.type_ptr, row.type_len), "guid": text(row.guid_ptr, row.guid_len),
                               "name": attribute(handle, entity_id, 2)}
    return result


def digest(lines):
    return hashlib.sha256("\n".join(lines).encode()).hexdigest()[:16]


class Table:
    """Decoded parts of a property or column table. README.md describes the form of the values."""

    def __init__(self, kind, name, *args):
        self.pointer = c.c_void_p()
        call(f"slopifc_{name}_create", *args, None, c.byref(self.pointer))
        self.close = lambda: getattr(lib, f"slopifc_{name}_close")(self.pointer)
        self.view = kind.from_address(self.pointer.value)
        self.pool = bytes(self.view.text.read(c.c_uint8))
        self.values = self.view.values.read(TableValue)
        self.symbols = [self.text(s) for s in self.view.symbols.read(TableText)]

    def text(self, t):
        return self.pool[t.offset:t.offset + t.length].decode()

    def write(self, value, typed):
        """`typed` keeps measure types and logicals as authored, as table() in Python does and psets() does not."""
        kind, inner = value.kind, None
        if kind in (0, 1, 11):  # omitted, derived, missing
            return "$"
        if kind == 2:
            inner = str(value.payload - (value.payload >> 63 << 64))
        elif kind == 3:
            inner = "r" + struct.pack(">Q", value.payload).hex()
        elif kind == 4:
            inner = "'" + self.text(value.text)
        elif kind == 6:
            inner = self.text(value.text)
            if typed or inner not in ("T", "F"):
                inner = "'" + ("UNKNOWN" if inner == "U" and not typed else inner)
        elif kind == 7:
            inner = str(value.payload)
        elif kind in (9, 10):
            first, count = value.payload & 0xFFFFFFFF, value.payload >> 32
            inner = ",".join(self.write(v, typed) for v in self.values[first:first + count])
            if kind == 9 or not typed:
                inner = f"({inner})"
        else:
            raise ValueError(f"value kind {kind}")
        return f"{self.symbols[value.measure]}({inner})" if typed and value.measure != 0xFFFFFFFF else inner


def properties(handle):
    table = Table(PropertyTable, "property_table", handle, None, c.c_uint64(0), c.c_uint32(1), c.c_uint32(1))
    try:
        view = table.view
        assignments, sets = view.assignments.read(TableAssignment), view.sets.read(TableSet)
        members, rows, units = view.members.read(c.c_uint32), view.properties.read(TableProperty), view.units.read(TableUnit)

        def held(owner):
            """Later properties replace earlier ones; an unset attribute of a predefined set is not one."""
            found = [rows[i] for i in members[owner.first_member:owner.first_member + owner.member_count]]
            return {table.text(p.name): write(p) for p in found if p.kind != 9 or table.values[p.first_value].kind}

        def write(p):
            values = [table.write(v, False) for v in table.values[p.first_value:p.first_value + p.value_count]]
            if p.kind in (0, 1, 2, 7, 9):  # single, enumerated, list, quantity, attribute
                return values[0]
            nested = p.kind in (6, 8)
            fields = [str(p.id), "'" + table.symbols[p.type], *([] if nested else ["'" + table.text(p.name)]),
                      *(v for v in values if v != "$")]
            if p.kind == 4:
                fields += [str(units[u].id) for u in (p.unit, p.defined_unit) if u != 0xFFFFFFFF]
            if nested:
                fields += sorted(f"{name}={value}" for name, value in held(p).items())
            return "{" + ",".join(fields) + "}"

        result = {}
        for product in view.products.read(TableProduct):
            found = {}
            for a in assignments[product.first_assignment:product.first_assignment + product.assignment_count]:
                assigned = sets[a.set]
                name = table.text(assigned.name)
                found.update({f"{name}/{key}": value for key, value in held(assigned).items()})
                found[f"{name}/id"] = str(assigned.id)
            result[str(product.id)] = digest(sorted(f"{key}={value}" for key, value in found.items()))
        return result
    finally:
        table.close()


def columns(handle):
    ids = ids_of(handle, b"IFCPRODUCT") + ids_of(handle, b"IFCPROPERTY")
    names = ["type", "Name", "ObjectPlacement", "NominalValue", "EnumerationValues", 0]
    wanted = [TableColumn(name.encode(), len(name), 0) if name else TableColumn(None, 0, name) for name in names]
    table = Table(ColumnTable, "column_table", handle, (c.c_uint64 * len(ids))(*ids), c.c_uint64(len(ids)),
                  (TableColumn * len(names))(*wanted), c.c_uint64(len(names)))
    try:
        count = table.view.entity_count
        return {str(name): digest(table.write(v, True) for v in table.values[i * count:(i + 1) * count])
                for i, name in enumerate(names)}
    finally:
        table.close()


def geometry(handle, flags):
    prepared = c.c_void_p()
    options = GeometryOptions(1, c.sizeof(GeometryOptions), flags)
    call("slopifc_native_geometry_prepare", handle, c.byref(options), None, c.byref(prepared), None)
    try:
        d = lib.slopifc_geometry_descriptor(prepared).contents
        assert (d.abi_version, d.descriptor_size) == (2, c.sizeof(Descriptor))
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
                "properties": properties(handle), "columns": columns(handle),
                "geometry": {"as-placed": geometry(handle, flags), "to-origin": geometry(handle, flags | TO_ORIGIN)}}
    finally:
        lib.slopifc_native_close(handle)


print(json.dumps([dump(path) for path in sys.argv[1:]]))
