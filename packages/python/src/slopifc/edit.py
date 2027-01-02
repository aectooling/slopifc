"""Native editing over the slopifc edit ABI v1 (``include/slopifc_native.h``).

``open_for_edit(path)``, ``open_for_edit_bytes(data)`` and ``create()`` return
an :class:`EditableFile`. Each ordinary method is atomic, publishes at most
once and mirrors its TypeScript counterpart in ``@slopifc/wasm``. IDs and
revisions are unsigned 64-bit Python ints. JSON-shaped results (inspection,
ledger, scope, semantics and validation) keep the native JSON, with 64-bit IDs
as decimal strings, like the existing ``File.query_semantics``.

The native owner serializes mutations under its own mutex, including while
ctypes has released the GIL. Methods may be called from several threads.
``close()`` returns immediately, revokes the model and cancels operations in
flight; results already returned stay valid.
"""

from __future__ import annotations

import base64
import ctypes
import difflib
import hashlib
import json
import math
import os
import threading
from collections import deque
from contextlib import contextmanager
from dataclasses import dataclass, field, fields, replace
from enum import IntEnum
from functools import lru_cache, wraps
from numbers import Integral, Real
from typing import Any, Iterable, Iterator, List, Mapping, Optional, Literal, Protocol, Sequence, TypedDict, Union, runtime_checkable

from . import (_lib, Entity, File, TypedValue, BinaryValue, _NUMPY, _LOGICAL, _encode_guid, _encode_type_name, _id, _id_array,
               _require_entity_type)
from . import _edit_abi as abi
from ._ports import PortColumns, PortIds, stage_ports
from .clash import ClashReport, detect_clashes as _detect_clashes
from .edit_values import encode_value, encode_attributes, DERIVED, Enumeration, Ref, _utf8

__all__ = [
    "IfcReader", "EditableFile", "EditEntity", "Transaction", "CancellationToken",
    "open_for_edit", "open_for_edit_bytes", "create", "ifc_enumeration_values",
    "generate_global_id", "edit_features", "mesh_asset",
    "EditState", "ModelState", "RevisionChange", "MutationResult", "BimResult", "NamedEditResult", "ProductRoute",
    "CreatedEntity", "CreatedIds", "BootstrapIds", "ClearHistoryPreflight",
    "ReferenceIndexInfo", "NamedProperty", "EditDiff", "RecordChange", "AttributeChange",
    "BufferedSave", "SaveReceipt", "PathPublication", "DeleteReferrer",
    "IfcEditError", "StaleRevisionError", "ReferencedEntityError", "ClosedModelError",
    "UnsupportedOperationError", "IfcEditCancelledError", "IfcEditOutOfMemoryError",
    "ExternalOutcomeUnknownError",
    "TransactionAbortedError",
    "EditableView", "ViewStamp", "Comparison", "compare",
    "BrepEncoding",
    "BrepItemKind",
    "IfcProfileKind", "IfcSweepKind", "IfcProductKind",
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
]


# ---------------------------------------------------------------- errors



def _camel(name: str) -> str:
    head, *rest = name.split("_")
    return head + "".join(part.capitalize() for part in rest)


class IfcEditError(RuntimeError):
    """A typed edit failure. Branch on :attr:`code`, never on the message.

    :attr:`details` holds the TS ``IfcEditErrorDetails`` fields that apply,
    keyed by their TS names (``requestIndex``, ``entityId`` ...), plus the
    native ``commandIndex`` of a staged command. Snake-case attribute access
    reads the same fields (``error.request_index``), or ``None``.
    """

    def __init__(self, code: str, message: str = "", details: Optional[Mapping[str, Any]] = None,
                 *, status: Optional[int] = None, reason: str = ""):
        self.code = code
        self.status = status
        self.reason = reason
        self.details = dict(details or {})
        text = message or reason or code
        if self.details.get("entityType") and not (self.details.get("column") and self.details["entityType"] in text):
            context = self.details["entityType"]
            if self.details.get("attributeName"):
                context += "." + self.details["attributeName"]
            if "requestIndex" in self.details:
                context = f"row {self.details['requestIndex']}, {context}"
            elif self.details.get("entityId"):
                context = f"#{self.details['entityId']} {context}"
            expected = self.details.get("expectedType") or self.details.get("expectedKind")
            if "schemaArity" in self.details:
                expected = f"{self.details['schemaArity']} attributes"
            text = f"{context}: {text}" + (f", expected {expected}" if expected else "")
        elif code == "entity_referenced" and self.details.get("referrers"):
            referrers = self.details["referrers"]
            shown = ", ".join(
                f"#{ref.entity_id} {ref.entity_type} -> #{ref.referenced_id}"
                for ref in referrers[:3]
            )
            total = self.details.get("referrerCount", len(referrers))
            extra = f", +{total - len(referrers[:3])} more" if total > 3 else ""
            text = f"{text} ({shown}{extra})"
        super().__init__(f"{code}: {text}")

    def __getattr__(self, name: str):
        if name.startswith("_") or name in ("code", "status", "reason", "details"):
            raise AttributeError(name)
        details = self.__dict__.get("details", {})
        key = "referrerCount" if name == "referrer_count" else _camel(name)
        return details.get(key)


class StaleRevisionError(IfcEditError):
    """``stale_revision``: an ``expected_revision`` no longer matches."""


class ReferencedEntityError(IfcEditError):
    """``entity_referenced``: surviving rows still reference a delete target.

    :attr:`referrers` lists every (holder, target) pair sorted by target and
    then holder; :attr:`referrer_count` is the exact total.
    """

    @property
    def referrers(self) -> tuple:
        return tuple(self.details.get("referrers", ()))


class ClosedModelError(IfcEditError):
    """``closed_model``: the model was closed."""


class UnsupportedOperationError(IfcEditError):
    """``unsupported_operation``: the library or the edited content cannot serve this call."""


class IfcEditCancelledError(IfcEditError):
    """``cancelled``: a cancellation token or close stopped the operation."""


class IfcEditOutOfMemoryError(IfcEditError, MemoryError):
    """``out_of_memory`` or a memory cap refusal."""


class TransactionAbortedError(IfcEditError):
    """A staged failure aborted the transaction; nothing was published."""


class ExternalOutcomeUnknownError(IfcEditError):
    """A sink raised after it was called; the bytes may have been published.

    :attr:`all_chunks_accepted` says whether every chunk was delivered before
    the failure. The saved baseline is unchanged.
    """

    all_chunks_accepted: bool


class InvalidTopologyError(IfcEditError):
    """The analytic Brep builder reported invalid_topology."""


class InvalidBrepGeometryError(IfcEditError):
    """The analytic Brep builder reported invalid_brep_geometry."""


class BrepEncodingUnavailableError(IfcEditError):
    """The analytic Brep builder reported brep_encoding_unavailable."""


_ERROR_TYPES = {
    "invalid_topology": InvalidTopologyError,
    "invalid_brep_geometry": InvalidBrepGeometryError,
    "brep_encoding_unavailable": BrepEncodingUnavailableError,
    "stale_revision": StaleRevisionError,
    "entity_referenced": ReferencedEntityError,
    "closed_model": ClosedModelError,
    "unsupported_operation": UnsupportedOperationError,
    "cancelled": IfcEditCancelledError,
    "out_of_memory": IfcEditOutOfMemoryError,
    "external_outcome_unknown": ExternalOutcomeUnknownError,
}


def _text(span, errors="replace") -> str:
    if not span.ptr or not span.len:
        return ""
    return ctypes.string_at(span.ptr, span.len).decode("utf-8", errors)


def _last_error() -> str:
    raw = _lib.slopifc_native_edit_last_error()
    return raw.decode("utf-8", "replace") if raw else ""


def _error(status: int, handle, *, release: bool = True) -> IfcEditError:
    """Snapshot an error into a typed exception, consuming the handle by default."""
    code = abi.STATUS_NAMES.get(status, f"status_{status}")
    details: dict = {}
    reason = ""
    if handle:
        try:
            view = abi.init(abi.ErrorView())
            view.table_row = abi.ABSENT
            if _lib.slopifc_native_edit_error_view(handle, ctypes.byref(view), ctypes.sizeof(view)) == abi.OK:
                reason = _text(view.reason)
                absent = abi.ABSENT
                for name in ("request_index", "product_index", "required_random_bytes",
                             "expected_revision", "current_revision", "attribute_index",
                             "requested_attribute_index", "record_arity", "schema_arity", "ring_index", "table_row"):
                    number = getattr(view, name)
                    if number != absent:
                        details[_camel(name)] = int(number)
                for name in ("entity_id", "property_id", "property_set_id"):
                    if getattr(view, name):
                        details[_camel(name)] = int(getattr(view, name))
                if view.referenced_id not in (0, absent):
                    details["referencedId"] = int(view.referenced_id)
                for name in abi.ERROR_TEXT_FIELDS:
                    text = _text(getattr(view, name))
                    if text:
                        details[_camel(name)] = text
            command = ctypes.c_uint64(abi.ABSENT)
            if _lib.slopifc_native_edit_error_command_index(handle, ctypes.byref(command)) == abi.OK and command.value != abi.ABSENT:
                details["commandIndex"] = int(command.value)
            referrers = abi.init(abi.ReferrerView())
            if _lib.slopifc_native_edit_error_referrers(handle, ctypes.byref(referrers), ctypes.sizeof(referrers)) == abi.OK and referrers.total:
                details["referrerCount"] = int(referrers.total)
                rows = ctypes.cast(referrers.referrers, ctypes.POINTER(abi.Referrer)) if referrers.referrers else None
                items = []
                for i in range(int(referrers.count) if rows else 0):
                    row = rows[i]
                    items.append(DeleteReferrer(
                        entity_id=int(row.entity), entity_type=_text(row.entity_type),
                        referenced_id=int(row.target),
                        attribute_index=None if row.attribute_index == 2**32 - 1 else int(row.attribute_index)))
                details["referrers"] = tuple(items)
        finally:
            if release:
                _lib.slopifc_native_edit_error_release(handle)
    else:
        reason = _last_error()
    kind = _ERROR_TYPES.get(code, IfcEditError)
    return kind(code, "file is closed" if code == "closed_model" else reason, details, status=status, reason=reason)


def _unsupported(message: str) -> UnsupportedOperationError:
    return UnsupportedOperationError("unsupported_operation", message, status=42, reason=message)


def _invalid(message: str) -> IfcEditError:
    return IfcEditError("invalid_argument", message, status=1, reason=message)


# ---------------------------------------------------------------- feature probe

def edit_features() -> int:
    """The native edit feature mask, or 0 when the library has no edit ABI v1."""
    return abi.configure(_lib)


_ROW_FEATURE = {
    "bim": abi.FEATURE_BIM,
    "type attributes": abi.FEATURE_TYPE_ATTRIBUTES,
    "schema inspection": abi.FEATURE_SCHEMA_INSPECTION,
    "staged builders": abi.FEATURE_STAGED_BUILDERS,
    "builder IDs": abi.FEATURE_BUILDER_IDS,
    "product attributes": abi.FEATURE_PRODUCT_ATTRIBUTES,
    "product shapes": abi.FEATURE_PRODUCT_SHAPES,
    "helpers": abi.FEATURE_PROPERTY_HELPERS, "references": abi.FEATURE_REFERENCE_QUERIES,
    "named": abi.FEATURE_NAMED_EDITS, "inspection": abi.FEATURE_INSPECTION,
    "delete": abi.FEATURE_GUARDED_DELETE, "safe_delete": abi.FEATURE_SAFE_DELETE,
    "remove_products": abi.FEATURE_REMOVE_PRODUCTS,
    "cascade_parts": abi.FEATURE_CASCADE_PARTS,
    "commands": abi.FEATURE_STAGED_COMMANDS, "create": abi.FEATURE_CREATE,
    "bootstrap": abi.FEATURE_BOOTSTRAP, "transactions": abi.FEATURE_TRANSACTIONS, "storeys": abi.FEATURE_STOREYS,
    "meshes": abi.FEATURE_TRIANGLE_MESHES, "swept": abi.FEATURE_SWEPT_SOLIDS,
    "byog": abi.FEATURE_BYOG, "products": abi.FEATURE_PRODUCTS, "mapped": abi.FEATURE_MAPPED_ITEMS,
    "ledger": abi.FEATURE_EDIT_LEDGER, "validation": abi.FEATURE_LIVE_VALIDATION,
    "enumerations": abi.FEATURE_ENUMERATION_VALUES,
    "compare": abi.FEATURE_COMPARE_V1, "compare head": abi.FEATURE_COMPARE_HEAD_V1, "breps": abi.FEATURE_ANALYTIC_BREPS,
}
_BASE_FEATURES = (abi.FEATURE_SESSION | abi.FEATURE_INDEXED_COMMIT | abi.FEATURE_HISTORY
                  | abi.FEATURE_PULL_SAVE | abi.FEATURE_PATH_PUBLICATION | abi.FEATURE_COMMITTED_READS)


def _require(group: Optional[str] = None) -> None:
    features = edit_features()
    if features & _BASE_FEATURES != _BASE_FEATURES:
        raise _unsupported("the native library has no edit ABI v1")
    if group is not None and not features & _ROW_FEATURE[group]:
        raise _unsupported(f"the native library does not advertise the {group} edit feature")


# ---------------------------------------------------------------- argument helpers

def _u64(value, what: str) -> int:
    """A revision, count or offset. IDs go through ``slopifc._id``."""
    if isinstance(value, str):
        # TS-shaped JSON carries u64 values as decimal strings.
        if not value.isdigit() or not value.isascii():
            raise ValueError(f"{what} must be an unsigned 64-bit integer, got {value!r}")
        value = int(value)
    if isinstance(value, bool) or not isinstance(value, Integral):
        raise TypeError(f"{what} must be an unsigned 64-bit integer")
    value = int(value)
    if not 0 <= value < 2**64:
        raise ValueError(f"{what} must be an unsigned 64-bit integer")
    return value


class _Keep:
    """Holds input buffers alive for the duration of one native call on ``model``."""

    __slots__ = ("items", "model")

    def __init__(self, model=None):
        self.items = []
        self.model = model

    def bytes(self, data) -> abi.Bytes:
        if data is None:
            return abi.Bytes(None, 0)
        if isinstance(data, str):
            data = _utf8(data)
        data = bytes(data)
        if not data:
            return abi.Bytes(None, 0)
        # c_char_p borrows the immutable bytes object without copying it.
        pointer = ctypes.c_char_p(data)
        self.items.append((data, pointer))
        return abi.Bytes(ctypes.cast(pointer, ctypes.c_void_p), len(data))

    def point_name(self, name) -> abi.Bytes:
        try:
            return self.bytes(name)
        except ValueError as exc:
            raise _invalid("point names must be well-formed Unicode") from exc

    def value(self, value) -> abi.Bytes:
        return self.bytes(encode_value(value, self.model))

    def id(self, value) -> int:
        return _id(self.model, value)

    def ids(self, values):
        array = _id_array(self.model, values)
        self.items.append(array)
        return ctypes.cast(array, ctypes.c_void_p) if len(array) else None, len(array)

    def keep(self, item):
        self.items.append(item)
        return item

    def ref(self, structure):
        self.items.append(structure)
        return ctypes.cast(ctypes.pointer(structure), ctypes.c_void_p)


def _expected(options, expected_revision) -> None:
    if expected_revision is not None:
        options.flags |= abi.EXPECTED_REVISION
        options.expected_revision = _u64(expected_revision, "expected_revision")


@contextmanager
def _borrow_token(cancellation, options=None):
    # Native options start with a null token. Bind a live pointer only for
    # the duration of the call that consumes those options.
    if cancellation is None:
        yield None
        return
    if not isinstance(cancellation, CancellationToken):
        raise TypeError("cancellation must be a slopifc.edit.CancellationToken")
    with cancellation._borrow() as handle:
        if options is not None:
            options.cancellation = handle
        yield handle


def _options(expected_revision=None, *, no_replace=False, memory_cap_bytes=None):
    options = abi.init(abi.Options())
    _expected(options, expected_revision)
    if no_replace:
        options.flags |= abi.NO_REPLACE
    if memory_cap_bytes is not None:
        options.memory_cap_bytes = _u64(memory_cap_bytes, "memory_cap_bytes")
    return options


def _helper_options(keep: _Keep, expected_revision=None, random_bytes=None, *, dry_run=False):
    options = abi.init(abi.HelperOptions())
    _expected(options, expected_revision)
    if random_bytes is not None:
        options.flags |= abi.RANDOM_BYTES
        options.random_bytes = keep.bytes(_random(random_bytes))
    if dry_run:
        options.flags |= abi.DRY_RUN
    return options


def _product_flags(operation, relationships, placement, representation, property_sets,
                   cascade_dependents, cascade_fillings, cascade_parts) -> int:
    # A value like cascade_fillings=2 must never spill into the parts bit.
    if any(value not in (False, True) for value in
           (relationships, placement, representation, property_sets, cascade_dependents, cascade_fillings, cascade_parts)):
        raise _invalid(f"{operation} flags must be boolean")
    if cascade_parts:
        _require("cascade_parts")
    flags = (relationships * 1 | placement * 2 | representation * 4 | property_sets * 8
             | cascade_dependents * 16 | cascade_fillings * 32 | cascade_parts * 64)
    if flags == 0:
        raise _invalid(f"{operation} needs at least one action")
    return flags


def _random(data) -> bytes:
    if isinstance(data, str):
        data = bytes.fromhex(data)
    if not isinstance(data, (bytes, bytearray, memoryview)):
        raise TypeError("random_bytes must be bytes")
    return bytes(data)


def _owner_history(keep: _Keep, structure, value) -> None:
    if value is None:
        return
    if isinstance(value, Mapping):
        structure.kind = 2
        structure.user = keep.id(value["user"])
        structure.application = keep.id(value["application"])
        timestamp = value["timestamp"]
        if isinstance(timestamp, str) and timestamp.lstrip("-").isdigit():
            timestamp = int(timestamp)
        if isinstance(timestamp, bool) or not isinstance(timestamp, Integral):
            raise TypeError("ownerHistory.timestamp must be an integer")
        structure.timestamp = int(timestamp)
    else:
        structure.kind = 1
        structure.id = keep.id(value)


def _field(mapping: Mapping, *names, default=None):
    for name in names:
        if name in mapping:
            return mapping[name]
    return default


def _check_columns(mapping: Mapping, allowed: frozenset[str], context: str,
                   aliases: Sequence[tuple[str, str]] = ()) -> None:
    if not isinstance(mapping, Mapping):
        raise TypeError(f"{context} must be a mapping")
    for key in mapping:
        if key not in allowed:
            hint = ""
            if isinstance(key, str):
                matches = difflib.get_close_matches(key, sorted(allowed), n=1, cutoff=0.6)
                if matches:
                    hint = f" (did you mean {matches[0]!r}?)"
            raise _invalid(f"unknown column {key!r} in {context}{hint}")
    for first, second in aliases:
        if first in mapping and second in mapping:
            raise _invalid(f"duplicate column {first!r} and {second!r} in {context}")


def _scope(value) -> int:
    if value in (None, "only-this", "products", "only_this"):
        return 0
    if value in ("shared", "shared-definition", "shared_definition"):
        return 1
    raise _invalid(f"unknown property scope {value!r}")


# ---------------------------------------------------------------- DTOs

def _to_json(value):
    if isinstance(value, bool) or value is None:
        return value
    if isinstance(value, int):
        return str(value)
    if isinstance(value, (list, tuple)):
        return [_to_json(item) for item in value]
    if hasattr(value, "to_json"):
        return value.to_json()
    return value


class _Dto:
    """Owned result; ``to_json()`` gives the TS field names with u64 as decimal strings."""

    _json_names: Mapping[str, str] = {}
    _json_numbers: frozenset = frozenset()

    def to_json(self) -> dict:
        out = {}
        for item in fields(self):
            value = getattr(self, item.name)
            if value is None or (item.name in getattr(self, "_json_omit_empty", ()) and not value):
                continue
            name = self._json_names.get(item.name, _camel(item.name))
            if item.name in self._json_numbers and isinstance(value, int) and not isinstance(value, bool):
                out[name] = value
            else:
                out[name] = _to_json(value)
        return out


_LIFECYCLE = {0: "open", 1: "editing", 2: "closed", 3: "frozen"}


@dataclass(frozen=True)
class EditState(_Dto):
    """Native lifecycle and counters after an edit. ``dirty`` is the native extension."""

    lifecycle: str
    dirty: bool
    revision: int
    saved_revision: int
    storage_generation: int
    entity_count: int
    slot_high_water: int
    undo_count: int
    redo_count: int
    requested_bytes: int
    peak_requested_bytes: int
    owner_generation: int

    @classmethod
    def _from(cls, state) -> "EditState":
        return cls(_LIFECYCLE.get(int(state.lifecycle), str(state.lifecycle)), bool(state.dirty),
                   *(int(getattr(state, name)) for name in (
                       "revision", "saved_revision", "storage_generation", "entity_count",
                       "slot_high_water", "undo_count", "redo_count",
                       "requested_bytes", "peak_requested_bytes", "owner_generation")))


@dataclass(frozen=True)
class ModelState(EditState):
    """``get_state``: the counters plus the retained history, which is too slow to count per edit."""

    history_bytes: int


@dataclass(frozen=True)
class RevisionChange(_Dto):
    """The last publication's invalidation (TS ``IfcRevisionChange``)."""

    _json_names = {"touched_ids": "touchedIDs"}
    _json_numbers = frozenset({"entity_count", "slot_high_water"})

    revision: int
    semantics_changed: bool
    geometry_changed: bool
    touched_ids: tuple
    entity_count: int
    slot_high_water: int

    @classmethod
    def _from(cls, change) -> "RevisionChange":
        touched = ()
        if change.touched_ids and change.touched_count:
            array = ctypes.cast(change.touched_ids, ctypes.POINTER(ctypes.c_uint64))
            touched = tuple(int(array[i]) for i in range(int(change.touched_count)))
        return cls(int(change.revision), bool(change.semantics_changed), bool(change.geometry_changed),
                   touched, int(change.entity_count), int(change.slot_high_water))


