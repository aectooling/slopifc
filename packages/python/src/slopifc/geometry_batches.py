"""Pull-based geometry preparation with bounded native working storage."""
from __future__ import annotations

from ._cleanup import finalize

import ctypes
import functools
import threading
from bisect import bisect_right
from dataclasses import dataclass, field
from itertools import accumulate
from numbers import Integral

from . import _lib, _OWNED_GEOMETRY_ITERATOR
from .geometry import (Geometry, GeometryOptions, GeometryReport, Mesh, ProductCounts, _Descriptor, _Options,
                       _RetainedOwner, _check_workers, _configure, _copy_geometry, _index, _native_options,
                       _raise_status, _report_dict)


@dataclass(frozen=True)
class GeometryFrames:
    """Owned snapshots in pull order, with final totals and diagnostics."""

    frames: tuple[Geometry, ...]
    products: ProductCounts
    report: GeometryReport
    _offsets: tuple[int, ...] = field(init=False, repr=False)

    def __post_init__(self):
        sizes = (len(frame.instances) for frame in self.frames)
        object.__setattr__(self, "_offsets", tuple(accumulate(sizes, initial=0)))

    @property
    def instance_count(self) -> int:
        """Number of instances across frames. A product may have several."""
        return self._offsets[-1]

    def locate_instance(self, index: int) -> tuple[int, int]:
        """Map a zero-based global instance index to (frame index, local index)."""
        index = _index(index, self.instance_count)
        frame = bisect_right(self._offsets, index) - 1
        return frame, index - self._offsets[frame]

    def instance_mesh(self, index: int, *, world_coordinates: bool = True) -> Mesh:
        """Materialize an instance in world metres or its frame's local coordinates."""
        frame, local = self.locate_instance(index)
        return self.frames[frame].instance_mesh(local, world_coordinates=world_coordinates)


@dataclass(frozen=True)
class GeometryBatchOptions:
    """Byte budgets for native preparation; copied NumPy arrays are caller-owned.

    A product is never split. ``target_bytes`` is a target between products;
    ``output_limit_bytes`` is the hard limit, including temporary packing.
    File storage, diagnostic details, report snapshots and allocator overhead
    are outside these limits. Cache storage is part of the context budget.
    The limits hold for all workers together.
    """

    target_bytes: int = 8 * 1024 * 1024
    output_limit_bytes: int = 64 * 1024 * 1024
    scratch_limit_bytes: int = 96 * 1024 * 1024
    context_limit_bytes: int = 160 * 1024 * 1024
    cache_limit_bytes: int = 64 * 1024 * 1024

    def _native(self):
        result = _Limits(abi_version=2, descriptor_size=ctypes.sizeof(_Limits))
        for name in self.__dataclass_fields__:
            value = getattr(self, name)
            if isinstance(value, bool) or not isinstance(value, Integral):
                raise TypeError(f"{name} must be an integer")
            if not 0 <= value <= 0xffff_ffff_ffff_ffff:
                raise ValueError(f"{name} must be an unsigned 64-bit integer")
            setattr(result, name, int(value))
        return result


class _Limits(ctypes.Structure):
    _fields_ = [("abi_version", ctypes.c_uint32), ("descriptor_size", ctypes.c_uint32)] + [
        (name, ctypes.c_uint64) for name in (
            "target_bytes", "output_limit_bytes", "scratch_limit_bytes", "context_limit_bytes",
            "cache_limit_bytes")]


class _Products(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint64) for name in ("with_body", "emitted", "left_out")]


class _Memory(ctypes.Structure):
    _fields_ = [("abi_version", ctypes.c_uint32), ("descriptor_size", ctypes.c_uint32)] + [
        (name, ctypes.c_uint64) for name in (
            "output_peak_bytes", "scratch_bytes", "scratch_peak_bytes", "context_bytes",
            "context_peak_bytes", "cache_bytes", "consumer_pinned_bytes",
            "consumer_pinned_peak_bytes", "control_bytes")]


@functools.cache
def _configure_batches(lib):
    _configure(lib)
    pointer = ctypes.c_void_p
    signatures = {
        "iterator_create": ([pointer, ctypes.POINTER(_Options), ctypes.POINTER(_Limits),
                             ctypes.POINTER(pointer)], ctypes.c_uint32),
        "iterator_next": ([pointer, ctypes.POINTER(pointer)], ctypes.c_uint32),
        "iterator_cancel": ([pointer], None),
        "iterator_close": ([pointer], None),
        "iterator_memory": ([pointer, ctypes.POINTER(_Memory)], ctypes.c_uint32),
        "iterator_opening_fallbacks": ([pointer], ctypes.c_uint64),
        "batch_opening_fallbacks": ([pointer], ctypes.c_uint64),
        "iterator_products": ([pointer, ctypes.POINTER(_Products)], ctypes.c_uint32),
        "iterator_report": ([pointer, ctypes.POINTER(pointer)], ctypes.c_uint32),
        "batch_descriptor": ([pointer], ctypes.POINTER(_Descriptor)),
        "batch_close": ([pointer], None),
    }
    for suffix, (args, result) in signatures.items():
        call = getattr(lib, "slopifc_native_geometry_" + suffix)
        call.argtypes, call.restype = args, result


