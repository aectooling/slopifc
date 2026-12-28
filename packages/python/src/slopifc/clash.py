"""Single-model clash detection over native geometry, without copying meshes."""
from __future__ import annotations

import ctypes
import json
import math
from collections.abc import Sequence
from dataclasses import dataclass, field, replace
from numbers import Integral, Real
from typing import TYPE_CHECKING, Literal

from . import _id_array, _last_error, _lib, _NativeOwner, _OWNED_GEOMETRY_REPORT, _OWNED_GEOMETRY_SNAPSHOT
from .geometry import (
    GeometryError, GeometryOptions, GeometryReport, _Options as _GeometryOptions,
    _check_workers, _configure, _native_options, _prepare_native, _raise_status, _report_dict, _selected_ids,
)

if TYPE_CHECKING:
    from . import CancellationToken, EditableFile, File

_Point = tuple[float, float, float]
_OWNED_CLASH_REPORT = 14


@dataclass(frozen=True)
class ClashElement:
    """Product metadata captured at the checked revision."""

    express_id: int
    global_id: str
    ifc_class: str
    name: str
    storey: str
    storey_global_id: str
    elevation: float | None


@dataclass(frozen=True)
class Clash:
    """A penetration or a gap. All distances and world coordinates are in metres."""

    id: str
    kind: Literal["hard", "clearance"]
    a: ClashElement
    b: ClashElement
    distance: float
    point: _Point
    bounds_min: _Point
    bounds_max: _Point
    containment: bool
    witness_a: _Point
    witness_b: _Point

    @property
    def depth(self) -> float | None:
        return self.distance if self.kind == "hard" else None

    @property
    def clearance(self) -> float | None:
        return self.distance if self.kind == "clearance" else None


@dataclass(frozen=True)
class ClashReport(Sequence[Clash]):
    """Owned findings. Partial indicates a finding limit, independent of geometry coverage.

    excluded_pairs counts candidate pairs rejected by relationship filters.
    Distinct selections can contribute both orientations of one product pair.
    """

    clashes: tuple[Clash, ...]
    partial: bool
    work: int
    peak_bytes: int
    excluded_pairs: int
    raw_json: str = field(repr=False)
    geometry_report: GeometryReport | None = field(repr=False)
    opening_fallbacks: int
    geometry_report_b: GeometryReport | None = field(default=None, repr=False)

    @property
    def geometry_report_a(self) -> GeometryReport | None:
        """The first preparation's report. Equal selectors share one report."""
        return self.geometry_report

    def __len__(self) -> int:
        return len(self.clashes)

    def __getitem__(self, index):
        return self.clashes[index]


def _element(row) -> ClashElement:
    return ClashElement(int(row["express_id"]), row["guid"], row["ifc_class"], row["name"],
                        row["storey"], row["storey_guid"], row["elevation_m"])


def _finding(row) -> Clash:
    kind = row["kind"]
    distance = row[{"hard": "penetration_depth_m", "clearance": "clearance_distance_m"}[kind]]
    lo, hi = row["clash_aabb"]
    return Clash(row["clash_id"], kind, _element(row["a"]), _element(row["b"]), distance,
                 tuple(row["contact_point"]), tuple(lo), tuple(hi), row["containment"],
                 tuple(row["witness_a"]), tuple(row["witness_b"]))


_u32, _u64, _ptr = ctypes.c_uint32, ctypes.c_uint64, ctypes.c_void_p


class _Options(ctypes.Structure):
    _fields_ = [
        ("abi_version", _u32), ("descriptor_size", _u32), ("flags", _u32), ("exclusion_flags", _u32),
        ("hard_tolerance_m", ctypes.c_double), ("clearance_m", ctypes.c_double),
        ("work_budget", _u64), ("memory_limit_bytes", _u64), ("max_findings", _u32), ("set_flags", _u32),
        ("set_a", ctypes.POINTER(_u64)), ("set_a_count", _u64),
        ("set_b", ctypes.POINTER(_u64)), ("set_b_count", _u64),
    ]


class _Text(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("ptr", _ptr), ("len", _u64)]


_lib.slopifc_python_cancellation_flag.argtypes = [_ptr]
_lib.slopifc_python_cancellation_flag.restype = _ptr
_lib.slopifc_native_clash_detect.argtypes = [_ptr, _ptr, ctypes.POINTER(_Options), _ptr, ctypes.POINTER(_ptr)]
_lib.slopifc_native_clash_detect.restype = _u32
_lib.slopifc_native_clash_detect_selected.argtypes = [
    _ptr, ctypes.POINTER(_GeometryOptions), ctypes.POINTER(_GeometryOptions),
    ctypes.POINTER(_Options), _ptr, ctypes.POINTER(_ptr), ctypes.POINTER(_ptr),
    ctypes.POINTER(_ptr), ctypes.POINTER(_u64),
]
_lib.slopifc_native_clash_detect_selected.restype = _u32
_lib.slopifc_native_clash_report_json.argtypes = [_ptr, ctypes.POINTER(_Text)]
_lib.slopifc_native_clash_report_json.restype = _u32


