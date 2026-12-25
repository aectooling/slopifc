"""Edit values: Python wrappers, value wire v1 and the TS ``EditValue`` JSON.

Plain ``None``, ``bool``, ``int``, ``float`` and ``str`` map to the
unambiguous wire kinds (omitted, boolean, integer, real64, string). Lists and
tuples are aggregates. Use :class:`Real32` or a NumPy ``float32`` to keep a
32-bit real, :class:`Enumeration` for ``.ELEMENT.``, :class:`Logical` for a
LOGICAL (including ``Logical.UNKNOWN``), :class:`Ref` (or an ``Entity``) for
``#id``, :data:`DERIVED` for ``*``, :class:`TypedValue` for a wrapper such as
``IFCLABEL('x')`` and :class:`BinaryValue` for BINARY.

The JSON form uses the TS literal vocabulary verbatim (``omitted``,
``derived``, ``integer``, ``real32``, ``real64``, ``boolean``, ``logical``,
``string``, ``enumeration``, ``binary``, ``ref``, ``typed``, ``list``) with
decimal strings for 64-bit integers (``value`` of an integer, ``expressID`` of
a ref and ``bitLength`` of a binary) and byte arrays as integers 0..255.
"""

from __future__ import annotations

import math
import struct
from dataclasses import dataclass
from numbers import Integral, Real
from typing import Any

from . import BinaryValue, Entity, TypedValue, _id

__all__ = [
    "Ref", "Enumeration", "Logical", "Real32", "DERIVED", "OMITTED",
    "TypedValue", "BinaryValue", "encode_value", "encode_attributes",
    "value_from_json", "value_to_json",
]

_OMITTED, _DERIVED, _INTEGER, _REAL32, _REAL64, _BOOLEAN, _LOGICAL, _STRING, _BINARY, _ENUM, _REF, _TYPED, _LIST = range(13)
_KINDS = ("omitted", "derived", "integer", "real32", "real64", "boolean", "logical", "string",
          "binary", "enumeration", "ref", "typed", "list")
_MAX_DEPTH = 64


class _Sentinel:
    __slots__ = ("_name",)

    def __init__(self, name: str):
        self._name = name

    def __repr__(self) -> str:
        return f"slopifc.edit_values.{self._name}"

    def __reduce__(self):
        return self._name


DERIVED = _Sentinel("DERIVED")
"""The STEP ``*`` derived-value marker."""
OMITTED = _Sentinel("OMITTED")
"""An explicit ``$``; ``None`` means the same."""


@dataclass(frozen=True)
class Ref:
    """A reference ``#express_id``."""

    express_id: int

    def __post_init__(self):
        if isinstance(self.express_id, bool) or not isinstance(self.express_id, Integral) or not 0 < self.express_id < 2**64:
            raise ValueError("Ref express_id must be a positive unsigned 64-bit integer")
        if type(self.express_id) is not int:
            object.__setattr__(self, "express_id", int(self.express_id))


@dataclass(frozen=True, eq=False)
class Enumeration:
    """An enumeration literal without dots, such as ``Enumeration("ELEMENT")``."""

    value: str

    def __eq__(self, other) -> bool:
        if not isinstance(other, Enumeration):
            return NotImplemented
        left = self.value.upper() if isinstance(self.value, str) else self.value
        right = other.value.upper() if isinstance(other.value, str) else other.value
        return left == right

    def __hash__(self) -> int:
        value = self.value.upper() if isinstance(self.value, str) else self.value
        return hash(("Enumeration", value))


@dataclass(frozen=True)
class Real32:
    """A real that keeps 32-bit width on the wire."""

    value: float


class Logical:
    """A LOGICAL: ``Logical(True)``, ``Logical(False)`` or ``Logical.UNKNOWN``."""

    __slots__ = ("value",)
    UNKNOWN: "Logical"

    def __init__(self, value):
        if value is not True and value is not False and value != "unknown":
            raise ValueError("Logical takes True, False or 'unknown'")
        self.value = value

    def __eq__(self, other):
        if not isinstance(other, Logical):
            return NotImplemented
        return other.value == self.value

    def __hash__(self):
        return hash(("Logical", self.value))

    def __repr__(self):
        return "Logical.UNKNOWN" if self.value == "unknown" else f"Logical({self.value!r})"


