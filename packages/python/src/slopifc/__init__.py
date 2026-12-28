"""Python ctypes binding for the slopifc C ABI.

Entities are views into the owning File. Build the platform library with `zig build python`.
"""

from __future__ import annotations

import ctypes
import builtins
import functools
import json
import math
import os
import platform
import stat
import struct
from array import array
from dataclasses import dataclass
from numbers import Integral, Real
from types import MappingProxyType
from typing import TYPE_CHECKING, Iterator, List, Mapping, Optional, Union

if TYPE_CHECKING:
    import numpy

__version__ = "0.3.0"
__all__ = [
    "BrepEncoding",
    "BrepItemKind",
    "IfcProfileKind",
    "IfcSweepKind",
    "IfcProductKind",
    "BrepSurfaceKind",
    "BrepCurveKind",
    "AnalyticBrepColumns",
    "PlacementFrameColumns",
    "SweptSolidColumns",
    "PortColumns", "PortIds",
    "ProductColumns",
    "MappedItemColumns",
    "InvalidTopologyError",
    "InvalidBrepGeometryError",
    "BrepEncodingUnavailableError",
    "open",
    "open_bytes",
    "File",
    "Entity",
    "IfcFile",
    "TypedValue",
    "BinaryValue",
    "Geometry",
    "BodyTable",
    "GeometryOptions",
    "GeometryBatchOptions",
    "GeometryFrames",
    "GeometryIterator",
    "CurveQuality",
    "GeometryError",
    "Clash",
    "ClashElement",
    "ClashReport",
    "Mesh",
    "ProductCounts",
    "IfcReader",
    "EditableFile",
    "EditableView",
    "ViewStamp",
    "Comparison",
    "compare",
    "EditEntity",
    "Transaction",
    "CancellationToken",
    "open_for_edit",
    "open_for_edit_bytes",
    "create",
    "ifc_enumeration_values",
    "ifc_entity_info",
    "ifc_attributes",
    "IfcAggregateInfo",
    "IfcAttributeInfo",
    "IfcEntityInfo",
    "generate_global_id",
    "edit_features",
    "Ref",
    "Enumeration",
    "Logical",
    "Real32",
    "DERIVED",
    "MutationResult",
    "BimResult",
    "NamedEditResult",
    "BufferedSave",
    "SaveReceipt",
    "PathPublication",
    "IfcEditError",
    "StaleRevisionError",
    "ReferencedEntityError",
    "UnsupportedOperationError",
    "ClosedModelError",
    "TransactionAbortedError",
    "ExternalOutcomeUnknownError",
    "IfcEditCancelledError",
    "__version__",
]


try:
    import numpy as _NUMPY
except ImportError:
    _NUMPY = None  # type: ignore[assignment]


def _find_library() -> str:
    """Locate the current platform's native library."""
    here = os.path.dirname(os.path.abspath(__file__))
    suffix = {
        "Linux": ".so",
        "Darwin": ".dylib",
        "Windows": ".dll",
    }.get(platform.system())
    if suffix is None:
        raise ImportError(f"slopifc does not support {platform.system() or 'this platform'}")
    library_name = f"_slopifc_core{suffix}"
    # packages/python/src/slopifc -> repo root is four levels up
    repo_root = os.path.join(here, "..", "..", "..", "..")
    candidates = [
        os.path.join(here, library_name),
        os.path.join(repo_root, "zig-out", "lib", library_name),
    ]
    for path in candidates:
        if os.path.isfile(path):
            return os.path.normpath(path)
    searched = "\n  ".join(os.path.normpath(c) for c in candidates)
    raise ImportError(
        f"{library_name} not found. Build it first with `zig build python`.\n"
        f"Searched:\n  {searched}"
    )


_lib = ctypes.CDLL(_find_library())
# The same library for calls that take about a microsecond and never wait. They
# keep the GIL: giving it up costs more than the call, and with another busy
# thread a read would wait for up to 5 ms to get it back.
_short = ctypes.PyDLL(_lib._name, handle=_lib._handle)

_c_void = ctypes.c_void_p
_c_u64 = ctypes.c_uint64
_c_u8 = ctypes.c_uint8
_c_charptr = ctypes.c_char_p

_OWNED_FILE = 1
_OWNED_SOURCE = 2
_OWNED_SEMANTIC_CONTEXT = 3
_OWNED_GEOMETRY_ITERATOR = 4
_OWNED_SEMANTIC_RESULT = 5
_OWNED_GEOMETRY_BATCH = 6
_OWNED_GEOMETRY_REPORT = 7
_OWNED_STRING = 8
_OWNED_GEOMETRY_SNAPSHOT = 9
_OWNED_ANALYTIC_CONTEXT = 10
_OWNED_ANALYTIC_RESULT = 11
# ABI v6 snapshots the complete native last-error buffer, including its NUL.
_ERROR_SNAPSHOT_CAPACITY = 1024
# Returned in place of a count by slopifc_file_query_type_ids.
_QUERY_UNSUPPORTED_SCHEMA = 2**64 - 1


class _ValueDescriptor(ctypes.Structure):
    _fields_ = [
        ("kind", _c_u8),
        ("reserved", _c_u8 * 7),
        ("child_count", _c_u64),
        ("integer", ctypes.c_int64),
        ("real", ctypes.c_double),
        ("text_ptr", ctypes.POINTER(ctypes.c_char)),
        ("text_len", ctypes.c_size_t),
        ("ref_id", _c_u64),
        ("binary_ptr", _c_void),
        ("binary_len", ctypes.c_size_t),
        ("bit_length", _c_u64),
    ]


class _NumericShape(ctypes.Structure):
    _fields_ = [("rows", _c_u64), ("columns", _c_u64), ("kind", _c_u8), ("reserved", _c_u8 * 7)]