@dataclass(frozen=True)
class ProductRoute(_Dto):
    """One selected product of a named edit; IDs reflect splits after the commit."""

    _json_names = {"express_id": "expressID"}

    express_id: int
    property_set: Optional[int] = None
    property: Optional[int] = None


@dataclass(frozen=True)
class CreatedEntity(_Dto):
    """A record a safe-delete split created, with its new GlobalId."""

    _json_names = {"global_id": "globalId"}

    id: int
    global_id: str


@dataclass(frozen=True)
class BootstrapIds(_Dto):
    """Express IDs created by ``bootstrap`` (TS ``IfcBootstrapResult``); absent ones are None."""

    project: int
    units: int
    model_context: int
    body_context: int
    axis_context: int
    site: Optional[int] = None
    building: Optional[int] = None
    storey: Optional[int] = None
    owner_history: Optional[int] = None

    def to_json(self) -> dict:
        out = {name: str(getattr(self, attr)) for name, attr in (
            ("project", "project"), ("units", "units"), ("modelContext", "model_context"),
            ("bodyContext", "body_context"), ("axisContext", "axis_context"))}
        if self.site:
            out["spatial"] = {"site": str(self.site), "building": str(self.building), "storey": str(self.storey)}
        if self.owner_history:
            out["ownerHistory"] = str(self.owner_history)
        return out


@dataclass(frozen=True)
class CreatedIds(_Dto):
    """Rows created by a builder: the contiguous batch, one ID per input row."""

    _json_names = {"first_id": "firstID", "row_ids": "rowIDs", "placement_ids": "placementIDs", "map_id": "representationMap"}
    _json_numbers = frozenset({"record_count", "upper_bound_bytes", "body_bytes"})

    first_id: int
    record_count: int
    row_ids: tuple
    map_id: Optional[int] = None
    bootstrap: Optional[BootstrapIds] = None
    upper_bound_bytes: int = 0
    body_bytes: int = 0
    placement_ids: tuple = ()


@dataclass(frozen=True)
class MutationResult(_Dto):
    """A published (or dry-run) mutation (TS ``IfcMutationResult`` plus native fields).

    ``content_revision`` is the canonical revision. Property helpers set
    ``property_set_id`` (the resulting, last set); safe-delete helpers report
    sorted ``removed_ids``/``updated_ids`` and split ``created`` rows, with
    ``applied`` False for a dry run; builders and bootstrap set ``created_ids``.
    Product removals report sorted ``surviving_part_ids`` for live products
    that lost a direct decomposition or port owner. This is None for older
    native libraries and other operations, or () for a supported empty report.
    """

    _json_names = {"property_set_id": "propertySetID", "removed_ids": "removedIDs",
                   "updated_ids": "updatedIDs", "created_ids": "createdIDs",
                   "surviving_part_ids": "survivingPartIDs"}
    _json_omit_empty = ("routes", "removed_ids", "updated_ids", "created")

    content_revision: int
    editing: EditState
    change: RevisionChange
    property_set_id: Optional[int] = None
    applied: bool = True
    routes: tuple = ()
    removed_ids: tuple = ()
    updated_ids: tuple = ()
    created: tuple = ()
    created_ids: Optional[CreatedIds] = None
    surviving_part_ids: Optional[tuple[int, ...]] = None

    @property
    def revision(self) -> int:
        return self.content_revision


@dataclass(frozen=True)
class BimResult:
    """Command output (native keys plus descriptive ID aliases) and its mutation."""

    output: dict
    mutation: MutationResult


def _bim_command_output(name: str, output: dict) -> dict:
    # A committed edit can return the native fallback without any IDs.
    if output.get("encoding_error"):
        return output
    # ABI v1 reuses the hosted-window tuple for doors, gables and joins.
    # Interpret it by command only, keeping every native field (including zeros).
    match name:
        case "place_hosted_door" | "update_hosted_door":
            output["door_id"] = output["window_id"]
        case "create_gable_roof" | "update_gable_roof":
            output.update(roof_id=output["wall_id"], slab1_id=output["opening_id"], slab2_id=output["window_id"])
        case "join_walls":
            output.update(wall_a_id=output["wall_id"], wall_b_id=output["opening_id"], connection_id=output["window_id"])
        case "create_storey" | "update_storey":
            output["storey_id"] = output["id"]
        case "create_slab" | "update_slab" | "add_slab_void":
            output["slab_id"] = output["id"]
        case "create_roof" | "update_roof":
            output["roof_id"] = output["id"]
        case "create_space" | "update_space":
            output["space_id"] = output["id"]
        case "unjoin_wall" | "clip_wall_to_roof" | "unclip_wall":
            output["wall_id"] = output["id"]
    return output


@dataclass(frozen=True)
class NamedEditResult(_Dto):
    """TS ``IfcNamedEditResult``: the revision and one route per selected product."""

    revision: int
    products: tuple


@dataclass(frozen=True)
class ClearHistoryPreflight(_Dto):
    """TS ``IfcClearHistoryPreflight``; ``available_bytes`` is 2**64-1 when uncapped."""

    _json_numbers = frozenset({"needed_bytes", "available_bytes", "live_bytes", "reclaimable_bytes"})

    fits: bool
    needed_bytes: int
    available_bytes: int
    live_bytes: int
    reclaimable_bytes: int


@dataclass(frozen=True)
class ReferenceIndexInfo(_Dto):
    """TS ``IfcReferenceIndexInfo``. Byte counts depend on pointer width."""

    _json_numbers = frozenset({"lazy_build_fallbacks", "segment_bytes", "delta_bytes", "filter_bytes",
                               "covered_targets", "edges", "build_peak", "fallback_scans",
                               "scanned_bodies", "link_operations"})

    present: bool
    scan_mode: bool
    lazy_build_deferred: bool
    lazy_build_fallbacks: int
    segment_bytes: int
    delta_bytes: int
    filter_bytes: int
    covered_targets: int
    edges: int
    build_peak: int
    fallback_scans: int
    scanned_bodies: int
    link_operations: int


@dataclass(frozen=True)
class NamedProperty(_Dto):
    """TS ``IfcNamedProperty``: owned IDs from a read-only name lookup."""

    property_set: int
    property: int
    inherited: bool


@dataclass(frozen=True)
class DeleteReferrer(_Dto):
    """TS ``IfcDeleteReferrer``: one (live holder, blocked target) pair."""

    entity_id: int
    entity_type: str
    referenced_id: int
    attribute_index: Optional[int] = None

    def to_json(self) -> dict:
        out = {"entityId": str(self.entity_id), "entityType": self.entity_type,
               "referencedId": str(self.referenced_id)}
        if self.attribute_index is not None:
            out["attributeIndex"] = self.attribute_index
        return out


@dataclass(frozen=True)
class AttributeChange(_Dto):
    attribute: int
    before: Optional[str]
    after: Optional[str]

    def to_json(self) -> dict:
        return {"attribute": self.attribute, "before": self.before, "after": self.after}


@dataclass(frozen=True)
class RecordChange(_Dto):
    """TS ``IfcRecordChange``: STEP bodies before/after, sorted by Express ID."""

    _json_names = {"express_id": "expressID"}

    express_id: int
    kind: str
    before: Optional[str]
    after: Optional[str]
    geometry_changed: bool
    attributes: tuple

    def to_json(self) -> dict:
        return {"expressID": str(self.express_id), "kind": self.kind, "before": self.before,
                "after": self.after, "geometryChanged": self.geometry_changed,
                "attributes": [a.to_json() for a in self.attributes]}


@dataclass(frozen=True)
class EditDiff(_Dto):
    """TS ``IfcEditDiff`` with u64 revisions."""

    baseline: str
    revision: int
    baseline_revision: int
    records: tuple
    header_changed: bool = False

    def to_json(self) -> dict:
        out = {"baseline": self.baseline, "revision": str(self.revision),
               "baselineRevision": str(self.baseline_revision),
               "records": [record.to_json() for record in self.records]}
        if self.header_changed:
            out["headerChanged"] = True
        return out


def _decode_diff(data: bytes, baseline: str) -> EditDiff:
    import struct

    offset = 0

    def take(fmt):
        nonlocal offset
        value = struct.unpack_from(fmt, data, offset)[0]
        offset += struct.calcsize(fmt)
        return value

    def text():
        nonlocal offset
        length = take("<I")
        if length == 0xFFFFFFFF:
            return None
        value = data[offset:offset + length].decode("utf-8", "surrogateescape")
        offset += length
        return value

    version = take("<I")
    if version not in (1, 2):
        raise IfcEditError("internal_error", "unsupported edit diff wire version")
    count, revision, baseline_revision = take("<I"), take("<Q"), take("<Q")
    header = take("<I") if version == 2 else 0
    records = []
    for _ in range(count):
        express_id, code, geometry = take("<Q"), take("<I"), take("<I")
        before, after = text(), text()
        attributes = []
        for _ in range(take("<I")):
            attributes.append(AttributeChange(take("<I"), text(), text()))
        records.append(RecordChange(express_id, ("modified", "added", "removed")[code], before, after,
                                    bool(geometry), tuple(attributes)))
    if offset != len(data):
        raise IfcEditError("internal_error", "unexpected trailing diff bytes")
    records.sort(key=lambda record: record.express_id)
    return EditDiff(baseline, revision, baseline_revision, tuple(records), header == 1)


_IDENTITY = {1: "file_id", 2: "path_and_digest"}


def _identity(identity) -> str:
    return f"{identity.volume:016x}:{bytes(identity.file).hex()}"


@dataclass(frozen=True)
class PathPublication(_Dto):
    """The file a save installed (``SlopIfcEditPathOutcome``).

    The byte count and SHA-256 come from the write; the file is not read again.
    """

    identity_strength: Optional[str]
    revision: int
    byte_count: int
    sha256: str
    resolved_path: str
    installed_identity: Optional[str]
    timings: Mapping[str, int] = field(default_factory=dict)

    def to_json(self) -> dict:
        out = {"revision": str(self.revision), "byteCount": str(self.byte_count),
               "sha256": self.sha256, "resolvedPath": self.resolved_path}
        for name, value in (("identityStrength", self.identity_strength),
                            ("installedIdentity", self.installed_identity)):
            if value is not None:
                out[name] = value
        return out


def _outcome(handle) -> PathPublication:
    try:
        view = abi.init(abi.PathOutcomeView())
        status = _lib.slopifc_native_edit_path_outcome_view(handle, ctypes.byref(view), ctypes.sizeof(view))
        if status:
            raise _error(status, None)
        installed = view.installed_identity
        return PathPublication(
            identity_strength=_IDENTITY.get(int(view.identity_strength)),
            revision=int(view.revision),
            byte_count=int(view.byte_count), sha256=bytes(view.sha256).hex(),
            resolved_path=_text(view.resolved_path),
            installed_identity=_identity(installed) if installed.volume or any(installed.file) else None,
            timings={name: int(getattr(view.timings, name)) for name in abi.TIMING_FIELDS})
    finally:
        _lib.slopifc_native_edit_path_outcome_release(handle)


# ---------------------------------------------------------------- handles

class CancellationToken:
    """A thread-safe native cancellation token; ``cancel()`` from any thread."""

    __slots__ = ("_handle", "_lock", "_borrows", "_released", "__weakref__")

    def __init__(self):
        _require()
        handle = ctypes.c_void_p()
        status = _lib.slopifc_native_edit_cancel_create(ctypes.byref(handle))
        if status:
            raise _error(status, None)
        self._handle = handle
        self._lock = threading.Lock()
        self._borrows = []
        self._released = False

    @contextmanager
    def _borrow(self):
        # A borrow is counted by one list append of a fresh marker and
        # returned by removing that marker if present. An asynchronous
        # exception (KeyboardInterrupt) on any line lands either before the
        # append, so nothing is counted, or after it, so cleanup finds it.
        marker = object()
        handle = None
        try:
            with self._lock:
                if self._released:
                    raise _invalid("cancellation token is released")
                handle = self._handle
                self._borrows.append(marker)
            yield handle
        finally:
            free = None
            with self._lock:
                try:
                    self._borrows.remove(marker)
                except ValueError:
                    pass
                else:
                    if self._released and not self._borrows and self._handle:
                        free, self._handle = self._handle, None
            if free:
                _lib.slopifc_native_edit_cancel_release(free)

    def cancel(self) -> None:
        with self._lock:
            if not self._released:
                _lib.slopifc_native_edit_cancel_request(self._handle)

    def release(self) -> None:
        """Revoke the token and free its reference once active calls finish."""
        with self._lock:
            self._released = True
            if self._borrows:
                return
            handle, self._handle = self._handle, None
        if handle:
            _lib.slopifc_native_edit_cancel_release(handle)

    def __del__(self):
        # Every borrow's frame keeps this token alive, so none is active
        # once it is being finalized; a marker still listed was left by an
        # interrupt during borrow cleanup. Free the handle regardless.
        # (An interrupt between detaching the handle and the native release
        # in _borrow can still leak one token reference; Python cannot close
        # that window.)
        try:
            handle, self._handle = self._handle, None
            self._released = True
            self._borrows.clear()
            if handle:
                _lib.slopifc_native_edit_cancel_release(handle)
        except Exception:
            pass


class _Result:
    """An owned native result; released by ``close`` (views borrow from it)."""

    __slots__ = ("pointer",)

    def __init__(self, pointer):
        self.pointer = pointer

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def close(self):
        pointer, self.pointer = self.pointer, None
        if pointer:
            _lib.slopifc_native_edit_result_release(pointer)

    def view(self) -> abi.ResultView:
        view = abi.init(abi.ResultView())
        status = _lib.slopifc_native_edit_result_view(self.pointer, ctypes.byref(view), ctypes.sizeof(view))
        if status:
            raise _error(status, None)
        return view

    def read(self) -> abi.ReadView:
        view = abi.init(abi.ReadView())
        status = _lib.slopifc_native_edit_result_read_view(self.pointer, ctypes.byref(view), ctypes.sizeof(view))
        if status:
            raise _error(status, None)
        return view

    def helper(self) -> abi.HelperView:
        view = abi.init(abi.HelperView())
        status = _lib.slopifc_native_edit_result_helper_view(self.pointer, ctypes.byref(view), ctypes.sizeof(view))
        if status:
            raise _error(status, None)
        return view

    def created(self) -> abi.CreatedView:
        view = abi.init(abi.CreatedView())
        status = _lib.slopifc_native_edit_result_created_view(self.pointer, ctypes.byref(view), ctypes.sizeof(view))
        if status:
            raise _error(status, None)
        return view

    def data(self) -> bytes:
        span = self.view().bytes
        return ctypes.string_at(span.ptr, span.len) if span.ptr and span.len else b""

    def json(self):
        return json.loads(self.data())

    def integers(self) -> list:
        view = self.read()
        if not view.integers or not view.count:
            return []
        array = ctypes.cast(view.integers, ctypes.POINTER(ctypes.c_uint64))
        return [int(array[i]) for i in range(int(view.count))]

    def rows(self) -> list:
        view = self.read()
        if not view.rows or not view.count:
            return []
        array = ctypes.cast(view.rows, ctypes.POINTER(abi.ReadRow))
        return [(int(r.id), int(r.slot), int(r.type_id), int(r.attribute_count),
                 _text(r.type_name, "surrogateescape"), _text(r.guid, "surrogateescape"))
                for r in (array[i] for i in range(int(view.count)))]


def _call(function, *args) -> _Result:
    """Call a native ``(..., SlopIfcEditResult **, SlopIfcEditError **)`` export."""
    out, err = ctypes.c_void_p(), ctypes.c_void_p()
    status = function(*args, ctypes.byref(out), ctypes.byref(err))
    if status:
        if out:
            _lib.slopifc_native_edit_result_release(out)
        raise _error(status, err)
    if err:
        _lib.slopifc_native_edit_error_release(err)
    return _Result(out)


def _check(function, *args) -> None:
    """Call a native ``(..., SlopIfcEditError **)`` export."""
    err = ctypes.c_void_p()
    status = function(*args, ctypes.byref(err))
    if status:
        raise _error(status, err)
    if err:
        _lib.slopifc_native_edit_error_release(err)


class _Gate:
    """Handle lease. Close revokes immediately; the final native
    release waits for calls that already started (the C ABI's rule). A lease
    is a counter, not a lock: it never blocks close or another call, so it can
    stay held across native filesystem work."""

    __slots__ = ("pointer", "what", "lock", "leases", "closed", "_release", "_revoke")

    def __init__(self, pointer, what, *, release=None, revoke=True):
        self.pointer = pointer
        self.what = what
        self.lock = threading.Lock()
        self.leases = 0
        self.closed = False
        self._release = release or _lib.slopifc_native_edit_release
        self._revoke = _lib.slopifc_native_edit_close if revoke else None

    def acquire(self):
        with self.lock:
            if self.closed:
                raise ClosedModelError("closed_model", f"{self.what} is closed", status=abi.CLOSED_MODEL)
            self.leases += 1
            return self.pointer

    def release(self):
        with self.lock:
            self.leases -= 1
            pointer = self.pointer if self.closed and self.leases == 0 else None
            if pointer:
                self.pointer = None
        if pointer:
            self._release(pointer)

    def close(self) -> bool:
        with self.lock:
            if self.closed or not self.pointer:
                return False
            self.closed = True
            self.leases += 1
            pointer = self.pointer
        try:
            if self._revoke is not None:
                self._revoke(pointer)
        finally:
            self.release()
        return True

    @contextmanager
    def borrow(self):
        pointer = self.acquire()
        try:
            yield pointer
        finally:
            self.release()


@dataclass(frozen=True)
class ViewStamp:
    """Owner-scoped identity of a retained revision."""

    owner_generation: int
    revision: int
    storage_generation: int


def _native_stamp(stamp):
    if not isinstance(stamp, ViewStamp):
        raise _invalid("expected a ViewStamp")
    return abi.ViewStamp(*(_u64(getattr(stamp, field), field) for field in (
        "owner_generation", "revision", "storage_generation",
    )))


def _view_selector(keep, at, expected, point=None):
    selector = abi.init(abi.ViewSelectorV2())
    if isinstance(at, ViewStamp) and point is None:
        if expected is not None:
            raise _invalid("a revision selector already specifies its stamp")
        selector.kind = 4
        selector.stamp = _native_stamp(at)
        return selector
    if point is not None and at == "current":
        selector.kind = 5
        selector.point = keep.point_name(point)
    elif point is None and at in ("current", "original", "saved"):
        selector.kind = {"current": 0, "original": 2, "saved": 3}[at]
    else:
        raise _invalid("at must be an alias or a ViewStamp, or pass point")
    if expected is not None:
        if selector.kind == 2:
            raise _invalid("original always selects the opened revision")
        selector.flags = 1
        selector.stamp = _native_stamp(expected)
    return selector


class _CompareHandle:
    def release(self) -> None:
        self._gate.close()

    close = release

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def __del__(self):
        try:
            self.close()
        except Exception:
            pass


class EditableView(_CompareHandle):
    """An immutable view pin. Close it or use it as a context manager."""

    def __init__(self, pointer, model, name):
        self._gate = _Gate(pointer, "view", release=_lib.slopifc_native_edit_view_release, revoke=False)
        self._model = model
        self.name = name
        info = abi.ViewInfo()
        try:
            _check(_lib.slopifc_native_edit_view_info, pointer, ctypes.byref(info), ctypes.sizeof(info))
        except BaseException:
            self.close()
            raise
        self.stamp = ViewStamp(info.stamp.owner_generation, info.stamp.revision, info.stamp.storage_generation)


_COMPARE_CATEGORIES = ("attributes", "relationships", "properties", "representation", "placement", "provenance")
_COMPARE_SECTIONS = ("entity", "relationship", "property", "representation", "placement", "provenance", "unresolved")
_COMPARE_KINDS = (
    "added", "removed", "type_changed", "attribute_changed", "identity_changed", "membership_changed",
    "property_changed", "property_added", "property_removed", "source_changed", "representation_changed",
    "placement_changed", "header_changed", "owner_history_changed", "duplicate_guid", "invalid_guid",
    "unmatched_key", "unit_mismatch", "tolerance_unresolved", "topology_unresolved", "cycle_unresolved",
    "ambiguous", "over_budget", "unsupported",
)
_COMPARE_STATUSES = ("added", "removed", "changed", "unresolved")
_COMPARE_SIDES = ("from", "to")
_COMPARE_ANY = 2**32 - 1
_COMPARE_LIMITS = (
    "page_rows", "preview_bytes", "work", "scratch_limit_bytes", "roots", "memo_entries", "issues",
    "depth", "walk_passes", "tolerance_visits", "tolerance_payload_bytes", "walk_rows", "cancel_at_work",
)

def _compare_enum(choices, value, what):
    try:
        return choices.index(value)
    except ValueError:
        raise _invalid(f"unknown {what} {value!r}") from None


def _compare_u32(value, what):
    try:
        value = _u64(value, what)
    except (TypeError, ValueError) as exc:
        raise _invalid(str(exc)) from exc
    if value > _COMPARE_ANY:
        raise _invalid(f"{what} must fit in an unsigned 32-bit integer")
    return value


