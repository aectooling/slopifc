"""Single-step map replacement, including existing and shared IFC data."""

import math

import pytest

import slopifc
from slopifc import Enumeration, Ref, TypedValue

SCHEMAS = ("IFC2X3", "IFC4", "IFC4X3_ADD2")
OWNER = dict(person="p", organization="o", application="a", application_identifier="a",
             application_version="1", timestamp=0)
ORIGIN = (501688., 5961400.6, 7.5)
MAP = dict(crs="EPSG:25832", vertical_datum="DHHN2016", origin=ORIGIN, turn=30, map_scale=.9996)


def _model(schema, unit=None):
    model = slopifc.create(schema)
    model.bootstrap("P", length_prefix=None if unit == "foot" else unit,
                    owner=OWNER if schema == "IFC2X3" else None,
                    spatial=dict(site="S", building="B", storey="L"))
    if unit == "foot":
        assignment = model.by_type("IfcProject")[0].UnitsInContext
        metre, *other = assignment.Units
        with model.transaction() as tx:
            dims = tx.create_typed("IfcDimensionalExponents", [1, 0, 0, 0, 0, 0, 0])
            factor = tx.create_typed("IfcMeasureWithUnit", [
                TypedValue("IFCLENGTHMEASURE", (.3048,)), Ref(metre.id)])
            foot = tx.create_typed("IfcConversionBasedUnit", [
                Ref(dims), Enumeration("LENGTHUNIT"), "foot", Ref(factor)])
            tx.stage_attributes([(assignment.id, 0, [Ref(foot)] + [Ref(u.id) for u in other])])
    return model


@pytest.mark.parametrize("schema", SCHEMAS)
@pytest.mark.parametrize("unit,metres", [(None, 1.), ("MILLI", .001), ("foot", .3048)])
def test_roundtrip(tmp_path, schema, unit, metres):
    path = tmp_path / "map.ifc"
    with _model(schema, unit) as model:
        assert model.place_on_map(**MAP) == ()
        model.save(path)
    with slopifc.open(path) as file:
        op, = file.get_georeferencing()["operations"]
        assert op["status"] == "supported"
        assert op["crs"]["name"] == MAP["crs"]
        assert op["crs"]["vertical_datum"] == MAP["vertical_datum"]
        assert op["parameters"]["scale"] == pytest.approx(.9996 * metres)
        assert op["project_metres_per_unit"] == pytest.approx(metres)
        assert op["target_metres_per_unit"] == 1.
        matrix = op["map_from_model_metres"]
        assert matrix[12:15] == pytest.approx(ORIGIN)
        assert matrix[:2] == pytest.approx([math.cos(math.pi / 6) * .9996, .5 * .9996])


@pytest.mark.parametrize("schema", SCHEMAS)
def test_ifcopenshell(tmp_path, schema):
    ifc = pytest.importorskip("ifcopenshell")
    from ifcopenshell.util.geolocation import get_helmert_transformation_parameters

    path = tmp_path / "feet.ifc"
    with _model(schema, "foot") as model:
        model.place_on_map(**MAP)
        model.save(path)
    file = ifc.open(str(path))
    params = get_helmert_transformation_parameters(file)
    assert (params.e, params.n, params.h) == pytest.approx(ORIGIN)
    assert (params.xaa, params.xao, params.scale) == pytest.approx(
        (math.cos(math.pi / 6), .5, .3048 * .9996))


