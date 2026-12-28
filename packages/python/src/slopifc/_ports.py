"""Columnar distribution ports over the existing staged typed-create ABI."""
from __future__ import annotations

import base64
import ctypes
import math
import os
from dataclasses import dataclass
from itertools import islice
from numbers import Integral, Real
from typing import Any, Mapping, TypedDict

from . import _edit_abi as abi, _id
from .edit_values import (Enumeration, Ref, encode_value,
                          _PACK_U32, _PACK_U64, _PACK_TAG_U32, _LIST, _REF, _STRING, _B_OMITTED)


class PortColumns(TypedDict, total=False):
    owners: Any
    owner_placements: Any
    positions: Any
    directions: Any
    names: Any
    flow_directions: Any
    predefined_types: Any
    system_types: Any
    connections: Any
    owner_history: Any


@dataclass(frozen=True)
class PortIds:
    """Port and placement IDs in row order, attachments and joints in creation order."""
    row_ids: tuple[int, ...]
    placement_ids: tuple[int, ...]
    attachment_ids: tuple[int, ...]
    connection_ids: tuple[int, ...]


# Two zero bytes align each 128-bit integer to a Base64 group. Drop the
# first two zero digits and translate the remaining 22 to the IFC alphabet.
_ALPHABET = bytes.maketrans(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/",
                            b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$")


def _guids(count):
    for start in range(0, count, 8192):
        size = min(count - start, 8192)
        bits = os.urandom(16 * size)
        padded = b"".join(b"\0\0" + bits[i:i + 16] for i in range(0, len(bits), 16))
        encoded = base64.b64encode(padded).translate(_ALPHABET)
        for i in range(0, len(encoded), 24):
            yield encoded[i + 2:i + 24]


def _create(tx, name, attributes):
    """Stage homogeneous encoded rows, bounding temporary wire and descriptor memory."""
    from .edit import _Keep

    keep = _Keep(tx._model)
    template = abi.init(abi.TypedCreate())
    template.type_name = keep.bytes(name)
    template.value_wire_version = abi.VALUE_WIRE_VERSION
    header = bytes(template)
    rows = iter(attributes)
    result = []
    while batch := list(islice(rows, 8192)):
        count = len(batch)
        data = b"".join(batch)
        pointer = ctypes.c_char_p(data)
        address = ctypes.cast(pointer, ctypes.c_void_p).value
        # Copy the invariant ABI fields in bulk. The keep object owns the
        # borrowed type name, and data owns all attribute bytes until return.
        descriptors = (abi.TypedCreate * count).from_buffer(bytearray(header) * count)
        ids = (ctypes.c_uint64 * count)()
        for slot, blob in zip(descriptors, batch):
            span = slot.attributes
            span.ptr = address
            span.len = len(blob)
            address += len(blob)
        tx._staged("slopifc_native_edit_create_typed", ctypes.addressof(descriptors), count, ctypes.addressof(ids))
        result.extend(ids[:])
    return tuple(result)


def _ref(value):
    return _PACK_U64(_REF, value)


def _column(columns, name, count=None):
    from .edit import _invalid

    values = columns.get(name)
    if values is None or isinstance(values, (str, bytes)):
        raise _invalid(f"{name} must be a column")
    try:
        values = list(values.tolist() if hasattr(values, "tolist") else values)
    except TypeError:
        raise _invalid(f"{name} must be a column") from None
    if count is not None and len(values) != count:
        raise _invalid(f"{name} must contain {count} rows")
    return values


def _vectors(columns, name, count):
    from .edit import _invalid

    for i, row in enumerate(_column(columns, name, count)):
        if not hasattr(row, "__len__") or len(row) != 3 or any(
            (type(v) not in (int, float) and (isinstance(v, bool) or not isinstance(v, Real)))
            or not math.isfinite(v) for v in row
        ):
            raise _invalid(f"{name}[{i}] must contain three finite numbers")
        vector = tuple(map(float, row))
        if name == "directions" and not any(vector):
            raise _invalid(f"directions[{i}] must be nonzero")
        yield vector


def _attributes(columns, schema, count):
    from .edit import ifc_enumeration_values, _invalid

    fields = [("names", None), ("flow_directions", "IfcFlowDirectionEnum")]
    if schema != "IFC2X3":
        fields.extend([("predefined_types", "IfcDistributionPortTypeEnum"),
                       ("system_types", "IfcDistributionSystemEnum")])
    elif "predefined_types" in columns or "system_types" in columns:
        raise _invalid("IFC2X3 ports have no predefined_types or system_types")
    encoded, literals = [], {}
    for name, enum in fields:
        if name not in columns:
            encoded.append([_B_OMITTED] * count)
            continue
        allowed = {v: v for v in ifc_enumeration_values(enum, schema)} if enum else None
        cache = {None: _B_OMITTED}
        values = _column(columns, name, count)
        for i, value in enumerate(values):
            if value is not None and not isinstance(value, str):
                raise _invalid(f"{name}[{i}] must be a string or None")
            if enum and value is not None:
                try:
                    value = values[i] = allowed[value.upper()]
                except KeyError:
                    raise _invalid(f"invalid {name}[{i}]: {value!r}") from None
            if value not in cache:
                cache[value] = encode_value(Enumeration(value) if enum else value)
        if enum:
            literals[name] = values
        encoded.append([cache[value] for value in values])
    return encoded, literals


def _pairs(columns, owners, literals):
    from .edit import _invalid

    count = len(owners)
    flows = literals.get("flow_directions")
    types = [(name, literals[name]) for name in ("predefined_types", "system_types") if name in literals]
    outgoing, incoming = set(), set()
    if "connections" in columns:
        for i, pair in enumerate(_column(columns, "connections")):
            if not hasattr(pair, "__len__") or len(pair) != 2:
                raise _invalid(f"connections[{i}] must be a pair")
            a, b = pair
            if any(isinstance(v, bool) or not isinstance(v, Integral) or not 0 <= v < count for v in (a, b)):
                raise _invalid(f"connections[{i}] requires two valid zero-based row indices")
            if a == b or a in outgoing or b in incoming:
                raise _invalid(f"connections[{i}] self connection or repeated source/target")
            if owners[a] == owners[b]:
                raise _invalid(f"connections[{i}] rows {a} and {b} must belong to different elements")
            if flows is not None:
                if flows[a] == "SINK":
                    raise _invalid(f"connections[{i}] flow_directions[{a}] cannot be SINK on the relating port")
                if flows[b] == "SOURCE":
                    raise _invalid(f"connections[{i}] flow_directions[{b}] cannot be SOURCE on the related port")
            for name, values in types:
                left, right = values[a], values[b]
                if left != right and left not in (None, "NOTDEFINED") and right not in (None, "NOTDEFINED"):
                    raise _invalid(f"connections[{i}] incompatible {name} at rows {a} and {b}: {left} and {right}")
            outgoing.add(a)
            incoming.add(b)
            yield int(a), int(b)


def _axes(tx, frames):
    # Share relative geometry, never the IfcLocalPlacement itself. An explicit
    # Axis requires a nonparallel RefDirection as well (IfcAxis2Placement3D).
    points = dict.fromkeys(p for p, _ in frames)
    point_ids = tx.create_typed_many(("IfcCartesianPoint", (p,)) for p in points)
    points = dict(zip(points, map(Ref, point_ids)))
    directions = {}
    axes = []
    for p, z in frames:
        x = None
        if z is not None:
            x = (1., 0., 0.) if abs(z[0]) <= max(abs(z[1]), abs(z[2])) else (0., 1., 0.)
            directions[z] = directions[x] = None
        axes.append((points[p], z, x))
    if directions:
        ids = tx.create_typed_many(("IfcDirection", (v,)) for v in directions)
        directions = dict(zip(directions, map(Ref, ids)))
    return tx.create_typed_many(("IfcAxis2Placement3D", (p, directions.get(z), directions.get(x))) for p, z, x in axes)


def stage_ports(tx, columns):
    from .edit import _invalid

    if not isinstance(columns, Mapping) or columns.keys() - PortColumns.__annotations__.keys():
        raise _invalid("expected a mapping of known port columns")
    model = tx._model
    schema = model.schema
    legacy = schema == "IFC2X3"

    def positive(value):
        value = _id(model, value)
        if not value:
            raise _invalid("port references must be positive IDs")
        return value

    history = columns.get("owner_history")
    if legacy and history is None:
        raise _invalid("IFC2X3 requires owner_history")
    owner_history = _B_OMITTED if history is None else _ref(positive(history))
    owners = [positive(v) for v in _column(columns, "owners")]
    n = len(owners)
    parents = [positive(v) for v in _column(columns, "owner_placements", n)]
    groups = {}
    for i, owner in enumerate(owners):
        group = groups.setdefault(owner, [])
        if group and parents[group[0]] != parents[i]:
            raise _invalid(f"inconsistent owner_placements[{i}]")
        group.append(i)
    (names, *enums), literals = _attributes(columns, schema, n)
    pairs = list(_pairs(columns, owners, literals))
    del literals
    directions = _vectors(columns, "directions", n) if "directions" in columns else [None] * n
    frames = {}
    indices = [frames.setdefault(frame, len(frames)) for frame in zip(_vectors(columns, "positions", n), directions, strict=True)]
    if not n:
        return PortIds((), (), (), ())

    axes = _axes(tx, frames)
    places = _create(tx, "IfcLocalPlacement", (
        _PACK_U32(2) + _ref(parent) + _ref(axes[index]) for parent, index in zip(parents, indices)))
    guids = _guids(n + (n if legacy else len(groups)) + len(pairs))

    def root(size):
        return _PACK_U32(size) + _PACK_TAG_U32(_STRING, 22) + next(guids) + owner_history

    blank = _B_OMITTED * 2
    ports = _create(tx, "IfcDistributionPort", (
        root(8 if legacy else 10) + names[i] + blank + _ref(place) + _B_OMITTED + b"".join(c[i] for c in enums)
        for i, place in enumerate(places)))
    if legacy:
        attachments = _create(tx, "IfcRelConnectsPortToElement", (
            root(6) + blank + _ref(port) + _ref(owner) for port, owner in zip(ports, owners)))
    else:
        attachments = _create(tx, "IfcRelNests", (
            root(6) + blank + _ref(owner) + _PACK_TAG_U32(_LIST, len(rows)) + b"".join(_ref(ports[i]) for i in rows)
            for owner, rows in groups.items()))
    joints = _create(tx, "IfcRelConnectsPorts", (
        root(7) + blank + _ref(ports[a]) + _ref(ports[b]) + _B_OMITTED for a, b in pairs))
    return PortIds(ports, places, attachments, joints)
