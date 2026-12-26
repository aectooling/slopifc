"""Regression tests for typed row buffer ownership (#138)."""

import ctypes
import gc
import platform

import pytest

import slopifc
from slopifc import edit


@pytest.mark.skipif(platform.python_implementation() != "CPython", reason="checks immediate reference counting")
@pytest.mark.parametrize("reserved", [False, True])
def test_typed_batch_releases_buffers_without_cyclic_gc(reserved):
    size = 37
    buffers = (edit.abi.TypedCreate * size, ctypes.c_uint64 * size)

    def live_buffers():
        return {id(obj) for obj in gc.get_objects() if type(obj) in buffers}

    def stage(tx, name):
        rows = [(name, ("Name", None, slopifc.TypedValue("IfcText", str(i) * 200), None))
                for i in range(size)]
        if reserved:
            first = tx.reserve_ids(size)
            tx.create_typed_at_many((first + i, *row) for i, row in enumerate(rows))
        else:
            assert len(tx.create_typed_many(iter(rows))) == size

    with slopifc.create("IFC4") as model:
        enabled = gc.isenabled()
        gc.disable()
        try:
            before = live_buffers()
            for _ in range(3):
                tx = model.transaction().begin()
                stage(tx, "IfcPropertySingleValue")
                tx.abort()
                assert not live_buffers() - before
            tx = model.transaction().begin()
            with pytest.raises(slopifc.IfcEditError):
                stage(tx, "IfcNoSuchType")
            assert not tx.active
            # The transaction keeps the failure and its traceback for __exit__.
            assert not live_buffers() - before
        finally:
            if enabled:
                gc.enable()


def test_typed_batch_buffers_live_through_native_call(monkeypatch):
    staged = edit.Transaction._staged

    def collect_then_stage(self, name, *args):
        gc.collect()
        return staged(self, name, *args)

    monkeypatch.setattr(edit.Transaction, "_staged", collect_then_stage)
    with slopifc.create("IFC4") as model:
        with model.transaction() as tx:
            assert tx.create_typed_many([]) == []
            tx.create_typed_at_many([])
            first = tx.reserve_ids(1)
            tx.create_typed_at_many([(first, "IfcCartesianPoint", ([1., 2., 3.],))])
            second, = tx.create_typed_many([(bytearray(b"IfcCartesianPoint"), ([4., 5., 6.],))])
        assert tuple(model.by_id(first).Coordinates) == (1., 2., 3.)
        assert tuple(model.by_id(second).Coordinates) == (4., 5., 6.)