class GeometryIterator:
    """Synchronous iterator yielding copied, read-only ``Geometry`` snapshots.

    Use ``with model.iter_geometry(...) as batches`` to release native caches.
    The iterator retains the file's native storage even after ``File.close()``.
    Yielded arrays remain valid after both close. Each batch has its own origin
    and indices. Default mode is best effort with counters; strict mode uses
    ``GeometryOptions(diagnostics="strict")``. Reports cover pulls so far.
    Batches do not depend on ``workers``. Threads prepare a bounded distance
    ahead between pulls, so close an iterator that is no longer needed.
    """

    def __init__(self, model, options=None, batches=None, *, copy=True, workers=None):
        # Fail before native work if the optional dependency is missing.
        import numpy  # noqa: F401
        from . import _last_error

        if not isinstance(copy, bool):
            raise TypeError("copy must be bool")
        _check_workers(workers)
        self._copy = copy
        self._handle = ctypes.c_void_p()
        self._cancel_lock = threading.Lock()
        self._file = None
        self._exhausted = False
        self._model = model
        options = GeometryOptions() if options is None else options
        batches = GeometryBatchOptions() if batches is None else batches
        if not isinstance(options, GeometryOptions) or not isinstance(batches, GeometryBatchOptions):
            raise TypeError("options/batches must be GeometryOptions/GeometryBatchOptions")
        limits = batches._native()
        with model._lock:
            try:
                self._file = model._open()  # retains the native file
                model._iterators[id(self)] = self._handle
                _configure_batches(_lib)
                native = _native_options(model, options, workers)
                status = _lib.slopifc_native_geometry_iterator_create(
                    self._file, ctypes.byref(native), ctypes.byref(limits), ctypes.byref(self._handle))
                if status:
                    _raise_status(status, _last_error(), None)
            except BaseException:
                self.close()
                raise

    def _open(self):
        if not self._handle:
            raise ValueError("geometry iterator is closed")

    def __iter__(self):
        return self

    def __next__(self):
        from . import _lib, _last_error, _NativeOwner, _OWNED_GEOMETRY_BATCH

        with self._model._lock:
            self._open()
            if self._exhausted:
                raise StopIteration
            batch = _NativeOwner(_OWNED_GEOMETRY_BATCH)
            try:
                status = _lib.slopifc_native_geometry_iterator_next(self._handle, ctypes.byref(batch.pointer))
                if status:
                    message = _last_error()
                    report = None
                    try:
                        report = self.report
                    except (MemoryError, RuntimeError) as exc:
                        message += f"; report unavailable: {exc}"
                    _raise_status(status, message, report)
                if not batch.pointer:
                    self._exhausted = True
                    raise StopIteration
                fallbacks = _lib.slopifc_native_geometry_batch_opening_fallbacks(batch.pointer)
                descriptor = _lib.slopifc_native_geometry_batch_descriptor(batch.pointer).contents
                if not self._copy:
                    retained = _RetainedOwner(batch, self._model._lock)
                    batch = None
                    return _copy_geometry(descriptor, owner=retained, opening_fallbacks=fallbacks)
                return _copy_geometry(descriptor, opening_fallbacks=fallbacks)
            except BaseException:
                # A failed copy or signal must not silently skip a product on
                # retry. Native failures already make the core terminal.
                if batch is None or batch.pointer:
                    self.close()
                raise
            finally:
                try:
                    if batch is not None:
                        batch.close()
                except BaseException:
                    # The batch was not delivered if cleanup interrupted the
                    # return, so do not allow the next pull to skip it.
                    self.close()
                    raise

    @property
    def report(self) -> GeometryReport:
        """Owned v2 report dict; reading it does not advance preparation."""
        from . import _lib, _last_error, _NativeOwner, _OWNED_GEOMETRY_REPORT

        with self._model._lock:
            self._open()
            owned = _NativeOwner(_OWNED_GEOMETRY_REPORT)
            try:
                status = _lib.slopifc_native_geometry_iterator_report(self._handle, ctypes.byref(owned.pointer))
                if status:
                    _raise_status(status, _last_error(), None)
                return _report_dict(_lib, owned.pointer)
            finally:
                owned.close()

    @property
    def products(self) -> ProductCounts:
        """Totals over the products walked so far. After the last batch they cover
        everything selected, including products left out after that batch."""
        from . import _lib, _last_error

        with self._model._lock:
            self._open()
            value = _Products()
            status = _lib.slopifc_native_geometry_iterator_products(self._handle, ctypes.byref(value))
            if status:
                _raise_status(status, _last_error(), None)
            return ProductCounts(value.with_body, value.emitted, value.left_out,
                                 _lib.slopifc_native_geometry_iterator_opening_fallbacks(self._handle))

    @property
    def memory(self):
        """Native byte counters; excludes copied NumPy arrays and report dicts."""
        from . import _lib, _last_error

        with self._model._lock:
            self._open()
            value = _Memory()
            status = _lib.slopifc_native_geometry_iterator_memory(self._handle, ctypes.byref(value))
            if status:
                _raise_status(status, _last_error(), None)
            if value.abi_version != 1 or value.descriptor_size != ctypes.sizeof(_Memory):
                raise RuntimeError("incompatible batch memory descriptor")
            return {name: getattr(value, name) for name, _ in _Memory._fields_[2:]}

    def cancel(self):
        """Request cancellation from any thread; checks are cooperative."""
        with self._cancel_lock:
            if self._handle:
                _lib.slopifc_native_geometry_iterator_cancel(self._handle)

    def close(self):
        """Release native caches. Idempotent; previously yielded arrays survive."""
        model = getattr(self, "_model", None)
        if model is None:
            return
        with model._lock, self._cancel_lock:
            try:
                if self._handle:
                    _lib.slopifc_python_close_owned(ctypes.byref(self._handle), _OWNED_GEOMETRY_ITERATOR, 0)
            finally:
                if not self._handle:
                    model._iterators.pop(id(self), None)
                    self._file = None

    def __enter__(self):
        self._open()
        return self

    def __exit__(self, *args):
        self.close()

    def __del__(self):
        model = getattr(self, "_model", None)
        if model is not None:
            finalize(model._lock, self.close, propagate=True)
