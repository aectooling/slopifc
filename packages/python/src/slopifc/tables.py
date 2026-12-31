"""Property sets and attribute columns of many entities, read in one call.

Native code returns flat arrays (``include/slopifc_native.h``). This module
turns them into dicts and lists with ``memoryview``, so NumPy is not needed.
Results own their data and stay valid after the file is closed.
"""

from __future__ import annotations

import ctypes
import warnings
from collections.abc import Iterable, Sequence

from . import _LOGICAL, BinaryValue, File, TypedValue, _id_array, _last_error, _lib, _NativeOwner

_u32, _u64, _pointer = ctypes.c_uint32, ctypes.c_uint64, ctypes.c_void_p
_NONE = 2**32 - 1
_OWNED_PROPERTY_TABLE = 12
_OWNED_COLUMN_TABLE = 13

(_OMITTED, _DERIVED, _INTEGER, _REAL, _STRING, _STRING_BYTES, _ENUMERATION,
 _REFERENCE, _BINARY, _LIST, _TYPED, _MISSING) = range(12)
(_SINGLE, _ENUMERATED, _LISTED, _BOUNDED, _TABLE, _REFERS, _COMPLEX, _QUANTITY,
 _COMPLEX_QUANTITY, _ATTRIBUTE) = range(10)
# The value rows of the kinds that become a dict, in table order.
_FIELDS = {
    _BOUNDED: ("UpperBoundValue", "LowerBoundValue", "SetPointValue", "Description"),
    _TABLE: ("DefiningValues", "DefinedValues", "Expression", "CurveInterpolation", "Description"),
    _REFERS: ("PropertyReference", "UsageName", "Description"),
    _COMPLEX: ("UsageName", "Description"),
    _COMPLEX_QUANTITY: ("Discrimination", "Quality", "Usage", "Description"),
}


class _Data(ctypes.Structure):
    _fields_ = [("values", _pointer), ("value_count", _u64), ("symbols", _pointer), ("symbol_count", _u64),
                ("text", _pointer), ("text_length", _u64), ("skipped", _u64)]


class _PropertyTable(ctypes.Structure):
    _fields_ = [("data", _Data)] + [
        field for name in ("product", "assignment", "set", "member", "property", "unit")
        for field in ((name + "_rows", _pointer), (name + "_count", _u64))
    ]


class _ColumnTable(ctypes.Structure):
    _fields_ = [("data", _Data), ("entity_count", _u64), ("column_count", _u64)]


class _Column(ctypes.Structure):
    _fields_ = [("name", ctypes.c_char_p), ("name_length", _u32), ("index", _u32)]


def _configure() -> None:
    ids = [_pointer, _pointer, _u64]
    properties, columns = [_u32, _u32], [_pointer, _u64]
    for name, arguments in (
        ("slopifc_property_table_create", properties + [_pointer, _pointer]),
        ("slopifc_column_table_create", columns + [_pointer, _pointer]),
        ("slopifc_native_edit_property_table", properties + [_pointer] * 3),
        ("slopifc_native_edit_column_table", columns + [_pointer] * 3),
    ):
        function = getattr(_lib, name)
        function.argtypes, function.restype = ids + arguments, _u32


_configure()


def _rows(pointer, count: int, size: int, code: str) -> memoryview:
    """A native array of ``count`` rows as a flat view of ``code`` items."""
    if not count:
        return memoryview(b"").cast(code)
    return memoryview((ctypes.c_char * (count * size)).from_address(pointer)).cast("B").cast(code)


class _Text:
    """Decoded strings of a text pool; equal text is one Python string."""

    def __init__(self, data: _Data):
        self.bytes = ctypes.string_at(data.text, data.text_length) if data.text_length else b""
        self.known: dict[int, str] = {}

    def __call__(self, offset: int, length: int) -> str:
        if not length:
            return ""
        text = self.known.get(offset)
        if text is None:
            text = self.known[offset] = self.bytes[offset:offset + length].decode("utf-8", "surrogateescape")
        return text

    def symbols(self, data: _Data) -> list[str]:
        flat = _rows(data.symbols, data.symbol_count, 8, "I").tolist()
        return [self(flat[i], flat[i + 1]) for i in range(0, len(flat), 2)]