class Comparison(_CompareHandle):
    """Owned Compare v1 summary and a pageable report over two exact views.

    Returned dictionaries and value bytes survive source or report close.
    JSON IDs and endpoint generations use decimal strings.
    """

    def __init__(self, result, models):
        view = abi.CompareView()
        status = _lib.slopifc_native_edit_result_compare_view(result.pointer, ctypes.byref(view), ctypes.sizeof(view))
        if status:
            raise _error(status, None)
        self.summary_bytes = ctypes.string_at(view.summary.ptr, view.summary.len)
        self.content_summary_bytes = ctypes.string_at(view.content_summary.ptr, view.content_summary.len)
        self.summary = json.loads(self.summary_bytes)
        self.content_summary = json.loads(self.content_summary_bytes)
        self.fast_path = bool(view.flags & 1)
        self.hashed_base_rows = view.hashed_base_rows
        self._models = models
        self._gate = _Gate(result.pointer, "comparison", release=_lib.slopifc_native_edit_result_release, revoke=False)
        result.pointer = None

    def page_bytes(self, page="entries", *, rows=0, cursor=None, section=None, kind=None,
                   product=None, side=None, id=None, status=None, category=None) -> bytes:
        """Read one v1 JSON page as bytes, using the preceding page's next cursor."""
        request = abi.ComparePage(version=1, descriptor_size=ctypes.sizeof(abi.ComparePage))
        request.kind = 1 + _compare_enum(("entries", "products"), page, "page")
        request.rows = _compare_u32(rows, "rows")
        for name, value, choices in (
            ("section", section, _COMPARE_SECTIONS), ("entry_kind", kind, _COMPARE_KINDS),
            ("side", side, _COMPARE_SIDES), ("status", status, _COMPARE_STATUSES),
            ("category", category, _COMPARE_CATEGORIES),
        ):
            setattr(request, name, -1 if value is None else _compare_enum(choices, value, name))
        request.product = -1 if product is None else _compare_u32(product, "product")
        if (side is None) != (id is None):
            raise _invalid("side and id must be supplied together")
        request.id = 0 if id is None else _id(self._models[request.side], id)
        raw = None
        if cursor is not None:
            try:
                raw = bytes.fromhex(cursor) if isinstance(cursor, str) else cursor
                if len(raw) != 64:
                    raise ValueError
                raw = abi.CompareCursor.from_buffer_copy(raw)
            except (TypeError, ValueError):
                raise IfcEditError("invalid_cursor", "expected a Compare cursor", status=91) from None
        with self._gate.borrow() as pointer, _call(
            _lib.slopifc_native_edit_compare_page, pointer, ctypes.byref(request),
            ctypes.byref(raw) if raw is not None else None, None,
        ) as result:
            return result.data()

    def page(self, page="entries", **options) -> dict:
        """Read a detail or product page. Pass its next cursor to continue."""
        return json.loads(self.page_bytes(page, **options))

    def pages(self, page="entries", *, cursor=None, **options) -> Iterator[dict]:
        """Iterate pages of one kind with a fixed filter."""
        while True:
            result = self.page(page, cursor=cursor, **options)
            yield result
            cursor = result["next"]
            if cursor is None:
                break

    def value(self, side, id, attribute, *, offset=0, length=65536) -> bytes:
        """Read up to 64 KiB of verbatim STEP using a detail row's source."""
        index = _compare_enum(_COMPARE_SIDES, side, "side")
        with self._gate.borrow() as pointer, _call(
            _lib.slopifc_native_edit_compare_value, pointer, index, _id(self._models[index], id),
            _compare_u32(attribute, "attribute"), _u64(offset, "offset"),
            _compare_u32(length, "length"),
        ) as result:
            return result.data()


def compare(from_view: EditableView, to_view: EditableView, *, version=1, mode="semantic", categories=None,
            geometry_tolerance_metres=None, limits=None, fast_path_off=False, head=False, cancellation=None) -> Comparison:
    """Compare two pinned views. With head=True, large same-base results may return one page per kind."""
    _require("compare")
    if head:
        _require("compare head")
    if not isinstance(from_view, EditableView) or not isinstance(to_view, EditableView):
        raise _invalid("compare requires two EditableView handles")
    keep = _Keep()
    options = abi.CompareRequest(contract_version=_compare_u32(version, "version"),
                                 descriptor_size=ctypes.sizeof(abi.CompareRequest))
    options.mode = _compare_enum(("semantic", "guid_only"), mode, "mode")
    options.categories = _COMPARE_ANY
    if categories is not None:
        options.categories = 0
        for category in categories:
            options.categories |= 1 << _compare_enum(_COMPARE_CATEGORIES, category, "category")
    if geometry_tolerance_metres is not None:
        options.flags |= 1
        options.tolerance_metres = geometry_tolerance_metres
    if fast_path_off:
        options.flags |= 2
    if head:
        options.flags |= 8
    for name, value in (limits or {}).items():
        if name not in _COMPARE_LIMITS:
            raise _invalid(f"unknown compare limit {name!r}")
        validate = _compare_u32 if getattr(abi.CompareRequest, name).size == 4 else _u64
        setattr(options, name, validate(value, name))
    options.from_name = keep.bytes(from_view.name)
    options.to_name = keep.bytes(to_view.name)
    with from_view._gate.borrow() as left, to_view._gate.borrow() as right, _borrow_token(cancellation) as token:
        with _call(_lib.slopifc_native_edit_compare_views, left, right, ctypes.byref(options), token) as result:
            return Comparison(result, (from_view._model, to_view._model))


def _created_ids(result: _Result) -> CreatedIds:
    created_view = result.created()
    rows = ()
    if created_view.row_ids and created_view.row_count:
        array = ctypes.cast(created_view.row_ids, ctypes.POINTER(ctypes.c_uint64))
        rows = tuple(int(array[i]) for i in range(int(created_view.row_count)))
    placements = ()
    if rows and edit_features() & abi.FEATURE_BUILDER_IDS:
        ids = _lib.slopifc_native_edit_result_placement_ids(result.pointer)
        if ids:
            placements = tuple(ids[:len(rows)])
    boot = created_view.bootstrap
    bootstrap = None
    if boot.project:
        bootstrap = BootstrapIds(*(int(getattr(boot, name)) or None for name in abi.BOOTSTRAP_IDS))
    return CreatedIds(int(created_view.first_id), int(created_view.record_count), rows,
                                      int(created_view.map_id) or None, bootstrap,
                                      int(created_view.upper_bound), int(created_view.body_bytes), placements)


def _mutation(result: _Result, *, helper: bool = False, created: bool = False,
              product_removal: bool = False) -> MutationResult:
    view = result.view()
    state = EditState._from(view.state)
    change = RevisionChange._from(view.change)
    extra: dict = {}
    if helper:
        helper_view = result.helper()
        extra["property_set_id"] = int(helper_view.property_set_id) or None
        extra["applied"] = bool(helper_view.applied)
        if helper_view.routes and helper_view.route_count:
            routes = (abi.Route * helper_view.route_count).from_address(helper_view.routes)
            extra["routes"] = tuple(ProductRoute(r.product, r.property_set or None, r.property or None)
                                    for r in routes)

        def ids(pointer, count):
            if not pointer or not count:
                return ()
            array = ctypes.cast(pointer, ctypes.POINTER(ctypes.c_uint64))
            return tuple(int(array[i]) for i in range(int(count)))

        extra["removed_ids"] = ids(helper_view.removed_ids, helper_view.removed_count)
        extra["updated_ids"] = ids(helper_view.updated_ids, helper_view.updated_count)
        if product_removal and edit_features() & abi.FEATURE_SURVIVING_PART_IDS:
            pointer, count = ctypes.c_void_p(), ctypes.c_uint64()
            status = _lib.slopifc_native_edit_result_surviving_part_ids(
                result.pointer, ctypes.byref(pointer), ctypes.byref(count))
            if status:
                raise _error(status, None)
            extra["surviving_part_ids"] = ids(pointer, count.value)
        if helper_view.created and helper_view.created_count:
            rows = ctypes.cast(helper_view.created, ctypes.POINTER(abi.Created))
            extra["created"] = tuple(CreatedEntity(int(r.id), bytes(r.global_id).decode("ascii"))
                                     for r in (rows[i] for i in range(int(helper_view.created_count))))
    if created:
        extra["created_ids"] = _created_ids(result)
    return MutationResult(state.revision, state, change, **extra)


def _named(result: _Result) -> NamedEditResult:
    mutation = _mutation(result, helper=True)
    return NamedEditResult(mutation.content_revision, mutation.routes)


# ---------------------------------------------------------------- receipts

class SaveReceipt:
    """An owned save handle (``SlopIfcEditSave``). Release it when done."""

    __slots__ = ("_handle", "_lock", "content_revision", "__weakref__")

    def __init__(self, handle, content_revision: int):
        self._handle = handle
        self._lock = threading.Lock()
        self.content_revision = content_revision

    def _pointer(self):
        if not self._handle:
            raise IfcEditError("save_released", "save receipt is released", status=51)
        return self._handle

    @property
    def released(self) -> bool:
        return not self._handle

    def release(self) -> bool:
        """Release without acknowledging; True if this call released it."""
        with self._lock:
            handle, self._handle = self._handle, None
        if handle:
            _lib.slopifc_native_edit_release_save(handle)
            return True
        return False

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.release()

    def __del__(self):
        try:
            self.release()
        except Exception:
            pass


@dataclass(frozen=True)
class BufferedSave:
    """TS ``saveBuffered()``: owned bytes and the receipt to acknowledge."""

    bytes: bytes
    receipt: SaveReceipt = field(repr=False)
    content_revision: int

    @property
    def token(self) -> SaveReceipt:
        return self.receipt


# ---------------------------------------------------------------- reader protocol

@runtime_checkable
class IfcReader(Protocol):
    """The read surface shared by :class:`slopifc.File` and :class:`EditableFile`."""

    @property
    def schema(self) -> str: ...
    @property
    def schema_name(self) -> str: ...
    def __len__(self) -> int: ...
    def __iter__(self) -> Iterator[Entity]: ...
    def __contains__(self, item) -> bool: ...
    def by_id(self, id: Union[int, Entity, Ref]) -> Entity: ...
    def by_guid(self, guid: str) -> Optional[Entity]: ...
    def by_type(self, type_name: str, include_subtypes: bool = True) -> Sequence[Entity]: ...
    def fast_by_type_ids(self, type_name: str, include_subtypes: bool = True): ...
    def query_semantics(self, express_ids, *, include_type: bool = True) -> dict: ...
    def psets(self, type_or_ids=None, *, include_type: bool = True) -> dict: ...
    def table(self, type_or_ids, columns) -> dict: ...
    def query_analytic(self, express_ids, *, kinds=None) -> dict: ...
    def get_georeferencing(self) -> dict: ...
    def detect_clashes(self, set_a=None, set_b=None, **options) -> ClashReport: ...
    def prepare_geometry(self, options=None, *, copy: bool = True, workers: int | None = None): ...
    def prepare_geometry_frames(self, options=None, *, batches=None, copy: bool = True, workers: int | None = None): ...
    def iter_geometry(self, options=None, *, batches=None, copy: bool = True, workers: int | None = None): ...
    def validate(self, *, max_diagnostics: int = 1000, work_budget: Optional[int] = None) -> dict: ...
    def close(self) -> None: ...


# ---------------------------------------------------------------- entity

def _decode_json_value(model: "EditableFile", node):
    kind = node["kind"]
    if kind in ("omitted", "derived"):
        return None
    if kind == "integer":
        return int(node["value"])
    if kind == "real":
        value = node["value"]
        return float(value)
    if kind == "string":
        if "bytes_hex" in node:
            return bytes.fromhex(node["bytes_hex"]).decode("utf-8", "surrogateescape")
        return node["value"]
    if kind == "enumeration":
        # The eager reader returns the literal without its STEP dots.
        value = node["value"]
        value = value[1:-1] if len(value) >= 2 and value[0] == "." and value[-1] == "." else value
        return _LOGICAL.get(value, value)
    if kind == "reference":
        ref = int(node["value"])
        try:
            return model.by_id(ref) if ref else None
        except KeyError:
            return None
    if kind == "list":
        return [_decode_json_value(model, child) for child in node["values"]]
    if kind == "typed":
        return TypedValue(type_name=node["name"], values=tuple(_decode_json_value(model, c) for c in node["values"]))
    if kind == "binary":
        return BinaryValue(data=bytes.fromhex(node["bytes_hex"]), bit_length=int(node["bit_length"]))
    raise IfcEditError("internal_error", f"unknown value kind {kind!r}")


class EditEntity(Entity):
    """An entity of an :class:`EditableFile`, re-resolved on every read.

    It reads the current committed revision; a deleted ID raises ``KeyError``
    from attribute reads, like a missing ID.
    """

    __slots__ = ()

    @property
    def type(self) -> str:
        return self._file._find_row(self._id)[4]

    @property
    def global_id(self) -> Optional[str]:
        return self._file._find_row(self._id)[5] or None

    def is_a(self, name: Optional[str] = None):
        if name is None:
            return self.type
        return self._file._is_a(self._id, name)

    def _shape(self):
        row = self._file._find_row(self._id)
        return row[4], row[3]

    def _attribute_name(self, index: int) -> str:
        return self._file._attribute_name(self._id, index)

    def _value(self, index: int):
        return self._file._read_value(self._id, (index,))

    def _values(self, count: int) -> list:
        return self._file._read_value(self._id, ())

    def __getattr__(self, name: str):
        if name.startswith("_"):
            raise AttributeError(name)
        return self._named(name)


# ---------------------------------------------------------------- transactions

@lru_cache(maxsize=512)
def _entity_layout(schema_id: int, type_name: str):
    """Cache schema metadata only, never model or entity references."""
    _require("type attributes")
    keep = _Keep()
    name = keep.bytes(type_name)
    with _call(_lib.slopifc_native_edit_type_attributes, schema_id, name.ptr, name.len) as result:
        layout = result.json()
    if layout is None:
        raise _invalid(f"unknown entity type {type_name!r}")
    return ({field["name"]: index for index, field in enumerate(layout)},
            tuple(DERIVED if field["derived"] else None for field in layout))


def _named_tuple(model, type_name, attributes, named):
    if attributes is not None:
        raise _invalid("pass either positional or named attributes, not both")
    indices, defaults = _entity_layout(_schema_number(model.schema), type_name.upper())
    values = list(defaults)
    for name, value in named.items():
        if name not in indices:
            raise _invalid(f"{type_name} has no attribute {name!r}")
        values[indices[name]] = value
    return values


_IFC_DIGITS = {c: i for i, c in enumerate("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$")}


def _global_id_bytes(ids, count, random_bytes):
    _require("builder IDs")
    if random_bytes is not None:
        raise ValueError("global_ids and random_bytes are mutually exclusive")
    if len(ids) != count:
        raise ValueError("global_ids requires one IFC GlobalId per row")
    result = bytearray()
    for i, guid in enumerate(ids):
        if not isinstance(guid, str) or len(guid) != 22 or guid[0] not in "0123":
            raise ValueError(f"invalid IFC GlobalId at row {i}")
        value = 0
        for char in guid:
            if char not in _IFC_DIGITS:
                raise ValueError(f"invalid IFC GlobalId at row {i}")
            value = (value << 6) | _IFC_DIGITS[char]
        result.extend(value.to_bytes(16, "big"))
    return bytes(result)


def _staging_operation(method):
    """Include Python argument conversion in the native all-or-nothing contract."""
    @wraps(method)
    def checked(self, *args, **kwargs):
        try:
            return method(self, *args, **kwargs)
        except BaseException as error:
            # A native staging failure may already have ended the transaction.
            # A mismatched token never owns the transaction it tried to change.
            if isinstance(self, Transaction) and self.active and not (
                isinstance(error, IfcEditError) and error.reason == "TransactionMismatch"
            ):
                self._failure = error
                self.abort()
            raise
    return checked


