"""Owned NumPy geometry arrays prepared by the shared Zig geometry engine."""
from __future__ import annotations

from ._cleanup import finalize

import ctypes
import functools
import json
import math
from collections.abc import Sequence
from dataclasses import dataclass, fields, replace
from numbers import Integral, Real
from typing import TYPE_CHECKING, Any, Literal, TypedDict

if TYPE_CHECKING:
    import numpy as np
    from . import File


class GeometryDiagnosticRecord(TypedDict):
    """One (product, reason, detail); IDs name its first affected occurrence."""

    product_id: str
    item_id: str
    source_id: str
    sub_id: str
    reason: str
    detail: str
    origin: Literal["model", "engine", "tolerance", "unknown"]
    occurrences: int


class GeometryOccurrenceCounts(TypedDict):
    attempted_items: int
    emitted_items: int
    empty_items: int
    unsupported_items: int
    failed_items: int
    partial_items: int
    detail_overflow: int
    fallback_events: int
    reasons: dict[str, int]


class GeometryDiagnosticCounts(TypedDict):
    attempted_products: int
    exported_products: int
    skipped_products: int
    products: dict[str, int]
    reasons: dict[str, int]
    # Fault origins exclude ordinary absent_representation records.
    origins: dict[str, int]
    fallback_products: int
    occurrences: GeometryOccurrenceCounts


class GeometryReport(TypedDict):
    """Owned v2 dict; reason/origin counts are distinct products, even when truncated."""

    version: Literal[2]
    mode: Literal["best_effort", "strict"]
    failure: str | None
    failure_product_id: str
    failure_item_id: str
    observed_count: int
    stored_count: int
    truncated: bool
    counts: GeometryDiagnosticCounts
    records: list[GeometryDiagnosticRecord]


def _decode_geometry_report(data: bytes) -> GeometryReport:
    report = json.loads(data)
    if report.get("version") != 2:
        raise RuntimeError("incompatible geometry report version (expected 2)")
    return report


@dataclass(frozen=True)
class CurveQuality:
    """Physical curve sampling, not a certified final-mesh distance bound.

    Segment caps fail rather than weaken sampling. One immutable value
    applies to a batch iterator's cache.
    """

    chord_error_metres: float
    max_angle_radians: float = 0.1
    max_segments: int = 4096

    @classmethod
    def adaptive(cls) -> "CurveQuality":
        """Interactive sampling with 0.5 mm chord error and a 0.35 radian angle limit."""
        return cls(chord_error_metres=0.0005, max_angle_radians=0.35)

    def _native(self):
        for name in ("chord_error_metres", "max_angle_radians"):
            value = getattr(self, name)
            if isinstance(value, bool) or not isinstance(value, Real):
                raise TypeError(f"{name} must be a real number")
            if not math.isfinite(value) or value <= 0:
                raise ValueError(f"{name} must be finite and positive")
        if self.max_angle_radians > math.pi:
            raise ValueError("max_angle_radians must not exceed pi")
        if isinstance(self.max_segments, bool) or not isinstance(self.max_segments, Integral):
            raise TypeError("max_segments must be an integer")
        if not 3 <= self.max_segments <= 0xffff_ffff:
            raise ValueError("max_segments must be between 3 and 2^32-1")
        return _CurveQuality(1, ctypes.sizeof(_CurveQuality), float(self.chord_error_metres),
                             float(self.max_angle_radians), int(self.max_segments), 0)


class _CurveQuality(ctypes.Structure):
    _fields_ = [("abi_version", ctypes.c_uint32), ("descriptor_size", ctypes.c_uint32),
                ("chord_error_metres", ctypes.c_double), ("max_angle_radians", ctypes.c_double),
                ("max_segments", ctypes.c_uint32), ("reserved", ctypes.c_uint32)]


