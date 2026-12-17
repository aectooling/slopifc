"""Pull-based geometry preparation with bounded native working storage."""
from __future__ import annotations

from ._cleanup import finalize

import ctypes
import functools
import threading
from dataclasses import dataclass
from numbers import Integral

from .geometry import GeometryOptions, GeometryError, GeometryReport, _CurveQuality, _Descriptor, _configure, _copy_geometry, _selected_ids, _RetainedOwner


@dataclass(frozen=True)
class GeometryBatchOptions:
    """Byte budgets for native preparation; copied NumPy arrays are caller-owned.

    A product is never split. ``target_bytes`` is a target between products;
    ``output_limit_bytes`` is the hard limit, including temporary packing.
    File storage, diagnostic details, report snapshots and allocator overhead
    are outside these limits. Cache storage is part of the context budget.
    """

    target_bytes: int = 8 * 1024 * 1024
    output_limit_bytes: int = 64 * 1024 * 1024
    scratch_limit_bytes: int = 96 * 1024 * 1024
    context_limit_bytes: int = 160 * 1024 * 1024
    cache_limit_bytes: int = 64 * 1024 * 1024

    def _native(self, geometry: GeometryOptions):
        result = _Options(abi_version=1, descriptor_size=ctypes.sizeof(_Options),
                          mode=2 if geometry.diagnostics == "strict" else 1,
                          diagnostic_capacity=geometry.diagnostic_capacity)
        for name in self.__dataclass_fields__:
            value = getattr(self, name)
            if isinstance(value, bool) or not isinstance(value, Integral):
                raise TypeError(f"{name} must be an integer")
            if not 0 <= value <= 0xffff_ffff_ffff_ffff:
                raise ValueError(f"{name} must be an unsigned 64-bit integer")
            setattr(result, name, int(value))
        return result


class _Options(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in ("abi_version", "descriptor_size", "mode", "reserved")] + [
        (name, ctypes.c_uint64) for name in (
            "target_bytes", "output_limit_bytes", "scratch_limit_bytes", "context_limit_bytes",
            "cache_limit_bytes", "diagnostic_capacity")]


class _Memory(ctypes.Structure):
    _fields_ = [("abi_version", ctypes.c_uint32), ("descriptor_size", ctypes.c_uint32)] + [
        (name, ctypes.c_uint64) for name in (
            "output_peak_bytes", "scratch_bytes", "scratch_peak_bytes", "context_bytes",
            "context_peak_bytes", "cache_bytes", "consumer_pinned_bytes",
            "consumer_pinned_peak_bytes", "control_bytes")]


@functools.cache
def _configure_batches(lib):
    if not hasattr(lib, "slopifc_native_geometry_iterator_create"):
        raise RuntimeError("native library does not support geometry batches")
    _configure(lib)
    pointer = ctypes.c_void_p
    signatures = {
        "iterator_create": ([pointer, ctypes.c_uint32, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64),
                             ctypes.c_uint64, ctypes.POINTER(_Options), ctypes.POINTER(pointer)], ctypes.c_uint32),
        "iterator_next": ([pointer, ctypes.POINTER(pointer)], ctypes.c_uint32),
        "iterator_cancel": ([pointer], None),
        "iterator_close": ([pointer], None),
        "iterator_memory": ([pointer, ctypes.POINTER(_Memory)], ctypes.c_uint32),
        "iterator_report": ([pointer, ctypes.POINTER(pointer)], ctypes.c_uint32),
        "batch_descriptor": ([pointer], ctypes.POINTER(_Descriptor)),
        "batch_close": ([pointer], None),
    }
    for suffix, (args, result) in signatures.items():
        call = getattr(lib, "slopifc_native_geometry_" + suffix)
        call.argtypes, call.restype = args, result
    if hasattr(lib, "slopifc_native_geometry_iterator_create_quality"):
        call = lib.slopifc_native_geometry_iterator_create_quality
        call.argtypes = signatures["iterator_create"][0][:-1] + [ctypes.POINTER(_CurveQuality), ctypes.POINTER(pointer)]
        call.restype = ctypes.c_uint32


