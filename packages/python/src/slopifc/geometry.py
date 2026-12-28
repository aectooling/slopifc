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
    from . import Entity, File, Ref


class _GeometryMeasurements(TypedDict, total=False):
    chord_error_metres: float
    max_deviation_metres: float


class GeometryDiagnosticRecord(_GeometryMeasurements):
    """One cause per product, or per solid for non_planar_face. IDs name the first occurrence."""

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


_MODES = ("off", "best_effort", "strict")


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

    Set crease_normals=True for smooth shading with sharp edges above 30
    degrees. This splits vertices when include_normals=True. Leave it off
    for topology operations that require shared indices across sharp edges.

    Adaptive sampling defaults to 0.5 mm chord error and 0.35 radians.
    Set curve_quality=None for legacy fixed-angle sampling.
    Enable analytical and/or void scopes to include those products too.
    By default an origin near the model is subtracted from placements, so models
    far from zero keep their precision: the centre of the bounds, or of the
    densest part when elements are too far apart. ``world_from_model`` restores
    that translation, in metres. ``coordinate_to_origin=False`` keeps placements
    in world coordinates.

    Set representation, context_id and/or target_scale to select matching
    root representations only. Missing matches skip the product. A scale
    of 0.05 denotes 1:20. Omit all three for normal physical selection.
    """

    building: bool = True
    analytical: bool = False
    void: bool = False
    subtract_openings: bool = True
    coordinate_to_origin: bool = True
    include_bounds: bool = True
    include_normals: bool = True
    express_ids: Sequence[int | Entity | Ref] | None = None
    entity_types: Sequence[str] | None = None
    include_subtypes: bool = True
    diagnostics: Literal["off", "best_effort", "strict"] = "off"
    diagnostic_capacity: int = 0
    curve_quality: CurveQuality | None = CurveQuality.adaptive()
    crease_normals: bool = False
    representation: str | None = None
    context_id: int | None = None
    target_scale: float | None = None

    def _selector(self):
        name, context, scale = self.representation, self.context_id, self.target_scale
        if name is not None:
            if not isinstance(name, str):
                raise TypeError("representation must be a string")
            if not name.strip() or "\0" in name:
                raise ValueError("representation must be non-empty and contain no NUL")
            name = name.encode("utf-8")
        if context is not None:
            if isinstance(context, bool) or not isinstance(context, Integral):
                raise TypeError("context_id must be an integer")
            context = int(context)
            if not 0 < context < 2**64:
                raise ValueError("context_id must be a positive unsigned 64-bit integer")
        if scale is not None:
            if isinstance(scale, bool) or not isinstance(scale, Real):
                raise TypeError("target_scale must be a number")
            try:
                scale = float(scale)
            except OverflowError as exc:
                raise ValueError("target_scale must be finite and positive") from exc
            if not math.isfinite(scale) or scale <= 0:
                raise ValueError("target_scale must be finite and positive")
        return name, context, scale

    def _flags(self) -> int:
        if self.curve_quality is not None and not isinstance(self.curve_quality, CurveQuality):
            raise TypeError("curve_quality must be CurveQuality or None")
        if self.diagnostics not in _MODES:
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
            ("include_bounds", 0x80), ("include_normals", 0x100), ("crease_normals", 0x1000),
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
class ProductCounts:
    """Products with a body to build, and how many of them are in the result.

    Counted with diagnostics off too. ``left_out`` counts missing products.
    ``opening_fallbacks`` counts products where one or more openings could
    not be cut as requested. Prepare again with ``diagnostics="best_effort"``
    for the reasons.
    """

    with_body: int = 0
    emitted: int = 0
    left_out: int = 0
    opening_fallbacks: int = 0


@dataclass(frozen=True)
class Mesh:
    """One mesh, with local triangle indices and optional vertex normals."""

    vertices: np.ndarray
    triangles: np.ndarray
    normals: np.ndarray | None


@dataclass(frozen=True)
class BodyTable:
    """Read-only instance columns. Area is in m² and volume in m³.

    Volume is NaN wherever ``closed`` is false. The rows follow
    ``Geometry.instances``, including multiple instances of a product.
    """

    closed: np.ndarray
    area: np.ndarray
    volume: np.ndarray

    def __len__(self) -> int:
        return len(self.closed)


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
    products: ProductCounts = ProductCounts()

    def bodies(self) -> BodyTable:
        """Measure the drawn triangles, including any opening cuts applied.

        Each shape is checked once on first use. Shading seams match by exact
        local position. An open, non-manifold or degenerate mesh has an area
        but no volume. The result is cached on this snapshot.
        """
        return self._bodies

    @functools.cached_property
    def _bodies(self) -> BodyTable:
        return _measure_bodies(self)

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

    def __reduce__(self):
        args = (self.args[0] if self.args else "", self.status, self.report)
        state = {k: v for k, v in self.__dict__.items() if k not in ("status", "report")}
        return (type(self), args, state) if state else (type(self), args)


class _Span(ctypes.Structure):
    _fields_ = [("ptr", ctypes.c_void_p), ("len", ctypes.c_uint64)]


# These orders are part of include/slopifc_geometry.h, native geometry ABI v2.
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
        *[(name, ctypes.c_uint64) for name in (
            "products_with_body", "products_emitted", "products_left_out")],
    ]


def _measure_bodies(snapshot: Geometry) -> BodyTable:
    import numpy as np
    from . import _lib, _last_error

    # Borrow the same columns for copied arrays, retained buffers and batches.
    # Keep contiguous temporaries and both arrays of chunk spans alive through
    # the call. The native side needs no model or geometry handle.
    buffers = []

    def span(array, dtype):
        values = np.require(array, dtype=dtype, requirements=["C", "A"])
        buffers.append(values)
        return _Span(values.ctypes.data, values.size)

    def chunks(arrays, dtype):
        parts = (_Span * len(arrays))(*(span(a, dtype) for a in arrays))
        buffers.append(parts)
        return _Span(ctypes.addressof(parts), len(parts))

    g, inst = snapshot.geometries, snapshot.instances
    n = len(inst)
    d = _Descriptor(abi_version=2, descriptor_size=ctypes.sizeof(_Descriptor),
                    vertex_stride=snapshot.vertex_stride, geometry_count=len(g), instance_count=n,
                    vertex_chunks=chunks(snapshot.vertex_chunks, np.float32),
                    index_chunks=chunks(snapshot.index_chunks, np.uint32),
                    instance_geometry_indices=span(inst.geometry_indices, np.uint32),
                    instance_matrices=span(inst.matrices.transpose(0, 2, 1), np.float32))
    for name in ("vertex_offsets", "vertex_counts", "vertex_chunk_indices",
                 "index_offsets", "index_counts", "index_chunk_indices"):
        setattr(d, "geometry_" + name, span(getattr(g, name), np.uint32))
    closed = np.empty(n, dtype=np.bool_)
    area = np.empty(n, dtype=np.float64)
    volume = np.empty(n, dtype=np.float64)
    _configure(_lib)
    status = _lib.slopifc_native_geometry_bodies(
        ctypes.byref(d), n, closed.ctypes.data, area.ctypes.data, volume.ctypes.data)
    if status:
        _raise_status(status, _last_error(), snapshot.report)
    return BodyTable(_readonly(closed), _readonly(area), _readonly(volume))


class _Options(ctypes.Structure):
    _fields_ = [
        *[(name, ctypes.c_uint32) for name in (
            "abi_version", "descriptor_size", "flags", "workers", "instancing", "mode")],
        ("diagnostic_capacity", ctypes.c_uint64),
        ("selected", ctypes.c_uint32), ("reserved", ctypes.c_uint32),
        ("express_ids", ctypes.POINTER(ctypes.c_uint64)), ("express_id_count", ctypes.c_uint64),
        ("curve_quality", ctypes.POINTER(_CurveQuality)),
    ]


class _OptionsV2(_Options):
    _fields_ = [
        ("selector_flags", ctypes.c_uint32), ("selector_reserved", ctypes.c_uint32),
        ("identifier", ctypes.c_char_p), ("identifier_len", ctypes.c_uint64),
        ("context_id", ctypes.c_uint64), ("target_scale", ctypes.c_double),
    ]


def _native_options(model: File, options: GeometryOptions, workers: int | None, instancing=False) -> _Options:
    """Caller holds the model lock; ctypes keeps the arrays the result points at."""
    flags = options._flags()
    selected = _selected_ids(model, options)
    name, context, scale = options._selector()
    bits = int(name is not None) | (2 if context is not None else 0) | (4 if scale is not None else 0)
    layout = _OptionsV2 if bits else _Options
    result = layout(2 if bits else 1, ctypes.sizeof(layout), flags, int(workers or 0), instancing,
                    _MODES.index(options.diagnostics), options.diagnostic_capacity)
    if bits:
        result.selector_flags = bits
        result.identifier, result.identifier_len = name, len(name) if name is not None else 0
        result.context_id, result.target_scale = context or 0, scale or 0
    if selected is not None:
        result.selected = 1
        result.express_ids = (ctypes.c_uint64 * len(selected))(*selected)
        result.express_id_count = len(selected)
    if options.curve_quality is not None:
        result.curve_quality = ctypes.pointer(options.curve_quality._native())
    return result


def _check_workers(workers) -> None:
    if workers is not None and (isinstance(workers, bool) or not isinstance(workers, Integral)
                                or not 1 <= workers <= 32):
        raise ValueError("workers must be None (automatic) or an integer from 1 to 32")


def _raise_status(status: int, message: str, report: GeometryReport | None):
    if status == 5:
        error = MemoryError(message)
        error.report = report
        raise error
    if status in (1, 3):
        raise ValueError(message)
    raise GeometryError(message, status, report)


@functools.cache
def _configure(lib) -> None:
    lib.slopifc_geometry_abi_version.argtypes = []
    lib.slopifc_geometry_abi_version.restype = ctypes.c_uint32
    if lib.slopifc_geometry_abi_version() != 2:
        raise ImportError("slopifc native library has an incompatible geometry ABI version")
    pointer = ctypes.c_void_p
    for name, args, result in (
        ("native_geometry_prepare", [pointer, ctypes.POINTER(_Options), pointer,
                                     ctypes.POINTER(pointer), ctypes.POINTER(pointer)], ctypes.c_uint32),
        ("native_geometry_report_json", [pointer, ctypes.POINTER(pointer),
                                         ctypes.POINTER(ctypes.c_uint64)], ctypes.c_uint32),
        ("native_geometry_bodies", [ctypes.POINTER(_Descriptor), ctypes.c_uint64, pointer,
                                    pointer, pointer], ctypes.c_uint32),
        ("geometry_opening_fallbacks", [pointer], ctypes.c_uint64),
        ("geometry_descriptor", [pointer], ctypes.POINTER(_Descriptor)),
        ("geometry_close", [pointer], None),
    ):
        call = getattr(lib, "slopifc_" + name)
        call.argtypes, call.restype = args, result


def _report_dict(lib, handle) -> GeometryReport:
    pointer, length = ctypes.c_void_p(), ctypes.c_uint64()
    if lib.slopifc_native_geometry_report_json(handle, ctypes.byref(pointer), ctypes.byref(length)):
        raise MemoryError("geometry report allocation failed")
    return _decode_geometry_report(ctypes.string_at(pointer, length.value))


def _selected_ids(model: File, options: GeometryOptions) -> set[int] | None:
    from . import _id_array

    selected = None
    if options.express_ids is not None:
        selected = set(_id_array(model, options.express_ids))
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


def _prepare_native(model, file, options, workers, snapshot_owner, *, instancing=False, cancellation=None):
    """Prepare into the caller's owner under the model lock, without materializing arrays."""
    from . import _lib, _last_error, _NativeOwner, _OWNED_GEOMETRY_REPORT

    _configure(_lib)
    native = _native_options(model, options, workers, instancing)
    diagnostics = _NativeOwner(_OWNED_GEOMETRY_REPORT)
    try:
        status = _lib.slopifc_native_geometry_prepare(
            file, ctypes.byref(native), cancellation, ctypes.byref(snapshot_owner.pointer),
            ctypes.byref(diagnostics.pointer))
        message = _last_error() if status else ""
        report = _report_dict(_lib, diagnostics.pointer) if diagnostics.pointer else None
        if status:
            _raise_status(status, message, report)
        return report
    finally:
        if diagnostics.pointer:
            diagnostics.close()