def _configure() -> None:
    L = _lib
    L.slopifc_c_abi_version.restype = ctypes.c_uint32
    if L.slopifc_c_abi_version() != 8:
        raise ImportError("slopifc native library has an incompatible C ABI version")
    L.slopifc_version.restype = _c_charptr
    L.slopifc_last_error.restype = _c_charptr

    holder, ids = ctypes.POINTER(_c_void), ctypes.POINTER(_c_u64)
    value, status = ctypes.POINTER(_ValueDescriptor), ctypes.c_uint32
    error = [ctypes.POINTER(ctypes.c_char), ctypes.c_size_t]
    for name, arguments, result in (
        ("source_alloc", [ctypes.c_size_t, holder], None),
        ("open_owned_source", [holder, ctypes.c_size_t, holder], None),
        ("python_close_owned", [holder, ctypes.c_uint32, ctypes.c_size_t], None),
        ("semantic_context_create", [_c_void, _c_void, holder], status),
        ("semantic_query", [_c_void, ids, _c_u64, ctypes.c_uint32, holder], status),
        ("semantic_json", [_c_void, holder, ids], status),
        ("analytic_context_create", [_c_void, holder], status),
        ("analytic_query", [_c_void, ids, _c_u64, ctypes.c_uint32, _c_void, holder], status),
        ("analytic_json", [_c_void, holder, ids], status),
        ("python_file_validate_json_with_error",
         [_c_void, ctypes.c_uint32, _c_u64, ctypes.c_uint32, *error, holder], None),
        ("python_file_georeferencing_json_with_error", [_c_void, *error, holder], None),
        ("file_by_guid", [_c_void, _c_charptr], _c_u64),
        ("file_query_type_ids", [_c_void, _c_charptr, ctypes.c_bool, _c_void, ctypes.c_size_t], _c_u64),
        ("entity_query_numeric",
         [_c_void, _c_u64, ids, ctypes.c_size_t, _c_void, ctypes.c_size_t, ctypes.POINTER(_NumericShape)], _c_u8),
    ):
        function = getattr(L, "slopifc_" + name)
        function.argtypes, function.restype = arguments, result

    for name, arguments, result in (
        ("file_count", [_c_void], _c_u64),
        ("python_file_schema", [_c_void, holder], None),
        ("python_file_schema_bytes", [_c_void, ctypes.POINTER(ctypes.c_size_t)], _c_void),
        ("file_by_id", [_c_void, _c_u64], _c_u64),
        ("file_entity_ids", [_c_void, _c_u64, ids, ctypes.c_size_t], ctypes.c_size_t),
        ("python_is_entity_type", [_c_charptr], ctypes.c_bool),
        ("python_entity_type", [_c_void, _c_u64], _c_charptr),
        ("entity_is_a", [_c_void, _c_u64, _c_charptr], ctypes.c_bool),
        ("entity_get_attr_count", [_c_void, _c_u64], _c_u64),
        ("python_entity_get_attr_name", [_c_void, _c_u64, _c_u64, holder], None),
        ("python_text", [_c_void, _c_u64, _c_charptr, _c_u64], _c_charptr),
        ("python_query_named_value", [_c_void, _c_u64, _c_charptr, value], ctypes.c_int32),
        ("entity_query_value", [_c_void, _c_u64, ids, ctypes.c_size_t, value], _c_u8),
        ("entity_query_children",
         [_c_void, _c_u64, ids, ctypes.c_size_t, _c_u64, value, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)],
         _c_u8),
    ):
        function = getattr(_short, "slopifc_" + name)
        function.argtypes, function.restype = arguments, result


_configure()


class _NativeOwner:
    """Retain a native output holder until native code has consumed it."""

    __slots__ = ("pointer", "kind", "size", "borrows")

    def __init__(self, kind: int, size: int = 0, borrows=None):
        self.pointer = _c_void()
        self.kind = kind
        self.size = size
        # Keeps the file open while this is in use. A garbage cycle may free the
        # file first; closing a query context does not read it.
        self.borrows = borrows

    def close(self):
        _lib.slopifc_python_close_owned(ctypes.byref(self.pointer), self.kind, self.size)

    def __del__(self):
        try:
            if getattr(self, "pointer", None):
                self.close()
        finally:
            # A signal before the native call leaves the holder populated.
            if getattr(self, "pointer", None):
                self.close()


class _FileOwner(ctypes.c_void_p):
    """The native file. It is freed with the last reference to it, or first of all
    when that reference is part of a garbage cycle: Python finalizes every object
    of a cycle before it clears any reference. Views then hold a null pointer.

    ``File._handle`` is a view that keeps this object alive. A reader passes the
    view to native code, so a file closed on another thread stays valid until
    that call returns. Reads need no lock and ``File.close()`` never waits.
    """

    # Open native geometry iterators. Their threads read the file between pulls, so
    # they close before it.
    iterators: Mapping = {}

    def _free(self):
        for iterator in self.iterators.values():
            _lib.slopifc_python_close_owned(ctypes.byref(iterator), _OWNED_GEOMETRY_ITERATOR, 0)
        _lib.slopifc_python_close_owned(ctypes.byref(self), _OWNED_FILE, 0)

    def __del__(self):
        try:
            self._free()
        finally:
            # A signal before a native call leaves its holder populated.
            if self:
                self._free()


_OMITTED = 0
_DERIVED = 1
_INTEGER = 2
_REAL = 3
_STRING = 4
_ENUM = 5
_REF = 6
_LIST = 7
_TYPED_WRAPPER = 8
_BINARY = 9

# STEP writes BOOLEAN and LOGICAL values like enumeration items. No enumeration
# of a supported schema has an item with one of these names.
_LOGICAL = {"T": True, "F": False, "U": "UNKNOWN"}


_TYPED_TAG_BOOL = 0
_TYPED_TAG_NUM = 1
_TYPED_TAG_SEQ = 2
_TYPED_TAG_OTHER = 3
_TYPED_TAG_NAN = 4
_PACK_F32 = struct.Struct("<f").pack
_UNPACK_F32 = struct.Struct("<f").unpack
_UNPACK_U32 = struct.Struct("<I").unpack