def _selected(model, file, geometry, other, workers, options, flag, report):
    """Prepare both sides against a single borrowed revision and own every output."""
    _configure(_lib)
    # Materialize common filters (which can be generators) once against the
    # checked revision. Exclude out-of-set products before strict diagnostics.
    selected = _selected_ids(model, geometry)
    a_ids = options.set_a[:options.set_a_count] if options.set_flags & 1 else None
    b_ids = options.set_b[:options.set_b_count] if options.set_flags & 2 else None

    def build(side, members):
        ids = selected
        if members is not None:
            ids = set(members) if selected is None else selected.intersection(members)
        filtered = replace(side, express_ids=None if ids is None else list(ids), entity_types=None)
        return _native_options(model, filtered, workers)

    if other is None:
        union = None if a_ids is None or b_ids is None else set(a_ids).union(b_ids)
        left, right = build(geometry, union), None
    else:
        left, right = build(geometry, a_ids), build(other, b_ids)
    first = _NativeOwner(_OWNED_GEOMETRY_REPORT)
    second = _NativeOwner(_OWNED_GEOMETRY_REPORT)
    fallbacks = _u64()
    try:
        status = _lib.slopifc_native_clash_detect_selected(
            file, ctypes.byref(left), ctypes.byref(right) if right is not None else None,
            ctypes.byref(options), flag, ctypes.byref(report.pointer), ctypes.byref(first.pointer),
            ctypes.byref(second.pointer), ctypes.byref(fallbacks))
        message = _last_error() if status else ""
        a = _report_dict(_lib, first.pointer) if first.pointer else None
        b = _report_dict(_lib, second.pointer) if second.pointer else None
        if status:
            _raise_status(status, message, b if b is not None else a)
        return a, b if right is not None else a, fallbacks.value
    finally:
        second.close()
        first.close()


def _run(model, geometry, other, workers, options, flag) -> ClashReport:
    snapshot = _NativeOwner(_OWNED_GEOMETRY_SNAPSHOT)
    report = _NativeOwner(_OWNED_CLASH_REPORT)
    try:
        with model._lock:
            # Keep exactly this file alive through both calls even if closed concurrently.
            file = model._open()
            if other is not None or geometry._selector() != (None, None, None):
                diagnostics, diagnostics_b, fallbacks = _selected(
                    model, file, geometry, other, workers, options, flag, report)
            else:
                diagnostics = _prepare_native(model, file, geometry, workers, snapshot, cancellation=flag)
                diagnostics_b = diagnostics
                fallbacks = _lib.slopifc_geometry_opening_fallbacks(snapshot.pointer)
                status = _lib.slopifc_native_clash_detect(
                    file, snapshot.pointer, ctypes.byref(options), flag, ctypes.byref(report.pointer))
                if status:
                    _raise_status(status, _last_error(), diagnostics)
        text = _Text()
        status = _lib.slopifc_native_clash_report_json(report.pointer, ctypes.byref(text))
        if status:
            _raise_status(status, _last_error(), diagnostics)
        raw = ctypes.string_at(text.ptr, text.len).decode("utf-8")
    finally:
        # The owned-holder operation calls clash_report_close and clears the pointer atomically.
        report.close()
        snapshot.close()
    data = json.loads(raw)
    if data["version"] != 1 or data["count"] != len(data["findings"]):
        raise RuntimeError("incompatible native clash report")
    return ClashReport(tuple(map(_finding, data["findings"])), data["partial"], data["work"],
                       data["peak_bytes"], data["excluded_pairs"], raw, diagnostics, fallbacks, diagnostics_b)


def _distance(value, name):
    if isinstance(value, bool) or not isinstance(value, Real):
        raise TypeError(f"{name} must be a number in metres")
    if not math.isfinite(value) or value < 0:
        raise ValueError(f"{name} must be finite and non-negative")
    return float(value)


def _limit(value, name, bits=64):
    if isinstance(value, bool) or not isinstance(value, Integral):
        raise TypeError(f"{name} must be an integer")
    value = int(value)
    if not 0 <= value < 1 << bits:
        raise ValueError(f"{name} must be an unsigned {bits}-bit integer")
    return value


def _bit(value, name, bit):
    if not isinstance(value, bool):
        raise TypeError(f"{name} must be bool")
    return bit if value else 0


