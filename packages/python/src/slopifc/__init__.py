"""Python ctypes binding for the slopifc C ABI.

Entities are views into the owning File; returned ABI strings are freed by the
binding. Build the platform library with `zig build python`.
"""

from __future__ import annotations

import ctypes
import builtins
import functools
import json
import os
import platform
import stat
import threading
from dataclasses import dataclass
from numbers import Integral
from types import MappingProxyType
from typing import Iterator, List, Mapping, Optional, Union

__version__ = "0.2.3"
__all__ = [
    "BrepEncoding",
    "BrepItemKind",
    "BrepSurfaceKind",
    "BrepCurveKind",
    "AnalyticBrepColumns",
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
    "GeometryOptions",
    "GeometryBatchOptions",
    "GeometryIterator",
    "CurveQuality",
    "GeometryError",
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
    "generate_global_id",
    "edit_features",
    "Ref",
    "Enumeration",
    "Logical",
    "Real32",
    "DERIVED",
    "MutationResult",
    "NamedEditResult",
    "BufferedSave",
    "SaveReceipt",
    "PathPublication",
    "PathReceipt",
    "IfcEditError",
    "StaleRevisionError",
    "ReferencedEntityError",
    "UnsupportedOperationError",
    "InstalledNotAcknowledgedError",
    "SupersededError",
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

IfcFile = "File"  # set after the class is defined below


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
    if L.slopifc_c_abi_version() != 7:
        raise ImportError("slopifc native library has an incompatible C ABI version")
    L.slopifc_version.restype = _c_charptr
    L.slopifc_last_error.restype = _c_charptr

    L.slopifc_open_bytes.argtypes = [_c_charptr, ctypes.c_size_t]
    L.slopifc_open_bytes.restype = _c_void
    L.slopifc_source_alloc.argtypes = [ctypes.c_size_t, ctypes.POINTER(_c_void)]
    L.slopifc_source_alloc.restype = None
    L.slopifc_source_free.argtypes = [_c_void, ctypes.c_size_t]
    L.slopifc_source_free.restype = None
    L.slopifc_open_owned_source.argtypes = [ctypes.POINTER(_c_void), ctypes.c_size_t, ctypes.POINTER(_c_void)]
    L.slopifc_open_owned_source.restype = None
    L.slopifc_close.argtypes = [_c_void]
    L.slopifc_python_close_owned.argtypes = [ctypes.POINTER(_c_void), ctypes.c_uint32, ctypes.c_size_t]
    L.slopifc_python_close_owned.restype = None
    if hasattr(L, "slopifc_semantic_context_create"):
        L.slopifc_semantic_context_create.argtypes = [_c_void, ctypes.POINTER(_c_void)]
        L.slopifc_semantic_context_create.restype = ctypes.c_uint32
        L.slopifc_semantic_context_close.argtypes = [_c_void]
        L.slopifc_semantic_context_close.restype = None
        L.slopifc_semantic_query.argtypes = [_c_void, ctypes.POINTER(_c_u64), _c_u64, ctypes.c_uint32, ctypes.POINTER(_c_void)]
        L.slopifc_semantic_query.restype = ctypes.c_uint32
        L.slopifc_semantic_json.argtypes = [_c_void, ctypes.POINTER(_c_void), ctypes.POINTER(_c_u64)]
        L.slopifc_semantic_json.restype = ctypes.c_uint32
        L.slopifc_semantic_result_close.argtypes = [_c_void]
        L.slopifc_semantic_result_close.restype = None
    if hasattr(L, "slopifc_analytic_context_create"):
        L.slopifc_analytic_context_create.argtypes = [_c_void, ctypes.POINTER(_c_void)]
        L.slopifc_analytic_context_create.restype = ctypes.c_uint32
        L.slopifc_analytic_context_close.argtypes = [_c_void]
        L.slopifc_analytic_context_close.restype = None
        L.slopifc_analytic_query.argtypes = [_c_void, ctypes.POINTER(_c_u64), _c_u64, ctypes.c_uint32, ctypes.POINTER(_c_void)]
        L.slopifc_analytic_query.restype = ctypes.c_uint32
        L.slopifc_analytic_json.argtypes = [_c_void, ctypes.POINTER(_c_void), ctypes.POINTER(_c_u64)]
        L.slopifc_analytic_json.restype = ctypes.c_uint32
        L.slopifc_analytic_result_close.argtypes = [_c_void]
        L.slopifc_analytic_result_close.restype = None

    L.slopifc_file_count.argtypes = [_c_void]
    L.slopifc_file_count.restype = _c_u64
    L.slopifc_file_schema.argtypes = [_c_void]
    L.slopifc_file_schema.restype = _c_void
    L.slopifc_python_file_schema.argtypes = [_c_void, ctypes.POINTER(_c_void)]
    L.slopifc_python_file_schema.restype = None
    L.slopifc_python_file_validate_json.argtypes = [_c_void, ctypes.c_uint32, _c_u64, ctypes.c_uint32, ctypes.POINTER(_c_void)]
    L.slopifc_python_file_validate_json.restype = None
    L.slopifc_python_file_georeferencing_json.argtypes = [_c_void, ctypes.POINTER(_c_void)]
    L.slopifc_python_file_georeferencing_json.restype = None
    L.slopifc_python_file_validate_json_with_error.argtypes = [
        _c_void, ctypes.c_uint32, _c_u64, ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_char), ctypes.c_size_t, ctypes.POINTER(_c_void),
    ]
    L.slopifc_python_file_validate_json_with_error.restype = None
    L.slopifc_python_file_georeferencing_json_with_error.argtypes = [
        _c_void, ctypes.POINTER(ctypes.c_char), ctypes.c_size_t, ctypes.POINTER(_c_void),
    ]
    L.slopifc_python_file_georeferencing_json_with_error.restype = None
    L.slopifc_file_by_id.argtypes = [_c_void, _c_u64]
    L.slopifc_file_by_id.restype = _c_u64
    L.slopifc_file_entity_id_at.argtypes = [_c_void, _c_u64]
    L.slopifc_file_entity_id_at.restype = _c_u64
    L.slopifc_file_entity_ids.argtypes = [_c_void, _c_u64, ctypes.POINTER(_c_u64), ctypes.c_size_t]
    L.slopifc_file_entity_ids.restype = ctypes.c_size_t
    L.slopifc_file_by_guid.argtypes = [_c_void, _c_charptr]
    L.slopifc_file_by_guid.restype = _c_u64
    L.slopifc_file_query_type_ids.argtypes = [
        _c_void,
        _c_charptr,
        ctypes.c_bool,
        ctypes.c_void_p,
        ctypes.c_size_t,
    ]
    L.slopifc_file_query_type_ids.restype = _c_u64

    L.slopifc_entity_type.argtypes = [_c_void, _c_u64]
    L.slopifc_entity_type.restype = _c_void
    L.slopifc_python_entity_type.argtypes = [_c_void, _c_u64, ctypes.POINTER(_c_void)]
    L.slopifc_python_entity_type.restype = None
    L.slopifc_entity_is_a.argtypes = [_c_void, _c_u64, _c_charptr]
    L.slopifc_entity_is_a.restype = ctypes.c_bool
    L.slopifc_entity_get_attr_count.argtypes = [_c_void, _c_u64]
    L.slopifc_entity_get_attr_count.restype = _c_u64
    L.slopifc_entity_get_attr_name.argtypes = [_c_void, _c_u64, _c_u64]
    L.slopifc_entity_get_attr_name.restype = _c_void
    L.slopifc_python_entity_get_attr_name.argtypes = [_c_void, _c_u64, _c_u64, ctypes.POINTER(_c_void)]
    L.slopifc_python_entity_get_attr_name.restype = None
    L.slopifc_python_query_named_value.argtypes = [
        _c_void, _c_u64, _c_charptr, ctypes.POINTER(_ValueDescriptor),
    ]
    L.slopifc_python_query_named_value.restype = ctypes.c_int32
    L.slopifc_entity_query_value.argtypes = [
        _c_void,
        _c_u64,
        ctypes.POINTER(_c_u64),
        ctypes.c_size_t,
        ctypes.POINTER(_ValueDescriptor),
    ]
    L.slopifc_entity_query_value.restype = _c_u8
    L.slopifc_entity_query_children.argtypes = [
        _c_void, _c_u64, ctypes.POINTER(_c_u64), ctypes.c_size_t,
        _c_u64, ctypes.POINTER(_ValueDescriptor), ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    L.slopifc_entity_query_children.restype = _c_u8
    L.slopifc_entity_query_numeric.argtypes = [
        _c_void, _c_u64, ctypes.POINTER(_c_u64), ctypes.c_size_t,
        _c_void, ctypes.c_size_t, ctypes.POINTER(_NumericShape),
    ]
    L.slopifc_entity_query_numeric.restype = _c_u8

    L.slopifc_free_string.argtypes = [_c_void]

_configure()


class _NativeOwner:
    """Retain a native output holder until native code has consumed it."""

    __slots__ = ("pointer", "kind", "size")

    def __init__(self, kind: int, size: int = 0):
        self.pointer = _c_void()
        self.kind = kind
        self.size = size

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


@dataclass(frozen=True)
class TypedValue:
    """An EXPRESS typed wrapper such as ``IFCLENGTHMEASURE(2.5)``."""

    type_name: str
    values: tuple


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


@functools.lru_cache(maxsize=64)
def _encode_type_name(type_name: str) -> bytes:
    if "\0" in type_name:
        raise ValueError("type_name must not contain NUL")
    return type_name.encode("utf-8")


@functools.lru_cache(maxsize=64)
def _encode_value_path(path: tuple[int, ...]):
    # Native queries only read these buffers; common attribute paths can be
    # shared across files and threads without allocating a ctypes array again.
    return (_c_u64 * len(path))(*path)


def _express_id(value: int) -> int:
    # ctypes silently reduces integers modulo 2**64. Reject invalid IDs before
    # crossing the ABI so they cannot accidentally select a different entity.
    if type(value) is not int and (isinstance(value, bool) or not isinstance(value, Integral)):
        raise TypeError("express ID must be an integer")
    if not 0 <= value < 2**64:
        raise ValueError("express ID must be an unsigned 64-bit integer")
    return int(value)


class File:
    """A parsed IFC file."""

    __slots__ = ("_handle", "_owned_handle", "_attribute_names", "_lock",
                 "_geometry_lease_tokens", "_semantic_context", "_semantic_holder")

    def __init__(self, handle: int):
        from ._cleanup import ModelLock
        self._lock = ModelLock()
        self._owned_handle = handle if isinstance(handle, _c_void) else _c_void(handle)
        self._semantic_context = None
        self._semantic_holder = _c_void()
        self._handle = self._owned_handle
        self._geometry_lease_tokens = set()
        # File scope isolates schemas and releases cached metadata on close.
        # Actual arity matters for permissively parsed short/extension records.
        self._attribute_names: dict[tuple[str, int], Mapping[str, int]] = {}

    def close(self) -> None:
        """Close the file. Active geometry iterators retain its native storage."""
        if not hasattr(self, "_attribute_names"):
            return  # A partially constructed File has not acquired a file.
        with self._lock:
            try:
                if self._handle:
                    try:
                        self._handle = 0
                        self._semantic_context = None
                        self._attribute_names.clear()
                    finally:
                        self._handle = 0
                        self._semantic_context = None
            finally:
                try:
                    if self._semantic_holder:
                        _lib.slopifc_python_close_owned(ctypes.byref(self._semantic_holder), _OWNED_SEMANTIC_CONTEXT, 0)
                finally:
                    self._close_unleased_file()

    @property
    def _geometry_leases(self):
        return len(self._geometry_lease_tokens)

    @property
    def _pending_handle(self):
        return (self._owned_handle.value or 0) if not self._handle else 0

    def _close_unleased_file(self):
        # The context borrows the file, as do any still-registered iterators.
        if not self._handle and not self._geometry_lease_tokens and not self._semantic_holder and self._owned_handle:
            _lib.slopifc_python_close_owned(ctypes.byref(self._owned_handle), _OWNED_FILE, 0)

    def prepare_geometry(self, options: GeometryOptions | None = None, *, copy: bool = True,
                         workers: int | None = None, implicit_instancing: bool = False) -> Geometry:
        """Return geometry in metres; copy=False retains read-only native arrays.

        workers=None picks the number of threads; the result is the same for any."""
        from .geometry import prepare_geometry
        return prepare_geometry(self, options, copy=copy, workers=workers,
                                implicit_instancing=implicit_instancing)

    def iter_geometry(self, options: GeometryOptions | None = None, *, batches=None, copy: bool = True,
                      workers: int | None = None):
        """Pull owned geometry batches; use as a context manager to release early."""
        from .geometry_batches import GeometryIterator
        return GeometryIterator(self, options, batches, copy=copy, workers=workers)

    def _release_geometry_lease(self, token):
        # Caller holds _lock. A retained iterator may finish after File.close().
        try:
            self._geometry_lease_tokens.discard(token)
        finally:
            self._close_unleased_file()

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
        function = getattr(_lib, "slopifc_python_file_validate_json_with_error", None)
        if function is None:
            raise RuntimeError("native library does not support validation reports")
        with self._lock:
            if not self._handle:
                raise RuntimeError("file is closed")
            error = ctypes.create_string_buffer(_ERROR_SNAPSHOT_CAPACITY)
            value = _take_string(function, self._handle, max_diagnostics, work_budget or 0, int(work_budget is not None), error, len(error), _allow_null=True)
            if value is None:
                message = error.value.decode("utf-8", "replace")
                if message == "OutOfMemory":
                    raise MemoryError(message)
                raise RuntimeError(message)
            return json.loads(value)

    def query_semantics(self, express_ids, *, include_type: bool = True) -> dict:
        """Return owned authored properties, quantities, materials and units.

        Empty IDs select none; duplicate IDs keep their first position. Values
        retain type/provenance without unit conversion or effective-value merging.
        IDs and signed integer values are decimal strings in the returned dict.
        """
        if not isinstance(include_type, bool):
            raise ValueError("include_type must be boolean")
        ids = list(express_ids)
        if any(isinstance(value, bool) or not isinstance(value, Integral) or not 0 <= value < 2**64 for value in ids):
            raise ValueError("express_ids must contain unsigned 64-bit integers")
        ids = [int(value) for value in ids]
        if not hasattr(_lib, "slopifc_semantic_query"):
            raise RuntimeError("native library does not support semantic queries")
        def check(status):
            if status:
                message = _last_error()
                if status == 5:
                    raise MemoryError(message)
                raise RuntimeError(message)
        with self._lock:
            if not self._handle:
                raise RuntimeError("file is closed")
            if not self._semantic_context:
                self._semantic_context = self._semantic_holder
                check(_lib.slopifc_semantic_context_create(self._handle, ctypes.byref(self._semantic_context)))
            array = (_c_u64 * len(ids))(*ids)
            result = _NativeOwner(_OWNED_SEMANTIC_RESULT)
            try:
                check(_lib.slopifc_semantic_query(self._semantic_context, array, len(ids), int(include_type), ctypes.byref(result.pointer)))
                pointer, length = _c_void(), _c_u64()
                check(_lib.slopifc_semantic_json(result.pointer, ctypes.byref(pointer), ctypes.byref(length)))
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
        ids = list(express_ids)
        if any(isinstance(v, bool) or not isinstance(v, Integral) or not 0 <= v < 2**64 for v in ids):
            raise ValueError("express_ids must contain unsigned 64-bit integers")
        if not hasattr(_lib, "slopifc_analytic_query"):
            raise RuntimeError("native library does not support analytic queries")
        def check(status):
            if status:
                message = _last_error()
                if status == 5:
                    raise MemoryError(message)
                raise RuntimeError(message)
        with self._lock:
            if not self._handle:
                raise RuntimeError("file is closed")
            context = _NativeOwner(_OWNED_ANALYTIC_CONTEXT)
            result = _NativeOwner(_OWNED_ANALYTIC_RESULT)
            try:
                check(_lib.slopifc_analytic_context_create(self._handle, ctypes.byref(context.pointer)))
                array = (_c_u64 * len(ids))(*(int(v) for v in ids))
                check(_lib.slopifc_analytic_query(context.pointer, array, len(ids), mask, ctypes.byref(result.pointer)))
                pointer, length = _c_void(), _c_u64()
                check(_lib.slopifc_analytic_json(result.pointer, ctypes.byref(pointer), ctypes.byref(length)))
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
        function = getattr(_lib, "slopifc_python_file_georeferencing_json_with_error", None)
        if function is None:
            raise RuntimeError("native library does not support georeferencing reports")
        with self._lock:
            if not self._handle:
                raise RuntimeError("file is closed")
            error = ctypes.create_string_buffer(_ERROR_SNAPSHOT_CAPACITY)
            value = _take_string(function, self._handle, error, len(error), _allow_null=True)
            if value is None:
                message = error.value.decode("utf-8", "replace")
                if message == "OutOfMemory":
                    raise MemoryError(message)
                raise RuntimeError(message)
            return json.loads(value)

    def __enter__(self) -> "File":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def __del__(self):
        try:
            self.close()
        finally:
            self.close()

    @property
    def schema(self) -> str:
        with self._lock:
            s = _take_string(_lib.slopifc_python_file_schema, self._handle)
            return s or ""

    @property
    def schema_name(self) -> str:
        return self.schema

    def __len__(self) -> int:
        with self._lock:
            return int(_lib.slopifc_file_count(self._handle))

    def __iter__(self) -> Iterator["Entity"]:
        # Bounded copies amortize ctypes transitions without retaining native
        # pointers, or allocating an ID array for the entire model.
        ids = (_c_u64 * 1024)()
        offset = 0
        while True:
            with self._lock:
                count = _lib.slopifc_file_entity_ids(self._handle, offset, ids, len(ids))
            if not count:
                return
            for i in range(count):
                if not self._handle:
                    return
                if ids[i]:
                    yield Entity(self, ids[i])
            offset += count

    def __contains__(self, item) -> bool:
        if isinstance(item, Integral) and not isinstance(item, bool) and 0 <= item < 2**64:
            with self._lock:
                return _lib.slopifc_file_by_id(self._handle, int(item)) != 0
        return False

    def by_id(self, id: int) -> "Entity":
        id = _express_id(id)
        with self._lock:
            rid = int(_lib.slopifc_file_by_id(self._handle, id))
        if rid == 0:
            raise KeyError(f"no entity with id #{id}")
        return Entity(self, rid)

    def by_type(self, type_name: str, include_subtypes: bool = True) -> List["Entity"]:
        ids = self.fast_by_type_ids(
            type_name, include_subtypes=include_subtypes
        )
        if _NUMPY is not None:
            # NumPy converts the whole buffer to Python ints in C, avoiding a
            # temporary NumPy scalar and a Python int() call for every entity.
            ids = ids.tolist()
        return [Entity(self, entity_id) for entity_id in ids]

    def by_guid(self, guid: str) -> Optional["Entity"]:
        if "\0" in guid:
            raise ValueError("guid must not contain NUL")
        with self._lock:
            rid = int(_lib.slopifc_file_by_guid(self._handle, guid.encode("ascii")))
        if rid == 0:
            return None
        return Entity(self, rid)

    def fast_by_type_ids(
        self, type_name: str, include_subtypes: bool = True
    ) -> Union[List[int], "numpy.ndarray"]:
        """Return ordered IDs for a type, including descendants by default.

        Raises ``ValueError`` when descendants are requested and the file's
        schema has no generated tables. Exact types can always be queried.
        """
        key = _encode_type_name(type_name)
        with self._lock:
            return self._type_ids(key, include_subtypes)

    def _type_ids(self, key: bytes, include_subtypes: bool):
        # Keep both calls under the same lock: close cannot invalidate the
        # file between sizing and filling the caller-owned output buffer.
        required = int(_lib.slopifc_file_query_type_ids(
            self._handle, key, include_subtypes, None, 0
        ))
        if required == _QUERY_UNSUPPORTED_SCHEMA:
            raise ValueError(
                f"unsupported IFC schema {self.schema!r}: subtypes are unknown; "
                "pass include_subtypes=False to query an exact type"
            )
        if required == 0:
            return [] if _NUMPY is None else _NUMPY.array([], dtype=_NUMPY.uint64)

        # NumPy owns the destination, so no temporary ctypes array or copy is
        # needed. The result remains independent of the native File lifetime.
        if _NUMPY is not None:
            result = _NUMPY.empty(required, dtype=_NUMPY.uint64)
            buf = result.ctypes.data_as(ctypes.c_void_p)
        else:
            buf = (_c_u64 * required)()
        written = int(_lib.slopifc_file_query_type_ids(
            self._handle, key, include_subtypes, buf, required
        ))
        if written != required:
            raise RuntimeError("native type query returned an inconsistent count")

        if _NUMPY is not None:
            return result
        else:
            return [int(buf[i]) for i in range(written)]

    def __repr__(self) -> str:
        return f"<slopifc.File schema={self.schema!r} instances={len(self)}>"


IfcFile = File


class Entity:
    """A single IFC entity — a view into its owning ``File``.

    Attribute access (``wall.GlobalId``) resolves the schema attribute name
    via the ABI's name table; positional access (``wall[0]``) hits the raw
    argument list. Typed values are returned per attribute kind: strings,
    ints, floats, enums, ``None`` for omitted/derived, nested ``Entity``
    objects for references.
    """

    __slots__ = ("_file", "_id", "_names", "_type")

    def __init__(self, file: "File", id: int):
        self._file = file
        self._id = _express_id(id)
        self._names: Optional[Mapping[str, int]] = None
        self._type: Optional[str] = None

    @property
    def id(self) -> int:
        return self._id

    @property
    def type(self) -> str:
        # Preserve the closed-file behavior even after the value is cached.
        with self._file._lock:
            if not self._file._handle:
                return ""
            if self._type is None:
                self._type = _take_string(
                    _lib.slopifc_python_entity_type, self._file._handle, self._id
                ) or ""
            return self._type

    def is_a(self, name: Optional[str] = None):
        """Return the concrete type, or test it against a type and its ancestors."""
        if name is None:
            return self.type
        with self._file._lock:
            return bool(_lib.slopifc_entity_is_a(
                self._file._handle, self._id, _encode_type_name(name)
            ))

    def _attr_count(self) -> int:
        with self._file._lock:
            return int(_lib.slopifc_entity_get_attr_count(self._file._handle, self._id))

    def _name_map(self) -> Mapping[str, int]:
        with self._file._lock:
            return self._read_name_map()

    def _read_name_map(self) -> Mapping[str, int]:
        if not self._file._handle:
            return {}
        if self._names is None:
            h = self._file._handle
            n = self._attr_count()
            key = (self.type, n)
            names = self._file._attribute_names.get(key)
            if names is None:
                m = {}
                for i in range(n):
                    nm = _take_string(_lib.slopifc_python_entity_get_attr_name, h, self._id, i)
                    if nm is not None:
                        m[nm] = i
                names = MappingProxyType(m)
                self._file._attribute_names[key] = names
            self._names = names
        return self._names

    def _typed_value(self, idx: int):
        return self._value_at_path((idx,))

    def _value_at_path(self, path: tuple[int, ...]):
        # Descriptors borrow text from the file. Keep close() out until the
        # complete value, including nested collection children, is copied.
        with self._file._lock:
            return self._read_value_at_path(path)

    def _read_value_at_path(self, path: tuple[int, ...]):
        raw_path = _encode_value_path(path)
        descriptor = _ValueDescriptor()
        status = int(_lib.slopifc_entity_query_value(
            self._file._handle,
            self._id,
            raw_path,
            len(path),
            ctypes.byref(descriptor),
        ))
        if status != 0:
            raise RuntimeError(f"native value query failed with status {status} at {path!r}")
        return self._decode_value(descriptor, path)

    def _children_at_path(self, path: tuple[int, ...], count: int):
        if not count:
            return []
        raw_path = _encode_value_path(path) if len(path) == 1 else (_c_u64 * len(path))(*path)
        if count >= 16:
            packed = self._numeric_children(raw_path, len(path))
            if packed is not None:
                return packed
        descriptors = (_ValueDescriptor * min(count, 256))()
        written = ctypes.c_size_t()
        result = []
        for start in range(0, count, len(descriptors)):
            status = _lib.slopifc_entity_query_children(
                self._file._handle, self._id, raw_path, len(path), start,
                descriptors, len(descriptors), ctypes.byref(written),
            )
            if status or written.value != min(len(descriptors), count - start):
                raise RuntimeError(f"native child query failed with status {status} at {path!r}")
            for i in range(written.value):
                descriptor = descriptors[i]
                # Only nested collections need their own path. Scalars can be
                # decoded without allocating a tuple for every list element.
                child_path = path + (start + i,) if descriptor.kind in (_LIST, _TYPED_WRAPPER) else path
                result.append(self._decode_value(descriptor, child_path))
        return result

    def _numeric_children(self, raw_path, path_len):
        shape = _NumericShape()
        query = _lib.slopifc_entity_query_numeric
        status = query(self._file._handle, self._id, raw_path, path_len, None, 0, ctypes.byref(shape))
        if status or not shape.kind:
            return None
        count = shape.rows * (shape.columns or 1)
        if _NUMPY is not None:
            values = _NUMPY.empty(count, dtype=_NUMPY.int64 if shape.kind == _INTEGER else _NUMPY.float64)
            output = values.ctypes.data_as(ctypes.c_void_p)
        else:
            values = ((ctypes.c_int64 if shape.kind == _INTEGER else ctypes.c_double) * count)()
            output = values
        status = query(self._file._handle, self._id, raw_path, path_len, output, count, ctypes.byref(shape))
        if status:
            raise RuntimeError(f"native numeric query failed with status {status}")
        if _NUMPY is not None:
            return values.reshape((shape.rows, shape.columns)).tolist() if shape.columns else values.tolist()
        flat = list(values)
        return [flat[i:i + shape.columns] for i in range(0, count, shape.columns)] if shape.columns else flat

    def _decode_value(self, descriptor: _ValueDescriptor, path: tuple[int, ...]):
        kind = int(descriptor.kind)
        if kind in (_OMITTED, _DERIVED):
            return None
        if kind == _INTEGER:
            return int(descriptor.integer)
        if kind == _REAL:
            return float(descriptor.real)
        if kind in (_STRING, _ENUM):
            return descriptor.text_ptr[:descriptor.text_len].decode("utf-8", "surrogateescape") if descriptor.text_len else ""
        if kind == _REF:
            ref_id = int(descriptor.ref_id)
            if ref_id == 0:
                return None
            try:
                return self._file.by_id(ref_id)
            except KeyError:
                # A dangling reference must not hide its siblings in a list.
                return None
        if kind == _LIST:
            return self._children_at_path(path, descriptor.child_count)
        if kind == _TYPED_WRAPPER:
            type_name = descriptor.text_ptr[:descriptor.text_len].decode("utf-8", "surrogateescape") if descriptor.text_len else ""
            values = tuple(self._children_at_path(path, descriptor.child_count))
            return TypedValue(type_name=type_name, values=values)
        if kind == _BINARY:
            return BinaryValue(
                data=ctypes.string_at(descriptor.binary_ptr, descriptor.binary_len),
                bit_length=int(descriptor.bit_length),
            )
        raise RuntimeError(f"native value query returned unknown kind {kind}")

    def get_attr(self, idx: int):
        """Return the typed value of the positional argument at ``idx``."""
        with self._file._lock:
            if idx < 0 or idx >= self._attr_count():
                raise IndexError(idx)
            return self._typed_value(idx)

    def __getitem__(self, idx: int):
        return self.get_attr(idx)

    @property
    def Name(self):
        """Read the common IFC name without a failed Python attribute lookup."""
        file = self._file
        with file._lock:
            descriptor = _ValueDescriptor()
            index = _lib.slopifc_python_query_named_value(file._handle, self._id, b"Name", descriptor)
            if index < 0:
                # Python invokes __getattr__ for synthetic names and errors.
                raise AttributeError("Name")
            if descriptor.kind == _STRING:
                return descriptor.text_ptr[:descriptor.text_len].decode("utf-8", "surrogateescape") if descriptor.text_len else ""
            return self._decode_value(descriptor, (index,))

    def __getattr__(self, name: str):
        if name.startswith("_"):
            raise AttributeError(name)
        with self._file._lock:
            # Avoid fetching the type, argument count and name table just to
            # read one field. Keep borrowed text protected through decoding.
            if self._names is None and name.isascii() and "\x00" not in name:
                descriptor = _ValueDescriptor()
                # POINTER(_ValueDescriptor) lets ctypes pass this by reference.
                index = _lib.slopifc_python_query_named_value(
                    self._file._handle, self._id, name.encode(), descriptor
                )
                if index >= 0:
                    return self._decode_value(descriptor, (index,))
            names = self._read_name_map()
            if name in names:
                return self._read_value_at_path((names[name],))
            raise AttributeError(
                f"{self.type}#{self._id} has no attribute {name!r}; "
                f"known: {sorted(names)}"
            )

    def get_info(self, include_identifier: bool = True) -> dict:
        """Return the entity identifier, type, and named attributes."""
        with self._file._lock:
            info: dict = {}
            if include_identifier:
                info["id"] = self._id
                info["type"] = self.type
            for nm, idx in self._name_map().items():
                info[nm] = self._typed_value(idx)
            return info

    def info(self) -> str:
        """Human-readable one-line summary (debug aid)."""
        return f"#{self._id}={self.type}({self._attr_count()} attrs)"

    def __repr__(self) -> str:
        return f"<slopifc.Entity #{self._id} {self.type}>"


def _adopt_source(source, size: int, name: str, handle) -> None:
    # The caller constructs and retains the File before transfer. The native
    # output remains visible when a pending signal is raised as ctypes returns.
    _lib.slopifc_open_owned_source(ctypes.byref(source.pointer), size, ctypes.byref(handle))
    if not handle:
        raise IOError(f"failed to parse {name}: {_last_error()}")


def open(path) -> "File":  # noqa: A001
    """Read and parse an IFC file from a string, bytes, or path-like path."""
    model = None
    try:
        with builtins.open(path, "rb") as stream:
            info = os.fstat(stream.fileno())
            if stat.S_ISREG(info.st_mode) and info.st_size > 0:
                size = info.st_size
                source = _NativeOwner(_OWNED_SOURCE, size)
                try:
                    _lib.slopifc_source_alloc(size, ctypes.byref(source.pointer))
                    if not source.pointer:
                        raise MemoryError(_last_error())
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
                        handle = _c_void()
                        model = File(handle)
                        _adopt_source(source, size, os.fsdecode(path), handle)
                    else:
                        # A file that changed size during the read uses the ordinary
                        # stream path; do not parse an uninitialized or truncated tail.
                        stream.seek(0)
                finally:
                    source.close()
                if model is not None:
                    return model
            data = stream.read()
        model = open_bytes(data, name=os.fsdecode(path))
        return model
    except BaseException:
        if model is not None:
            model.close()
        raise


def open_bytes(data: bytes, name: str = "<bytes>") -> "File":
    """Open and parse an IFC file from an in-memory ``bytes`` buffer."""
    if not isinstance(data, bytes):
        raise TypeError("data must be bytes")
    data = bytes(data)
    size = len(data)
    source = _NativeOwner(_OWNED_SOURCE, size)
    model = None
    try:
        try:
            _lib.slopifc_source_alloc(size, ctypes.byref(source.pointer))
            if not source.pointer:
                raise MemoryError(_last_error())
            ctypes.memmove(source.pointer.value, data, size)
            handle = _c_void()
            model = File(handle)
            _adopt_source(source, size, name, handle)
        finally:
            # Native clears source when consuming it, including failed parses.
            source.close()
        return model
    except BaseException:
        if model is not None:
            model.close()
        raise


def version() -> str:
    raw = _lib.slopifc_version()
    return ctypes.cast(raw, _c_charptr).value.decode("utf-8") if raw else ""


from .geometry import CurveQuality, Geometry, GeometryOptions, GeometryError, Mesh, ProductCounts
from .geometry_batches import GeometryBatchOptions, GeometryIterator
from .edit_values import DERIVED, Enumeration, Logical, Real32, Ref
from .edit import (
    BrepEncoding,
    BrepItemKind,
    BrepSurfaceKind,
    BrepCurveKind,
    AnalyticBrepColumns,
    InvalidTopologyError,
    InvalidBrepGeometryError,
    BrepEncodingUnavailableError,
    BufferedSave, CancellationToken, ClosedModelError, Comparison, EditableFile, EditableView, EditEntity,
    ExternalOutcomeUnknownError, IfcEditCancelledError, IfcEditError, IfcReader,
    InstalledNotAcknowledgedError, MutationResult, NamedEditResult, PathPublication, PathReceipt,
    ReferencedEntityError, SaveReceipt, StaleRevisionError, SupersededError, Transaction, TransactionAbortedError,
    UnsupportedOperationError, ViewStamp, compare, create, edit_features, generate_global_id, ifc_enumeration_values,
    open_for_edit, open_for_edit_bytes,
)
