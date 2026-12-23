"""Python keyword arguments follow the active EXPRESS schema."""
import pytest

import slopifc


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_keyword_creation_uses_schema_order_and_derived_attributes(schema):
    with slopifc.create(schema) as model:
        with model.transaction() as tx:
            material = tx.create_typed("IfcMaterial", Name="Steel")
            direction = tx.reserve_ids(1)
            tx.create_typed_at(direction, "IfcDirection", DirectionRatios=(1., 0.))
        assert model.by_id(material).Name == "Steel"
        assert model.by_id(direction).is_a("IfcDirection")
        model.create_typed("IfcSIUnit", Name=slopifc.Enumeration("METRE"),
                           UnitType=slopifc.Enumeration("LENGTHUNIT"))
        data = model.save_buffered().bytes
        assert b"IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.)" in data
        expected = b"IFCMATERIAL('Steel')" if schema == "IFC2X3" else b"IFCMATERIAL('Steel',$,$)"
        assert expected in data


def test_invalid_keywords_abort_without_publication():
    with slopifc.create("IFC4") as model:
        with pytest.raises(slopifc.IfcEditError, match="Nmae"):
            with model.transaction() as tx:
                tx.create_typed("IfcMaterial", Name="Steel")
                tx.create_typed("IfcMaterial", Nmae="Oak")
        with pytest.raises(slopifc.IfcEditError, match="positional"):
            model.create_typed("IfcMaterial", ["Steel", None, None], Name="Oak")
        assert model.get_revision() == 0


def test_column_kinds_pack_as_unsigned_bytes():
    assert bytes([slopifc.IfcProfileKind.POLYLINE, slopifc.IfcSweepKind.REVOLUTION,
                  slopifc.IfcProductKind.SLAB]) == bytes([3, 1, 3])


@pytest.mark.parametrize(("fail", "error"), [
    (lambda tx: tx.create_typed("IfcMaterial", Nmae="Oak"), slopifc.IfcEditError),
    (lambda tx: tx.add_storeys(1, [{"name": "Missing elevation"}]), KeyError),
    (lambda tx: tx.stage_attributes([(1, -1, "Oak")]), TypeError),
    (lambda tx: tx.reserve_ids(-1), ValueError),
])
def test_caught_staging_errors_cannot_publish_partial_transaction(fail, error):
    with slopifc.create("IFC4") as model:
        with pytest.raises(slopifc.TransactionAbortedError):
            with model.transaction() as tx:
                tx.create_typed("IfcMaterial", Name="Steel")
                with pytest.raises(error):
                    fail(tx)
                assert not tx.active
        assert model.get_revision() == 0
        assert model.create_typed("IfcMaterial", Name="Next").revision == 1