@dataclass(frozen=True)
class GeometryOptions:
    """Building meshes in metres, with opening subtraction, normals and bounds.

    Adaptive sampling defaults to 0.5 mm chord error and 0.35 radians.
    Set curve_quality=None for legacy fixed-angle sampling.
    Enable analytical and/or void scopes to include those products too.
    By default the centre of the model bounds is subtracted from placements, so
    models far from the origin keep their precision; ``world_from_model`` restores
    that translation, in metres. ``coordinate_to_origin=False`` keeps placements
    in world coordinates.
    """

    building: bool = True
    analytical: bool = False
    void: bool = False
    subtract_openings: bool = True
    coordinate_to_origin: bool = True
    include_bounds: bool = True
    include_normals: bool = True
    express_ids: Sequence[int] | None = None
    entity_types: Sequence[str] | None = None
    include_subtypes: bool = True
    diagnostics: Literal["off", "best_effort", "strict"] = "off"
    diagnostic_capacity: int = 0
    curve_quality: CurveQuality | None = CurveQuality.adaptive()

    def _flags(self) -> int:
        if self.curve_quality is not None and not isinstance(self.curve_quality, CurveQuality):
            raise TypeError("curve_quality must be CurveQuality or None")
        if self.diagnostics not in ("off", "best_effort", "strict"):
            raise ValueError("diagnostics must be off, best_effort, or strict")
        if isinstance(self.diagnostic_capacity, bool) or not isinstance(self.diagnostic_capacity, Integral):
            raise TypeError("diagnostic_capacity must be an integer")
        if not 0 <= self.diagnostic_capacity <= 0xffff_ffff_ffff_ffff:
            raise ValueError("diagnostic_capacity must be an unsigned 64-bit integer")
        if self.diagnostics == "off" and self.diagnostic_capacity:
            raise ValueError("diagnostic_capacity requires diagnostics")
        if not isinstance(self.include_subtypes, bool):
            raise TypeError("include_subtypes must be bool")
        flags = 0
        for name, bit in (
            ("building", 0x08), ("analytical", 0x10), ("void", 0x400),
            ("subtract_openings", 0x20), ("coordinate_to_origin", 0x40),
            ("include_bounds", 0x80), ("include_normals", 0x100),
        ):
            value = getattr(self, name)
            if not isinstance(value, bool):
                raise TypeError(f"{name} must be bool")
            if value:
                flags |= bit
        if not (self.building or self.analytical or self.void):
            raise ValueError("geometry requires at least one scope")
        return flags


@dataclass(frozen=True)
class GeometryTable:
    vertex_offsets: np.ndarray
    vertex_counts: np.ndarray
    vertex_chunk_indices: np.ndarray
    index_offsets: np.ndarray
    index_counts: np.ndarray
    index_chunk_indices: np.ndarray
    bounds: np.ndarray | None
    representation_item_ids: np.ndarray

    def __len__(self) -> int:
        return len(self.vertex_offsets)


@dataclass(frozen=True)
class InstanceTable:
    geometry_indices: np.ndarray
    material_indices: np.ndarray
    entity_indices: np.ndarray
    matrices: np.ndarray
    flags: np.ndarray
    # With implicit instancing a geometry can represent several source items.
    representation_item_ids: np.ndarray | None = None

    def __len__(self) -> int:
        return len(self.geometry_indices)


@dataclass(frozen=True)
class BatchTable:
    geometry_indices: np.ndarray
    material_indices: np.ndarray
    instance_offsets: np.ndarray
    instance_counts: np.ndarray
    flags: np.ndarray

    def __len__(self) -> int:
        return len(self.geometry_indices)


@dataclass(frozen=True)
class MaterialTable:
    rgba: np.ndarray
    names: tuple[str, ...]

    def __len__(self) -> int:
        return len(self.names)


@dataclass(frozen=True)
class RenderEntityTable:
    express_ids: np.ndarray
    type_ids: np.ndarray

    def __len__(self) -> int:
        return len(self.express_ids)