def _f32_roundtrip_float(value):
    """Canonical Python float produced by STEP f32 serialization of ``value``.

    Mirrors ``real.encode(f32, ...)`` (Ryu shortest decimal with the single
    binary64 double-rounding exception ``0x15ae43fd``) without raising on
    out-of-range values during ``__eq__`` / ``__hash__``.
    """
    try:
        num = float(value)
    except OverflowError:
        return int(value) if isinstance(value, Integral) and not isinstance(value, bool) else value
    except (TypeError, ValueError):
        return value
    if not math.isfinite(num) or num == 0.0:
        return num
    try:
        raw = _PACK_F32(num)
    except OverflowError:
        return num
    bits = _UNPACK_U32(raw)[0]
    mag = bits & 0x7FFF_FFFF
    if mag == 0:
        return -0.0 if (bits >> 31) else 0.0
    f32 = _UNPACK_F32(raw)[0]
    abs_f32 = abs(f32)
    if 1.0 <= abs_f32 < 1_000_000.0 and f32.is_integer():
        return f32
    if mag == 0x15AE43FD:
        for digits in range(1, 10):
            candidate = float(f"{f32:.{digits}g}")
            try:
                if _PACK_F32(candidate) == raw:
                    return candidate
            except OverflowError:
                continue
        return f32
    neg = (bits >> 31) != 0
    ieee_exp = (bits >> 23) & 0xFF
    ieee_mant = bits & 0x7F_FFFF
    if ieee_exp == 0:
        e2 = 1 - 127 - 23 - 2
        m2 = ieee_mant
    else:
        e2 = ieee_exp - 127 - 23 - 2
        m2 = (1 << 23) | ieee_mant
    accept_bounds = (m2 & 1) == 0
    mv = 4 * m2
    mm_shift = 1 if (ieee_mant != 0 or ieee_exp == 0) else 0
    if e2 >= 0:
        vr = mv << e2
        vp = (mv + 2) << e2
        vm = (mv - 1 - mm_shift) << e2
        e10 = 0
    else:
        p5 = 5 ** (-e2)
        vr = mv * p5
        vp = (mv + 2) * p5
        vm = (mv - 1 - mm_shift) * p5
        e10 = e2
    if not accept_bounds:
        vp -= 1
    vm_tz = accept_bounds
    vr_tz = True
    last_digit = 0
    while True:
        vp10 = vp // 10
        vm10 = vm // 10
        if vp10 <= vm10:
            break
        vm_tz = vm_tz and (vm % 10 == 0)
        vr_tz = vr_tz and (last_digit == 0)
        vr, last_digit = divmod(vr, 10)
        vp = vp10
        vm = vm10
        e10 += 1
    if vm_tz:
        while vm % 10 == 0:
            vr_tz = vr_tz and (last_digit == 0)
            vr, last_digit = divmod(vr, 10)
            vp //= 10
            vm //= 10
            e10 += 1
    if vr_tz and last_digit == 5 and (vr & 1) == 0:
        last_digit = 4
    mant = vr + (1 if ((vr == vm and (not accept_bounds or not vm_tz)) or last_digit >= 5) else 0)
    while mant and mant % 10 == 0:
        mant //= 10
        e10 += 1
    return float(f"{'-' if neg else ''}{mant}e{e10}")


def _num_key(num, *, for_hash: bool):
    if isinstance(num, float) and math.isnan(num):
        return (_TYPED_TAG_NAN,) if for_hash else (_TYPED_TAG_NUM, float("nan"))
    return (_TYPED_TAG_NUM, num)


def _typed_value_key(value, *, for_hash: bool, is_logical: bool):
    """Canonical comparison/hash key for an item inside ``TypedValue.values``.

    Canonicalizes non-bool numeric scalars (including NumPy scalars) to plain
    Python ``int`` / ``float``, quantizes ``Real32`` and ``numpy.float32`` to
    their STEP f32 round-trip float, stabilizes ``NaN`` hashing, separates
    booleans from numbers, aligns ``Logical`` with read-back values on
    ``IfcLogical``, and compares ``list`` and ``tuple`` aggregates structurally
    while keeping lists unhashable.
    """
    t = type(value)
    if t is bool:
        return (_TYPED_TAG_BOOL, value)
    if t is int:
        return (_TYPED_TAG_NUM, value)
    if t is float:
        return _num_key(value, for_hash=for_hash)
    if t is str or value is None:
        return (_TYPED_TAG_OTHER, value)
    if t is tuple:
        return (_TYPED_TAG_SEQ, tuple(_typed_value_key(item, for_hash=for_hash, is_logical=False) for item in value))
    if t is list:
        if for_hash:
            raise TypeError("unhashable type: 'list'")
        return (_TYPED_TAG_SEQ, tuple(_typed_value_key(item, for_hash=False, is_logical=False) for item in value))
    if is_logical and isinstance(value, Logical):
        if value.value == "unknown":
            return (_TYPED_TAG_OTHER, "UNKNOWN")
        return (_TYPED_TAG_BOOL, value.value)
    if isinstance(value, Real32):
        return _num_key(_f32_roundtrip_float(value.value), for_hash=for_hash)
    if _NUMPY is not None:
        if isinstance(value, _NUMPY.bool_):
            return (_TYPED_TAG_BOOL, bool(value))
        if isinstance(value, _NUMPY.float32):
            return _num_key(_f32_roundtrip_float(value), for_hash=for_hash)
    if isinstance(value, bool):
        return (_TYPED_TAG_BOOL, bool(value))
    if isinstance(value, Integral):
        return (_TYPED_TAG_NUM, int(value))
    if isinstance(value, Real):
        try:
            num = float(value)
        except OverflowError:
            num = value
        return _num_key(num, for_hash=for_hash)
    if isinstance(value, tuple):
        return (_TYPED_TAG_SEQ, tuple(_typed_value_key(item, for_hash=for_hash, is_logical=False) for item in value))
    if isinstance(value, list):
        if for_hash:
            raise TypeError("unhashable type: 'list'")
        return (_TYPED_TAG_SEQ, tuple(_typed_value_key(item, for_hash=False, is_logical=False) for item in value))
    return (_TYPED_TAG_OTHER, value)