@pytest.mark.parametrize("schema", SCHEMAS)
def test_replace_reopened_undo_redo(tmp_path, schema):
    path = tmp_path / "replace.ifc"
    with _model(schema, "MILLI") as model:
        initial = len(model)
        model.place_on_map(**MAP)
        model.save(path)
    with slopifc.open_for_edit(path) as model:
        before = model.get_revision()
        model.place_on_map(crs="New", origin=(4, 5, 6), x_axis=(0, -2))
        assert model.get_revision() == before + 1
        assert len(model) == initial + (13 if schema == "IFC2X3" else 3)
        if schema == "IFC2X3":
            sets = {p.Name: p for p in model.by_type("IfcPropertySet")}
            assert len(sets) == 2
            props = {p.Name: p for p in sets["ePSet_MapConversion"].HasProperties}
            for name in ("Eastings", "Northings", "OrthogonalHeight"):
                assert props[name].NominalValue.type_name == "IFCLENGTHMEASURE"
                assert props[name].Unit.Name == "METRE" and props[name].Unit.Prefix is None
            assert props["XAxisOrdinate"].NominalValue.values == (-1.,)
            assert props["Scale"].NominalValue.values == (.001,)
        else:
            op, = model.by_type("IfcMapConversion")
            assert op.TargetCRS.Name == "New"
            assert op.TargetCRS.VerticalDatum is None
            assert (op.XAxisAbscissa, op.XAxisOrdinate, op.Scale) == (0., -1., .001)
        model.undo()
        assert not model.diff("original").records
        model.redo()
        model.place_on_map(**MAP)
        assert len(model) == initial + (14 if schema == "IFC2X3" else 3)


@pytest.mark.parametrize("shared_crs", [True, False])
def test_preserves_other_context_and_shared_data(shared_crs):
    with _model("IFC4") as model:
        model.place_on_map(**MAP)
        op, = model.by_type("IfcMapConversion")
        target = op.TargetCRS
        unit = target.MapUnit
        with model.transaction() as tx:
            context = tx.create_typed("IfcGeometricRepresentationContext", [
                None, "Plan", 3, None, Ref(op.SourceCRS.WorldCoordinateSystem.id), None])
            other = target.id if shared_crs else tx.create_typed("IfcProjectedCRS", [
                "Plan", None, None, None, None, None, Ref(unit.id)])
            second = tx.create_typed("IfcMapConversion", [
                Ref(context), Ref(other), 1., 2., 3., None, None, None])
        model.place_on_map(crs="New", origin=(0, 0, 0))
        assert len(model.by_type("IfcMapConversion")) == 2
        assert len(model.by_type("IfcProjectedCRS")) == 2
        assert model.by_id(second).TargetCRS.id == other
        assert model.by_id(other).MapUnit.id == unit.id


@pytest.mark.parametrize("case", ["private", "project_height", "omitted", "shared_crs", "shared_units", "duplicate"])
def test_replace_geographic_target(tmp_path, case):
    path = tmp_path / "geographic.ifc"
    with _model("IFC4X3_ADD2") as model:
        project = model.by_type("IfcProject")[0]
        context = project.RepresentationContexts[0]
        original_units = {u.id for u in model.by_type("IfcSIUnit")}
        with model.transaction() as tx:
            def unit(kind, name):
                return Ref(tx.create_typed("IfcSIUnit", [
                    slopifc.DERIVED, Enumeration(kind), None, Enumeration(name)]))

            def geographic():
                return Ref(tx.create_typed("IfcGeographicCRS", ["EPSG:4326", None, "WGS84", None, angle, height]))

            def rigid(source, target):
                tx.create_typed("IfcRigidOperation", [
                    Ref(source), target, TypedValue("IFCPLANEANGLEMEASURE", (.1,)),
                    TypedValue("IFCPLANEANGLEMEASURE", (.2,)), 0.])

            angle = height = None
            if case != "omitted":
                angle = unit("PLANEANGLEUNIT", "RADIAN")
                height = (Ref(project.UnitsInContext.Units[0].id) if case == "project_height"
                          else unit("LENGTHUNIT", "METRE"))
            target = geographic()
            rigid(context.id, target)
            if case == "duplicate":
                rigid(context.id, geographic())
            if case in ("shared_crs", "shared_units"):
                other = tx.create_typed("IfcGeometricRepresentationContext", [
                    None, "Plan", 3, None, Ref(context.WorldCoordinateSystem.id), None])
                survivor = target if case == "shared_crs" else geographic()
                rigid(other, survivor)
        model.save(path)

    placed = tmp_path / "placed.ifc"
    with slopifc.open_for_edit(path) as model:
        model.place_on_map(crs="EPSG:25832", origin=(1, 2, 3))
        model.undo()
        assert not model.diff("original").records
        model.redo()
        model.save(placed)
    with slopifc.open(placed) as file:
        conversion, = file.by_type("IfcMapConversion")
        expected = original_units | {conversion.TargetCRS.MapUnit.id}
        if case in ("shared_crs", "shared_units"):
            remaining, = file.by_type("IfcGeographicCRS")
            operation, = file.by_type("IfcRigidOperation")
            assert operation.TargetCRS.id == remaining.id == survivor.express_id
            assert (remaining.AngleUnit.id, remaining.HeightUnit.id) == (angle.express_id, height.express_id)
            expected.update((angle.express_id, height.express_id))
        else:
            assert not file.by_type("IfcGeographicCRS")
            assert not file.by_type("IfcRigidOperation")
        assert {u.id for u in file.by_type("IfcSIUnit")} == expected