@dataclass(frozen=True)
class Mesh:
    """One mesh, with local triangle indices and optional vertex normals."""

    vertices: np.ndarray
    triangles: np.ndarray
    normals: np.ndarray | None


@dataclass(frozen=True)
class Geometry:
    """An owned geometry snapshot. Arrays remain valid after the file closes.

    Arrays are read-only. Use ``array.copy()`` for writable data. Mesh vertices
    are local metres; instance matrices place them into the rebased model.
    Matrices have shape (N, 4, 4), indexed as [instance, row, column], and act on
    column vectors. ``world_from_model`` restores the original placement.
    """

    vertex_stride: int
    vertex_chunks: tuple[np.ndarray, ...]
    index_chunks: tuple[np.ndarray, ...]
    geometries: GeometryTable
    instances: InstanceTable
    batches: BatchTable
    materials: MaterialTable
    entities: RenderEntityTable
    model_origin: np.ndarray
    world_from_model: np.ndarray
    model_bounds: np.ndarray
    report: GeometryReport | None = None

    def mesh(self, index: int) -> Mesh:
        """Return a unique mesh with positions (N,3) and triangles (T,3)."""
        index = _index(index, len(self.geometries))
        g = self.geometries
        start = int(g.vertex_offsets[index])
        count = int(g.vertex_counts[index])
        vertices = self.vertex_chunks[int(g.vertex_chunk_indices[index])]
        values = vertices[start:start + count]
        offset = int(g.index_offsets[index])
        indices = self.index_chunks[int(g.index_chunk_indices[index])]
        triangles = indices[offset:offset + int(g.index_counts[index])].reshape(-1, 3)
        return Mesh(values[:, :3], _readonly(triangles - start),
                    values[:, 3:6] if self.vertex_stride == 6 else None)

    def instance_mesh(self, index: int, *, world_coordinates: bool = True) -> Mesh:
        """Materialize one placement; reflected placements reverse winding.

        ``world_coordinates=False`` keeps the origin rebasing, if any.
        Normals use the inverse transpose and are normalized after placement.
        """
        import numpy as np

        index = _index(index, len(self.instances))
        mesh = self.mesh(int(self.instances.geometry_indices[index]))
        matrix = self.instances.matrices[index].astype(np.float64)
        if world_coordinates:
            matrix = self.world_from_model @ matrix
        vertices = mesh.vertices @ matrix[:3, :3].T + matrix[:3, 3]
        triangles = mesh.triangles
        if int(self.instances.flags[index]) & 1:
            triangles = triangles[:, [0, 2, 1]]
        normals = None
        if mesh.normals is not None:
            normals = mesh.normals @ np.linalg.inv(matrix[:3, :3])
            lengths = np.linalg.norm(normals, axis=1, keepdims=True)
            np.divide(normals, lengths, out=normals, where=lengths > 0)
            normals = _readonly(normals)
        return Mesh(_readonly(vertices), _readonly(triangles), normals)


def _index(value: int, count: int) -> int:
    import operator
    index = operator.index(value)
    if index < 0 or index >= count:
        raise IndexError(index)
    return index


def _readonly(array):
    array.setflags(write=False)
    return array


class GeometryError(RuntimeError):
    """Preparation failed; ``report`` remains owned and readable after file close."""

    def __init__(self, message: str, status: int, report: GeometryReport | None):
        super().__init__(message)
        self.status = status
        self.report = report


class _Span(ctypes.Structure):
    _fields_ = [("ptr", ctypes.c_void_p), ("len", ctypes.c_uint64)]


