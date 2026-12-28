"""Batch named edits retain their inputs through one atomic native call."""

import gc

import pytest

import slopifc as s
from slopifc.edit import ProductRoute


def test_named_batch_products_values_and_history():
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            a, b, c = [tx.create_typed("IfcTaskTime", ScheduleDuration="PT1H") for _ in range(3)]
            prop = tx.create_typed("IfcPropertySingleValue", Name="Note")
            cost = tx.create_typed("IfcCostValue", Name="Labour")
        rev = model.get_revision()
        text = s.TypedValue("IFCTEXT", "café 水")
        money = s.TypedValue("IFCMONETARYMEASURE", 125.5)

        def products():
            gc.collect()
            yield model.by_id(b)
            yield s.Ref(a)

        def edits():
            yield dict(expressID=str(b), name="ScheduleDuration", value="PT2H",
                       expectedRevision=rev, products=products())
            yield dict(express_id=c, name="ScheduleDuration", value="PT3H")
            yield dict(express_id=prop, name="NominalValue", value=text)
            yield dict(express_id=cost, name=bytearray(b"AppliedValue"), value=money,
                       expected_revision=rev)
            yield dict(express_id=a, name="IsCritical", value=True)

        result = model.set_attributes(edits(), expected_revision=rev)
        assert result.revision == rev + 1

        def values():
            return ([model.by_id(i).ScheduleDuration for i in (a, b, c)],
                    model.by_id(a).IsCritical, model.by_id(prop).NominalValue,
                    model.by_id(cost).AppliedValue)

        assert values() == (["PT2H", "PT2H", "PT3H"], True, text, money)
        model.undo()
        assert values() == (["PT1H"] * 3, None, None, None)
        model.redo()
        assert values() == (["PT2H", "PT2H", "PT3H"], True, text, money)
    assert result.products == tuple(ProductRoute(i) for i in (b, a, c, prop, cost))


def test_named_batch_validation_order_and_atomicity():
    with s.create("IFC4") as model:
        key = model.create_typed("IfcTaskTime", ScheduleDuration="PT1H").created_ids.first_id
        rev = model.get_revision()
        first = dict(express_id=key, name="ScheduleDuration", value="PT2H")
        last = dict(express_id=key, name="IsCritical", value=True)
        with pytest.raises(s.StaleRevisionError):
            model.set_attributes([first, dict(last, expected_revision=rev + 1)])
        with pytest.raises(s.IfcEditError):
            model.set_attributes([first, dict(last, products=iter(()))])
        with pytest.raises(TypeError, match="cannot encode"):
            model.set_attributes([dict(first, value=object(), expected_revision=-1), {}])
        with pytest.raises(ValueError, match="UTF-8"):
            model.set_attributes([dict(first, name="\ud800", value=object())])
        assert model.get_revision() == rev
        assert model.by_id(key).ScheduleDuration == "PT1H"