class _Builders:
    """The same column encoders serve independent calls and staged transactions."""

    @_staging_operation
    def add_storeys(self, building, storeys: Sequence[Mapping], *, owner_history=None, random_bytes=None, global_ids=None,
                    expected_revision=None, cancellation: Optional[CancellationToken] = None) -> MutationResult | CreatedIds:
        """Add named storeys to a building using building-local elevations in project units.

        Each mapping contains ``name`` and ``elevation``. The result's
        ``created_ids.row_ids`` are in input order. IFC2X3 requires ``owner_history``.
        """
        _require("storeys")
        keep = _Keep(self._builder_model)
        rows = []
        for row in storeys:
            _check_columns(row, _STOREY_ROW_COLUMNS, "add_storeys row")
            rows.append(abi.StoreyRow(keep.bytes(row["name"]), float(row["elevation"])))
        array = (abi.StoreyRow * len(rows))(*rows)
        request = abi.init(abi.StoreyRequest())
        request.building = keep.id(building)
        request.owner_history = 0 if owner_history is None else keep.id(owner_history)
        request.rows = abi.Span(ctypes.cast(array, ctypes.c_void_p) if rows else None, len(rows))
        if global_ids is not None:
            request.flags |= 1 << 5
            request.random_bytes = keep.bytes(_global_id_bytes(global_ids, len(rows), random_bytes))
        elif random_bytes is not None:
            request.flags |= 1 << 4
            request.random_bytes = keep.bytes(_random(random_bytes))
        return self._build("slopifc_native_edit_storeys", request, expected_revision, cancellation)

    @_staging_operation
    def add_triangle_meshes(self, positions, indices, vertex_offsets, triangle_offsets, closed, *,
                            expected_revision=None, cancellation: Optional[CancellationToken] = None) -> MutationResult | CreatedIds:
        """Append one triangulated item per mesh in one transaction.

        ``positions`` is float32 or float64 ``(n, 3)``; ``indices`` uint32
        ``(m, 3)`` mesh-local; ``vertex_offsets``/``triangle_offsets`` uint64
        ``mesh_count + 1``; ``closed`` one bool/u8 per mesh. NumPy input must
        be C-contiguous with native byte order; it is pinned, not copied.
        """
        _require("meshes")
        keep = _Keep(self._builder_model)
        columns = abi.init(abi.MeshColumns())
        width = 8
        if _NUMPY is not None and isinstance(positions, _NUMPY.ndarray) and positions.dtype == _NUMPY.float32:
            width = 4
        pointer, count = _column(keep, positions, "f4" if width == 4 else "f8", 3, "positions")
        columns.position_width, columns.positions, columns.vertex_count = width, pointer, count
        columns.indices = _span(keep, indices, "u4", 3, "indices")
        columns.vertex_offsets = _span(keep, vertex_offsets, "u8", 1, "vertex_offsets")
        columns.triangle_offsets = _span(keep, triangle_offsets, "u8", 1, "triangle_offsets")
        columns.closed = _span(keep, [int(bool(c)) for c in closed] if not _is_array(closed) else closed, "u1", 1, "closed")
        return self._build("slopifc_native_edit_triangle_meshes", columns, expected_revision, cancellation)

    @_staging_operation
    def add_swept_solids(self, columns: SweptSolidColumns | Mapping[str, Any], *, expected_revision=None,
                         cancellation: Optional[CancellationToken] = None) -> MutationResult | CreatedIds:
        """Append extruded or revolved solids, one per row (TS ``addSweptSolids`` columns).

        Accepted columns (snake_case or TS camelCase): ``profile_kinds``,
        ``profile_parameters``, ``placements``, ``kinds`` (or ``sweep_kinds``),
        ``directions``, ``depths_or_angles``, and optional ``axis_origins``,
        ``ring_points``, ``ring_offsets``, ``profile_ring_offsets``.

        A polyline profile in ``ring_points`` has at most 100,000 corners
        without holes, or 16,384 corners with holes (extrusions only), and
        coordinates within the binary32 range.
        """
        _require("swept")
        _check_columns(columns, _SWEPT_SOLID_COLUMNS, "add_swept_solids", _SWEPT_SOLID_ALIASES)
        keep = _Keep(self._builder_model)
        c = abi.init(abi.SweptSolidColumns())
        c.profile_kinds = _span(keep, _field(columns, "profile_kinds", "profileKinds"), "u1", 1, "profileKinds")
        c.profile_parameters = _span(keep, _field(columns, "profile_parameters", "profileParameters"), "f8", 4, "profileParameters")
        c.placements = _frames(keep, columns["placements"], "placements")
        c.sweep_kinds = _span(keep, _field(columns, "kinds", "sweep_kinds"), "u1", 1, "kinds")
        c.directions = _span(keep, columns["directions"], "f8", 3, "directions")
        c.axis_origins = _span(keep, _field(columns, "axis_origins", "axisOrigins"), "f8", 3, "axisOrigins", required=False)
        c.depths_or_angles = _span(keep, _field(columns, "depths_or_angles", "depthsOrAngles"), "f8", 1, "depthsOrAngles")
        c.ring_points = _span(keep, _field(columns, "ring_points", "ringPoints"), "f8", 2, "ringPoints", required=False)
        c.ring_offsets = _span(keep, _field(columns, "ring_offsets", "ringOffsets"), "u8", 1, "ringOffsets", required=False)
        c.profile_ring_offsets = _span(keep, _field(columns, "profile_ring_offsets", "profileRingOffsets"), "u8", 1,
                                       "profileRingOffsets", required=False)
        return self._build("slopifc_native_edit_swept_solids", c, expected_revision, cancellation)

    @_staging_operation
    def add_analytic_breps(self, columns: AnalyticBrepColumns | Mapping[str, Any], *,
                           encoding: BrepEncoding | Literal["auto", "advanced", "faceted"] = "auto",
                           expected_revision: Optional[int] = None,
                           cancellation: Optional[CancellationToken] = None) -> MutationResult | CreatedIds:
        """Append one analytic Brep or shell model per item in a single transaction.

        Accepts snake_case and TS camelCase columns. NumPy columns must use
        native byte order and be C-contiguous. Coordinates are in model units.
        Boolean values are accepted for flag columns.
        """
        _require("breps")
        _check_columns(columns, _ANALYTIC_BREP_COLUMNS, "add_analytic_breps", _ANALYTIC_BREP_ALIASES)
        try:
            if isinstance(encoding, str):
                encoding = {"auto": BrepEncoding.AUTO, "advanced": BrepEncoding.ADVANCED,
                            "faceted": BrepEncoding.FACETED}[encoding]
            if isinstance(encoding, bool) or not isinstance(encoding, Integral):
                raise ValueError
            encoding = BrepEncoding(encoding)
        except (KeyError, ValueError):
            raise _invalid("encoding must be auto, advanced or faceted") from None
        keep = _Keep(self._builder_model)
        c = abi.init(abi.BrepColumns())
        c.table_version, c.encoding, c.real_width = 1, encoding, 8
        flags = {"edge_same_sense", "shell_closed", "face_same_sense", "loop_orientations", "loop_outer", "use_orientations"}
        for name, dtype, width, required in abi.BREP_COLUMNS:
            key = _camel(name)
            value = _field(columns, name, key)
            setattr(c, name, _span(keep, value, dtype, width, key, required=required, allow_bool=name in flags))
        return self._build("slopifc_native_edit_analytic_breps", c, expected_revision, cancellation)

    @_staging_operation
    def add_products(self, columns: ProductColumns | Mapping[str, Any], *, expected_revision=None,
                     cancellation: Optional[CancellationToken] = None) -> MutationResult | CreatedIds:
        """Append placed products with generated or existing representations.

        In IFC4 and IFC4X3, ``shapes`` can replace ``items`` and ``item_offsets``.
        Supply one live IfcProductDefinitionShape ID per row. IDs may repeat.
        Omit ``extra_representations`` in this mode. ``body_context`` is optional.

        Accepted columns (snake_case or camelCase): ``shapes``, ``items``, ``item_offsets``,
        ``placements``, ``containers``, ``body_context``, ``kinds`` and/or
        ``type_names``, and optional ``owner_history``, ``names``, ``random_bytes``,
        ``global_ids``, ``tags``, ``object_types``, ``predefined_types``,
        ``long_names``, ``overall_heights``, ``overall_widths``,
        ``extra_representations``.

        Supply ``kinds``, ``type_names`` or both. A non-None type name overrides
        the kind for that row. The optional ``tags``, ``object_types``,
        ``predefined_types``, ``long_names``, ``overall_heights``, ``overall_widths``
        and ``extra_representations`` have one entry per row. Use None to omit.
        ``predefined_types`` populates ``PredefinedType``, ``ShapeType``, or
        (in IFC2X3) ``OperationType`` (for example on ``IfcTransportElement``).
        A parent element in ``containers`` aggregates its parts. ``random_bytes`` holds 16
        bytes per product, then 16 per distinct (container, relationship kind)
        pair in first appearance order. Each opening needs its own void relationship.
        """
        _require("products")
        _check_columns(columns, _PRODUCT_COLUMNS, "add_products", _PRODUCT_ALIASES)
        keep = _Keep(self._builder_model)
        c = abi.init(abi.ProductColumns())
        reuse_shapes = "shapes" in columns
        if reuse_shapes:
            _require("product shapes")
            if any(key in columns for key in ("items", "item_offsets", "itemOffsets",
                                              "extra_representations", "extraRepresentations")):
                raise _invalid("shapes cannot be combined with items, item_offsets or extra_representations")
            if columns["shapes"] is None:
                raise _invalid("shapes must contain one IfcProductDefinitionShape ID per product")
            c.flags |= abi.PRODUCT_SHAPES
            c.items = _id_span(keep, columns["shapes"], "shapes")
        else:
            c.items = _id_span(keep, columns["items"], "items")
        body_context = _field(columns, "body_context", "bodyContext")
        if (reuse_shapes or c.items.count == 0) and body_context in (None, 0):
            c.body_context = 0
        else:
            c.body_context = keep.id(body_context)
        owner = _field(columns, "owner_history", "ownerHistory")
        if owner is not None:
            c.owner_history = keep.id(owner)
        product_fields = {key: _field(columns, key, _camel(key)) for key in _PRODUCT_FIELDS}
        kinds = columns.get("kinds")
        type_names = product_fields["type_names"]
        if type_names is not None:
            if isinstance(type_names, (str, bytes)):
                raise _invalid("type_names must contain IFC entity names")
            product_fields["type_names"] = tuple(type_names)
            kinds = _resolve_product_kinds(keep, kinds, product_fields["type_names"])
        c.kinds = _span(keep, kinds, "u1", 1, "kinds")
        c.placements = _frames(keep, columns["placements"], "placements")
        c.containers = _id_span(keep, columns["containers"], "containers")
        if not reuse_shapes:
            c.item_offsets = _span(keep, _field(columns, "item_offsets", "itemOffsets"), "u8", 1, "itemOffsets")
        names = columns.get("names")
        if names is not None:
            encoded = [None if n is None else _utf8(n) for n in names]
            blob = b"".join(n or b"" for n in encoded)
            offsets, total = [0], 0
            for n in encoded:
                total += len(n or b"")
                offsets.append(total)
            c.names = _span(keep, blob, "u1", 1, "names", required=False)
            c.name_offsets = _span(keep, _NUMPY.array(offsets, dtype=_NUMPY.uint64) if _NUMPY is not None else offsets, "u8", 1, "name_offsets")
            c.name_present = _span(keep, bytes(n is not None for n in encoded), "u1", 1, "name_present")
        random_bytes = _field(columns, "random_bytes", "randomBytes")
        global_ids = _field(columns, "global_ids", "globalIds")
        if global_ids is not None:
            c.flags |= 1 << 5
            c.random_bytes = _span(keep, _global_id_bytes(global_ids, c.kinds.count, random_bytes), "u1", 1, "global_ids")
        elif random_bytes is not None:
            c.flags |= 1 << 4
            c.random_bytes = _span(keep, _random(random_bytes), "u1", 1, "randomBytes")
        if any(values is not None for values in product_fields.values()):
            _require("product attributes")
            payload = _product_attributes(keep, product_fields, c.kinds.count)
            c.descriptor_size = ctypes.sizeof(abi.ProductColumnsV2)
            request = abi.ProductColumnsV2(c, abi.Span(payload.ptr, payload.len))
            return self._build("slopifc_native_edit_products_v2", request, expected_revision, cancellation)
        return self._build("slopifc_native_edit_products", c, expected_revision, cancellation)

    @_staging_operation
    def add_mapped_items(self, columns: MappedItemColumns | Mapping[str, Any], *, expected_revision=None,
                         cancellation: Optional[CancellationToken] = None) -> MutationResult | CreatedIds:
        """One representation map plus one mapped item per transform (TS ``addMappedItems``).

        Accepted columns (snake_case or TS camelCase): ``body_context``,
        ``items`` or ``representation_map``, ``transforms``, and optional
        ``scales``, ``mirrored`` (requires explicit ``transforms["axes"]``).
        """
        _require("mapped")
        _check_columns(columns, _MAPPED_ITEM_COLUMNS, "add_mapped_items", _MAPPED_ITEM_ALIASES)
        keep = _Keep(self._builder_model)
        c = abi.init(abi.MappedItemColumns())
        c.body_context = keep.id(_field(columns, "body_context", "bodyContext"))
        existing = _field(columns, "representation_map", "representationMap")
        if existing is not None:
            _require("product attributes")
            if columns.get("items") is not None:
                raise _invalid("supply either items or representation_map")
        c.items = _id_span(keep, [existing] if existing is not None else columns["items"], "items")
        c.transforms = _frames(keep, columns["transforms"], "transforms")
        c.scales = _span(keep, columns.get("scales"), "f8", 1, "scales", required=False)
        c.mirrored = _span(keep, columns.get("mirrored"), "u1", 1, "mirrored", required=False)
        if c.mirrored.count != 0 and c.transforms.axes.count == 0:
            raise IfcEditError(
                "invalid_columns",
                'InvalidMappedItemColumns: column "mirrored" requires explicit transforms.axes',
                {"column": "mirrored"},
                status=72,
                reason="InvalidMappedItemColumns",
            )
        return self._build("slopifc_native_edit_mapped_items", c, expected_revision, cancellation)


class Transaction(_Builders):
    """An explicit staged transaction (native ``begin_transaction``).

    Use as a context manager: a successful exit publishes once, an exception
    aborts. Any staged failure other than a wrong token aborts the native
    transaction even if the caller catches it; the context then raises
    :class:`TransactionAbortedError` on exit instead of publishing.

    After a manual :meth:`begin`, end the transaction with :meth:`publish`
    or :meth:`abort`. Until then other mutations on the model raise
    ``transaction_active``. A dropped transaction is aborted by the model's
    next call.
    """

    def __init__(self, model: "EditableFile", expected_revision=None, cancellation=None):
        self._model = model
        self._expected = expected_revision
        self._cancellation = cancellation
        self._token: Optional[int] = None
        self._state = "new"
        self._failure: Optional[BaseException] = None
        self.result: Optional[MutationResult] = None

    @property
    def token(self) -> Optional[int]:
        return self._token

    @property
    def active(self) -> bool:
        return self._state == "active"

    def begin(self) -> "Transaction":
        if self._state != "new":
            raise IfcEditError("invalid_state", "transaction already began", status=6)
        token = ctypes.c_uint64()
        options = _options()
        try:
            with _borrow_token(self._cancellation, options):
                self._model._check("slopifc_native_edit_begin_transaction", ctypes.byref(options), ctypes.byref(token))
        finally:
            # Native begin writes a nonzero token only on success. Record it
            # even if an exception (KeyboardInterrupt in the borrow's exit)
            # interrupts us afterwards, so abort() can still end it.
            if token.value:
                self._token = int(token.value)
                self._state = "active"
        return self

    def _staged(self, name, *args):
        if self._state != "active":
            raise TransactionAbortedError("invalid_state", f"transaction is {self._state}", status=6)
        try:
            return self._model._check(name, self._token, *args)
        except IfcEditError as error:
            # Wrong-token refusals leave the native transaction intact; any
            # other staged failure aborts it.
            if not (error.code == "invalid_state" and error.reason == "TransactionMismatch"):
                self._state = "aborted"
                self._failure = error
            raise

    @property
    def _builder_model(self):
        return self._model

    def _build(self, name, request, expected_revision, cancellation) -> CreatedIds:
        """Return provisional IDs. Only publish makes them visible to readers."""
        if not self.active:
            raise TransactionAbortedError("invalid_state", f"transaction is {self._state}", status=6)
        if expected_revision is not None:
            raise _invalid("set expected_revision on the transaction")
        _require("staged builders")
        options = abi.init(abi.BuilderOptions())
        options.flags = abi.STAGE_BUILDER
        options.token = self._token
        with _borrow_token(cancellation if cancellation is not None else self._cancellation, options):
            try:
                with self._model._call(name, ctypes.byref(request), ctypes.byref(options)) as result:
                    return _created_ids(result)
            except IfcEditError as error:
                if error.reason != "TransactionMismatch":
                    self._state = "aborted"
                    self._failure = error
                raise

    @_staging_operation
    def add_ports(self, columns: PortColumns | Mapping[str, Any]) -> PortIds:
        """Stage distribution ports and optional directed connections.

        Pass owners, owner_placements and positions in matching row order.
        Directions specify local Z. Connections are zero-based pairs of row
        indices. IFC2X3 requires owner_history and uses one attachment per
        port. Returned IDs are provisional until this transaction publishes.
        """
        if not self.active:
            raise TransactionAbortedError("invalid_state", f"transaction is {self._state}", status=6)
        return stage_ports(self, columns)

    @_staging_operation
    def reserve_ids(self, count: int) -> int:
        """Reserve ``count`` IDs above every ID in the model; returns the first."""
        first = ctypes.c_uint64()
        self._staged("slopifc_native_edit_reserve_ids", _u64(count, "count"), ctypes.byref(first))
        return int(first.value)

    @_staging_operation
    def create_typed(self, type_name: str, attributes: Optional[Sequence] = None, **named) -> int:
        """Create one entity from a positional tuple or EXPRESS keyword arguments."""
        if named:
            attributes = _named_tuple(self._model, type_name, attributes, named)
        return self.create_typed_many([(type_name, () if attributes is None else attributes)])[0]

    @_staging_operation
    def create_typed_many(self, rows: Iterable) -> List[int]:
        keep = _Keep(self._model)
        structures = self._typed_rows(keep, rows, with_ids=False)
        count = len(structures)
        ids = (ctypes.c_uint64 * max(count, 1))()
        # cast(array, c_void_p) makes the array own a reference to itself.
        # Pass borrowed addresses and keep their owners through the call, but
        # out of any failure traceback retained by the transaction.
        try:
            self._staged("slopifc_native_edit_create_typed",
                         ctypes.addressof(structures) if count else None, count, ctypes.addressof(ids))
            return ids[:count]
        finally:
            del structures, ids, keep

    @_staging_operation
    def create_typed_at(self, express_id: Union[int, Entity, Ref], type_name: str,
                        attributes: Optional[Sequence] = None, **named) -> None:
        """Fill a reserved ID, allowing forward and cyclic references."""
        if named:
            attributes = _named_tuple(self._model, type_name, attributes, named)
        self.create_typed_at_many([(express_id, type_name, () if attributes is None else attributes)])

    @_staging_operation
    def create_typed_at_many(self, rows: Iterable) -> None:
        keep = _Keep(self._model)
        structures = self._typed_rows(keep, rows, with_ids=True)
        try:
            self._staged("slopifc_native_edit_create_typed_at",
                         ctypes.addressof(structures) if len(structures) else None, len(structures))
        finally:
            del structures, keep

    @staticmethod
    def _typed_rows(keep: _Keep, rows, with_ids: bool):
        rows = list(rows)
        n = len(rows)
        array = (abi.TypedCreate * n)()
        if not n:
            return array
        struct_size = ctypes.sizeof(abi.TypedCreate)
        wire_version = abi.VALUE_WIRE_VERSION
        model = keep.model
        type_cache: dict = {}
        blobs: list = []
        lengths: list = []
        for slot, row in zip(array, rows):
            slot.abi_version = 1
            slot.descriptor_size = struct_size
            if with_ids:
                express_id, type_name, attributes = row
                slot.id = keep.id(express_id)
            else:
                type_name, attributes = row
            type_cls = type(type_name)
            if type_cls is str or type_cls is bytes:
                cached = type_cache.get(type_name)
                if cached is None:
                    cached = keep.bytes(type_name)
                    type_cache[type_name] = cached
            else:
                cached = keep.bytes(type_name)
            slot.type_name = cached
            slot.value_wire_version = wire_version
            encoded = encode_attributes(attributes, model)
            blobs.append(encoded)
            lengths.append(len(encoded))
        base_addr = keep.bytes(b"".join(blobs)).ptr or 0
        offset = 0
        for slot, length in zip(array, lengths):
            slot.attributes = abi.Bytes(ctypes.c_void_p(base_addr + offset) if length else None, length)
            offset += length
        return array

    @_staging_operation
    def stage_attributes(self, edits: Iterable) -> None:
        """Indexed attribute writes inside the transaction, including created rows."""
        keep = _Keep(self._model)
        array = _attribute_edits(keep, edits)
        self._staged("slopifc_native_edit_stage_attributes",
                     ctypes.cast(array, ctypes.c_void_p) if len(array) else None, len(array))

    def publish(self, *, expected_revision=None) -> MutationResult:
        if self._state != "active":
            raise TransactionAbortedError("invalid_state", f"transaction is {self._state}", status=6)
        expected = expected_revision if expected_revision is not None else self._expected
        options = _options(expected)
        with _borrow_token(self._cancellation, options):
            try:
                with self._model._call("slopifc_native_edit_publish_transaction", self._token, ctypes.byref(options)) as result:
                    self.result = _mutation(result)
            except IfcEditError as error:
                if error.code != "stale_revision":
                    self._state = "aborted"
                    self._failure = error
                raise
        self._state = "published"
        return self.result

    def __del__(self):
        # A finalizer can run on a thread that holds the model's locks, so it
        # only leaves a note for the model's next call.
        if getattr(self, "_state", None) == "active":
            self._model._dropped.append(self._token)

    def abort(self) -> None:
        if self._state != "active":
            return
        self._state = "aborted"
        try:
            self._model._check("slopifc_native_edit_abort_transaction", self._token)
        except ClosedModelError:
            pass

    def __enter__(self) -> "Transaction":
        if self._state == "new":
            self.begin()
        return self

    def __exit__(self, exc_type, exc, tb):
        if exc_type is not None:
            self.abort()
            return False
        if self._state == "aborted":
            raise TransactionAbortedError(
                "invalid_state", "an earlier staged failure aborted this transaction; nothing was published",
                status=6) from self._failure
        if self._state == "active":
            self.publish()
        return False


def _attribute_edits(keep: _Keep, edits) -> ctypes.Array:
    edits = list(edits)
    array = (abi.AttributeEdit * len(edits))()
    for slot, edit in zip(array, edits):
        abi.init(slot)
        if isinstance(edit, Mapping):
            express_id = _field(edit, "express_id", "expressID")
            attribute = _field(edit, "attribute", "attribute_index")
            value = edit["value"]
        else:
            express_id, attribute, value = edit
        slot.entity_id = keep.id(express_id)
        if isinstance(attribute, bool) or not isinstance(attribute, Integral) or not 0 <= attribute < 2**32:
            raise TypeError("attribute must be a zero-based u32 index")
        slot.attribute_index = int(attribute)
        slot.value_wire_version = abi.VALUE_WIRE_VERSION
        slot.value = keep.value(value)
    keep.keep(array)
    return array


# ---------------------------------------------------------------- columns

class BrepEncoding(IntEnum):
    AUTO = 0
    ADVANCED = 1
    FACETED = 2


class IfcProfileKind(IntEnum):
    RECTANGLE = 0
    CIRCLE = 1
    I_SHAPE = 2
    POLYLINE = 3
    CIRCLE_HOLLOW = 4
    RECTANGLE_HOLLOW = 5


class IfcSweepKind(IntEnum):
    EXTRUSION = 0
    REVOLUTION = 1


class IfcProductKind(IntEnum):
    WALL = 0
    BEAM = 1
    COLUMN = 2
    SLAB = 3
    BUILDING_ELEMENT_PROXY = 4
    FURNITURE = 5
    DOOR = 6
    WINDOW = 7
    SPACE = 8
    MEMBER = 9
    PLATE = 10
    FOOTING = 11
    RAILING = 12
    STAIR = 13
    STAIR_FLIGHT = 14
    COVERING = 15
    WALL_STANDARD_CASE = 16
    PIPE_SEGMENT = 17
    DUCT_SEGMENT = 18
    CABLE_CARRIER_SEGMENT = 19
    CABLE_SEGMENT = 20
    ELEMENT_ASSEMBLY = 21
    ROOF = 22
    RAMP = 23
    CURTAIN_WALL = 24
    BUILDING_ELEMENT_PART = 25


class BrepItemKind(IntEnum):
    SOLID = 0
    SURFACE = 1


class BrepSurfaceKind(IntEnum):
    PLANE = 0
    CYLINDER = 1
    SPHERE = 2
    TORUS = 3
    BSPLINE = 4


class BrepCurveKind(IntEnum):
    LINE = 0
    CIRCLE = 1
    ELLIPSE = 2
    POLYLINE = 3
    BSPLINE = 4


class PlacementFrameColumns(TypedDict, total=False):
    """Frame columns accepted for ``placements`` and ``transforms``."""

    positions: Sequence[float] | Sequence[Sequence[float]]
    axes: Sequence[float] | Sequence[Sequence[float]]
    ref_directions: Sequence[float] | Sequence[Sequence[float]]


class SweptSolidColumns(TypedDict, total=False):
    """Column dictionary accepted by :meth:`EditableFile.add_swept_solids`."""

    profile_kinds: Sequence[int]
    profile_parameters: Sequence[float] | Sequence[Sequence[float]]
    placements: PlacementFrameColumns | Sequence[float] | Sequence[Sequence[float]]
    kinds: Sequence[int]
    sweep_kinds: Sequence[int]
    directions: Sequence[float] | Sequence[Sequence[float]]
    axis_origins: Sequence[float] | Sequence[Sequence[float]]
    depths_or_angles: Sequence[float]
    ring_points: Sequence[float] | Sequence[Sequence[float]]
    ring_offsets: Sequence[int]
    profile_ring_offsets: Sequence[int]


class ProductColumns(TypedDict, total=False):
    """Column dictionary accepted by :meth:`EditableFile.add_products`."""

    shapes: Sequence[Any]
    items: Sequence[Any]
    item_offsets: Sequence[int]
    placements: PlacementFrameColumns | Sequence[float] | Sequence[Sequence[float]]
    containers: Sequence[Any]
    body_context: Any
    owner_history: Any
    kinds: Sequence[int]
    type_names: Sequence[Optional[str]]
    names: Sequence[Optional[str]]
    tags: Sequence[Optional[str]]
    object_types: Sequence[Optional[str]]
    predefined_types: Sequence[Any]
    long_names: Sequence[Optional[str]]
    overall_heights: Sequence[Optional[float]]
    overall_widths: Sequence[Optional[float]]
    extra_representations: Sequence[Optional[Sequence[Any]]]
    random_bytes: bytes | bytearray | memoryview
    global_ids: Sequence[str]


class MappedItemColumns(TypedDict, total=False):
    """Column dictionary accepted by :meth:`EditableFile.add_mapped_items`."""

    body_context: Any
    items: Sequence[Any]
    representation_map: Any
    transforms: PlacementFrameColumns | Sequence[float] | Sequence[Sequence[float]]
    scales: Sequence[float]
    mirrored: Sequence[int]


class _OptionalBrepColumns(TypedDict, total=False):
    item_encodings: Sequence[int]
    surface_int_offsets: Sequence[int]
    surface_ints: Sequence[int]
    curve_int_offsets: Sequence[int]
    curve_ints: Sequence[int]
    loop_vertices: Sequence[int]