# This order is part of include/slopifc_geometry.h, native geometry ABI v1.
class _Descriptor(ctypes.Structure):
    _fields_ = [
        ("abi_version", ctypes.c_uint32), ("descriptor_size", ctypes.c_uint32),
        ("feature_flags", ctypes.c_uint32), ("vertex_stride", ctypes.c_uint32),
        *[(name, ctypes.c_uint32) for name in (
            "geometry_count", "instance_count", "batch_count", "material_count",
            "entity_count", "reserved0")],
        *[(name, _Span) for name in (
            "geometry_vertex_offsets", "geometry_vertex_counts", "geometry_index_offsets",
            "geometry_index_counts", "geometry_bounds", "geometry_representation_item_ids",
            "instance_geometry_indices", "instance_material_indices", "instance_entity_indices",
            "instance_matrices", "instance_flags", "batch_geometry_indices", "batch_material_indices",
            "batch_instance_offsets", "batch_instance_counts", "batch_flags", "material_rgba",
            "material_name_data", "material_name_offsets", "entity_express_ids", "entity_type_ids",
            "model_origin", "world_from_model", "model_bounds", "vertex_chunks", "index_chunks",
            "geometry_vertex_chunk_indices", "geometry_index_chunk_indices")],
    ]


@functools.cache
def _configure(lib) -> None:
    lib.slopifc_geometry_abi_version.argtypes = []
    lib.slopifc_geometry_abi_version.restype = ctypes.c_uint32
    if lib.slopifc_geometry_abi_version() != 1:
        raise ImportError("slopifc native library has an incompatible geometry ABI version")
    lib.slopifc_geometry_prepare.argtypes = [ctypes.c_void_p, ctypes.c_uint32,
                                            ctypes.POINTER(ctypes.c_void_p)]
    lib.slopifc_geometry_prepare.restype = ctypes.c_uint32
    if hasattr(lib, "slopifc_python_geometry_prepare"):
        lib.slopifc_python_geometry_prepare.argtypes = [
            ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_void_p),
        ]
        lib.slopifc_python_geometry_prepare.restype = ctypes.c_uint32
    if hasattr(lib, "slopifc_python_geometry_prepare_quality"):
        lib.slopifc_python_geometry_prepare_quality.argtypes = [
            ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
            ctypes.POINTER(_CurveQuality), ctypes.POINTER(ctypes.c_void_p),
        ]
        lib.slopifc_python_geometry_prepare_quality.restype = ctypes.c_uint32
    if hasattr(lib, "slopifc_geometry_prepare_selected"):
        lib.slopifc_geometry_prepare_selected.argtypes = [
            ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64),
            ctypes.c_uint64, ctypes.POINTER(ctypes.c_void_p),
        ]
        lib.slopifc_geometry_prepare_selected.restype = ctypes.c_uint32
    lib.slopifc_geometry_descriptor.argtypes = [ctypes.c_void_p]
    lib.slopifc_geometry_descriptor.restype = ctypes.POINTER(_Descriptor)
    lib.slopifc_geometry_close.argtypes = [ctypes.c_void_p]
    lib.slopifc_geometry_close.restype = None
    if hasattr(lib, "slopifc_geometry_prepare_reported"):
        lib.slopifc_geometry_prepare_reported.argtypes = [
            ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint64,
            ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64), ctypes.c_uint64,
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p),
        ]
        lib.slopifc_geometry_prepare_reported.restype = ctypes.c_uint32
        lib.slopifc_geometry_report_json.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_uint64)]
        lib.slopifc_geometry_report_json.restype = ctypes.c_uint32
        lib.slopifc_geometry_report_close.argtypes = [ctypes.c_void_p]
        lib.slopifc_geometry_report_close.restype = None
    if hasattr(lib, "slopifc_geometry_prepare_quality"):
        lib.slopifc_geometry_prepare_quality.argtypes = [
            ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint64,
            ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64), ctypes.c_uint64,
            ctypes.POINTER(_CurveQuality), ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p),
        ]
        lib.slopifc_geometry_prepare_quality.restype = ctypes.c_uint32


