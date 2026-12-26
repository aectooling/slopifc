"""Compare v1 change grouping (`group="same_change"`, #343).

Extends :class:`slopifc.Comparison` and :func:`slopifc.compare` with in-core
change grouping (`group="same_change"`), `"groups"` paging, and the owned
``report.groups`` attribute without modifying ``edit.py``.
"""

from __future__ import annotations

import ctypes
from typing import Optional

from . import _edit_abi as abi
from . import edit as _edit

_COMPARE_PAGES = ("entries", "products", "groups")
_COMPARE_GROUP_MODES = ("same_change",)
_FLAG_GROUP_SAME_CHANGE = 16


def _page_bytes(self, page="entries", *, rows=0, cursor=None, section=None, kind=None,
                product=None, side=None, id=None, status=None, category=None) -> bytes:
    """Read one v1 JSON page as bytes, using the preceding page's next cursor."""
    request = abi.ComparePage(version=1, descriptor_size=ctypes.sizeof(abi.ComparePage))
    request.kind = 1 + _edit._compare_enum(_COMPARE_PAGES, page, "page")
    request.rows = _edit._compare_u32(rows, "rows")
    for name, value, choices in (
        ("section", section, _edit._COMPARE_SECTIONS),
        ("entry_kind", kind, _edit._COMPARE_KINDS),
        ("side", side, _edit._COMPARE_SIDES),
        ("status", status, _edit._COMPARE_STATUSES),
        ("category", category, _edit._COMPARE_CATEGORIES),
    ):
        setattr(request, name, -1 if value is None else _edit._compare_enum(choices, value, name))
    request.product = -1 if product is None else _edit._compare_u32(product, "product")
    if (side is None) != (id is None):
        raise _edit._invalid("side and id must be supplied together")
    request.id = 0 if id is None else _edit._id(self._models[request.side], id)
    raw = None
    if cursor is not None:
        try:
            raw = bytes.fromhex(cursor) if isinstance(cursor, str) else cursor
            if len(raw) != 64:
                raise ValueError
            raw = abi.CompareCursor.from_buffer_copy(raw)
        except (TypeError, ValueError):
            raise _edit.IfcEditError("invalid_cursor", "expected a Compare cursor", status=91) from None
    with self._gate.borrow() as pointer, _edit._call(
        _edit._lib.slopifc_native_edit_compare_page,
        pointer,
        ctypes.byref(request),
        ctypes.byref(raw) if raw is not None else None,
        None,
    ) as result:
        return result.data()


def _groups(self) -> Optional[list[dict]]:
    """Grouped changes when ``group="same_change"`` was requested; ``None`` otherwise."""
    if getattr(self, "_groups_loaded", False):
        return self._groups
    if self.summary.get("group") != "same_change":
        self._groups = None
        self._groups_loaded = True
        return None
    rows = [row for page in self.pages("groups", rows=500) for row in page["rows"]]
    self._groups = rows
    self._groups_loaded = True
    return rows


def compare(from_view: _edit.EditableView, to_view: _edit.EditableView, *, version=1, mode="semantic",
            categories=None, geometry_tolerance_metres=None, limits=None, fast_path_off=False,
            head=False, group=None, cancellation=None) -> _edit.Comparison:
    """Compare two pinned views.

    Pass ``group="same_change"`` to collapse identical changes in core memory
    before crossing FFI; grouped rows are available on ``report.groups`` and
    via ``report.page("groups")`` / ``report.pages("groups")``.
    """
    _edit._require("compare")
    if head:
        _edit._require("compare head")
    if not isinstance(from_view, _edit.EditableView) or not isinstance(to_view, _edit.EditableView):
        raise _edit._invalid("compare requires two EditableView handles")
    keep = _edit._Keep()
    options = abi.CompareRequest(
        contract_version=_edit._compare_u32(version, "version"),
        descriptor_size=ctypes.sizeof(abi.CompareRequest),
    )
    options.mode = _edit._compare_enum(("semantic", "guid_only"), mode, "mode")
    options.categories = _edit._COMPARE_ANY
    if categories is not None:
        options.categories = 0
        for category in categories:
            options.categories |= 1 << _edit._compare_enum(_edit._COMPARE_CATEGORIES, category, "category")
    if geometry_tolerance_metres is not None:
        options.flags |= 1
        options.tolerance_metres = geometry_tolerance_metres
    if fast_path_off:
        options.flags |= 2
    if head:
        options.flags |= 8
    if group is not None:
        _edit._compare_enum(_COMPARE_GROUP_MODES, group, "group")
        options.flags |= _FLAG_GROUP_SAME_CHANGE
    for name, value in (limits or {}).items():
        if name not in _edit._COMPARE_LIMITS:
            raise _edit._invalid(f"unknown compare limit {name!r}")
        validate = _edit._compare_u32 if getattr(abi.CompareRequest, name).size == 4 else _edit._u64
        setattr(options, name, validate(value, name))
    options.from_name = keep.bytes(from_view.name)
    options.to_name = keep.bytes(to_view.name)
    with from_view._gate.borrow() as left, to_view._gate.borrow() as right, _edit._borrow_token(cancellation) as token:
        with _edit._call(_edit._lib.slopifc_native_edit_compare_views, left, right, ctypes.byref(options), token) as result:
            report = _edit.Comparison(result, (from_view._model, to_view._model))
    if group == "same_change":
        try:
            report._groups = [row for page in report.pages("groups", rows=500) for row in page["rows"]]
            report._groups_loaded = True
        except BaseException:
            report.close()
            raise
    else:
        report._groups = None
        report._groups_loaded = True
    return report


_edit.Comparison.page_bytes = _page_bytes
_edit.Comparison.groups = property(_groups)
_edit.compare = compare

Comparison = _edit.Comparison

__all__ = ["Comparison", "compare"]