def test_preserves_shared_legacy_set():
    with _model("IFC2X3") as model:
        model.place_on_map(**MAP)
        rel = next(r for r in model.by_type("IfcRelDefinesByProperties")
                   if r.RelatingPropertyDefinition.Name == "ePSet_MapConversion")
        building = model.by_type("IfcBuilding")[0]
        with model.transaction() as tx:
            tx.stage_attributes([(rel.id, 4, [Ref(rel.RelatedObjects[0].id), Ref(building.id)])])
        model.place_on_map(crs="New", origin=(0, 0, 0))
        assert [o.id for o in rel.RelatedObjects] == [building.id]
        east = next(p for p in rel.RelatingPropertyDefinition.HasProperties if p.Name == "Eastings")
        assert east.NominalValue.values == (ORIGIN[0],)
        assert east.Unit.Name == "METRE"
        assert len(model.by_type("IfcPropertySet")) == 3


@pytest.mark.parametrize("site_owned,lowercase", [(False, True), (True, False), (True, True)])
def test_replace_legacy_owner_and_case(tmp_path, site_owned, lowercase):
    path = tmp_path / "legacy.ifc"
    with _model("IFC2X3") as model:
        model.place_on_map(**MAP)
        site = model.by_type("IfcSite")[0]
        building = model.by_type("IfcBuilding")[0]
        with model.transaction() as tx:
            for rel in model.by_type("IfcRelDefinesByProperties"):
                pset = rel.RelatingPropertyDefinition
                if lowercase:
                    tx.stage_attributes([(pset.id, 2, pset.Name.lower())])
                if site_owned:
                    tx.stage_attributes([(rel.id, 4, [Ref(site.id), Ref(building.id)])])
        model.save(path)
    with slopifc.open_for_edit(path) as model:
        model.place_on_map(crs="EPSG:25832", origin=(100., 200., 300.))
        if site_owned:
            old = [r for r in model.by_type("IfcRelDefinesByProperties")
                   if r.RelatedObjects[0].type == "IFCBUILDING"]
            assert len(old) == 2 and all(len(r.RelatedObjects) == 1 for r in old)
        model.save(tmp_path / "placed.ifc")
    with slopifc.open(tmp_path / "placed.ifc") as file:
        op, = file.get_georeferencing()["operations"]
        assert op["status"] == "supported"
        assert op["map_from_model_metres"][12:15] == [100., 200., 300.]


def test_competing_legacy_owners_rejected_atomically():
    with _model("IFC2X3") as model:
        model.place_on_map(**MAP)
        site = model.by_type("IfcSite")[0]
        with model.transaction() as tx:
            for rel in model.by_type("IfcRelDefinesByProperties"):
                tx.stage_attributes([(rel.id, 4, [Ref(rel.RelatedObjects[0].id), Ref(site.id)])])
        revision = model.get_revision()
        with pytest.raises(ValueError, match="multiple owners"):
            model.place_on_map(crs="New", origin=(0, 0, 0))
        assert model.get_revision() == revision
        assert all(len(r.RelatedObjects) == 2 for r in model.by_type("IfcRelDefinesByProperties"))


def test_shared_legacy_property_and_unit_survive():
    with _model("IFC2X3") as model:
        model.place_on_map(**MAP)
        east = next(p for p in model.by_type("IfcPropertySingleValue") if p.Name == "Eastings")
        project = model.by_type("IfcProject")[0]
        with model.transaction() as tx:
            other = tx.create_typed("IfcPropertySet", [
                model.generate_global_id(), Ref(project.OwnerHistory.id), "Survey", None, [Ref(east.id)]])
        model.place_on_map(crs="New", origin=(0, 0, 0))
        prop, = model.by_id(other).HasProperties
        assert prop.id == east.id
        assert prop.Unit.Name == "METRE"
        assert prop.NominalValue.values == (ORIGIN[0],)