def _selected_ids(model: File, options: GeometryOptions) -> set[int] | None:
    selected = None
    if options.express_ids is not None:
        selected = set()
        for value in options.express_ids:
            if isinstance(value, bool) or not isinstance(value, Integral):
                raise TypeError("express_ids must contain integers")
            if not 0 <= value <= 0xffff_ffff_ffff_ffff:
                raise ValueError("express_ids must be unsigned 64-bit integers")
            selected.add(int(value))
    if options.entity_types is not None:
        if isinstance(options.entity_types, (str, bytes)):
            raise TypeError("entity_types must be a sequence of type names")
        typed = set()
        for name in options.entity_types:
            if not isinstance(name, str):
                raise TypeError("entity_types must contain strings")
            if not name or "\0" in name:
                raise ValueError("entity_types must contain non-empty names without NUL")
            typed.update(map(int, model.fast_by_type_ids(name, options.include_subtypes)))
        selected = typed if selected is None else selected.intersection(typed)
    return selected


def prepare_geometry(model: File, options: GeometryOptions | None = None, *, copy: bool = True,
                     workers: int = 1, implicit_instancing: bool = False) -> Geometry:
    """Tessellate a model into owned arrays. Requires ``slopifc[numpy]``."""
    try:
        import numpy as np
    except ImportError as exc:
        raise ImportError('Python geometry requires NumPy: pip install "slopifc[numpy]"') from exc
    from . import _lib, _last_error, _NativeOwner, _OWNED_GEOMETRY_SNAPSHOT, _OWNED_GEOMETRY_REPORT

    if options is None:
        options = GeometryOptions()
    if not isinstance(options, GeometryOptions):
        raise TypeError("options must be GeometryOptions or None")
    if not isinstance(copy, bool):
        raise TypeError("copy must be bool")
    flags = options._flags()
    if isinstance(workers, bool) or not isinstance(workers, Integral) or not 1 <= workers <= 32:
        raise ValueError("workers must be an integer from 1 to 32")
    if not isinstance(implicit_instancing, bool):
        raise TypeError("implicit_instancing must be bool")
    optimized = workers > 1 or implicit_instancing
    if optimized and (options.diagnostics != "off"
                      or options.express_ids is not None or options.entity_types is not None):
        raise ValueError("workers and implicit instancing require full snapshots with diagnostics off")
    quality = None if options.curve_quality is None else options.curve_quality._native()
    snapshot_owner = _NativeOwner(_OWNED_GEOMETRY_SNAPSHOT)
    report_owner = _NativeOwner(_OWNED_GEOMETRY_REPORT)
    handle = snapshot_owner.pointer
    report_handle = report_owner.pointer
    report = None
    try:
        # Guard the native call too: a pending signal can raise as ctypes returns.
        # ctypes releases the GIL: serialize preparation and close on this file.
        with model._lock:
            if not model._handle:
                raise ValueError("IFC file is closed")
            _configure(_lib)
            selected = _selected_ids(model, options)
            if optimized and quality is not None:
                call = getattr(_lib, "slopifc_python_geometry_prepare_quality", None)
                if call is None:
                    raise RuntimeError("native library does not support parallel or instanced curve sampling")
                status = call(model._handle, flags, int(workers), implicit_instancing,
                              ctypes.byref(quality), ctypes.byref(handle))
            elif optimized:
                status = _lib.slopifc_python_geometry_prepare(
                    model._handle, flags, int(workers), implicit_instancing, ctypes.byref(handle))
            elif options.diagnostics != "off" or quality is not None:
                call = getattr(_lib, "slopifc_geometry_prepare_quality" if quality is not None else "slopifc_geometry_prepare_reported", None)
                if call is None:
                    raise RuntimeError("native library does not support the requested geometry options")
                ids = None if selected is None else (ctypes.c_uint64 * len(selected))(*selected)
                extra = () if quality is None else (ctypes.byref(quality),)
                status = call(model._handle, flags, ("off", "best_effort", "strict").index(options.diagnostics),
                              options.diagnostic_capacity, int(selected is not None), ids,
                              0 if selected is None else len(selected), *extra, ctypes.byref(handle), ctypes.byref(report_handle))
                message = _last_error() if status else ""
                if report_handle:
                    pointer, length = ctypes.c_void_p(), ctypes.c_uint64()
                    if _lib.slopifc_geometry_report_json(report_handle, ctypes.byref(pointer), ctypes.byref(length)):
                        raise MemoryError(f"{message + '; ' if message else ''}geometry report allocation failed")
                    report = _decode_geometry_report(ctypes.string_at(pointer, length.value))
            elif selected is None:
                status = _lib.slopifc_geometry_prepare(model._handle, flags, ctypes.byref(handle))
            else:
                call = getattr(_lib, "slopifc_geometry_prepare_selected", None)
                if call is None:
                    raise RuntimeError("native library does not support geometry selection")
                ids = (ctypes.c_uint64 * len(selected))(*selected)
                status = call(model._handle, flags, ids, len(ids), ctypes.byref(handle))
            if status:
                message = message if options.diagnostics != "off" else _last_error()
                if status == 3:
                    error = MemoryError(message)
                    error.report = report
                    raise error
                if status in (1, 2):
                    raise ValueError(message)
                if options.diagnostics == "off":
                    raise RuntimeError(message)
                raise GeometryError(message, status, report)
        retained = None
        if not copy:
            retained = _RetainedOwner(snapshot_owner, model._lock)
            snapshot_owner = None
        result = _copy_geometry(_lib.slopifc_geometry_descriptor(handle).contents, report, owner=retained)
        return _instance_shared_ranges(result) if implicit_instancing else result
    finally:
        try:
            if snapshot_owner is not None and handle:
                snapshot_owner.close()
        finally:
            if report_handle:
                report_owner.close()