def _side(base, representation, context_id, target_scale):
    # Unspecified fields inherit the common geometry settings independently.
    side = replace(base,
                   representation=base.representation if representation is None else representation,
                   context_id=base.context_id if context_id is None else context_id,
                   target_scale=base.target_scale if target_scale is None else target_scale)
    name, context, scale = side._selector()
    return side, (name.lower() if name is not None else None, context, scale)


def detect_clashes(
    self: File | EditableFile, set_a=None, set_b=None, *,
    tolerance: float = 0.001, clearance: float | None = None, detect_hard: bool = True,
    check_containment: bool = True, ignore_hosted: bool = True, ignore_path_connected: bool = True,
    ignore_same_assembly: bool = True, ignore_connected: bool = False, ignore_non_physical: bool = True,
    max_clashes: int = 10_000, fail_when_limited: bool = False, work_budget: int | None = None,
    memory_limit_bytes: int | None = None, geometry: GeometryOptions | None = None,
    representation_a: str | None = None, representation_b: str | None = None,
    context_id_a: int | None = None, context_id_b: int | None = None,
    target_scale_a: float | None = None, target_scale_b: float | None = None,
    workers: int | None = None, cancellation: CancellationToken | None = None,
) -> ClashReport:
    """Check pairs between two selections of IDs or entities from this model.

    None selects all products, an empty collection selects none. A positive
    clearance adds gap checks. Distances are in metres. Editable models use
    a buffered snapshot of the committed revision without marking it saved.
    Side-specific representation, context ID and target scale override the
    corresponding geometry fields. Products without a match skip that side.
    Findings retain canonical product order even when the selectors differ.
    """
    from . import open_bytes
    from .edit import EditableFile, IfcEditCancelledError, _borrow_token

    _check_workers(workers)
    if geometry is None:
        geometry = GeometryOptions()
    if not isinstance(geometry, GeometryOptions):
        raise TypeError("geometry must be GeometryOptions or None")
    geometry._selector()  # Validate even common fields overridden by both sides.
    options = _Options(1, ctypes.sizeof(_Options))
    options.hard_tolerance_m = _distance(tolerance, "tolerance")
    options.clearance_m = 0 if clearance is None else _distance(clearance, "clearance")
    options.flags = (_bit(detect_hard, "detect_hard", 1) | (2 if options.clearance_m else 0)
                     | _bit(fail_when_limited, "fail_when_limited", 16)
                     | _bit(check_containment, "check_containment", 32))
    if not options.flags & 3:
        raise ValueError("enable detect_hard or supply a positive clearance")
    options.exclusion_flags = (
        _bit(ignore_hosted, "ignore_hosted", 1) | _bit(ignore_path_connected, "ignore_path_connected", 2)
        | _bit(ignore_same_assembly, "ignore_same_assembly", 4) | _bit(ignore_connected, "ignore_connected", 8)
        | _bit(ignore_non_physical, "ignore_non_physical", 16))
    options.max_findings = _limit(max_clashes, "max_clashes", 32)
    if work_budget is not None:
        options.work_budget = _limit(work_budget, "work_budget")
    if memory_limit_bytes is not None:
        options.memory_limit_bytes = _limit(memory_limit_bytes, "memory_limit_bytes")

    a = None if set_a is None else _id_array(self, set_a)
    b = None if set_b is None else _id_array(self, set_b)
    if a is not None:
        options.set_a, options.set_a_count = a, len(a)
        options.set_flags |= 1
    if b is not None:
        options.set_b, options.set_b_count = b, len(b)
        options.set_flags |= 2
    if geometry.express_ids is not None and isinstance(self, EditableFile):
        geometry = self._geometry_options(geometry)
    left, key_a = _side(geometry, representation_a, context_id_a, target_scale_a)
    right, key_b = _side(geometry, representation_b, context_id_b, target_scale_b)
    geometry, other = left, None if key_a == key_b else right
    if key_a == key_b == (None, None, None) and a is not None and b is not None and geometry.express_ids is None:
        geometry = replace(geometry, express_ids=list(set(a).union(b)))

    with _borrow_token(cancellation) as token:
        flag = _lib.slopifc_python_cancellation_flag(token) if token else None
        if token and not flag:
            raise IfcEditCancelledError("cancelled", status=7)
        try:
            if isinstance(self, EditableFile):
                saved = self._buffered_snapshot(None, token)
                saved.receipt.release()
                with open_bytes(saved.bytes, name="<clash snapshot>") as projection:
                    del saved
                    return _run(projection, geometry, other, workers, options, flag)
            return _run(self, geometry, other, workers, options, flag)
        except GeometryError as error:
            if error.status == 7:
                raise IfcEditCancelledError("cancelled", str(error), status=7) from error
            raise