Logical.UNKNOWN = Logical("unknown")


def _numpy_kind(value):
    module = type(value).__module__
    if module != "numpy":
        return None
    name = type(value).__name__
    if name == "float32":
        return _REAL32
    if name in ("float64", "float16", "longdouble"):
        return _REAL64
    if name.startswith(("int", "uint")):
        return _INTEGER
    if name == "bool_":
        return _BOOLEAN
    return None


def _u32(n: int) -> bytes:
    return struct.pack("<I", n)


def _utf8(text: str) -> bytes:
    try:
        return text.encode("utf-8")
    except UnicodeEncodeError:
        raise ValueError(
            f"text cannot be written as UTF-8: {text!r}. A value read from a file with another encoding keeps "
            "its bytes as surrogates; decode them first, for example with "
            "value.encode('utf-8', 'surrogateescape').decode('cp1252')"
        ) from None


def _blob(text: str, what: str) -> bytes:
    if not isinstance(text, str):
        raise TypeError(f"{what} must be a string")
    data = _utf8(text)
    if len(data) >= 2**32:
        raise ValueError(f"{what} is too long")
    return _u32(len(data)) + data


def _identifier(name: str, what: str) -> str:
    if not isinstance(name, str) or not name.isascii() or not name.isidentifier() or not name[0].isalpha():
        raise ValueError(f"{what} must be an EXPRESS identifier, got {name!r}")
    return name


def _finite(value: float) -> float:
    value = float(value)
    if not math.isfinite(value):
        raise ValueError("edit reals must be finite")
    return value


_PACK_U32 = struct.Struct("<I").pack
_PACK_F32 = struct.Struct("<Bf").pack
_PACK_F64 = struct.Struct("<Bd").pack
_PACK_I64 = struct.Struct("<Bq").pack
_PACK_U64 = struct.Struct("<BQ").pack
_PACK_TAG_U32 = struct.Struct("<BI").pack
_B_OMITTED = bytes((_OMITTED,))
_B_DERIVED = bytes((_DERIVED,))
_B_BOOL = (bytes((_BOOLEAN, 0)), bytes((_BOOLEAN, 1)))
_B_LOGICAL = {False: bytes((_LOGICAL, 0)), True: bytes((_LOGICAL, 1)), "unknown": bytes((_LOGICAL, 2))}