class GeometryIterator:
    """Synchronous iterator yielding copied, read-only ``Geometry`` snapshots.

    Use ``with model.iter_geometry(...) as batches`` to release native caches.
    The iterator retains the file's native storage even after ``File.close()``.
    Yielded arrays remain valid after both close. Each batch has its own origin
    and indices. Default mode is best effort with counters; strict mode uses
    ``GeometryOptions(diagnostics="strict")``. Reports cover pulls so far.
    """

    def __init__(self, model, options=None, batches=None, *, copy=True):
        # Fail before native work if the optional dependency is missing.
        import numpy  # noqa: F401
        from . import _lib, _last_error

        if not isinstance(copy, bool):
            raise TypeError("copy must be bool")
        self._copy = copy
        self._handle = ctypes.c_void_p()
        self._cancel_lock = threading.Lock()
        self._lease_token = object()
        self._exhausted = False
        self._model = model
        options = GeometryOptions() if options is None else options
        batches = GeometryBatchOptions() if batches is None else batches
        if not isinstance(options, GeometryOptions) or not isinstance(batches, GeometryBatchOptions):
            raise TypeError("options/batches must be GeometryOptions/GeometryBatchOptions")
        flags = options._flags()
        native = batches._native(options)
        quality = None if options.curve_quality is None else options.curve_quality._native()
        with model._lock:
            try:
                if not model._handle:
                    raise ValueError("IFC file is closed")
                _configure_batches(_lib)
                selected = _selected_ids(model, options)
                ids = None if selected is None else (ctypes.c_uint64 * len(selected))(*selected)
                model._geometry_lease_tokens.add(self._lease_token)
                call = getattr(_lib, "slopifc_native_geometry_iterator_create_quality" if quality is not None else "slopifc_native_geometry_iterator_create", None)
                if call is None:
                    raise RuntimeError("native library does not support curve sampling options")
                extra = () if quality is None else (ctypes.byref(quality),)
                status = call(
                    model._handle, flags, int(selected is not None), ids,
                    0 if selected is None else len(selected), ctypes.byref(native), *extra, ctypes.byref(self._handle))
                if status:
                    self._raise(status, _last_error(), None)
            except BaseException:
                self.close()
                raise

    @staticmethod
    def _raise(status, message, report):
        if status == 5:
            error = MemoryError(message)
            error.report = report
            raise error
        if status in (1, 3):
            raise ValueError(message)
        raise GeometryError(message, status, report)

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
                    self._raise(status, message, report)
                if not batch.pointer:
                    self._exhausted = True
                    raise StopIteration
                descriptor = _lib.slopifc_native_geometry_batch_descriptor(batch.pointer).contents
                if not self._copy:
                    retained = _RetainedOwner(batch, self._model._lock)
                    batch = None
                    return _copy_geometry(descriptor, owner=retained)
                return _copy_geometry(descriptor)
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
        from .geometry import _decode_geometry_report

        with self._model._lock:
            self._open()
            owned = _NativeOwner(_OWNED_GEOMETRY_REPORT)
            try:
                status = _lib.slopifc_native_geometry_iterator_report(self._handle, ctypes.byref(owned.pointer))
                if status:
                    self._raise(status, _last_error(), None)
                pointer, length = ctypes.c_void_p(), ctypes.c_uint64()
                if _lib.slopifc_geometry_report_json(owned.pointer, ctypes.byref(pointer), ctypes.byref(length)):
                    raise MemoryError("geometry report allocation failed")
                return _decode_geometry_report(ctypes.string_at(pointer, length.value))
            finally:
                owned.close()

    @property
    def memory(self):
        """Native byte counters; excludes copied NumPy arrays and report dicts."""
        from . import _lib, _last_error

        with self._model._lock:
            self._open()
            value = _Memory()
            status = _lib.slopifc_native_geometry_iterator_memory(self._handle, ctypes.byref(value))
            if status:
                self._raise(status, _last_error(), None)
            if value.abi_version != 1 or value.descriptor_size != ctypes.sizeof(_Memory):
                raise RuntimeError("incompatible batch memory descriptor")
            return {name: getattr(value, name) for name, _ in _Memory._fields_[2:]}

    def cancel(self):
        """Request cancellation from any thread; checks are cooperative."""
        from . import _lib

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
                    from . import _lib, _OWNED_GEOMETRY_ITERATOR

                    _lib.slopifc_python_close_owned(ctypes.byref(self._handle), _OWNED_GEOMETRY_ITERATOR, 0)
            finally:
                if not self._handle:
                    model._release_geometry_lease(self._lease_token)

    @property
    def _lease(self):
        return self._lease_token in self._model._geometry_lease_tokens

    def __enter__(self):
        self._open()
        return self

    def __exit__(self, *args):
        self.close()

    def __del__(self):
        model = getattr(self, "_model", None)
        if model is not None:
            finalize(model._lock, self.close, propagate=True)