def _values(data: _Data, text: _Text, symbols: list[str], plain: bool) -> list:
    """Every value row as a Python value. ``plain`` drops measure types."""
    count = data.value_count
    # The owner stays open throughout this call. Strided views let us box
    # just the fields each kind needs, avoiding six temporary Python lists.
    signed = _rows(data.values, count, 24, "q")[::3]
    reals = _rows(data.values, count, 24, "d")[::3]
    words = _rows(data.values, count, 24, "I")
    offsets, lengths, measures, kinds = (words[i::6] for i in (2, 3, 4, 5))
    out: list = [None] * count
    # A list comes before its items, so going backwards finds them ready.
    for i in range(count - 1, -1, -1):
        kind = kinds[i]
        if kind == _REAL:
            value = reals[i]
        elif kind == _STRING or kind == _STRING_BYTES:
            value = text(offsets[i], lengths[i])
        elif kind == _ENUMERATION:
            value = text(offsets[i], lengths[i])
            value = _LOGICAL.get(value, value)
        elif kind == _INTEGER or kind == _REFERENCE:
            value = signed[i]
            if kind == _REFERENCE and value < 0:
                value += 2**64
        elif kind == _LIST or kind == _TYPED:
            first, size = signed[i] & _NONE, signed[i] >> 32
            value = out[first:first + size]
        elif kind == _BINARY:
            value = BinaryValue(text.bytes[offsets[i]:offsets[i] + lengths[i]], signed[i])
        else:
            continue
        if not plain and measures[i] != _NONE:
            value = TypedValue(symbols[measures[i]], tuple(value) if kind == _TYPED else (value,))
        out[i] = value
    return out


def _copy(value, copies: dict):
    """``value`` with its own lists and dicts. A crafted file can reach one
    nested property on any number of paths, so ``copies`` makes one of each."""
    if type(value) is not dict and type(value) is not list:
        return value
    copy = copies.get(id(value))
    if copy is None:
        if type(value) is dict:
            copy = {key: _copy(item, copies) for key, item in value.items()}
        else:
            copy = [_copy(item, copies) for item in value]
        copies[id(value)] = copy
    return copy


def _psets(table: _PropertyTable, schema: str) -> dict:
    ifc2x3 = schema.upper() in ("IFC2X3", "IFC2X3TC1")
    data = table.data
    text = _Text(data)
    symbols = text.symbols(data)
    values = _values(data, text, symbols, plain=True)
    members = _rows(table.member_rows, table.member_count, 4, "I").tolist()

    words = _rows(table.property_rows, table.property_count, 48, "I")
    names = [text(offset, length) for offset, length in zip(words[2::12].tolist(), words[3::12].tolist())]
    kinds, first_values = words[5::12].tolist(), words[6::12].tolist()
    properties: list = [None] * len(names)
    nested = []
    for i, kind in enumerate(kinds):
        if kind in _FIELDS:
            nested.append(i)
        else:
            properties[i] = values[first_values[i]]
    if nested:
        ids = _rows(table.property_rows, table.property_count, 48, "Q")[::6]
        types, first_members, member_counts = words[4::12], words[8::12], words[9::12]
        units, defined_units = words[10::12], words[11::12]
        unit_ids = _rows(table.unit_rows, table.unit_count, 40, "Q")[::5].tolist()
        for i in nested:
            kind = kinds[i]
            row = properties[i] = {"id": ids[i], "type": symbols[types[i]]}
            first, names_of_values = first_values[i], _FIELDS[kind]
            fields = dict(zip(names_of_values, values[first:first + len(names_of_values)]))
            # Native value slots are fixed across schemas, including placeholders for IFC4 additions.
            if ifc2x3:
                if kind == _BOUNDED:
                    del fields["SetPointValue"]
                elif kind == _TABLE:
                    del fields["CurveInterpolation"]
            if kind == _COMPLEX or kind == _COMPLEX_QUANTITY:
                row.update((name, value) for name, value in fields.items() if value is not None)
            else:
                row["Name"] = names[i]
                row.update(fields)
            if kind == _TABLE:
                for name, unit in (("DefiningUnit", units[i]), ("DefinedUnit", defined_units[i])):
                    row[name] = None if unit == _NONE else unit_ids[unit]
        # Every dict exists now, so members can be linked in any order.
        for i in nested:
            if kinds[i] == _COMPLEX or kinds[i] == _COMPLEX_QUANTITY:
                own = members[first_members[i]:first_members[i] + member_counts[i]]
                properties[i]["properties"] = {names[member]: properties[member] for member in own}

    words = _rows(table.set_rows, table.set_count, 32, "I")
    set_names = [text(offset, length) for offset, length in zip(words[2::8].tolist(), words[3::8].tolist())]
    set_ids = _rows(table.set_rows, table.set_count, 32, "Q")[::4].tolist()
    sets, nested_names = [], []
    for express_id, first, size, kind in zip(set_ids, words[6::8].tolist(), words[7::8].tolist(), words[5::8].tolist()):
        own = {names[member]: properties[member] for member in members[first:first + size]}
        if kind == 2:  # Predefined: IfcOpenShell leaves unset attributes out.
            own = {name: value for name, value in own.items() if value is not None}
        own["id"] = express_id
        sets.append(own)
        nested_names.append([name for name, value in own.items() if type(value) in (dict, list)])

    assigned = _rows(table.assignment_rows, table.assignment_count, 24, "I")[5::6].tolist()
    product_ids = _rows(table.product_rows, table.product_count, 16, "Q")[::2].tolist()
    words = _rows(table.product_rows, table.product_count, 16, "I")
    result = {}
    for express_id, first, size in zip(product_ids, words[2::4].tolist(), words[3::4].tolist()):
        psets: dict = {}
        copies: dict = {}
        # The type's sets come first, so the product's own values replace them.
        for index in assigned[first:first + size]:
            own = sets[index].copy()
            for name in nested_names[index]:
                own[name] = _copy(own[name], copies)
            present = psets.get(set_names[index])
            if present is None:
                psets[set_names[index]] = own
            else:
                present.update(own)
        result[express_id] = psets
    return result