def test_replaces_multiple_operations_sharing_a_target():
    with _model("IFC4X3_ADD2") as model:
        model.place_on_map(**MAP)
        size = len(model)
        op, = model.by_type("IfcMapConversion")
        with model.transaction() as tx:
            tx.create_typed("IfcMapConversionScaled", [
                Ref(op.SourceCRS.id), Ref(op.TargetCRS.id), 1., 2., 3., None, None, None, 1., 2., 3.])
        model.place_on_map(crs="New", origin=(0, 0, 0))
        assert len(model) == size
        new, = model.by_type("IfcCoordinateOperation")
        assert new.type == "IFCMAPCONVERSION" and new.TargetCRS.Name == "New"


def test_flags_populated_attributes_without_rewriting():
    with _model("IFC4") as model:
        site = model.by_type("IfcSite")[0]
        context = model.by_type("IfcProject")[0].RepresentationContexts[0]
        with model.transaction() as tx:
            direction = tx.create_typed("IfcDirection", [[0., 1.]])
            tx.stage_attributes([(context.id, 5, Ref(direction)), (site.id, 9, [52, 0, 0]),
                                 (site.id, 10, [1, 0, 0])])
        assert model.place_on_map(**MAP) == ("TrueNorth", "RefLatitude", "RefLongitude")
        assert context.TrueNorth.id == direction
        assert site.RefLatitude == [52, 0, 0] and site.RefLongitude == [1, 0, 0]


@pytest.mark.parametrize("bad", [
    dict(x_axis=(0, 0), turn=None), dict(x_axis=(1, 0)), dict(turn=float("inf")),
    dict(x_axis=(1,), turn=None), dict(x_axis=(1, math.nan), turn=None),
    dict(map_scale=0), dict(map_scale=-1), dict(map_scale=math.nan), dict(map_scale=True),
    dict(origin=(1, 2)), dict(origin=(1, 2, math.inf)), dict(crs="  "), dict(vertical_datum=""),
])
def test_invalid_input(bad):
    with _model("IFC4") as model:
        revision = model.get_revision()
        with pytest.raises(ValueError):
            model.place_on_map(**{**MAP, **bad})
        assert model.get_revision() == revision


def test_missing_length_unit():
    with _model("IFC4") as model:
        assignment = model.by_type("IfcProject")[0].UnitsInContext
        with model.transaction() as tx:
            tx.stage_attributes([(assignment.id, 0, [Ref(u.id) for u in assignment.Units[1:]])])
        with pytest.raises(ValueError, match="length unit"):
            model.place_on_map(**MAP)
        assert not model.by_type("IfcMapConversion")


def test_older_library_preserves_existing_placement(monkeypatch):
    from slopifc import _georeferencing
    from slopifc.edit import UnsupportedOperationError

    with _model("IFC4") as model:
        model.place_on_map(**MAP)
        revision = model.get_revision()
        monkeypatch.setattr(_georeferencing, "_lib", object())
        with pytest.raises(UnsupportedOperationError, match="staged removal"):
            model.place_on_map(**MAP)
        assert model.get_revision() == revision
        assert len(model.by_type("IfcMapConversion")) == 1


@pytest.mark.parametrize("schema", SCHEMAS)
def test_failure_after_staging_rolls_back(schema, monkeypatch):
    with _model(schema) as model:
        model.place_on_map(**MAP)
        revision, size = model.get_revision(), len(model)
        from slopifc.edit import Transaction

        def fail(*args):
            raise RuntimeError("creation failed")

        with monkeypatch.context() as patch:
            patch.setattr(Transaction, "create_typed", fail)
            with pytest.raises(RuntimeError, match="creation failed"):
                model.place_on_map(**MAP)
        assert (model.get_revision(), len(model)) == (revision, size)
        model.place_on_map(**MAP)
        assert len(model) == size