class AnalyticBrepColumns(_OptionalBrepColumns):
    """Borrowed model-space columns. Offsets count rows, including the final sentinel."""

    item_kinds: Sequence[int]
    surface_offsets: Sequence[int]
    curve_offsets: Sequence[int]
    vertex_offsets: Sequence[int]
    edge_offsets: Sequence[int]
    shell_offsets: Sequence[int]
    surface_kinds: Sequence[int]
    surface_real_offsets: Sequence[int]
    surface_reals: Sequence[float]
    curve_kinds: Sequence[int]
    curve_real_offsets: Sequence[int]
    curve_reals: Sequence[float]
    vertex_positions: Sequence[float] | Sequence[Sequence[float]]
    edge_vertices: Sequence[int] | Sequence[Sequence[int]]
    edge_curves: Sequence[int]
    edge_same_sense: Sequence[int]
    shell_closed: Sequence[int]
    shell_face_offsets: Sequence[int]
    face_surfaces: Sequence[int]
    face_same_sense: Sequence[int]
    face_loop_offsets: Sequence[int]
    loop_orientations: Sequence[int]
    loop_outer: Sequence[int]
    loop_edge_offsets: Sequence[int]
    use_edges: Sequence[int]
    use_orientations: Sequence[int]


def _column(keep: _Keep, data, dtype: str, width: int, name: str, *, required=True, allow_bool=True):
    """Pin a typed column without copying NumPy input; returns (pointer, rows)."""
    if data is None:
        if required:
            raise _invalid(f"{name} is required")
        return None, 0
    codes = {"i4": ctypes.c_int32, "f8": ctypes.c_double, "f4": ctypes.c_float, "u4": ctypes.c_uint32, "u8": ctypes.c_uint64, "u1": ctypes.c_uint8}
    data_type = type(data)
    if dtype == "u1" and (data_type is bytes or data_type is bytearray):
        n = len(data)
        if n % width:
            raise _invalid(f"{name} must hold a multiple of {width} values")
        if not n:
            return None, 0
        if data_type is bytes:
            ptr = ctypes.c_char_p(data)
            keep.keep((data, ptr))
            return ctypes.cast(ptr, ctypes.c_void_p), n // width
        buf = (ctypes.c_uint8 * n).from_buffer(data)
        keep.keep((data, buf))
        return ctypes.cast(buf, ctypes.c_void_p), n // width
    if dtype == "u1" and data_type is memoryview and data.format == "B" and data.c_contiguous:
        if width > 1 and (data.ndim != 2 or data.shape[1] != width) and not (data.ndim == 1 and data.nbytes % width == 0):
            raise _invalid(f"{name} must have shape (n, {width})")
        n = data.nbytes
        if not n:
            return None, 0
        if _NUMPY is not None:
            data = _NUMPY.asarray(data)
        elif not data.readonly and data.ndim == 1:
            buf = (ctypes.c_uint8 * n).from_buffer(data)
            keep.keep((data, buf))
            return ctypes.cast(buf, ctypes.c_void_p), n // width
        else:
            raw = data.tobytes()
            ptr = ctypes.c_char_p(raw)
            keep.keep((raw, ptr))
            return ctypes.cast(ptr, ctypes.c_void_p), n // width
    if _NUMPY is not None and isinstance(data, _NUMPY.ndarray):
        if allow_bool and data.dtype.kind == "b" and dtype == "u1":
            data = data.view(_NUMPY.uint8)
        expected = _NUMPY.dtype(dtype).newbyteorder("=")
        if data.dtype.str[1:] != expected.str[1:] or data.dtype.kind != expected.kind:
            raise _invalid(f"{name} must have dtype {expected.name}, got {data.dtype.name}; convert explicitly")
        if data.dtype.byteorder not in ("=", "|") and data.dtype.byteorder != expected.byteorder:
            raise _invalid(f"{name} must use native byte order; convert explicitly")
        # The exact dtype checked above already guarantees the C range.
        if not data.flags["C_CONTIGUOUS"]:
            raise _invalid(f"{name} must be C-contiguous; copy it with numpy.ascontiguousarray")
        if width > 1 and (data.ndim != 2 or data.shape[1] != width) and not (data.ndim == 1 and data.size % width == 0):
            raise _invalid(f"{name} must have shape (n, {width})")
        keep.keep(data)
        count = data.size // width
        return (ctypes.c_void_p(data.ctypes.data) if data.size else None), count
    flat = []
    for item in data:
        if isinstance(item, (list, tuple)):
            if len(item) != width:
                raise _invalid(f"{name} rows must have {width} values")
            flat.extend(item)
        else:
            flat.append(item)
    if len(flat) % width:
        raise _invalid(f"{name} must hold a multiple of {width} values")
    if dtype.startswith(("u", "i")):
        signed = dtype.startswith("i")
        width_bits = 8 * ctypes.sizeof(codes[dtype])
        limit = 1 << (width_bits - 1 if signed else width_bits)
        minimum = -limit if signed else 0
        bool_types = (bool, _NUMPY.bool_) if _NUMPY is not None else (bool,)
        for index, value in enumerate(flat):
            if isinstance(value, bool_types):
                if allow_bool and not signed:
                    flat[index] = int(value)
                    continue
            elif isinstance(value, Integral) and minimum <= int(value) < limit:
                continue
            kind = "signed" if signed else "unsigned"
            raise _invalid(f"{name} values must be {kind} {width_bits}-bit integers")
    array = (codes[dtype] * len(flat))(*flat)
    keep.keep(array)
    return (ctypes.cast(array, ctypes.c_void_p) if flat else None), len(flat) // width


def _span(keep: _Keep, data, dtype: str, width: int, name: str, required=True, *, allow_bool=True) -> abi.Span:
    pointer, count = _column(keep, data, dtype, width, name, required=required, allow_bool=allow_bool)
    return abi.Span(pointer, count)


def _id_span(keep: _Keep, data, name: str) -> abi.Span:
    return _span(keep, data, "u8", 1, name) if _is_array(data) else abi.Span(*keep.ids(data))


# Positional fields in the product builder's value-wire tuple.
_PRODUCT_FIELDS = ("type_names", "tags", "object_types", "predefined_types", "long_names",
                   "overall_heights", "overall_widths", "extra_representations")

_STOREY_ROW_COLUMNS = frozenset({"name", "elevation"})
_FRAME_COLUMNS = frozenset({"positions", "axes", "ref_directions", "refDirections"})
_FRAME_ALIASES = (("ref_directions", "refDirections"),)
_SWEPT_SOLID_COLUMNS = frozenset({
    "profile_kinds", "profileKinds",
    "profile_parameters", "profileParameters",
    "placements",
    "kinds", "sweep_kinds",
    "directions",
    "axis_origins", "axisOrigins",
    "depths_or_angles", "depthsOrAngles",
    "ring_points", "ringPoints",
    "ring_offsets", "ringOffsets",
    "profile_ring_offsets", "profileRingOffsets",
})
_SWEPT_SOLID_ALIASES = (
    ("profile_kinds", "profileKinds"),
    ("profile_parameters", "profileParameters"),
    ("kinds", "sweep_kinds"),
    ("axis_origins", "axisOrigins"),
    ("depths_or_angles", "depthsOrAngles"),
    ("ring_points", "ringPoints"),
    ("ring_offsets", "ringOffsets"),
    ("profile_ring_offsets", "profileRingOffsets"),
)
_PRODUCT_COLUMNS = frozenset({
    "items", "shapes",
    "body_context", "bodyContext",
    "owner_history", "ownerHistory",
    "kinds",
    "placements",
    "containers",
    "item_offsets", "itemOffsets",
    "names",
    "random_bytes", "randomBytes",
    "global_ids", "globalIds",
    *_PRODUCT_FIELDS,
    *(_camel(key) for key in _PRODUCT_FIELDS),
})
_PRODUCT_ALIASES = (
    ("body_context", "bodyContext"),
    ("owner_history", "ownerHistory"),
    ("item_offsets", "itemOffsets"),
    ("random_bytes", "randomBytes"),
    ("global_ids", "globalIds"),
    *((key, _camel(key)) for key in _PRODUCT_FIELDS if _camel(key) != key),
)
_MAPPED_ITEM_COLUMNS = frozenset({
    "body_context", "bodyContext",
    "representation_map", "representationMap",
    "items",
    "transforms",
    "scales",
    "mirrored",
})
_MAPPED_ITEM_ALIASES = (
    ("body_context", "bodyContext"),
    ("representation_map", "representationMap"),
)
_ANALYTIC_BREP_COLUMNS = frozenset(
    {name for name, _, _, _ in abi.BREP_COLUMNS} | {_camel(name) for name, _, _, _ in abi.BREP_COLUMNS}
)
_ANALYTIC_BREP_ALIASES = tuple(
    (name, _camel(name)) for name, _, _, _ in abi.BREP_COLUMNS if _camel(name) != name
)


def _resolve_product_kinds(keep, kinds, type_names):
    # Preserve the caller's column, including any pinned NumPy array.
    if kinds is None:
        resolved = bytearray(len(type_names))
    else:
        pointer, count = _column(keep, kinds, "u1", 1, "kinds")
        if count != len(type_names):
            raise _invalid("type_names must contain one value per product")
        resolved = bytearray(ctypes.string_at(pointer, count)) if count else bytearray()
    for row, name in enumerate(type_names):
        if name is None:
            if kinds is None:
                raise _invalid(f"missing product kind or type name at row {row}")
        elif isinstance(name, str):
            # Native entropy grouping distinguishes spaces from other products.
            resolved[row] = IfcProductKind.SPACE if name.upper() == "IFCSPACE" else IfcProductKind.WALL
        else:
            raise _invalid(f"type_names[{row}] must be an IFC entity name or None")
    return resolved


def _is_enum_identifier(name: str) -> bool:
    return (
        len(name) > 0
        and name.isascii()
        and name[0].isalpha()
        and all(ch.isalnum() or ch == "_" for ch in name[1:])
    )


def _product_attributes(keep, columns, count):
    for key, values in columns.items():
        if values is not None and (isinstance(values, (str, bytes)) or len(values) != count):
            raise _invalid(f"{key} must contain one value per product")

    def field(key, row):
        values = columns[key]
        value = values[row] if values is not None else None
        if value is None:
            return None
        if key == "extra_representations":
            return [Ref(keep.id(item)) for item in value]
        if key in ("overall_heights", "overall_widths"):
            if isinstance(value, bool) or not isinstance(value, Real):
                raise _invalid(f"{key}[{row}] must be a real number")
            dim = float(value)
            if not math.isfinite(dim):
                col = _camel(key)
                raise IfcEditError(
                    "invalid_columns",
                    f'InvalidProductColumns: column "{col}", row {row}: non-finite dimension',
                    {"column": col, "requestIndex": row},
                    status=72,
                    reason="InvalidProductColumns",
                )
            return dim
        if key == "predefined_types":
            if not isinstance(value, (Enumeration, str)):
                raise _invalid(f"{key}[{row}] must be an enumeration or string")
            raw = value.value if isinstance(value, Enumeration) else value
            if not isinstance(raw, str) or not _is_enum_identifier(raw):
                shown = repr(raw[:64] + "..." if isinstance(raw, str) and len(raw) > 64 else raw)
                raise IfcEditError(
                    "invalid_columns",
                    f'InvalidProductColumns: column "predefinedTypes", row {row}: invalid enumeration identifier {shown}',
                    {"column": "predefinedTypes", "requestIndex": row},
                    status=72,
                    reason="InvalidProductColumns",
                )
            return Enumeration(raw)
        if not isinstance(value, str):
            raise _invalid(f"{key}[{row}] must be a string")
        return value

    return keep.value([tuple(field(key, row) for key in _PRODUCT_FIELDS) for row in range(count)])


def _frames(keep: _Keep, frames, name: str, required=True) -> abi.Frames:
    if frames is None:
        if required:
            raise _invalid(f"{name} is required")
        return abi.Frames()
    if isinstance(frames, Mapping):
        _check_columns(frames, _FRAME_COLUMNS, name, _FRAME_ALIASES)
    else:
        frames = {"positions": frames}
    return abi.Frames(
        _span(keep, _field(frames, "positions"), "f8", 3, f"{name}.positions"),
        _span(keep, _field(frames, "axes"), "f8", 3, f"{name}.axes", required=False),
        _span(keep, _field(frames, "ref_directions", "refDirections"), "f8", 3, f"{name}.refDirections", required=False))


def mesh_asset(positions, indices, *, closed: bool = False, rgba=None, double_sided: bool = True) -> dict:
    """Build a single-part asset for place_geometry or replace_product_geometry.

    Supply Z-up XYZ vertices in metres and zero-based triangle indices, flat
    or in triples. Set closed=True for a watertight, consistently wound solid.
    Optional rgba is four floats in [0, 1] (alpha 1 is opaque). A colour
    applies to both sides by default. The returned mapping borrows the input
    sequences and is validated when placed or used for replacement.
    """
    asset = dict(positions=positions, indices=indices, offsets=[0, 0], closed=[closed],
                 parts=[0], groups=[0, 1], materials=[-1], name_offsets=[0])
    if rgba is not None:
        asset.update(materials=[0], rgba=rgba, material_flags=[double_sided], name_offsets=[0, 0])
    return asset


# ---------------------------------------------------------------- the model

_SCHEMA_ALIASES = {"IFC2X3TC1": "IFC2X3", "IFC4ADD2": "IFC4", "IFC4ADD2TC1": "IFC4"}


def _schema_number(schema: str) -> int:
    name = str(schema)
    if name.isascii():
        name = name.upper()
    name = _SCHEMA_ALIASES.get(name, name)
    if name not in abi.SCHEMAS:
        raise IfcEditError(
            "invalid_value",
            f"unknown schema {schema!r}; known: IFC2X3, IFC4, IFC4X3_ADD2",
            status=24,
        )
    return abi.SCHEMAS[name]


_REFERENCE_ROLES = ("property", "set", "type", "product", "assigned-type", "all")
_DROP_SCOPES = {"products": 0, "types": 1, "shared_definition": 2, "shared-definition": 2}
_COMMAND_KINDS = {"set_property_values": 1, "setPropertyValues": 1, "add_property_set": 2,
                  "addPropertySet": 2, "set_property": 3, "setProperty": 3,
                  "set_attributes": 4, "setAttributes": 4}