@dataclass(frozen=True, eq=False)
class TypedValue:
    """An EXPRESS typed wrapper such as ``IFCLENGTHMEASURE(2.5)``."""

    type_name: str
    values: tuple

    def __post_init__(self):
        if not isinstance(self.values, tuple):
            object.__setattr__(self, "values", (self.values,))

    def __eq__(self, other) -> bool:
        if not isinstance(other, TypedValue):
            return NotImplemented
        left = self.type_name.upper() if isinstance(self.type_name, str) else self.type_name
        right = other.type_name.upper() if isinstance(other.type_name, str) else other.type_name
        if left != right or len(self.values) != len(other.values):
            return False
        is_logical = left == "IFCLOGICAL"
        return (
            tuple(_typed_value_key(item, for_hash=False, is_logical=is_logical) for item in self.values)
            == tuple(_typed_value_key(item, for_hash=False, is_logical=is_logical) for item in other.values)
        )

    def __hash__(self) -> int:
        name = self.type_name.upper() if isinstance(self.type_name, str) else self.type_name
        is_logical = name == "IFCLOGICAL"
        key = tuple(_typed_value_key(item, for_hash=True, is_logical=is_logical) for item in self.values)
        return hash(("TypedValue", name, key))


@dataclass(frozen=True)
class BinaryValue:
    """An immutable STEP BINARY value and its significant bit length."""

    data: bytes
    bit_length: int


def _take_string(function, *args, _allow_null=False) -> Optional[str]:
    owner = _NativeOwner(_OWNED_STRING)
    try:
        function(*args, ctypes.byref(owner.pointer))
        if not owner.pointer:
            if _allow_null:
                return None
            raise MemoryError("native string allocation failed")
        return ctypes.string_at(owner.pointer).decode("utf-8", "surrogateescape")
    finally:
        # Equivalent to owner.close(): this holder always owns a string.
        _lib.slopifc_python_close_owned(ctypes.byref(owner.pointer), _OWNED_STRING, 0)


def _last_error() -> str:
    raw = _lib.slopifc_last_error()
    if not raw:
        return ""
    return ctypes.cast(raw, _c_charptr).value.decode("utf-8", "replace")


def _check_query(status: int) -> None:
    if status:
        message = _last_error()
        raise MemoryError(message) if status == 5 else RuntimeError(message)


@functools.lru_cache(maxsize=64)
def _encode_type_name(type_name: str) -> bytes:
    if not isinstance(type_name, str):
        raise TypeError(f"type_name must be a string, not {type_name!r}")
    if "\0" in type_name:
        raise ValueError("type_name must not contain NUL")
    return type_name.encode("utf-8")


@functools.lru_cache(maxsize=64)
def _encode_value_path(path: tuple[int, ...]):
    # Native queries only read these buffers; common attribute paths can be
    # shared across files and threads without allocating a ctypes array again.
    return (_c_u64 * len(path))(*path)


def _encode_guid(guid: str) -> Optional[bytes]:
    """The bytes to look up, or None for text that no file can hold."""
    if not isinstance(guid, str):
        raise TypeError(f"guid must be a string, not {guid!r}")
    if "\0" in guid:
        raise ValueError("guid must not contain NUL")
    try:
        return guid.encode("utf-8", "surrogateescape")
    except UnicodeEncodeError:
        return None


def _id(model, value) -> int:
    """An Express ID argument of any call on ``model``.

    Takes an entity of that model, a Ref, an integer, or a decimal string
    from a JSON report. ctypes would silently reduce other integers modulo
    2**64 and select a different entity.
    """
    if type(value) is not int:
        if isinstance(value, Entity):
            if value._file is not model:
                raise ValueError(f"#{value._id} is an entity of another file")
            return value._id
        if isinstance(value, Ref):
            value = value.express_id
        if isinstance(value, bool) or not isinstance(value, (Integral, str)):
            raise TypeError(f"not an entity or unsigned 64-bit Express ID: {value!r}")
        if isinstance(value, str) and not (value.isascii() and value.isdigit() and len(value) <= 20):
            raise ValueError(f"not an entity or unsigned 64-bit Express ID: {value!r}")
        value = int(value)
    if not 0 <= value < 2**64:
        raise ValueError(f"not an entity or unsigned 64-bit Express ID: {value!r}")
    return value


def _id_array(model, values):
    """One ID or many as a ctypes array; see ``_id``."""
    if isinstance(values, (Entity, Ref, Integral, str)):
        values = (values,)
    elif _NUMPY is not None and isinstance(values, _NUMPY.ndarray):
        values = values.tolist()
    # Most are plain integers, and one table call may take a million of them.
    ids = [value if type(value) is int and 0 <= value < 2**64 else _id(model, value) for value in values]
    return (_c_u64 * len(ids)).from_buffer(array("Q", ids))


@functools.lru_cache(maxsize=64)
def _is_entity_type(type_name: str) -> bool:
    return bool(_short.slopifc_python_is_entity_type(_encode_type_name(type_name)))


def _require_entity_type(type_name: str) -> None:
    if not _is_entity_type(type_name):
        raise ValueError(f"unknown IFC entity type {type_name!r}")


from .clash import Clash, ClashElement, ClashReport, detect_clashes as _detect_clashes