def _instance_shared_ranges(snapshot: Geometry) -> Geometry:
    """Group native aliases after all per-item precision checks are complete."""
    import numpy as np

    g, inst = snapshot.geometries, snapshot.instances
    source = g.representation_item_ids[inst.geometry_indices]
    keys = (g.vertex_chunk_indices.astype(np.uint64) << 32) | g.vertex_offsets
    _, first, remap = np.unique(keys, return_index=True, return_inverse=True)
    if len(first) == len(g):
        return replace(snapshot, instances=replace(inst, representation_item_ids=_readonly(source)))
    geometry = remap.reshape(-1)[inst.geometry_indices].astype(np.uint32)
    order = np.lexsort((inst.entity_indices, inst.flags, inst.material_indices, geometry))
    instances = InstanceTable(*(_readonly(col[order]) for col in (
        geometry, inst.material_indices, inst.entity_indices, inst.matrices, inst.flags, source)))
    groups = (instances.geometry_indices, instances.material_indices, instances.flags)
    changes = np.logical_or.reduce([col[1:] != col[:-1] for col in groups])
    offsets = np.flatnonzero(np.r_[True, changes]).astype(np.uint32)
    counts = np.diff(offsets, append=len(order)).astype(np.uint32)
    batches = BatchTable(_readonly(groups[0][offsets]), _readonly(groups[1][offsets]),
                         _readonly(offsets), _readonly(counts), _readonly(groups[2][offsets]))
    masters = GeometryTable(**{
        field.name: None if (col := getattr(g, field.name)) is None else _readonly(col[first])
        for field in fields(g)
    })
    return replace(snapshot, geometries=masters, instances=instances, batches=batches)


class _RetainedOwner:
    """Shared lifetime and serialization for every exported native span."""

    def __init__(self, native, lock):
        self.lock = lock
        self.native = native

    def __del__(self):
        native = getattr(self, "native", None)
        if native is None:
            return
        def release():
            if native.pointer:
                native.close()
        finalize(self.lock, release)