class EditableFile(_Builders):
    """A native edit session over a schema-bound record store.

    Implements :class:`IfcReader`. Reads observe committed rows at the current
    revision. Geometry, analytics and georeferencing need content equal to the
    opening bytes (revision zero, or edits undone); otherwise they raise
    :class:`UnsupportedOperationError` until the M4 native projections ship.
    Validation runs on the live revision.
    """

    def __init__(self, pointer):
        self._gate = _Gate(pointer, "file")
        self._lock = threading.RLock()
        self._dropped: deque = deque()
        self._attribute_names: dict = {}
        self._is_a_cache: dict = {}
        self._projection = None
        self._projection_key = None
        self._schema: Optional[str] = None

    # --------------------------------------------------- plumbing

    def _abort_dropped(self) -> None:
        while self._dropped:
            try:
                token = self._dropped.popleft()
            except IndexError:  # another thread took it
                return
            try:
                self._check("slopifc_native_edit_abort_transaction", token)
            except IfcEditError:
                pass  # closed, or a staged failure already ended it

    def _acquire(self):
        if self._dropped:
            self._abort_dropped()
        return self._gate.acquire()

    def _call(self, name: str, *args) -> _Result:
        pointer = self._acquire()
        try:
            return _call(getattr(_lib, name), pointer, *args)
        finally:
            self._gate.release()

    def _check(self, name: str, *args) -> None:
        pointer = self._acquire()
        try:
            _check(getattr(_lib, name), pointer, *args)
        finally:
            self._gate.release()

    # --------------------------------------------------- lifecycle

    def close(self) -> None:
        """Revoke the model, cancel its operations and drop cached projections."""
        self._gate.close()  # first, so that _base_projection sees it when it stores one after this
        with self._lock:
            projection, self._projection = self._projection, None
            self._attribute_names.clear()
            self._is_a_cache.clear()
        if projection is not None:
            projection.close()

    def is_closed(self) -> bool:
        with self._gate.lock:
            if self._gate.closed or not self._gate.pointer:
                return True
            return bool(_lib.slopifc_native_edit_is_closed(self._gate.pointer))

    @property
    def closed(self) -> bool:
        return self.is_closed()

    def __enter__(self) -> "EditableFile":
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def __del__(self):
        try:
            self.close()
        except Exception:
            pass

    def __repr__(self) -> str:
        if self.is_closed():
            return "<slopifc.EditableFile closed>"
        return f"<slopifc.EditableFile schema={self.schema!r} revision={self.get_revision()} instances={len(self)}>"

    def acquire_view(self, at="current", *, expected=None, point=None) -> EditableView:
        """Pin an alias, a retained ViewStamp or a named point."""
        _require("compare")
        keep = _Keep(self)
        selector = _view_selector(keep, at, expected, point)
        out = ctypes.c_void_p()
        self._check("slopifc_native_edit_view_acquire", ctypes.byref(selector), ctypes.byref(out))
        return EditableView(out, self, point or (at if isinstance(at, str) else "revision"))

    def retain_point(self, name=None, *, expected_revision=None) -> ViewStamp:
        """Retain the current committed view, optionally by a unique name."""
        _require("compare")
        keep = _Keep(self)
        text = keep.point_name(name)
        if name is not None and not text.len:
            raise _invalid("point name must be nonempty")
        options = _options(expected_revision)
        stamp = abi.ViewStamp()
        self._check("slopifc_native_edit_point_retain", text.ptr, text.len, ctypes.byref(options), ctypes.byref(stamp))
        return ViewStamp(stamp.owner_generation, stamp.revision, stamp.storage_generation)

    def release_point(self, point=None, *, name=None) -> None:
        """Release a revision point by stamp or a named point by name."""
        _require("compare")
        if isinstance(point, str) and name is None:
            name, point = point, None
        if (point is None) == (name is None):
            raise _invalid("pass a stamp or a name")
        keep = _Keep(self)
        text = keep.point_name(name)
        stamp = _native_stamp(point) if point is not None else None
        self._check("slopifc_native_edit_point_release", ctypes.byref(stamp) if stamp is not None else None,
                    text.ptr, text.len)

    def points(self) -> dict:
        """List aliases, retained points, save generation and capacity."""
        _require("compare")
        with self._call("slopifc_native_edit_point_list") as result:
            return result.json()

    def compare(self, from_="original", to="current", *, from_expected=None, to_expected=None,
                from_point=None, to_point=None, **options) -> Comparison:
        """Resolve both points under one owner lock, then compare the exact pair."""
        _require("compare")
        keep = _Keep(self)
        first = _view_selector(keep, "current" if from_point is not None and from_ == "original" else from_,
                               from_expected, from_point)
        second = _view_selector(keep, to, to_expected, to_point)
        left, right = ctypes.c_void_p(), ctypes.c_void_p()
        with self._gate.borrow() as pointer:
            _check(_lib.slopifc_native_edit_view_acquire_pair, pointer, ctypes.byref(first), pointer,
                   ctypes.byref(second), ctypes.byref(left), ctypes.byref(right))
        first_name = from_point or (from_ if isinstance(from_, str) else "revision")
        second_name = to_point or (to if isinstance(to, str) else "revision")
        try:
            with EditableView(left, self, first_name) as before:
                to_handle, right = right, None
                with EditableView(to_handle, self, second_name) as after:
                    return compare(before, after, **options)
        finally:
            if right:
                _lib.slopifc_native_edit_view_release(right)

    # --------------------------------------------------- state

    def get_revision(self) -> int:
        value = ctypes.c_uint64()
        self._check("slopifc_native_edit_get_revision", ctypes.byref(value))
        return int(value.value)

    def _read_state(self) -> EditState:
        state = abi.State()
        self._check("slopifc_native_edit_read_state", ctypes.byref(state), ctypes.sizeof(state))
        return EditState._from(state)

    def get_state(self) -> ModelState:
        with self._call("slopifc_native_edit_get_state") as result:
            view = result.view()
            return ModelState(**vars(EditState._from(view.state)), history_bytes=int(view.history_bytes))

    def get_change_summary(self) -> RevisionChange:
        with self._call("slopifc_native_edit_get_change_summary") as result:
            return RevisionChange._from(result.view().change)

    def get_source_digest(self) -> str:
        """SHA-256 of the opening bytes as lowercase hex (unchanged by saves)."""
        with self._call("slopifc_native_edit_get_source_digest") as result:
            return result.data().hex()

    def can_clear_history(self) -> ClearHistoryPreflight:
        with self._call("slopifc_native_edit_can_clear_history") as result:
            p = result.view().preflight
            return ClearHistoryPreflight(bool(p.fits), int(p.needed_bytes), int(p.available_bytes),
                                         int(p.live_bytes), int(p.reclaimable_bytes))

    def clear_history(self, *, expected_revision=None) -> MutationResult:
        options = _options(expected_revision)
        with self._call("slopifc_native_edit_clear_history", ctypes.byref(options)) as result:
            return _mutation(result)

    def undo(self, *, expected_revision=None) -> MutationResult:
        options = _options(expected_revision)
        with self._call("slopifc_native_edit_undo", ctypes.byref(options)) as result:
            return _mutation(result)

    def redo(self, *, expected_revision=None) -> MutationResult:
        options = _options(expected_revision)
        with self._call("slopifc_native_edit_redo", ctypes.byref(options)) as result:
            return _mutation(result)

    def diff(self, baseline: str = "saved") -> EditDiff:
        """Net record and header differences from ``original`` or the last ``saved`` baseline."""
        code = {"original": 0, "saved": 1}.get(baseline)
        if code is None:
            raise _invalid("baseline must be 'original' or 'saved'")
        with self._call("slopifc_native_edit_diff", code) as result:
            return _decode_diff(result.data(), baseline)

    # --------------------------------------------------- indexed and named edits

    def commit(self, edits: Iterable, *, expected_revision=None) -> MutationResult:
        """Atomically replace indexed attributes: ``(express_id, attribute, value)`` or TS-shaped dicts."""
        keep = _Keep(self)
        array = _attribute_edits(keep, edits)
        options = _options(expected_revision)
        with self._call("slopifc_native_edit_commit", ctypes.cast(array, ctypes.POINTER(abi.AttributeEdit)) if len(array) else None,
                        len(array), ctypes.byref(options)) as result:
            return _mutation(result)

    def _named_options(self, keep: _Keep, target, expected_revision, products):
        options = abi.init(abi.NamedOptions())
        _expected(options, expected_revision)
        express_id = 0
        if isinstance(target, Mapping):
            products = target["products"]
        elif target is not None:
            express_id = keep.id(target)
        if products is not None:
            options.flags |= abi.PRODUCTS
            options.products, options.product_count = keep.ids(products)
        return express_id, options

    def set_attribute(self, target, name: str, value, *, expected_revision=None, products=None,
                      cancellation: Optional[CancellationToken] = None) -> NamedEditResult:
        """Set a scalar attribute of a schema entity by name (TS ``setAttribute``)."""
        _require("named")
        keep = _Keep(self)
        express_id, options = self._named_options(keep, target, expected_revision, products)
        name_bytes, value_bytes = keep.bytes(name), keep.value(value)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_set_attribute", express_id, name_bytes.ptr, name_bytes.len,
            abi.VALUE_WIRE_VERSION, value_bytes.ptr, value_bytes.len, ctypes.byref(options),
        ) as result:
            return _named(result)

    def set_attributes(self, edits: Iterable[Mapping], *, expected_revision=None,
                       cancellation: Optional[CancellationToken] = None) -> NamedEditResult:
        """Resolve every name, then commit the whole selection once (TS ``setAttributes``)."""
        _require("named")
        keep = _Keep(self)
        array = self._named_attribute_rows(keep, edits)
        _, options = self._named_options(keep, None, expected_revision, None)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_set_attributes", ctypes.cast(array, ctypes.c_void_p) if len(array) else None,
            len(array), ctypes.byref(options),
        ) as result:
            return _named(result)

    @staticmethod
    def _named_attribute_rows(keep: _Keep, edits):
        edits = list(edits)
        array = (abi.NamedAttributeEdit * len(edits))()
        names = {}
        for slot, edit in zip(array, edits):
            abi.init(slot)
            slot.express_id = keep.id(_field(edit, "express_id", "expressID"))
            name = edit["name"]
            if type(name) is str:
                if name not in names:
                    names[name] = keep.bytes(name)
                cached = names[name]
            else:
                cached = keep.bytes(name)
            slot.name.ptr = cached.ptr
            slot.name.len = cached.len
            slot.value_wire_version = abi.VALUE_WIRE_VERSION
            # Keep the borrowing pointer alive without building a ctypes cast
            # ownership graph for every value. The wire can contain NULs.
            blob = encode_value(edit["value"], keep.model)
            pointer = keep.keep(ctypes.c_char_p(blob))
            slot.value.ptr = ctypes.c_void_p.from_buffer(pointer).value
            slot.value.len = len(blob)
            _expected(slot, _field(edit, "expected_revision", "expectedRevision"))
            products = _field(edit, "products")
            if products is not None:
                slot.flags |= abi.PRODUCTS
                slot.products, slot.product_count = keep.ids(products)
        keep.keep(array)
        return array

    def _property_options(self, keep: _Keep, target, *, expected_revision=None, products=None, scope=None,
                          create=False, convert=False, value_type=None, owner_history=None,
                          random_bytes=None):
        options = abi.init(abi.NamedPropertyOptions())
        _expected(options, expected_revision)
        express_id = 0
        if isinstance(target, Mapping):
            products = target["products"]
        elif target is not None:
            express_id = keep.id(target)
        if products is not None:
            options.flags |= abi.PRODUCTS
            options.products, options.product_count = keep.ids(products)
        options.scope = _scope(scope)
        if create:
            options.flags |= abi.CREATE
        if convert:
            options.flags |= abi.CONVERT
        if value_type is not None:
            options.flags |= abi.VALUE_TYPE
            options.value_type = keep.bytes(value_type)
        if random_bytes is not None:
            options.flags |= abi.RANDOM_BYTES
            options.random_bytes = keep.bytes(_random(random_bytes))
        _owner_history(keep, options.owner_history, owner_history)
        return express_id, options

    def set_property(self, target, pset_name: str, prop_name: str, value, *, scope: Optional[str] = None,
                     create: bool = False, convert: bool = False, value_type: Optional[str] = None,
                     owner_history=None, random_bytes=None, expected_revision=None, products=None,
                     cancellation: Optional[CancellationToken] = None) -> NamedEditResult:
        """Edit a named scalar property, preserving its wrapper (TS ``setProperty``).

        An enumerated property takes one selection. Its referenced list, if
        present, constrains both the wrapper and value even with ``convert=True``.
        Plain values keep the current wrapper. Use ``convert=True`` with
        ``value_type`` to change it. ``create=True`` with ``value_type`` adds a
        missing property inside an existing set. ``scope`` is ``only-this``
        (default, isolates the selected occurrences) or ``shared``.
        """
        _require("named")
        keep = _Keep(self)
        express_id, options = self._property_options(
            keep, target, expected_revision=expected_revision, products=products, scope=scope, create=create,
            convert=convert, value_type=value_type, owner_history=owner_history, random_bytes=random_bytes)
        pset, prop, data = keep.bytes(pset_name), keep.bytes(prop_name), keep.value(value)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_set_property", express_id, pset.ptr, pset.len, prop.ptr, prop.len,
            abi.VALUE_WIRE_VERSION, data.ptr, data.len, ctypes.byref(options),
        ) as result:
            return _named(result)

    # --------------------------------------------------- property helpers

    @staticmethod
    def _property_rows(keep: _Keep, edits) -> ctypes.Array:
        edits = list(edits)
        array = (abi.PropertyEdit * len(edits))()
        for slot, edit in zip(array, edits):
            abi.init(slot)
            slot.products, slot.product_count = keep.ids(edit["products"])
            slot.property_set = keep.id(_field(edit, "property_set", "propertySet"))
            slot.property = keep.id(_field(edit, "property"))
            slot.value_wire_version = abi.VALUE_WIRE_VERSION
            slot.value = keep.value(edit["value"])
            slot.scope = _scope(_field(edit, "scope"))
            _expected(slot, _field(edit, "expected_revision", "expectedRevision"))
            create_name = _field(edit, "create_name", "createName")
            if create_name is not None:
                slot.flags |= abi.CREATE
                slot.create_name = keep.bytes(create_name)
            value_type = _field(edit, "value_type", "valueType")
            if value_type is not None:
                slot.flags |= abi.VALUE_TYPE
                slot.value_type = keep.bytes(value_type)
            _owner_history(keep, slot.owner_history, _field(edit, "owner_history", "ownerHistory"))
        keep.keep(array)
        return array

    def set_property_value(self, edit: Mapping, *, random_bytes=None, expected_revision=None,
                           cancellation: Optional[CancellationToken] = None) -> MutationResult:
        """Edit one indexed property (TS ``setPropertyValue``); ``result.property_set_id`` is the set."""
        _require("helpers")
        keep = _Keep(self)
        array = self._property_rows(keep, [edit])
        options = _helper_options(keep, expected_revision, random_bytes)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_set_property_value", ctypes.byref(array[0]), ctypes.byref(options),
        ) as result:
            return _mutation(result, helper=True)

    def set_property_values(self, edits: Iterable[Mapping], *, random_bytes=None, expected_revision=None,
                            cancellation: Optional[CancellationToken] = None) -> MutationResult:
        """One transaction over indexed property edits; ``property_set_id`` is the last set."""
        _require("helpers")
        keep = _Keep(self)
        array = self._property_rows(keep, edits)
        options = _helper_options(keep, expected_revision, random_bytes)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_set_property_values", ctypes.cast(array, ctypes.c_void_p) if len(array) else None,
            len(array), ctypes.byref(options),
        ) as result:
            return _mutation(result, helper=True)

    @staticmethod
    def _add_set_request(keep: _Keep, request: Mapping):
        structure = abi.init(abi.AddPropertySet())
        structure.products, structure.product_count = keep.ids(request["products"])
        structure.name = keep.bytes(request["name"])
        properties = list(request["properties"])
        singles = (abi.SingleValue * len(properties))()
        for slot, item in zip(singles, properties):
            slot.name = keep.bytes(item["name"])
            slot.value_wire_version = abi.VALUE_WIRE_VERSION
            slot.value = keep.value(item["value"])
        keep.keep(singles)
        structure.properties = ctypes.cast(singles, ctypes.c_void_p) if properties else None
        structure.property_count = len(properties)
        _owner_history(keep, structure.owner_history, _field(request, "owner_history", "ownerHistory"))
        random_bytes = _field(request, "random_bytes", "randomBytes")
        if random_bytes is not None:
            structure.flags |= abi.RANDOM_BYTES
            structure.random_bytes = keep.bytes(_random(random_bytes))
        _expected(structure, _field(request, "expected_revision", "expectedRevision"))
        keep.keep(structure)
        return structure

    def add_property_set(self, request: Mapping, *, cancellation: Optional[CancellationToken] = None) -> MutationResult:
        """Add one occurrence set (TS ``addPropertySet``); ``result.property_set_id`` is the new set.

        ``request`` carries ``products``, ``name``, ``properties`` (each a
        ``name`` and ``value``), and optional ``owner_history``,
        ``random_bytes`` (32 bytes) and ``expected_revision``.
        """
        return self._add_definition(request, cancellation, quantity=False)

    def add_quantity_set(self, request: Mapping, *, cancellation: Optional[CancellationToken] = None) -> MutationResult:
        """Add an IfcElementQuantity using the same fields as add_property_set.

        Each property value must be a TypedValue containing a length, area,
        volume, count, mass or time measure. Use plain numbers for updates.
        """
        return self._add_definition(request, cancellation, quantity=True)

    def _add_definition(self, request, cancellation, *, quantity):
        _require("helpers")
        keep = _Keep(self)
        structure = self._add_set_request(keep, request)
        if quantity:
            structure.flags |= abi.QUANTITY_SET
        options = _helper_options(keep)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_add_property_set", ctypes.byref(structure), ctypes.byref(options),
        ) as result:
            return _mutation(result, helper=True)

    def remove_added_property_set(self, property_set, *, expected_revision=None) -> MutationResult:
        """Remove a set added since the saved baseline with its private records."""
        _require("helpers")
        keep = _Keep(self)
        options = _helper_options(keep, expected_revision)
        with self._call("slopifc_native_edit_remove_added_property_set", keep.id(property_set), ctypes.byref(options)) as result:
            return _mutation(result, helper=True)

    def update_relationship_members(self, requests: Iterable[Mapping], *, expected_revision=None) -> MutationResult:
        """Add/remove relationship members in one transaction (TS ``updateRelationshipMembers``)."""
        _require("helpers")
        keep = _Keep(self)
        requests = list(requests)
        array = (abi.MembershipEdit * len(requests))()
        for slot, request in zip(array, requests):
            abi.init(slot)
            slot.relationship = keep.id(request["relationship"])
            slot.add, slot.add_count = keep.ids(request.get("add", ()))
            slot.remove, slot.remove_count = keep.ids(request.get("remove", ()))
        options = _helper_options(keep, expected_revision)
        with self._call("slopifc_native_edit_update_relationship_members", ctypes.cast(array, ctypes.c_void_p) if requests else None,
                        len(requests), ctypes.byref(options)) as result:
            return _mutation(result, helper=True)

    def generate_global_id(self, random_bytes=None) -> str:
        """Encode 128 random bits (16 bytes, or OS entropy) as an IFC GlobalId."""
        return generate_global_id(random_bytes)

    def _bim(self, verb, name, inputs, expected_revision, cancellation):
        _require("bim")
        if not isinstance(name, str):
            raise TypeError("BIM command or query name must be a string")

        def encode(value):
            if isinstance(value, (Entity, Ref)):
                return _id(self, value)
            raise TypeError(f"unsupported BIM input type: {type(value).__name__}")

        request = json.dumps({verb: name, "input": inputs}, default=encode, allow_nan=False,
                             ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        options = _options(expected_revision)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_bim_execute", request, len(request), ctypes.byref(options),
        ) as result:
            output = result.json()
            if verb == "query":
                return output
            return BimResult(_bim_command_output(name, output), _mutation(result))

    def execute_bim_command(self, name: str, inputs: Mapping | int | Entity | Ref, *, expected_revision=None,
                            cancellation: Optional[CancellationToken] = None) -> BimResult:
        """Run a native BIM v1 command in one undoable revision.

        Supply snake_case fields as a mapping. See ``slopifc.bim`` for the
        corresponding TypedDicts (e.g. ``PlaceHostedDoor`` for ``place_hosted_door``)
        and ``docs/python-bim.md`` for all inputs, units and output IDs.
        ``result.output`` includes descriptive IDs such as ``door_id`` alongside
        the original native keys. Commands that take a single wall ID (``unjoin_wall``,
        ``unclip_wall``) accept either ``{"wall_id": id}`` or the wall ID
        directly. Omit ``random_bytes`` for OS entropy or supply deterministic bytes.
        """
        if isinstance(inputs, Mapping):
            data = dict(inputs)
            entropy = data.get("random_bytes")
            if isinstance(entropy, (bytes, bytearray, memoryview)):
                data["random_bytes"] = base64.b64encode(entropy).decode("ascii")
        elif isinstance(inputs, (Entity, Ref)) or (isinstance(inputs, Integral) and not isinstance(inputs, bool)):
            data = _id(self, inputs)
        else:
            raise TypeError("BIM command inputs must be a mapping or an entity ID")
        return self._bim("command", name, data, expected_revision, cancellation)

    def set_container(
        self, ids: Sequence[int | Entity | Ref], container_id: int | Entity | Ref, *,
        random_bytes=None, expected_revision=None, cancellation: Optional[CancellationToken] = None,
    ) -> BimResult:
        """Assign elements to a spatial container while preserving world placement."""
        data = {"ids": list(ids), "container_id": container_id}
        if random_bytes is not None:
            data["random_bytes"] = random_bytes
        return self.execute_bim_command("set_container", data, expected_revision=expected_revision, cancellation=cancellation)

    def set_type(
        self, ids: Sequence[int | Entity | Ref], type_id: int | Entity | Ref, *,
        random_bytes=None, expected_revision=None, cancellation: Optional[CancellationToken] = None,
    ) -> BimResult:
        """Assign a matching product type and refresh mapped occurrence shapes."""
        data = {"ids": list(ids), "type_id": type_id}
        if random_bytes is not None:
            data["random_bytes"] = random_bytes
        return self.execute_bim_command("set_type", data, expected_revision=expected_revision, cancellation=cancellation)

    def set_material(
        self, ids: Sequence[int | Entity | Ref], material_id: int | Entity | Ref, *,
        random_bytes=None, expected_revision=None, cancellation: Optional[CancellationToken] = None,
    ) -> BimResult:
        """Replace direct material associations of elements or element types."""
        data = {"ids": list(ids), "material_id": material_id}
        if random_bytes is not None:
            data["random_bytes"] = random_bytes
        return self.execute_bim_command("set_material", data, expected_revision=expected_revision, cancellation=cancellation)

    def execute_bim_query(self, name: str, inputs, *, expected_revision=None,
                          cancellation: Optional[CancellationToken] = None):
        """Return a native BIM v1 query result without publishing a revision."""
        return self._bim("query", name, inputs, expected_revision, cancellation)

    def apply_commands(self, commands: Iterable[Mapping], *, expected_revision=None,
                       cancellation: Optional[CancellationToken] = None) -> MutationResult:
        """Run ordered helper commands in one staged transaction and publish once.

        Each command is ``{"op": "add_property_set", "request": {...}}``,
        ``{"op": "set_property_values", "edits": [...], "random_bytes": ...}``,
        ``{"op": "set_property", "target": id, "set": name, "property": name,
        "value": v, "options": {...}}`` or ``{"op": "set_attributes", "edits":
        [...]}``. A set added by one command resolves by name in the next. A
        failure raises with ``commandIndex`` and publishes nothing.
        """
        _require("commands")
        keep = _Keep(self)
        commands = list(commands)
        array = (abi.Command * len(commands))()
        for slot, command in zip(array, commands):
            abi.init(slot)
            kind = _COMMAND_KINDS.get(command.get("op"))
            if kind is None:
                raise _invalid(f"unknown staged command op {command.get('op')!r}")
            slot.kind = kind
            options = command.get("options") or {}
            if kind == 1:
                edits = command.get("edits") if "edits" in command else [command["edit"]]
                rows = self._property_rows(keep, edits)
                slot.property_edits = ctypes.cast(rows, ctypes.c_void_p) if len(rows) else None
                slot.property_edit_count = len(rows)
                helper = _helper_options(keep, _field(options, "expected_revision", "expectedRevision"),
                                         _field(command, "random_bytes", "randomBytes"))
                slot.helper_options = keep.ref(helper)
            elif kind == 2:
                slot.add_property_set = keep.ref(self._add_set_request(keep, command["request"]))
            elif kind == 3:
                express_id, property_options = self._property_options(
                    keep, command["target"],
                    expected_revision=_field(options, "expected_revision", "expectedRevision"),
                    products=options.get("products"), scope=options.get("scope"),
                    create=bool(options.get("create")), convert=bool(options.get("convert")),
                    value_type=_field(options, "value_type", "valueType"),
                    owner_history=_field(options, "owner_history", "ownerHistory"),
                    random_bytes=_field(options, "random_bytes", "randomBytes"))
                slot.express_id = express_id
                slot.set_name = keep.bytes(_field(command, "set", "pset"))
                slot.property_name = keep.bytes(command["property"])
                slot.value_wire_version = abi.VALUE_WIRE_VERSION
                slot.value = keep.value(command["value"])
                slot.property_options = keep.ref(property_options)
            else:
                rows = self._named_attribute_rows(keep, command["edits"])
                slot.attribute_edits = ctypes.cast(rows, ctypes.c_void_p) if len(rows) else None
                slot.attribute_edit_count = len(rows)
                _, named = self._named_options(keep, None, _field(options, "expected_revision", "expectedRevision"), None)
                slot.attribute_options = keep.ref(named)
        call = _helper_options(keep, expected_revision)
        with _borrow_token(cancellation, call), self._call(
            "slopifc_native_edit_apply_commands", ctypes.cast(array, ctypes.c_void_p) if commands else None,
            len(commands), ctypes.byref(call),
        ) as result:
            return _mutation(result, helper=True)

    # --------------------------------------------------- reference queries

    def referrers(self, express_id, *, cancellation: Optional[CancellationToken] = None) -> List[int]:
        """Return every live entity referring to this ID, once in ascending ID order."""
        return self.reference_owners(express_id, "all", cancellation=cancellation)

    def reference_owners(self, express_id, kind: str, *, cancellation: Optional[CancellationToken] = None) -> List[int]:
        """Reverse references by TS role (``property``, ``set``, ``type``, ``product``, ``assigned-type``, ``all``)."""
        _require("references")
        if kind not in _REFERENCE_ROLES:
            raise _invalid(f"unknown reference role {kind!r}")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_reference_owners", _id(self, express_id), _REFERENCE_ROLES.index(kind),
            token,
        ) as result:
            return result.integers()

    def visible_property_users(self, property_set, prop, *, cancellation: Optional[CancellationToken] = None) -> List[int]:
        _require("references")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_visible_property_users", _id(self, property_set), _id(self, prop),
            token,
        ) as result:
            return result.integers()

    def visible_property_user_count(self, property_set, prop, *, cancellation: Optional[CancellationToken] = None) -> int:
        _require("references")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_visible_property_user_count", _id(self, property_set), _id(self, prop),
            token,
        ) as result:
            return result.integers()[0]

    def get_owner_history(self, express_id) -> Optional[int]:
        _require("references")
        with self._call("slopifc_native_edit_get_owner_history", _id(self, express_id)) as result:
            values = result.integers()
            return values[0] if values else None

    def find_property_by_name(self, express_id, set_name: str, property_name: str) -> Optional[NamedProperty]:
        """Read-only lookup including type-inherited sets; occurrence properties win."""
        _require("references")
        keep = _Keep(self)
        s, p = keep.bytes(set_name), keep.bytes(property_name)
        with self._call("slopifc_native_edit_find_property_by_name", keep.id(express_id), s.ptr, s.len, p.ptr, p.len) as result:
            return _named_property(result.json())

    def find_properties_by_name(self, express_ids, set_name: str, property_name: str) -> List[Optional[NamedProperty]]:
        _require("references")
        keep = _Keep(self)
        ids, count = keep.ids(express_ids)
        s, p = keep.bytes(set_name), keep.bytes(property_name)
        with self._call("slopifc_native_edit_find_properties_by_name", ids, count, s.ptr, s.len, p.ptr, p.len) as result:
            return [_named_property(item) for item in result.json()]

    def prepare_reference_index(self, cap_bytes: int = 0, *, cancellation: Optional[CancellationToken] = None) -> ReferenceIndexInfo:
        """Build the reference index eagerly; zero is uncapped."""
        _require("references")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_prepare_reference_index", _u64(cap_bytes, "cap_bytes"), token,
        ) as result:
            return _index_info(result)

    def prepare_edit_references(self, *, cancellation: Optional[CancellationToken] = None) -> None:
        """TS ``prepareEditReferences``: warm references without mutating (uncapped index)."""
        self.prepare_reference_index(0, cancellation=cancellation)

    def get_reference_index_info(self) -> ReferenceIndexInfo:
        _require("references")
        with self._call("slopifc_native_edit_get_reference_index_info") as result:
            return _index_info(result)

    def release_reference_index(self) -> ReferenceIndexInfo:
        _require("references")
        with self._call("slopifc_native_edit_release_reference_index") as result:
            return _index_info(result)

    # --------------------------------------------------- inspection and ledger

    def inspect_edit(self, express_id, *, cancellation: Optional[CancellationToken] = None) -> dict:
        """TS ``inspectEdit`` JSON at the current revision."""
        _require("inspection")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_inspect_edit", _id(self, express_id), token,
        ) as result:
            return result.json()

    def inspect_edits(self, express_ids, *, cancellation: Optional[CancellationToken] = None) -> list:
        """TS ``inspectEdits``: 1-500 IDs in input order at one revision."""
        _require("inspection")
        keep = _Keep(self)
        ids, count = keep.ids(express_ids)
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_inspect_edits", ids, count, token,
        ) as result:
            return result.json()

    def get_property_scope(self, property_set, prop, offset: int = 0, include_ids: bool = False, *,
                           cancellation: Optional[CancellationToken] = None) -> dict:
        """TS ``getPropertyScope``: revision, total, class counts and a 20-label page."""
        _require("inspection")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_get_property_scope", _id(self, property_set), _id(self, prop),
            _u64(offset, "offset"), int(bool(include_ids)), token,
        ) as result:
            return result.json()

    def get_edit_ledger(self, baseline: str = "saved", *, cancellation: Optional[CancellationToken] = None) -> dict:
        """TS ``getEditLedger`` JSON (without ``computeMs``)."""
        _require("ledger")
        code = {"original": 0, "saved": 1}.get(baseline)
        if code is None:
            raise _invalid("baseline must be 'original' or 'saved'")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_get_edit_ledger", code, token,
        ) as result:
            return result.json()

    def get_ledger_elements(self, express_ids, *, filter: str = "", offset: int = 0, limit: int = 50,
                            cancellation: Optional[CancellationToken] = None) -> dict:
        """TS ``getLedgerElements``: limit 0 returns every match, others cap at 100."""
        _require("ledger")
        keep = _Keep(self)
        ids, count = keep.ids(express_ids)
        text = keep.bytes(filter)
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_get_ledger_elements", ids, count, text.ptr, text.len,
            _u64(offset, "offset"), _u64(limit, "limit"), token,
        ) as result:
            return result.json()

    # --------------------------------------------------- delete

    def delete(self, express_ids, *, expected_revision=None) -> MutationResult:
        """Guarded delete in one undo step (TS ``deleteEntities``).

        Raises :class:`ReferencedEntityError` with every (holder, target) pair
        when a surviving row references a target.
        """
        _require("delete")
        keep = _Keep(self)
        ids, count = keep.ids(express_ids)
        options = _helper_options(keep, expected_revision)
        with self._call("slopifc_native_edit_delete", ids, count, ctypes.byref(options)) as result:
            return _mutation(result, helper=True)

    delete_entities = delete

    def remove_product(self, product, *, relationships: bool = True, placement: bool = True,
                       representation: bool = True, property_sets: bool = True,
                       cascade_dependents: bool = True, cascade_fillings: bool = False,
                       cascade_parts: bool = False, dry_run: bool = False, expected_revision=None) -> MutationResult:
        """Preview or remove one product. With relationships enabled, ``cascade_parts``
        recursively includes owned non-spatial products in aggregates and nests.
        """
        _require("safe_delete")
        flags = _product_flags("remove_product", relationships, placement, representation, property_sets,
                               cascade_dependents, cascade_fillings, cascade_parts)
        keep = _Keep(self)
        options = _helper_options(keep, expected_revision, dry_run=dry_run)
        with self._call("slopifc_native_edit_remove_product", keep.id(product), flags, ctypes.byref(options)) as result:
            return _mutation(result, helper=True, product_removal=True)

    def remove_products(self, products, *, relationships: bool = True, placement: bool = True,
                        representation: bool = True, property_sets: bool = True,
                        cascade_dependents: bool = True, cascade_fillings: bool = False,
                        cascade_parts: bool = False, dry_run: bool = False, expected_revision=None) -> MutationResult:
        """Remove distinct products together in one undo step.

        Pass a nonempty iterable of product IDs or entities from this file.
        Uses the same cascade options as ``remove_product``. A dry run reports
        removed, updated and surviving part IDs without changing the file or history.
        """
        _require("remove_products")
        flags = _product_flags("remove_products", relationships, placement, representation, property_sets,
                               cascade_dependents, cascade_fillings, cascade_parts)
        keep = _Keep(self)
        ids, count = keep.ids(products)
        options = _helper_options(keep, expected_revision, dry_run=dry_run)
        with self._call("slopifc_native_edit_remove_products", ids, count, flags, ctypes.byref(options)) as result:
            return _mutation(result, helper=True, product_removal=True)

    def drop_property_set(self, property_set, scope: str = "products", owners=(), *, random_bytes=None,
                          dry_run: bool = False, expected_revision=None) -> MutationResult:
        """M2-C ``dropPropertySet``: scope ``products``, ``types`` or ``shared_definition``."""
        _require("safe_delete")
        if scope not in _DROP_SCOPES:
            raise _invalid(f"unknown drop scope {scope!r}")
        keep = _Keep(self)
        ids, count = keep.ids(owners)
        options = _helper_options(keep, expected_revision, random_bytes, dry_run=dry_run)
        with self._call("slopifc_native_edit_drop_property_set", keep.id(property_set), _DROP_SCOPES[scope], ids, count,
                        ctypes.byref(options)) as result:
            return _mutation(result, helper=True)

    def remove_relationship_member(self, relationship, member, *, cascade_dependents: bool = False,
                                   dry_run: bool = False, expected_revision=None) -> MutationResult:
        _require("safe_delete")
        keep = _Keep(self)
        options = _helper_options(keep, expected_revision, dry_run=dry_run)
        with self._call("slopifc_native_edit_remove_relationship_member", keep.id(relationship), keep.id(member),
                        int(bool(cascade_dependents)), ctypes.byref(options)) as result:
            return _mutation(result, helper=True)

    def purge_unreferenced(self, types: Optional[Iterable[str]] = None, *, dry_run: bool = False,
                           expected_revision=None) -> MutationResult:
        """Remove zero-reference records to a fixed point; ``types`` filters (at most 64)."""
        _require("safe_delete")
        keep = _Keep(self)
        names = list(types or ())
        array = (abi.Bytes * len(names))(*(keep.bytes(name) for name in names))
        keep.keep(array)
        options = _helper_options(keep, expected_revision, dry_run=dry_run)
        with self._call("slopifc_native_edit_purge_unreferenced", ctypes.cast(array, ctypes.c_void_p) if names else None,
                        len(names), ctypes.byref(options)) as result:
            return _mutation(result, helper=True)

    # --------------------------------------------------- authoring

    def transaction(self, *, expected_revision=None, cancellation: Optional[CancellationToken] = None) -> Transaction:
        """An explicit staged transaction; use ``with model.transaction() as tx:``."""
        _require("transactions")
        return Transaction(self, expected_revision, cancellation)

    def create_typed(self, type_name: str, attributes: Optional[Sequence] = None, *, expected_revision=None,
                     **named) -> MutationResult:
        """Create one entity in its own transaction; ``created_ids.row_ids[0]`` is its ID."""
        with self.transaction(expected_revision=expected_revision) as tx:
            new_id = tx.create_typed(type_name, attributes, **named)
        result = tx.result
        return MutationResult(result.content_revision, result.editing, result.change,
                              created_ids=CreatedIds(new_id, 1, (new_id,)))

    def place_on_map(self, *, crs: str, origin: Sequence[float], vertical_datum: Optional[str] = None,
                     x_axis: Optional[Sequence[float]] = None, turn: Optional[float] = None,
                     map_scale: float = 1.0, expected_revision=None) -> tuple[str, ...]:
        """Replace the Model context's map conversion in one undo step.

        Supply XYZ in map metres and either an XY direction or a counterclockwise
        turn in degrees. Returns names of potentially stale geographic attributes.
        """
        from ._georeferencing import place_on_map
        return place_on_map(self, crs, origin, vertical_datum, x_axis, turn, map_scale, expected_revision)

    def bootstrap(self, project_name: str, *, length_prefix: Optional[str] = None, spatial: Optional[Mapping] = None,
                  units: Optional[Mapping[str, str]] = None,
                  owner: Optional[Mapping] = None, header_stamp: Optional[Mapping] = None, random_bytes=None, global_ids=None,
                  expected_revision=None, cancellation: Optional[CancellationToken] = None) -> MutationResult:
        """Create a project, units, contexts and an optional spatial tree (TS ``bootstrap``).

        ``units`` adds project units, e.g. ``{"mass": "kg", "mass_density": "kg/m3"}``.
        Other choices are time=s, power=W, pressure=kPa, temperature=C,
        force=kN, speed=m/s, thermal_transmittance=W/m2K and flow=m3/h.
        ``created_ids.bootstrap`` holds the :class:`BootstrapIds`. IFC2X3 needs
        ``owner`` (``person``, ``organization``, ``application``,
        ``application_identifier``, ``application_version``, ``timestamp``).
        Pass ``global_ids`` in project, site, building, storey order or supply
        only the project ID without a spatial tree. Omit ``random_bytes`` then.
        ``header_stamp`` accepts the same keys as :meth:`stamp_header`.
        """
        _require("bootstrap")
        keep = _Keep(self)
        structure = abi.init(abi.ExtendedBootstrap())
        if units is not None:
            from ._bootstrap_units import unit_flags
            structure.flags |= unit_flags(units)
        structure.project_name = keep.bytes(project_name)
        if length_prefix is not None:
            structure.flags |= 1 << 3
            structure.length_prefix = keep.bytes(str(length_prefix).upper())
        if spatial is not None:
            structure.flags |= 1 << 0
            for name in ("site", "building", "storey"):
                setattr(structure, name, keep.bytes(spatial[name]))
        if owner is not None:
            structure.flags |= 1 << 1
            for name, keys in (("person", ("person",)), ("organization", ("organization",)),
                               ("application", ("application",)),
                               ("application_identifier", ("application_identifier", "applicationIdentifier")),
                               ("application_version", ("application_version", "applicationVersion"))):
                setattr(structure, name, keep.bytes(_field(owner, *keys)))
            structure.owner_timestamp = int(owner["timestamp"])
        if header_stamp is not None:
            structure.flags |= 1 << 2
            self._header_stamp(keep, header_stamp, abi.init(structure.header_stamp), structure.fields)
        if global_ids is not None:
            structure.flags |= 1 << 5
            structure.random_bytes = keep.bytes(_global_id_bytes(global_ids, 4 if spatial is not None else 1, random_bytes))
        elif random_bytes is not None:
            structure.flags |= 1 << 4
            structure.random_bytes = keep.bytes(_random(random_bytes))
        options = _options(expected_revision)
        with _borrow_token(cancellation, options), self._call(
            "slopifc_native_edit_bootstrap", ctypes.byref(structure), ctypes.byref(options),
        ) as result:
            return _mutation(result, created=True)

    @staticmethod
    def _header_stamp(keep: _Keep, stamp: Mapping, structure, fields) -> None:
        allowed = {"timestamp", "authors", "originating_system", "originatingSystem",
                   "description", "organizations", "preprocessor_version", "preprocessorVersion", "name"}
        for name in stamp:
            if name not in allowed:
                raise ValueError(f"Unknown header stamp field: {name!r}")

        def strings(key):
            items = stamp[key]
            if isinstance(items, (str, bytes)):
                raise TypeError(f"{key} must be a sequence of strings")
            items = list(items)
            if not items or not all(isinstance(item, str) for item in items):
                raise ValueError(f"{key} must be a nonempty sequence of strings")
            array = (abi.Bytes * len(items))(*(keep.bytes(item) for item in items))
            keep.keep(array)
            return abi.Span(ctypes.cast(array, ctypes.c_void_p), len(items))

        structure.timestamp = keep.bytes(stamp["timestamp"])
        authors = strings("authors")
        structure.authors, structure.author_count = authors.ptr, authors.count
        structure.originating_system = keep.bytes(_field(stamp, "originating_system", "originatingSystem", default=""))
        if "description" in stamp:
            fields.flags |= 1
            fields.description = strings("description")
        if "organizations" in stamp:
            fields.flags |= 2
            fields.organizations = strings("organizations")
        if "preprocessor_version" in stamp or "preprocessorVersion" in stamp:
            version = _field(stamp, "preprocessor_version", "preprocessorVersion")
            if not isinstance(version, str):
                raise TypeError("preprocessor_version must be a string")
            fields.flags |= 4
            fields.preprocessor_version = keep.bytes(version)
        if "name" in stamp:
            name = stamp["name"]
            if not isinstance(name, str):
                raise TypeError("name must be a string")
            fields.flags |= 8
            fields.name = keep.bytes(name)
        if fields.flags:
            structure.abi_version = 2

    @property
    def _builder_model(self):
        return self

    def _build(self, name, request, expected_revision, cancellation) -> MutationResult:
        options = _options(expected_revision)
        with _borrow_token(cancellation, options), self._call(name, ctypes.byref(request), ctypes.byref(options)) as result:
            return _mutation(result, created=True)

    def stamp_header(self, stamp: Mapping, *, expected_revision=None) -> MutationResult:
        """Update the STEP timestamp, authors and originating system atomically.

        Optional keys are description and organizations (nonempty lists of
        strings), preprocessor_version and name (strings). The name is the
        first FILE_NAME field, initially ``model.ifc``. Omitted fields survive
        and saving to a different path never changes the name.
        """
        _require("bootstrap")
        keep = _Keep(self)
        structure = abi.init(abi.ExtendedStamp())
        self._header_stamp(keep, stamp, structure, structure.fields)
        options = _options(expected_revision)
        with self._call("slopifc_native_edit_stamp_header", ctypes.byref(structure), ctypes.byref(options)) as result:
            return _mutation(result)

    def place_geometry(self, asset: Mapping, *, storey_id: Union[int, Entity, Ref], name: str, position=(0, 0, 0),
                       axis=None, ref_direction=None, ifc_class="IfcBuildingElementProxy",
                       description=None, object_type=None, tag=None, property_sets=(),
                       owner_history=None, random_bytes=None, expected_revision=None, cancellation=None):
        """Place a Z-up metre asset. The product ID is result.created_ids.row_ids[0].

        For one mesh use ``slopifc.edit.mesh_asset(positions, indices)``.
        A prepared mapping requires the following columns.

        * positions (float XYZ metres), indices (uint32 triangles, zero-based
          within each part), offsets (uint32 start vertex/triangle pairs,
          starting at (0, 0), no end pair), closed (0/1 per part).
        * materials (int32 per part, -1 or a zero-based colour index),
          name_offsets (uint64 UTF-8 byte boundaries, [0] without colours).
        * parts (uint32 part indices), groups (uint64 boundaries into parts,
          including the end). One part uses parts=[0], groups=[0, 1].

        Optional rgba (float64 quadruples in [0, 1]) needs one material_flags
        byte per colour (0 positive side, 1 both) and one more name offset
        than colours. Supply names as concatenated UTF-8 bytes. Each group
        appears once by default. For explicit instances, pair nodes (uint32
        group indices) with positions_xyz (XYZ metres). Supply axes and refs
        together for Z and X directions, scales for XYZ factors and mirrored
        to reverse Y. See docs/python-geometry-assets.md for shapes, defaults,
        validation and a complete example.
        """
        frame = [list(map(float, position)), None if axis is None else list(map(float, axis)),
                 None if ref_direction is None else list(map(float, ref_direction))]
        sets = [[s["name"], [[p["name"], p["value"]] for p in s["properties"]]] for s in property_sets]
        entropy = os.urandom(32 + 32 * len(sets)) if random_bytes is None else _random(random_bytes)
        row = [Ref(_id(self, storey_id)), frame, ifc_class, name, description, object_type, tag,
               None if owner_history is None else Ref(_id(self, owner_history)), BinaryValue(entropy, len(entropy)*8), sets]
        return self._byog(asset, [row], 0, 0, expected_revision, cancellation)

    def replace_product_geometry(self, product_id: Union[int, Entity, Ref], asset: Mapping, *, local_placement=None,
                                 preserve_non_body_representations=True, allow_voided_product=False,
                                 owner_history=None, expected_revision=None, cancellation=None):
        """Replace a single occurrence body, preserving its product identity.

        Use ``slopifc.edit.mesh_asset(positions, indices)`` for one Z-up mesh
        in metres with zero-based triangles. As in :meth:`place_geometry`,
        positions, indices, offsets, closed,
        materials, name_offsets, parts and groups are required. Optional
        columns are rgba, material_flags, names, nodes, positions_xyz, axes,
        refs, scales and mirrored. See docs/python-geometry-assets.md.
        """
        frame = None
        if local_placement is not None:
            frame = [None if local_placement.get(k) is None else list(map(float, local_placement[k]))
                     for k in ("position", "axis", "ref_direction")]
        meta = [Ref(_id(self, product_id)), frame, None if owner_history is None else Ref(_id(self, owner_history))]
        flags = int(bool(preserve_non_body_representations))*8 + int(bool(allow_voided_product))*16
        return self._byog(asset, meta, 1, flags, expected_revision, cancellation)

    def _byog(self, asset, meta, mode, flags, expected_revision, cancellation):
        _require("byog")
        if not isinstance(asset, Mapping):
            raise _invalid("asset must be a mapping")
        required = ("positions", "indices", "offsets", "closed", "materials", "name_offsets", "parts", "groups")
        missing = [key for key in required if asset.get(key) is None]
        if missing:
            raise _invalid(f"asset requires {', '.join(missing)}. "
                           "Use slopifc.edit.mesh_asset(positions, indices) for one mesh")
        keep = _Keep(self)
        c = abi.init(abi.ByogRequest())
        dtype = "f4" if _NUMPY is not None and getattr(asset["positions"], "dtype", None) == _NUMPY.float32 else "f8"
        c.mode, c.flags = mode, flags | (4 if dtype == "f4" else 0)
        c.products_count = 1
        for name, kind, width in (
            ("positions", dtype, 3), ("indices", "u4", 3), ("offsets", "u4", 2), ("closed", "u1", 1),
            ("materials", "i4", 1), ("rgba", "f8", 4), ("material_flags", "u1", 1), ("names", "u1", 1),
            ("name_offsets", "u8", 1), ("parts", "u4", 1), ("groups", "u8", 1), ("nodes", "u4", 1),
            ("positions_xyz", "f8", 3), ("axes", "f8", 3), ("refs", "f8", 3), ("scales", "f8", 3), ("mirrored", "u1", 1),
        ):
            span = _span(keep, asset.get(name), kind, width, name, required=False)
            # The native mesh spans count scalars. Other spans count rows.
            if name in ("positions", "indices", "offsets"):
                span.count *= width
            setattr(c, name, span)
        if c.groups.count < 2:
            raise _invalid("asset groups must include a start and an end offset")
        c.maps_count = c.groups.count - 1
        wire = keep.value(meta)
        c.wire = abi.Span(ctypes.cast(wire.ptr, ctypes.c_void_p), wire.len)
        options = _options(expected_revision)
        try:
            with _borrow_token(cancellation, options), self._call(
                "slopifc_native_edit_byog", ctypes.byref(c), ctypes.byref(options),
            ) as result:
                return _mutation(result, created=True)
        except IfcEditError as error:
            if error.column != "flags":
                raise
            raise IfcEditError(
                error.code, 'column "material_flags" requires one 0 (positive) or 1 (both) per rgba row',
                {**error.details, "column": "material_flags"}, status=error.status, reason=error.reason,
            ) from None

    # --------------------------------------------------- saving

    def save(self, path, *, expected_revision=None, no_replace: bool = False,
             cancellation: Optional[CancellationToken] = None) -> PathPublication:
        """Atomically install the current revision at ``path`` and mark it saved.

        The temporary is written beside the resolved destination and renamed
        over it. ``no_replace`` refuses an existing destination atomically.
        After any :class:`IfcEditError` the old file is in place and the model
        stays unsaved. Saves of one process take turns for the destination
        check and the rename, whatever their paths; a waiting save sees a
        cancellation when its turn comes.
        """
        data = _path_bytes(path)
        options = _options(expected_revision, no_replace=no_replace)
        out, err = ctypes.c_void_p(), ctypes.c_void_p()
        with _borrow_token(cancellation, options):
            pointer = self._acquire()
            try:
                status = _lib.slopifc_native_edit_save_publish_path(
                    pointer, data, len(data), ctypes.byref(options),
                    ctypes.byref(out), ctypes.byref(err))
            finally:
                self._gate.release()
        if status:
            raise _error(status, err)
        return _outcome(out)

    def _pinned_revision(self, expected_revision):
        """The revision a save will capture: the caller's, or the current one checked natively."""
        return self.get_revision() if expected_revision is None else _u64(expected_revision, "expected_revision")

    def save_buffered(self, *, expected_revision=None) -> BufferedSave:
        """Owned bytes plus a receipt; persist, then ``mark_saved``; always release.

        Without ``expected_revision`` the current revision is read and checked
        by the native save, so ``content_revision`` names the saved bytes; a
        racing commit retries once with the new revision.
        """
        return self._buffered_snapshot(expected_revision, None)

    def _buffered_snapshot(self, expected_revision, token) -> BufferedSave:
        """The caller holds any cancellation token borrowed through the save."""
        for attempt in range(3):
            revision = self._pinned_revision(expected_revision)
            try:
                return self._save_buffered(revision, token)
            except StaleRevisionError:
                if expected_revision is not None or attempt == 2:
                    raise
        raise AssertionError("unreachable")

    def _save_buffered(self, revision: int, token) -> BufferedSave:
        options = _options(revision)
        options.cancellation = token
        out, save, err = ctypes.c_void_p(), ctypes.c_void_p(), ctypes.c_void_p()
        # Own the output slots before ctypes can populate them and then raise.
        receipt = SaveReceipt(save, revision)
        try:
            with _Result(out) as result:
                try:
                    pointer = self._acquire()
                    try:
                        status = _lib.slopifc_native_edit_save_buffered(
                            pointer, ctypes.byref(options), ctypes.byref(out), ctypes.byref(save), ctypes.byref(err))
                    finally:
                        self._gate.release()
                    if status:
                        raise _error(status, err, release=False)
                finally:
                    if err:
                        _lib.slopifc_native_edit_error_release(err)
                return BufferedSave(result.data(), receipt, revision)
        except BaseException:
            receipt.release()
            raise

    def mark_saved(self, receipt: Union[SaveReceipt, BufferedSave], *, expected_revision=None) -> None:
        """Acknowledge persistence of a delivered buffered or streamed save."""
        if isinstance(receipt, BufferedSave):
            receipt = receipt.receipt
        options = _options(expected_revision)
        with receipt._lock:
            self._check("slopifc_native_edit_mark_saved", receipt._pointer(), ctypes.byref(options))

    def release_save(self, receipt: Union[SaveReceipt, BufferedSave]) -> bool:
        """Release save storage without acknowledging; True if this call released it."""
        if isinstance(receipt, BufferedSave):
            receipt = receipt.receipt
        return receipt.release()

    def write_to(self, stream, *, chunk_size: int = 0, expected_revision=None, mark_saved: bool = True,
                 cancellation: Optional[CancellationToken] = None) -> SaveReceipt:
        """Stream the current revision into a binary file-like sink.

        One bounded chunk (64 KiB by default) is copied out of native storage
        before each ``stream.write``; no native lock is held during the sink
        call. Short writes advance; zero progress or None fails delivery. With
        ``mark_saved`` (the default, for a sink that is the persistence
        target) the stream is flushed and the save acknowledged. A sink
        exception raises :class:`ExternalOutcomeUnknownError` and leaves the
        saved baseline unchanged.
        """
        # ctypes would wrap e.g. 2**32 to the default size. Reject it before
        # acquiring a save receipt or delivering anything to the sink.
        if isinstance(chunk_size, bool) or not isinstance(chunk_size, Integral) or not 0 <= chunk_size <= 1024 * 1024:
            raise _invalid("chunk_size must be an integer from 0 to 1048576 bytes")
        revision = self._pinned_revision(expected_revision)
        options = _options(revision)
        save, err = ctypes.c_void_p(), ctypes.c_void_p()
        # A successful save_begin retains the token for the pull stream.
        with _borrow_token(cancellation, options):
            pointer = self._acquire()
            try:
                status = _lib.slopifc_native_edit_save_begin(pointer, int(chunk_size), ctypes.byref(options),
                                                             ctypes.byref(save), ctypes.byref(err))
            finally:
                self._gate.release()
        if status:
            raise _error(status, err)
        receipt = SaveReceipt(save, revision)
        delivered = False
        try:
            while True:
                with receipt._lock:
                    result = _call(_lib.slopifc_native_edit_save_next, receipt._pointer())
                if not result.pointer:
                    delivered = True
                    break
                try:
                    view = result.view()
                    chunk = ctypes.string_at(view.bytes.ptr, view.bytes.len) if view.bytes.len else b""
                    ordinal, final = int(view.ordinal), bool(view.final)
                finally:
                    result.close()
                try:
                    _deliver(stream, chunk)
                    del chunk  # Release our copy before requesting the next native chunk.
                except Exception as error:  # KeyboardInterrupt and SystemExit propagate unwrapped
                    raise _sink_failure(error, False) from error
                with receipt._lock:
                    _check(_lib.slopifc_native_edit_save_accept, receipt._pointer(), ordinal)
                if final:
                    delivered = True
                    break
            if mark_saved:
                try:
                    flush = getattr(stream, "flush", None)
                    if flush is not None:
                        flush()
                except Exception as error:
                    raise _sink_failure(error, True) from error
                self.mark_saved(receipt, expected_revision=revision)
            return receipt
        except BaseException:
            receipt.release()
            raise
        finally:
            if not delivered and not receipt.released:
                receipt.release()

    # --------------------------------------------------- IfcReader

    def _open(self) -> None:
        if self._gate.closed:
            self._gate.acquire()  # raises

    def _find_row(self, express_id: int):
        try:
            with self._call("slopifc_native_edit_find_entity", express_id) as result:
                return result.rows()[0]
        except IfcEditError as error:
            if error.code == "unknown_entity":
                raise KeyError(f"no entity with id #{express_id}") from None
            raise

    @property
    def schema(self) -> str:
        self._open()
        if self._schema is None:
            with self._call("slopifc_native_edit_get_schema") as result:
                self._schema = result.data().decode("utf-8", "surrogateescape")
        return self._schema

    @property
    def schema_name(self) -> str:
        return self.schema

    def get_open_diagnostics(self) -> dict:
        """Return the opaque record count and distinct types found at open."""
        if not hasattr(_lib, "slopifc_native_edit_get_open_diagnostics"):
            raise NotImplementedError("open diagnostics require a newer slopifc native library")
        with self._call("slopifc_native_edit_get_open_diagnostics") as result:
            return result.json()

    def __len__(self) -> int:
        return self._read_state().entity_count

    def __iter__(self) -> Iterator[EditEntity]:
        cursor = abi.init(abi.Cursor())
        self._check("slopifc_native_edit_cursor_begin", ctypes.byref(cursor), ctypes.sizeof(cursor))
        while True:
            with self._call("slopifc_native_edit_read_entities", ctypes.byref(cursor), 1024) as result:
                view = result.read()
                rows = result.rows()
                cursor = abi.Cursor.from_buffer_copy(bytes(view.cursor))
            if not rows:
                return
            for row in rows:
                yield EditEntity(self, row[0])
                self._open()

    def __contains__(self, item) -> bool:
        self._open()
        try:
            self._find_row(_id(self, item))
            return True
        except (KeyError, TypeError, ValueError):
            return False

    def by_id(self, id: Union[int, Entity, Ref]) -> EditEntity:
        express_id = _id(self, id)
        self._find_row(express_id)
        return EditEntity(self, express_id)

    def _entity_or_none(self, express_id: int) -> Optional[EditEntity]:
        return EditEntity(self, express_id) if express_id in self else None

    def find_element_by_guid(self, guid: str) -> Optional[int]:
        """TS ``findElementByGuid``: the last GlobalId-carrying record in STEP order, or None."""
        self._open()
        data = _encode_guid(guid)
        if data is None:
            return None
        keep = _Keep(self)
        span = keep.bytes(data)
        try:
            with self._call("slopifc_native_edit_find_element_by_guid", span.ptr, span.len) as result:
                return result.rows()[0][0]
        except IfcEditError as error:
            if error.code in ("unknown_entity", "invalid_argument"):
                return None
            raise

    def by_guid(self, guid: str) -> Optional[EditEntity]:
        found = self.find_element_by_guid(guid)
        return None if found is None else EditEntity(self, found)

    def _type_ids(self, type_name: str, include_subtypes: bool) -> List[int]:
        keep = _Keep(self)
        name = keep.bytes(_encode_type_name(type_name))
        with self._call("slopifc_native_edit_query_type", name.ptr, name.len, int(bool(include_subtypes))) as result:
            return result.integers()

    def fast_by_type_ids(self, type_name: str, include_subtypes: bool = True):
        """Return ordered IDs for a type; ``ValueError`` for a name that no supported schema has."""
        ids = self._type_ids(type_name, include_subtypes)
        if not ids:
            _require_entity_type(type_name)
        if _NUMPY is not None:
            return _NUMPY.array(ids, dtype=_NUMPY.uint64)
        return ids

    def by_type(self, type_name: str, include_subtypes: bool = True) -> List[EditEntity]:
        ids = self.fast_by_type_ids(type_name, include_subtypes)
        if _NUMPY is not None:
            ids = ids.tolist()
        return [EditEntity(self, express_id) for express_id in ids]

    def project_metadata(self, express_ids) -> list:
        """``(id, type_name, global_id_or_None, attribute_count)`` rows in input order."""
        keep = _Keep(self)
        ids, count = keep.ids(express_ids)
        with self._call("slopifc_native_edit_project_metadata", ids, count, None) as result:
            return [(row[0], row[4], row[5] or None, row[3]) for row in result.rows()]

    def _is_a(self, express_id: int, name: str) -> bool:
        _encode_type_name(name)  # refuses what is not a type name
        key = name.upper()
        if self._find_row(express_id)[4].upper() == key:
            return True
        state = self._read_state()
        stamp = (state.revision, state.storage_generation)
        with self._lock:
            cached = self._is_a_cache.get(key)
            if cached is None or cached[0] != stamp:
                cached = (stamp, frozenset(self._type_ids(name, True)))
                self._is_a_cache[key] = cached
        if express_id in cached[1]:
            return True
        _require_entity_type(name)
        return False

    def _attribute_name(self, express_id: int, index: int) -> str:
        try:
            with self._call("slopifc_native_edit_get_attribute_name", express_id, index) as result:
                name = result.data().decode("utf-8", "surrogateescape")
        except IfcEditError as error:
            if error.code not in ("attribute_index", "attribute_not_found"):
                raise
            name = ""
        # Surplus arguments beyond the schema arity, named as the eager reader does.
        return name or f"_{index}"

    def _read_value(self, express_id: int, path):
        path = tuple(path)
        array = (ctypes.c_uint32 * len(path))(*path)
        try:
            with self._call("slopifc_native_edit_read_value", express_id, ctypes.cast(array, ctypes.c_void_p),
                            len(path)) as result:
                node = result.json()
        except IfcEditError as error:
            if error.code == "unknown_entity":
                raise KeyError(f"no entity with id #{express_id}") from None
            if error.code in ("attribute_index", "attribute_not_found"):
                raise IndexError(path[0]) from None
            raise
        return _decode_json_value(self, node)

    def psets(self, type_or_ids=None, *, include_type: bool = True) -> dict:
        """:meth:`slopifc.File.psets` at the current revision."""
        from .tables import psets
        return psets(self, type_or_ids, include_type=include_type)

    def table(self, type_or_ids, columns) -> dict:
        """:meth:`slopifc.File.table` at the current revision."""
        from .tables import table
        return table(self, type_or_ids, columns)

    def query_semantics(self, express_ids, *, include_type: bool = True,
                        cancellation: Optional[CancellationToken] = None) -> dict:
        """Committed-graph semantics in the ``File.query_semantics`` JSON v1 shape."""
        if not isinstance(include_type, bool):
            raise ValueError("include_type must be boolean")
        keep = _Keep(self)
        ids, count = keep.ids(express_ids)
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_query_semantics", ids, count, int(include_type), token,
        ) as result:
            return result.json()

    def validate(self, *, max_diagnostics: int = 1000, work_budget: Optional[int] = None,
                 budget_version: Optional[int] = None, cancellation: Optional[CancellationToken] = None) -> dict:
        """Validate the current revision against ifc-instance-v1.

        The default format 2 report lists unchecked rule families in omissions.
        An explicit work_budget retains format 1 and its row-based accounting
        unless budget_version=2 also charges for header fields, tokens and rule visits.
        """
        _require("validation")
        request = abi.init(abi.ValidateRequest())
        request.profile = 1
        if budget_version is None:
            budget_version = 2 if work_budget is None else 1
        if _u64(budget_version, "budget_version") not in (1, 2):
            raise ValueError("budget_version must be 1 or 2")
        request.budget_version = int(budget_version)
        request.max_diagnostics = _u64(max_diagnostics, "max_diagnostics")
        if work_budget is not None:
            request.flags |= 1
            request.work_budget = _u64(work_budget, "work_budget")
        with _borrow_token(cancellation) as token, self._call(
            "slopifc_native_edit_validate", None, ctypes.byref(request), token,
        ) as result:
            return result.json()

    def run_ids(self, ids, **options) -> dict:
        """Evaluate IDS XML or compiled IDS1 against the committed revision."""
        from .ids import run_ids
        return run_ids(self, ids, **options)

    def _base_projection(self, operation: str) -> File:
        """An eager reader over the opening bytes, when the content still equals them."""
        unsupported = f"{operation} on edited content needs the M4 native projection, which edit ABI v1 does not export"
        for attempt in range(3):
            state = self._read_state()
            key = (state.owner_generation, state.revision, state.storage_generation)
            with self._lock:
                if self._projection is not None and self._projection_key == key:
                    return self._projection
            if state.revision:
                diff = self.diff("original")
                if diff.records or diff.header_changed:
                    raise _unsupported(unsupported)
            # Pin the revision checked above so a racing edit cannot trigger
            # serialization of a revision that would fail the preflight.
            try:
                buffered = self.save_buffered(expected_revision=state.revision)
            except StaleRevisionError:
                if attempt == 2:
                    raise
            else:
                try:
                    data = buffered.bytes
                finally:
                    buffered.receipt.release()
                break
        if hashlib.sha256(data).hexdigest() != self.get_source_digest():
            raise _unsupported(unsupported)
        from . import open_bytes
        projection = open_bytes(data, name="<edit projection>")
        with self._lock:
            old, self._projection, self._projection_key = self._projection, projection, key
            if self.is_closed():  # closed meanwhile: do not retain the projection
                self._projection = None
        if old is not None:
            old.close()
        return projection

    def query_analytic(self, express_ids, *, kinds=None) -> dict:
        return self._base_projection("query_analytic").query_analytic(_id_array(self, express_ids), kinds=kinds)

    def get_georeferencing(self) -> dict:
        return self._base_projection("get_georeferencing").get_georeferencing()

    detect_clashes = _detect_clashes

    def _geometry_options(self, options):
        # The projection is another file, so it would refuse this model's entities.
        if getattr(options, "express_ids", None) is None:
            return options
        return replace(options, express_ids=_id_array(self, options.express_ids)[:])

    def prepare_geometry(self, options=None, *, copy: bool = True, workers: int | None = None):
        return self._base_projection("prepare_geometry").prepare_geometry(
            self._geometry_options(options), copy=copy, workers=workers)

    def prepare_geometry_frames(self, options=None, *, batches=None, copy: bool = True, workers: int | None = None):
        return self._base_projection("prepare_geometry_frames").prepare_geometry_frames(
            self._geometry_options(options), batches=batches, copy=copy, workers=workers)

    def iter_geometry(self, options=None, *, batches=None, copy: bool = True, workers: int | None = None):
        return self._base_projection("iter_geometry").iter_geometry(
            self._geometry_options(options), batches=batches, copy=copy, workers=workers)