class File:
    """A parsed IFC file.

    Reads need no lock and may run on several threads. After :meth:`close`,
    every read of the file or of its entities raises ``RuntimeError``.
    """

    __slots__ = ("_handle", "_attribute_names", "_lock", "_semantics", "_iterators")

    def __init__(self, owner: _FileOwner):
        from ._cleanup import ModelLock
        # An exact c_void_p costs half as much per call as a subclass of it.
        self._handle = _c_void.from_buffer(owner)
        self._iterators = owner.iterators = {}
        # Serializes geometry preparation and use of the semantic context.
        self._lock = ModelLock()
        self._semantics = None
        # File scope isolates schemas and releases cached metadata with the file.
        # Actual arity matters for permissively parsed short/extension records.
        self._attribute_names: dict[tuple[str, int], Mapping[str, int]] = {}

    def close(self) -> None:
        """Close the file. Running reads and geometry iterators retain its native storage."""
        self._handle = None
        self._semantics = None

    def _open(self):
        handle = self._handle
        if not handle:  # None after close(), null once a garbage cycle freed the file
            raise RuntimeError("file is closed")
        return handle

    detect_clashes = _detect_clashes

    def prepare_geometry(self, options: GeometryOptions | None = None, *, copy: bool = True,
                         workers: int | None = None, implicit_instancing: bool = False) -> Geometry:
        """Return geometry in metres; copy=False retains read-only native arrays.

        workers=None picks the number of threads; the result is the same for any."""
        from .geometry import prepare_geometry
        return prepare_geometry(self, options, copy=copy, workers=workers,
                                implicit_instancing=implicit_instancing)

    def prepare_geometry_frames(self, options: GeometryOptions | None = None, *,
                                batches: GeometryBatchOptions | None = None, copy: bool = True,
                                workers: int | None = None) -> GeometryFrames:
        """Collect all iterator batches with their own origins. Retains the entire result."""
        with self.iter_geometry(options, batches=batches, copy=copy, workers=workers) as iterator:
            frames = tuple(iterator)
            return GeometryFrames(frames, iterator.products, iterator.report)

    def iter_geometry(self, options: GeometryOptions | None = None, *, batches=None, copy: bool = True,
                      workers: int | None = None):
        """Pull owned geometry batches; use as a context manager to release early."""
        from .geometry_batches import GeometryIterator
        return GeometryIterator(self, options, batches, copy=copy, workers=workers)

    def _report(self, function, *args) -> dict:
        error = ctypes.create_string_buffer(_ERROR_SNAPSHOT_CAPACITY)
        value = _take_string(function, self._open(), *args, error, len(error), _allow_null=True)
        if value is None:
            message = error.value.decode("utf-8", "replace")
            raise MemoryError(message) if message == "OutOfMemory" else RuntimeError(message)
        return json.loads(value)

    def validate(self, *, max_diagnostics: int = 1000, work_budget: int | None = None) -> dict:
        """Return owned partial instance-validation JSON as a dict.

        Inspect phase/verdict: returning a report does not establish conformance.
        This does not recheck STEP syntax. IDs remain decimal strings. The optional
        budget counts indexed/validated records; zero stops immediately.
        """
        for name, value, limit in (("max_diagnostics", max_diagnostics, 2**32),
                                   ("work_budget", work_budget, 2**64)):
            if value is None and name == "work_budget":
                continue
            if isinstance(value, bool) or not isinstance(value, int) or not 0 <= value < limit:
                raise ValueError(f"{name} must be an unsigned {32 if name == 'max_diagnostics' else 64}-bit integer")
        return self._report(_lib.slopifc_python_file_validate_json_with_error,
                            max_diagnostics, work_budget or 0, int(work_budget is not None))

    def query_semantics(self, express_ids, *, include_type: bool = True) -> dict:
        """Return owned authored properties, quantities, materials and units.

        Empty IDs select none; duplicate IDs keep their first position. Values
        retain type/provenance without unit conversion or effective-value merging.
        IDs and signed integer values are decimal strings in the returned dict.
        """
        if not isinstance(include_type, bool):
            raise ValueError("include_type must be boolean")
        handle = self._open()
        ids = _id_array(self, express_ids)
        with self._lock:
            context = self._semantics
            if context is None:
                context = _NativeOwner(_OWNED_SEMANTIC_CONTEXT, borrows=handle)
                _check_query(_lib.slopifc_semantic_context_create(handle, None, ctypes.byref(context.pointer)))
                self._semantics = context
                if self._handle is None:  # closed meanwhile: do not retain the file
                    self._semantics = None
            result = _NativeOwner(_OWNED_SEMANTIC_RESULT)
            try:
                _check_query(_lib.slopifc_semantic_query(
                    context.pointer, ids, len(ids), int(include_type), ctypes.byref(result.pointer)))
                pointer, length = _c_void(), _c_u64()
                _check_query(_lib.slopifc_semantic_json(result.pointer, ctypes.byref(pointer), ctypes.byref(length)))
                return json.loads(ctypes.string_at(pointer, length.value))
            finally:
                result.close()

    def psets(self, type_or_ids=None, *, include_type: bool = True) -> dict:
        """Return ``{express_id: {set name: {property name: value}}}``.

        ``type_or_ids`` is a type name (with subtypes), Express IDs or entities;
        by default every IfcProduct. The inner dicts follow IfcOpenShell's
        ``get_psets``: values of the type come first and the product's own
        replace them, and ``"id"`` is the set's ID.
        Use :meth:`query_semantics` for units, measure types and provenance.
        """
        from .tables import psets
        return psets(self, type_or_ids, include_type=include_type)

    def table(self, type_or_ids, columns) -> dict:
        """Return one list per column, plus ``"id"``, for many entities.

        ``type_or_ids`` is a type name (with subtypes), Express IDs or entities.
        Columns are attribute names, positions or ``"type"``. A value is None
        when the entity has no such attribute; a reference is an Express ID.
        """
        from .tables import table
        return table(self, type_or_ids, columns)

    def query_analytic(self, express_ids, *, kinds=None) -> dict:
        """Return owned exact geometry in IFC world metres, without tessellation.

        Kinds default to all. Empty kinds selects none. Authored and derived
        candidates remain separate; inspect status, reference and uncut fields.
        """
        names = ("axis", "outline", "prism", "placement", "box", "grid_axis")
        mask = 63 if kinds is None else 0
        if kinds is not None:
            if isinstance(kinds, (str, bytes)):
                raise ValueError("kinds must be a collection of analytic kind names")
            for kind in kinds:
                if kind not in names:
                    raise ValueError(f"unknown analytic kind: {kind!r}")
                mask |= 1 << names.index(kind)
        handle = self._open()
        ids = _id_array(self, express_ids)
        context = _NativeOwner(_OWNED_ANALYTIC_CONTEXT, borrows=handle)
        result = _NativeOwner(_OWNED_ANALYTIC_RESULT)
        try:
            status = _lib.slopifc_analytic_context_create(handle, ctypes.byref(context.pointer))
            if status == 3:  # The file cannot be drawn: as from prepare_geometry.
                raise ValueError(_last_error())
            _check_query(status)
            _check_query(_lib.slopifc_analytic_query(context.pointer, ids, len(ids), mask, None, ctypes.byref(result.pointer)))
            pointer, length = _c_void(), _c_u64()
            _check_query(_lib.slopifc_analytic_json(result.pointer, ctypes.byref(pointer), ctypes.byref(length)))
            return json.loads(ctypes.string_at(pointer, length.value))
        finally:
            try:
                result.close()
            finally:
                context.close()

    def get_georeferencing(self) -> dict:
        """Return owned map metadata without changing geometry coordinates.

        Check each operation's status. Matrices are column-major f64, produce
        target MapUnit coordinates, and remove the context WCS. IDs are strings.
        """
        return self._report(_lib.slopifc_python_file_georeferencing_json_with_error)

    def __enter__(self) -> "File":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    @property
    def schema(self) -> str:
        handle = self._open()
        length = ctypes.c_size_t(0)
        ptr = _short.slopifc_python_file_schema_bytes(handle, ctypes.byref(length))
        if not ptr or length.value == 0:
            return ""
        return ctypes.string_at(ptr, length.value).decode("utf-8", "surrogateescape")

    @property
    def schema_name(self) -> str:
        return self.schema

    def __len__(self) -> int:
        return _short.slopifc_file_count(self._open())

    def __iter__(self) -> Iterator["Entity"]:
        # Bounded copies amortize ctypes transitions without retaining the
        # file, or allocating an ID array for the entire model.
        ids = (_c_u64 * 1024)()
        offset = 0
        while True:
            count = _short.slopifc_file_entity_ids(self._open(), offset, ids, len(ids))
            if not count:
                return
            for entity_id in ids[:count]:
                if entity_id:
                    yield Entity(self, entity_id)
                    if not self._handle:
                        self._open()
            offset += count

    def __contains__(self, item) -> bool:
        handle = self._open()
        try:
            return _short.slopifc_file_by_id(handle, _id(self, item)) != 0
        except (TypeError, ValueError):
            return False

    def by_id(self, id: Union[int, "Entity", "Ref"]) -> "Entity":
        id = _id(self, id)
        if not _short.slopifc_file_by_id(self._handle, id):
            self._open()
            raise KeyError(f"no entity with id #{id}")
        return Entity(self, id)

    def by_type(self, type_name: str, include_subtypes: bool = True) -> List["Entity"]:
        """Return entities of a type in ID order; see :meth:`fast_by_type_ids`."""
        ids = self.fast_by_type_ids(
            type_name, include_subtypes=include_subtypes
        )
        if _NUMPY is not None:
            # NumPy converts the whole buffer to Python ints in C, avoiding a
            # temporary NumPy scalar and a Python int() call for every entity.
            ids = ids.tolist()
        return [Entity(self, entity_id) for entity_id in ids]

    def by_guid(self, guid: str) -> Optional["Entity"]:
        handle = self._open()
        data = _encode_guid(guid)
        # The first lookup in a file builds its GlobalId map, which takes a while.
        found = data is not None and _lib.slopifc_file_by_guid(handle, data)
        if found:
            return Entity(self, found)
        if data is not None and (failure := _last_error()):
            raise MemoryError(failure)
        return None

    def fast_by_type_ids(
        self, type_name: str, include_subtypes: bool = True
    ) -> Union[List[int], "numpy.ndarray"]:
        """Return ordered IDs for a type, including descendants by default.

        Raises ``ValueError`` for a name that no supported schema has, and when
        descendants are requested and the file's schema has no generated tables.
        Exact types can always be queried in such a file.
        """
        key = _encode_type_name(type_name)
        query, handle = _lib.slopifc_file_query_type_ids, self._open()
        required = query(handle, key, include_subtypes, None, 0)
        if required == _QUERY_UNSUPPORTED_SCHEMA:
            raise ValueError(
                f"unsupported IFC schema {self.schema!r}: subtypes are unknown; "
                "pass include_subtypes=False to query an exact type"
            )
        if required == 0:
            self._check_type_name(type_name)
            return [] if _NUMPY is None else _NUMPY.array([], dtype=_NUMPY.uint64)

        # NumPy owns the destination, so no temporary ctypes array or copy is
        # needed. The result remains independent of the native File lifetime.
        if _NUMPY is not None:
            result = _NUMPY.empty(required, dtype=_NUMPY.uint64)
            buf = result.ctypes.data_as(ctypes.c_void_p)
        else:
            buf = (_c_u64 * required)()
        if query(handle, key, include_subtypes, buf, required) != required:
            raise RuntimeError("native type query returned an inconsistent count")
        return result if _NUMPY is not None else buf[:]

    def _check_type_name(self, type_name: str) -> None:
        """Raise for a name that no schema has, unless this file's schema has no tables."""
        if not _is_entity_type(type_name) and _lib.slopifc_file_query_type_ids(
                self._open(), _encode_type_name(type_name), True, None, 0) != _QUERY_UNSUPPORTED_SCHEMA:
            _require_entity_type(type_name)

    def __repr__(self) -> str:
        if not self._handle:
            return "<slopifc.File closed>"
        return f"<slopifc.File schema={self.schema!r} instances={len(self)}>"