def prepare_geometry(model: File, options: GeometryOptions | None = None, *, copy: bool = True,
                     workers: int | None = None, implicit_instancing: bool = False) -> Geometry:
    """Tessellate a model into owned arrays. Requires ``slopifc[numpy]``.

    ``workers=None`` chooses the number of native threads from the machine and
    the model. The arrays do not depend on it.
    """
    try:
        import numpy as np
    except ImportError as exc:
        raise ImportError('Python geometry requires NumPy: pip install "slopifc[numpy]"') from exc
    from . import _lib, _NativeOwner, _OWNED_GEOMETRY_SNAPSHOT

    if options is None:
        options = GeometryOptions()
    if not isinstance(options, GeometryOptions):
        raise TypeError("options must be GeometryOptions or None")
    if not isinstance(copy, bool):
        raise TypeError("copy must be bool")
    _check_workers(workers)
    if not isinstance(implicit_instancing, bool):
        raise TypeError("implicit_instancing must be bool")
    snapshot_owner = _NativeOwner(_OWNED_GEOMETRY_SNAPSHOT)
    handle = snapshot_owner.pointer
    try:
        # Guard the native call too: a pending signal can raise as ctypes returns.
        # ctypes releases the GIL: serialize preparation and close on this file.
        with model._lock:
            file = model._open()  # keeps the native file if another thread closes it
            report = _prepare_native(model, file, options, workers, snapshot_owner, instancing=implicit_instancing)
        retained = None
        if not copy:
            retained = _RetainedOwner(snapshot_owner, model._lock)
            snapshot_owner = None
        result = _copy_geometry(_lib.slopifc_geometry_descriptor(handle).contents, report, owner=retained,
                                opening_fallbacks=_lib.slopifc_geometry_opening_fallbacks(handle))
        return _instance_shared_ranges(result) if implicit_instancing else result
    finally:
        if snapshot_owner is not None and handle:
            snapshot_owner.close()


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


def _copy_geometry(descriptor, report=None, *, owner=None, opening_fallbacks=0) -> Geometry:
    import numpy as np

    if descriptor.abi_version != 2 or descriptor.descriptor_size != ctypes.sizeof(_Descriptor):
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
            names=tuple(names[int(a):int(b)].decode("utf-8", "surrogateescape") for a, b in zip(offsets, offsets[1:]))),
        entities=RenderEntityTable(
            express_ids=column("entity_express_ids", "uint64", (d.entity_count,)),
            type_ids=column("entity_type_ids", "uint16", (d.entity_count,))),
        model_origin=column("model_origin", "float64", (3,)),
        world_from_model=column("world_from_model", "float64", (4, 4)).T,
        model_bounds=column("model_bounds", "float32", (2, 3)),
        report=report,
        products=ProductCounts(d.products_with_body, d.products_emitted, d.products_left_out, opening_fallbacks),
    )