def _is_array(value) -> bool:
    return _NUMPY is not None and isinstance(value, _NUMPY.ndarray)


def _deliver(stream, chunk: bytes) -> None:
    view = memoryview(chunk)
    while view:
        written = stream.write(view)
        if written is None:
            raise BlockingIOError("stream.write() returned None, expected a positive byte count")
        if isinstance(written, bool) or not isinstance(written, int) or written <= 0 or written > len(view):
            raise IOError("sink made no progress")
        view = view[written:]


def _sink_failure(error: BaseException, all_accepted: bool) -> ExternalOutcomeUnknownError:
    failure = ExternalOutcomeUnknownError("external_outcome_unknown", f"sink failed: {error!r}", status=63,
                                          reason=type(error).__name__)
    failure.all_chunks_accepted = all_accepted
    return failure


def _named_property(value) -> Optional[NamedProperty]:
    if value is None:
        return None
    return NamedProperty(int(value["propertySet"]), int(value["property"]), bool(value["inherited"]))


def _index_info(result: _Result) -> ReferenceIndexInfo:
    info = abi.ReferenceIndexInfo.from_buffer_copy(result.data()[:ctypes.sizeof(abi.ReferenceIndexInfo)])
    flags = int(info.flags)
    return ReferenceIndexInfo(bool(info.present), bool(flags & 1), bool(flags & 2), flags >> 2,
                              int(info.segment_bytes), int(info.delta_bytes), int(info.filter_bytes),
                              int(info.covered_targets), int(info.edges), int(info.build_peak),
                              int(info.fallback_scans), int(info.scanned_bodies), int(info.link_operations))