IfcFile = File


class Entity:
    """A single IFC entity — a view into its owning ``File``.

    Attribute access (``wall.GlobalId``) uses the schema attribute name;
    positional access (``wall[0]``) hits the raw argument list. Values are
    strings, ints, floats, bools, enumeration names, ``None`` for
    omitted/derived, and nested ``Entity`` objects for references.
    Entities are equal when they have the same file and the same ID.
    """

    __slots__ = ("_file", "_id")

    def __init__(self, file: "File", id: int):
        self._file = file
        self._id = id

    def __eq__(self, other) -> bool:
        if not isinstance(other, Entity):
            return NotImplemented
        return self._id == other._id and self._file is other._file

    def __hash__(self) -> int:
        return hash((id(self._file), self._id))

    @property
    def id(self) -> int:
        return self._id

    @property
    def type(self) -> str:
        name = _short.slopifc_python_entity_type(self._file._handle, self._id)
        if name is None:
            raise self._missing()
        return name.decode("utf-8", "surrogateescape")

    def is_a(self, name: Optional[str] = None):
        """Return the concrete type, or test it against a type and its ancestors.

        Raises ``ValueError`` for a name that no supported schema has.
        """
        if name is None:
            return self.type
        if _short.slopifc_entity_is_a(self._file._handle, self._id, _encode_type_name(name)):
            return True
        self._file._open()
        self._file._check_type_name(name)
        return False

    def _missing(self) -> Exception:
        """Why native code found no entity: the file is closed, or has no such ID."""
        self._file._open()
        return KeyError(f"no entity with id #{self._id}")

    def _unreadable(self, status: int) -> Exception:
        """Why native code could not read a value: opening a file does not check them all."""
        return MemoryError() if status == 10 else RuntimeError(f"cannot read {_last_error()}")

    # EditEntity replaces the reads from here to __getattr__; the rest is shared.

    def _shape(self) -> tuple[str, int]:
        """Type name and attribute count, which decide the attribute names."""
        name, count = self.type, _short.slopifc_entity_get_attr_count(self._file._open(), self._id)
        if count == 2**64 - 1:
            raise self._unreadable(9)
        return name, count

    def _attribute_name(self, index: int) -> Optional[str]:
        return _take_string(_short.slopifc_python_entity_get_attr_name, self._file._open(), self._id, index)

    def _value(self, index: int):
        handle, descriptor = self._file._open(), _ValueDescriptor()
        status = _short.slopifc_entity_query_value(
            handle, self._id, _encode_value_path((index,)), 1, descriptor)
        if status == 4:
            raise IndexError(index)
        if status in (9, 10):
            raise self._unreadable(status)
        if status:
            raise self._missing()
        return self._decode_value(handle, descriptor, (index,))

    def _values(self, count: int) -> list:
        return self._children_at_path(self._file._open(), (), count)

    def __getattr__(self, name: str):
        # Most reads are of short text, which one native call can return.
        if name.startswith("_"):
            raise AttributeError(name)
        if "\0" not in name:
            key = name.encode("ascii", "replace")
            text = _short.slopifc_python_text(self._file._handle, self._id, key, 0)
            if text is not None:
                return text.decode("utf-8", "surrogateescape")
            handle, descriptor = self._file._open(), _ValueDescriptor()
            index = _short.slopifc_python_query_named_value(handle, self._id, key, descriptor)
            if index >= 0:
                return self._decode_value(handle, descriptor, (index,))
        return self._named(name)

    def _named(self, name: str):
        """Read by the name map, which also knows some names of schemas without tables."""
        shape = self._shape()
        names = self._name_map(shape)
        if name not in names:
            raise AttributeError(f"{shape[0]}#{self._id} has no attribute {name!r}; known: {sorted(names)}")
        return self._value(names[name])

    def _name_map(self, shape: tuple[str, int]) -> Mapping[str, int]:
        names = self._file._attribute_names.get(shape)
        if names is None:
            found = ((self._attribute_name(index), index) for index in range(shape[1]))
            names = MappingProxyType({name: index for name, index in found if name is not None})
            self._file._attribute_names[shape] = names
        return names

    def _children_at_path(self, handle, path: tuple[int, ...], count: int):
        """Items of a collection, or for an empty path the entity's attributes."""
        if not count:
            return []
        raw_path = _encode_value_path(path) if len(path) == 1 else (_c_u64 * len(path))(*path)
        if path and count >= 16:
            packed = self._numeric_children(handle, raw_path, len(path))
            if packed is not None:
                return packed
        descriptors = (_ValueDescriptor * min(count, 256))()
        written = ctypes.c_size_t()
        result = []
        for start in range(0, count, len(descriptors)):
            status = _short.slopifc_entity_query_children(
                handle, self._id, raw_path, len(path), start,
                descriptors, len(descriptors), ctypes.byref(written),
            )
            if status in (9, 10):
                raise self._unreadable(status)
            if status or written.value != min(len(descriptors), count - start):
                raise RuntimeError(f"native child query failed with status {status} at {path!r}")
            for i in range(written.value):
                descriptor = descriptors[i]
                # Only nested collections need their own path. Scalars can be
                # decoded without allocating a tuple for every list element.
                child_path = path + (start + i,) if descriptor.kind in (_LIST, _TYPED_WRAPPER) else path
                result.append(self._decode_value(handle, descriptor, child_path))
        return result

    def _numeric_children(self, handle, raw_path, path_len):
        shape = _NumericShape()
        query = _lib.slopifc_entity_query_numeric
        status = query(handle, self._id, raw_path, path_len, None, 0, ctypes.byref(shape))
        if status or not shape.kind:
            return None
        count = shape.rows * (shape.columns or 1)
        if _NUMPY is not None:
            values = _NUMPY.empty(count, dtype=_NUMPY.int64 if shape.kind == _INTEGER else _NUMPY.float64)
            output = values.ctypes.data_as(ctypes.c_void_p)
        else:
            values = ((ctypes.c_int64 if shape.kind == _INTEGER else ctypes.c_double) * count)()
            output = values
        status = query(handle, self._id, raw_path, path_len, output, count, ctypes.byref(shape))
        if status:
            raise RuntimeError(f"native numeric query failed with status {status}")
        if _NUMPY is not None:
            return values.reshape((shape.rows, shape.columns)).tolist() if shape.columns else values.tolist()
        flat = list(values)
        return [flat[i:i + shape.columns] for i in range(0, count, shape.columns)] if shape.columns else flat

    def _decode_value(self, handle, descriptor: _ValueDescriptor, path: tuple[int, ...]):
        # Descriptors borrow text from the file, which ``handle`` keeps alive.
        kind = descriptor.kind
        if kind in (_OMITTED, _DERIVED):
            return None
        if kind == _INTEGER:
            return descriptor.integer
        if kind == _REAL:
            return descriptor.real
        if kind == _REF:
            # A dangling reference must not hide its siblings in a list.
            ref_id = descriptor.ref_id
            return Entity(self._file, ref_id) if _short.slopifc_file_by_id(handle, ref_id) else None
        if kind == _LIST:
            return self._children_at_path(handle, path, descriptor.child_count)
        if kind == _BINARY:
            return BinaryValue(
                data=ctypes.string_at(descriptor.binary_ptr, descriptor.binary_len),
                bit_length=descriptor.bit_length,
            )
        size = descriptor.text_len
        text = descriptor.text_ptr[:size].decode("utf-8", "surrogateescape") if size else ""
        if kind == _STRING:
            return text
        if kind == _ENUM:
            return _LOGICAL.get(text, text)
        if kind == _TYPED_WRAPPER:
            values = self._children_at_path(handle, path, descriptor.child_count)
            return TypedValue(type_name=text, values=tuple(values))
        raise RuntimeError(f"native value query returned unknown kind {kind}")

    def get_attr(self, idx: int):
        """Return the typed value of the positional argument at ``idx``."""
        if not 0 <= idx < 2**32:
            raise IndexError(idx)
        return self._value(idx)

    def __getitem__(self, idx: int):
        return self.get_attr(idx)

    def get_info(self, include_identifier: bool = True) -> dict:
        """Return the entity identifier, type, and named attributes."""
        shape = self._shape()
        values = self._values(shape[1])
        info: dict = {"id": self._id, "type": shape[0]} if include_identifier else {}
        for name, index in self._name_map(shape).items():
            info[name] = values[index]
        return info

    def info(self) -> str:
        """Human-readable one-line summary (debug aid)."""
        type_name, count = self._shape()
        return f"#{self._id}={type_name}({count} attrs)"

    def __repr__(self) -> str:
        try:
            what = self.type
        except (RuntimeError, KeyError) as error:
            what = f"({error.args[0]})"
        return f"<slopifc.{type(self).__name__} #{self._id} {what}>"