def _encode(value: Any, out: list, depth: int, model) -> None:
    if depth > _MAX_DEPTH:
        raise ValueError("edit value nesting is too deep")

    if value is None or value is OMITTED:
        out.append(_B_OMITTED)
        return
    t = type(value)
    if t is Ref:
        out.append(_PACK_U64(_REF, value.express_id))
    elif t is str:
        data = _utf8(value)
        if len(data) >= 2**32:
            raise ValueError("string is too long")
        out.append(_PACK_TAG_U32(_STRING, len(data)))
        out.append(data)
    elif t is float:
        if not math.isfinite(value):
            raise ValueError("edit reals must be finite")
        out.append(_PACK_F64(_REAL64, value))
    elif t is Enumeration:
        name = value.value
        if not isinstance(name, str) or not name.isascii() or not name.isidentifier() or not name[0].isalpha():
            raise ValueError(f"enumeration must be an EXPRESS identifier, got {name!r}")
        data = name.encode("ascii")
        out.append(_PACK_TAG_U32(_ENUM, len(data)))
        out.append(data)
    elif t is int:
        if not -2**63 <= value < 2**63:
            raise ValueError("edit integers must fit in a signed 64-bit integer")
        out.append(_PACK_I64(_INTEGER, value))
    elif t is list or t is tuple:
        if len(value) >= 2**32:
            raise ValueError("edit list is too long")
        out.append(_PACK_TAG_U32(_LIST, len(value)))
        next_depth = depth + 1
        for item in value:
            _encode(item, out, next_depth, model)
    elif t is bool:
        out.append(_B_BOOL[1 if value else 0])
    elif value is DERIVED:
        out.append(_B_DERIVED)
    elif isinstance(value, Logical):
        out.append(_B_LOGICAL[value.value])
    elif isinstance(value, Real32):
        out.append(_PACK_F32(_REAL32, _finite(value.value)))
    elif isinstance(value, Ref):
        out.append(_PACK_U64(_REF, value.express_id))
    elif isinstance(value, Entity):
        out.append(_PACK_U64(_REF, value.id if model is None else _id(model, value)))
    elif isinstance(value, Enumeration):
        out.append(bytes((_ENUM,)) + _blob(_identifier(value.value, "enumeration"), "enumeration"))
    elif isinstance(value, str):
        out.append(bytes((_STRING,)) + _blob(value, "string"))
    elif isinstance(value, TypedValue):
        inner = value.values
        if isinstance(inner, tuple):
            if len(inner) != 1:
                raise ValueError("an edit TypedValue wraps exactly one value")
            inner = inner[0]
        out.append(bytes((_TYPED,)) + _blob(_identifier(value.type_name, "typed value name"), "typed value name"))
        _encode(inner, out, depth + 1, model)
    elif isinstance(value, BinaryValue):
        bits = value.bit_length
        if isinstance(bits, bool) or not isinstance(bits, Integral) or bits < 0:
            raise ValueError("BinaryValue bit_length must be a non-negative integer")
        data = bytes(value.data)
        if len(data) != (bits + 7) // 8:
            raise ValueError("BinaryValue data length must match bit_length")
        out.append(_PACK_U64(_BINARY, bits))
        out.append(data)
    elif isinstance(value, dict):
        _encode(value_from_json(value), out, depth, model)
    elif isinstance(value, (list, tuple)):
        if len(value) >= 2**32:
            raise ValueError("edit list is too long")
        out.append(_PACK_TAG_U32(_LIST, len(value)))
        for item in value:
            _encode(item, out, depth + 1, model)
    else:
        kind = _numpy_kind(value)
        if kind == _REAL32:
            out.append(_PACK_F32(_REAL32, _finite(value)))
        elif kind == _REAL64:
            out.append(_PACK_F64(_REAL64, _finite(value)))
        elif kind == _INTEGER:
            _encode(int(value), out, depth, model)
        elif kind == _BOOLEAN:
            out.append(_B_BOOL[1 if bool(value) else 0])
        elif isinstance(value, Integral):
            number = int(value)
            if not -2**63 <= number < 2**63:
                raise ValueError("edit integers must fit in a signed 64-bit integer")
            out.append(_PACK_I64(_INTEGER, number))
        elif isinstance(value, Real):
            out.append(_PACK_F64(_REAL64, _finite(value)))
        else:
            raise TypeError(f"cannot encode {type(value).__name__} as an edit value")


def encode_value(value: Any, model=None) -> bytes:
    """Encode one value as value wire v1 bytes. With ``model``, refuse entities of another file."""
    out: list = []
    _encode(value, out, 0, model)
    return b"".join(out)


def encode_attributes(values, model=None) -> bytes:
    """Encode an entity argument tuple: a u32 count, then one value each."""
    if not isinstance(values, (list, tuple)):
        values = list(values)
    out: list = [_PACK_U32(len(values))]
    for value in values:
        _encode(value, out, 0, model)
    return b"".join(out)


def _u64_field(raw, what: str, signed: bool = False) -> int:
    if isinstance(raw, bool):
        raise ValueError(f"{what} must be a decimal string")
    if isinstance(raw, str):
        if not raw.isascii() or not (raw.isdigit() or (signed and raw.startswith("-") and raw[1:].isdigit())):
            raise ValueError(f"{what} must be a decimal string, got {raw!r}")
        number = int(raw)
    elif isinstance(raw, int):
        number = raw
    else:
        raise ValueError(f"{what} must be a decimal string")
    low, high = (-2**63, 2**63) if signed else (0, 2**64)
    if not low <= number < high:
        raise ValueError(f"{what} is out of range")
    return number