# ---------------------------------------------------------------- factories

def _path_bytes(path) -> bytes:
    raw = os.fspath(path)
    if isinstance(raw, bytes):
        return raw if os.name != "nt" else os.fsdecode(raw).encode("utf-8")
    return raw.encode("utf-8") if os.name == "nt" else os.fsencode(raw)


def _open(name: str, data: bytes, memory_cap_bytes, cancellation) -> EditableFile:
    _require()
    function = getattr(_lib, name)
    options = _options(memory_cap_bytes=memory_cap_bytes)
    handle, err = ctypes.c_void_p(), ctypes.c_void_p()
    with _borrow_token(cancellation, options):
        status = function(data or None, len(data), ctypes.byref(options), ctypes.byref(handle), ctypes.byref(err))
    if status:
        if handle:
            _lib.slopifc_native_edit_release(handle)
        raise _error(status, err)
    if err:
        _lib.slopifc_native_edit_error_release(err)
    return EditableFile(handle)


def _looks_like_ifc_content(raw) -> bool:
    if isinstance(raw, bytes):
        stripped = raw.lstrip(b"\xef\xbb\xbf \t\r\n")
        if not stripped.startswith(b"ISO-10303-21;"):
            return False
        rest = stripped[len(b"ISO-10303-21;"):]
        return b"\n" in raw or b"\r" in raw or rest.lstrip(b" \t\r\n").startswith((b"HEADER;", b"/*"))
    if isinstance(raw, str):
        stripped = raw.lstrip("\ufeff \t\r\n")
        if not stripped.startswith("ISO-10303-21;"):
            return False
        rest = stripped[len("ISO-10303-21;"):]
        return "\n" in raw or "\r" in raw or rest.lstrip(" \t\r\n").startswith(("HEADER;", "/*"))
    return False


def open_for_edit(path, *, memory_cap_bytes: Optional[int] = None,
                  cancellation: Optional[CancellationToken] = None) -> EditableFile:
    """Open an IFC file as an edit session (the native library reads the path)."""
    raw = os.fspath(path)
    if _looks_like_ifc_content(raw):
        raise _invalid("path looks like IFC file content (starts with ISO-10303-21;); use open_for_edit_bytes() instead")
    return _open("slopifc_native_edit_open_path", _path_bytes(raw), memory_cap_bytes, cancellation)


def open_for_edit_bytes(data, *, memory_cap_bytes: Optional[int] = None,
                        cancellation: Optional[CancellationToken] = None) -> EditableFile:
    """Open IFC bytes as an edit session; the native library copies them."""
    if not isinstance(data, (bytes, bytearray, memoryview)):
        raise TypeError("data must be bytes")
    return _open("slopifc_native_edit_open_bytes", bytes(data), memory_cap_bytes, cancellation)


def create(schema: str = "IFC4", *, timestamp: Optional[str] = None, bootstrap: Optional[Mapping] = None,
           memory_cap_bytes: Optional[int] = None, cancellation: Optional[CancellationToken] = None) -> EditableFile:
    """Create an empty model (TS ``createEmpty``); optionally ``bootstrap`` it.

    ``timestamp`` is the extended ISO 8601 FILE_NAME stamp (default: now, UTC).
    ``bootstrap`` takes the :meth:`EditableFile.bootstrap` keyword arguments.
    """
    _require("create")
    if timestamp is None:
        import datetime
        timestamp = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    options = _options(memory_cap_bytes=memory_cap_bytes)
    keep = _Keep()
    stamp = keep.bytes(timestamp)
    handle, err = ctypes.c_void_p(), ctypes.c_void_p()
    with _borrow_token(cancellation, options):
        status = _lib.slopifc_native_edit_create(_schema_number(schema), stamp.ptr, stamp.len, ctypes.byref(options),
                                                 ctypes.byref(handle), ctypes.byref(err))
    if status:
        raise _error(status, err)
    model = EditableFile(handle)
    if bootstrap is not None:
        try:
            arguments = dict(bootstrap)
            project = arguments.pop("project_name", None) or arguments.pop("projectName")
            renamed = {{"lengthPrefix": "length_prefix", "headerStamp": "header_stamp",
                        "randomBytes": "random_bytes", "globalIds": "global_ids"}.get(k, k): v for k, v in arguments.items()}
            model.bootstrap(project, **renamed)
        except BaseException:
            model.close()
            raise
    return model


def ifc_enumeration_values(type_name: str, schema: str = "IFC4") -> Optional[tuple]:
    """Enumeration literals in EXPRESS order, or None (TS ``ifcEnumerationValues``)."""
    _require("enumerations")
    keep = _Keep()
    name = keep.bytes(type_name)
    with _call(_lib.slopifc_native_edit_enumeration_values, _schema_number(schema), name.ptr, name.len) as result:
        values = result.json()
    return None if values is None else tuple(values)


def generate_global_id(random_bytes=None) -> str:
    """Encode 16 random bytes (or OS entropy) as a 22-character IFC GlobalId."""
    _require("helpers")
    keep = _Keep()
    data = keep.bytes(_random(random_bytes)) if random_bytes is not None else abi.Bytes(None, 0)
    out = (ctypes.c_uint8 * 22)()
    _check(_lib.slopifc_native_edit_generate_global_id, data.ptr, data.len,
           abi.RANDOM_BYTES if random_bytes is not None else 0, ctypes.cast(out, ctypes.c_void_p))
    return bytes(out).decode("ascii")