def _long_path(path):
    """Windows opens a path of 260 or more characters only in its extended form."""
    if os.name != "nt":
        return path
    full = os.path.abspath(os.fsdecode(path))
    if len(full) < 260 or full.startswith(("\\\\?\\", "\\\\.\\")):
        return path
    return "\\\\?\\UNC" + full[1:] if full.startswith("\\\\") else "\\\\?\\" + full


def _allocate_source(size: int) -> _NativeOwner:
    source = _NativeOwner(_OWNED_SOURCE, size)
    _lib.slopifc_source_alloc(size, ctypes.byref(source.pointer))
    if not source.pointer:
        raise MemoryError(_last_error())
    return source


def _parse(source: _NativeOwner, name: str) -> "File":
    # Native code clears ``source`` when it consumes it, including on failure,
    # and fills ``owner``, which frees the file if a signal arrives here.
    owner = _FileOwner()
    _lib.slopifc_open_owned_source(ctypes.byref(source.pointer), source.size, ctypes.byref(owner))
    if not owner:
        raise IOError(f"failed to parse {name}: {_last_error()}")
    return File(owner)


def open(path) -> "File":  # noqa: A001
    """Read and parse an IFC file from a string, bytes, or path-like path."""
    with builtins.open(_long_path(path), "rb") as stream:
        info = os.fstat(stream.fileno())
        if stat.S_ISREG(info.st_mode) and info.st_size > 0:
            size = info.st_size
            source = _allocate_source(size)
            try:
                # Read directly into the parser's allocation. Python still
                # opens the path, preserving its filesystem encoding/errors.
                view = memoryview((ctypes.c_ubyte * size).from_address(source.pointer.value)).cast("B")
                offset = 0
                while offset < size:
                    count = stream.readinto(view[offset:])
                    if not count:
                        break
                    offset += count
                if offset == size and not stream.read(1):
                    return _parse(source, os.fsdecode(path))
                # A file that changed size during the read uses the ordinary
                # stream path; do not parse an uninitialized or truncated tail.
                stream.seek(0)
            finally:
                source.close()
        data = stream.read()
    return open_bytes(data, name=os.fsdecode(path))