def _select(model, type_or_ids):
    return _id_array(model, model.fast_by_type_ids(type_or_ids) if isinstance(type_or_ids, str) else type_or_ids)


def _create(model, name: str, kind: int, structure, *arguments):
    """Run the export on a parsed or edited model; the table frees itself."""
    owner = _NativeOwner(kind)
    if isinstance(model, File):
        status = getattr(_lib, f"slopifc_{name}_create")(model._open(), *arguments, None, ctypes.byref(owner.pointer))
        if status:
            message = _last_error()
            if status == 2:
                raise KeyError(f"no entity with id {message.rpartition(' ')[2]}")
            raise {1: ValueError, 5: MemoryError}.get(status, RuntimeError)(message)
    else:
        from .edit import IfcEditError
        try:
            model._check(f"slopifc_native_edit_{name}", *arguments, None, ctypes.byref(owner.pointer))
        except IfcEditError as error:
            if error.code == "unknown_entity":
                raise KeyError(f"no entity with id #{error.entity_id or 0}") from None
            raise
    result = structure.from_address(owner.pointer.value)
    if skipped := result.data.skipped:
        # Named for the caller of File.psets or File.table.
        warnings.warn(f"left out {skipped} malformed, dangling or wrongly typed item{'s' * (skipped != 1)}", stacklevel=4)
    return owner, result


def psets(model, type_or_ids: str | Iterable | None = None, *, include_type: bool = True) -> dict:
    selected = None if type_or_ids is None else _select(model, type_or_ids)
    owner, table = _create(
        model, "property_table", _OWNED_PROPERTY_TABLE, _PropertyTable,
        selected, len(selected or ()), int(selected is None), int(bool(include_type)),
    )
    try:
        return _psets(table, model.schema)
    finally:
        owner.close()


def table(model, type_or_ids, columns: Sequence) -> dict:
    if isinstance(columns, (str, int)):
        raise ValueError("columns must be a list of attribute names or positions")
    selected = _select(model, type_or_ids)
    requested = (_Column * len(columns))()
    for out, column in zip(requested, columns):
        if isinstance(column, str) and column:
            name = column.encode()
            out.name, out.name_length = name, len(name)
        elif isinstance(column, int) and 0 <= column < 2**32:
            out.index = column
        else:
            raise ValueError(f"not an attribute name or position: {column!r}")
    owner, cells = _create(
        model, "column_table", _OWNED_COLUMN_TABLE, _ColumnTable,
        selected, len(selected), requested, len(columns),
    )
    try:
        text = _Text(cells.data)
        values = _values(cells.data, text, text.symbols(cells.data), plain=False)
    finally:
        owner.close()
    result = {"id": selected[:]}
    for i, column in enumerate(columns):
        result[column] = values[i * len(selected):(i + 1) * len(selected)]
    return result