class _NativeArrayBuffer:
    # NumPy retains this object as its actual base. The read-only flag in the
    # array interface prevents setflags(write=True), including on derived views.
    def __init__(self, pointer, length, dtype, owner):
        self.owner = owner
        self.__array_interface__ = dict(version=3, shape=(length,),
                                        typestr=dtype.str, data=(pointer, True))


def _copy_geometry(descriptor, report=None, *, owner=None) -> Geometry:
    import numpy as np

    if descriptor.abi_version != 1 or descriptor.descriptor_size != ctypes.sizeof(_Descriptor):
        raise RuntimeError("incompatible native geometry descriptor")
    if descriptor.vertex_stride not in (3, 6) or descriptor.reserved0:
        raise RuntimeError("invalid native geometry descriptor")

    def copy(span, dtype, shape=None):
        dtype = np.dtype(dtype)
        if span.len and not span.ptr:
            raise RuntimeError("null geometry buffer")
        if owner is not None and span.len:
            array = np.asarray(_NativeArrayBuffer(span.ptr, span.len, dtype, owner))
        elif span.len:
            buffer = (ctypes.c_ubyte * (span.len * dtype.itemsize)).from_address(span.ptr)
            array = np.frombuffer(buffer, dtype=dtype).copy()
        else:
            array = np.empty(0, dtype=dtype)
        return _readonly(array.reshape(shape) if shape is not None else array)

    def column(name, dtype, shape=None):
        return copy(getattr(descriptor, name), dtype, shape)

    def chunks(name, dtype, shape=None):
        span = getattr(descriptor, name)
        if not span.len:
            return ()
        spans = (_Span * span.len).from_address(span.ptr)
        return tuple(copy(part, dtype, shape) for part in spans)

    d = descriptor
    names = ctypes.string_at(d.material_name_data.ptr, d.material_name_data.len)
    offsets = column("material_name_offsets", "uint32", (d.material_count + 1,))
    return Geometry(
        vertex_stride=d.vertex_stride,
        vertex_chunks=chunks("vertex_chunks", "float32", (-1, d.vertex_stride)),
        index_chunks=chunks("index_chunks", "uint32"),
        geometries=GeometryTable(
            **{name: column("geometry_" + name, "uint32", (d.geometry_count,)) for name in (
                "vertex_offsets", "vertex_counts", "vertex_chunk_indices",
                "index_offsets", "index_counts", "index_chunk_indices")},
            bounds=column("geometry_bounds", "float32", (d.geometry_count, 2, 3))
                if d.feature_flags & 1 else None,
            representation_item_ids=column("geometry_representation_item_ids", "uint64", (d.geometry_count,))),
        instances=InstanceTable(
            **{name: column("instance_" + name, "uint32", (d.instance_count,)) for name in (
                "geometry_indices", "material_indices", "entity_indices")},
            matrices=column("instance_matrices", "float32", (-1, 4, 4)).transpose(0, 2, 1),
            flags=column("instance_flags", "uint8", (d.instance_count,))),
        batches=BatchTable(
            **{name: column("batch_" + name, "uint32", (d.batch_count,)) for name in (
                "geometry_indices", "material_indices", "instance_offsets", "instance_counts")},
            flags=column("batch_flags", "uint8", (d.batch_count,))),
        materials=MaterialTable(
            rgba=column("material_rgba", "float32", (d.material_count, 4)),
            names=tuple(names[int(a):int(b)].decode("utf-8") for a, b in zip(offsets, offsets[1:]))),
        entities=RenderEntityTable(
            express_ids=column("entity_express_ids", "uint64", (d.entity_count,)),
            type_ids=column("entity_type_ids", "uint16", (d.entity_count,))),
        model_origin=column("model_origin", "float64", (3,)),
        world_from_model=column("world_from_model", "float64", (4, 4)).T,
        model_bounds=column("model_bounds", "float32", (2, 3)),
        report=report,
    )