def open_bytes(data: bytes, name: str = "<bytes>") -> "File":
    """Open and parse an IFC file from an in-memory ``bytes`` buffer."""
    if not isinstance(data, bytes):
        raise TypeError("data must be bytes")
    data = bytes(data)
    source = _allocate_source(len(data))
    try:
        ctypes.memmove(source.pointer.value, data, len(data))
        return _parse(source, name)
    finally:
        source.close()


def version() -> str:
    raw = _lib.slopifc_version()
    return ctypes.cast(raw, _c_charptr).value.decode("utf-8") if raw else ""


from .geometry import BodyTable, CurveQuality, Geometry, GeometryOptions, GeometryError, Mesh, ProductCounts
from .geometry_batches import GeometryBatchOptions, GeometryFrames, GeometryIterator
from .edit_values import DERIVED, Enumeration, Logical, Real32, Ref
from .edit import (
    BrepEncoding,
    BrepItemKind,
    IfcProfileKind,
    IfcSweepKind,
    IfcProductKind,
    BrepSurfaceKind,
    BrepCurveKind,
    AnalyticBrepColumns,
    PlacementFrameColumns,
    SweptSolidColumns,
    PortColumns, PortIds, ProductColumns,
    MappedItemColumns,
    InvalidTopologyError,
    InvalidBrepGeometryError,
    BrepEncodingUnavailableError,
    BufferedSave, CancellationToken, ClosedModelError, Comparison, EditableFile, EditableView, EditEntity,
    ExternalOutcomeUnknownError, IfcEditCancelledError, IfcEditError, IfcReader,
    BimResult, MutationResult, NamedEditResult, PathPublication,
    ReferencedEntityError, SaveReceipt, StaleRevisionError, Transaction, TransactionAbortedError,
    UnsupportedOperationError, ViewStamp, create, edit_features, generate_global_id, ifc_enumeration_values,
    open_for_edit, open_for_edit_bytes,
)
from .compare import Comparison, compare
from .schema import IfcAggregateInfo, IfcAttributeInfo, IfcEntityInfo, ifc_attributes, ifc_entity_info