def value_from_json(obj: Any) -> Any:
    """Decode a TS ``EditValue`` JSON object into Python wrapper values."""
    if not isinstance(obj, dict) or not isinstance(obj.get("kind"), str):
        raise ValueError(f"edit value must be an object with a kind, got {obj!r}")
    kind = obj["kind"]
    allowed = {
        "omitted": set(), "derived": set(), "integer": {"value"}, "real32": {"value"},
        "real64": {"value"}, "boolean": {"value"}, "logical": {"value"}, "string": {"value"},
        "enumeration": {"value"}, "binary": {"bytes", "bitLength"}, "ref": {"expressID"},
        "typed": {"name", "value"}, "list": {"values"},
    }.get(kind)
    if allowed is None:
        raise ValueError(f"unknown edit value kind {kind!r}")
    extra = set(obj) - allowed - {"kind"}
    missing = allowed - set(obj)
    if extra or missing:
        raise ValueError(f"edit value {kind!r} fields: missing {sorted(missing)}, unexpected {sorted(extra)}")
    if kind == "omitted":
        return None
    if kind == "derived":
        return DERIVED
    if kind == "integer":
        return _u64_field(obj["value"], "integer value", signed=True)
    if kind in ("real32", "real64"):
        raw = obj["value"]
        if isinstance(raw, bool) or not isinstance(raw, (int, float)):
            raise ValueError(f"{kind} value must be a number")
        return Real32(float(raw)) if kind == "real32" else float(raw)
    if kind == "boolean":
        if not isinstance(obj["value"], bool):
            raise ValueError("boolean value must be true or false")
        return obj["value"]
    if kind == "logical":
        return Logical(obj["value"])
    if kind in ("string", "enumeration"):
        if not isinstance(obj["value"], str):
            raise ValueError(f"{kind} value must be a string")
        return obj["value"] if kind == "string" else Enumeration(obj["value"])
    if kind == "binary":
        data = obj["bytes"]
        if not isinstance(data, list) or any(isinstance(b, bool) or not isinstance(b, int) or not 0 <= b <= 255 for b in data):
            raise ValueError("binary bytes must be an array of integers 0..255")
        return BinaryValue(bytes(data), _u64_field(obj["bitLength"], "bitLength"))
    if kind == "ref":
        return Ref(_u64_field(obj["expressID"], "expressID"))
    if kind == "typed":
        if not isinstance(obj["name"], str):
            raise ValueError("typed name must be a string")
        return TypedValue(obj["name"], (value_from_json(obj["value"]),))
    values = obj["values"]
    if not isinstance(values, list):
        raise ValueError("list values must be an array")
    return [value_from_json(item) for item in values]


def value_to_json(value: Any) -> dict:
    """Encode a Python edit value as a TS ``EditValue`` JSON object."""
    if value is None or value is OMITTED:
        return {"kind": "omitted"}
    if value is DERIVED:
        return {"kind": "derived"}
    if isinstance(value, dict):
        return value_to_json(value_from_json(value))
    if isinstance(value, bool):
        return {"kind": "boolean", "value": value}
    if isinstance(value, Logical):
        return {"kind": "logical", "value": value.value}
    if isinstance(value, Real32):
        return {"kind": "real32", "value": _finite(value.value)}
    if isinstance(value, Ref):
        return {"kind": "ref", "expressID": str(value.express_id)}
    if isinstance(value, Entity):
        return {"kind": "ref", "expressID": str(value.id)}
    if isinstance(value, Enumeration):
        return {"kind": "enumeration", "value": value.value}
    if isinstance(value, str):
        return {"kind": "string", "value": value}
    if isinstance(value, TypedValue):
        inner = value.values
        if isinstance(inner, tuple):
            if len(inner) != 1:
                raise ValueError("an edit TypedValue wraps exactly one value")
            inner = inner[0]
        return {"kind": "typed", "name": value.type_name, "value": value_to_json(inner)}
    if isinstance(value, BinaryValue):
        return {"kind": "binary", "bytes": list(bytes(value.data)), "bitLength": str(value.bit_length)}
    if isinstance(value, (list, tuple)):
        return {"kind": "list", "values": [value_to_json(item) for item in value]}
    kind = _numpy_kind(value)
    if kind == _REAL32:
        return {"kind": "real32", "value": _finite(value)}
    if kind == _BOOLEAN:
        return {"kind": "boolean", "value": bool(value)}
    if kind == _INTEGER or (kind is None and isinstance(value, Integral)):
        number = int(value)
        if not -2**63 <= number < 2**63:
            raise ValueError("edit integers must fit in a signed 64-bit integer")
        return {"kind": "integer", "value": str(number)}
    if isinstance(value, Real):
        return {"kind": "real64", "value": _finite(value)}
    raise TypeError(f"cannot encode {type(value).__name__} as an edit value")
