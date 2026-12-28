"""Project unit choices and schema-specific serialization for #252."""
import subprocess
import sys

import pytest
import slopifc


UNITS = dict(mass="kg", time="s", power="W", pressure="kPa", temperature="C", force="kN",
             mass_density="kg/m3", speed="m/s", thermal_transmittance="W/m2K", flow="m3/h")
OWNER = dict(person="P", organization="O", application="A", application_identifier="ID",
             application_version="1", timestamp=1)
SCHEMAS = ["IFC2X3", "IFC4", "IFC4X3_ADD2"]


def check_units(model, ids):
    assignment = model.by_id(ids.project).UnitsInContext
    assert assignment.id == ids.units
    units = {unit.UnitType: unit for unit in assignment.Units}
    assert len(assignment.Units) == len(units) == 14
    expected = {
        "LENGTHUNIT": ("MILLI", "METRE"), "AREAUNIT": (None, "SQUARE_METRE"),
        "VOLUMEUNIT": (None, "CUBIC_METRE"), "PLANEANGLEUNIT": (None, "RADIAN"),
        "MASSUNIT": ("KILO", "GRAM"), "TIMEUNIT": (None, "SECOND"), "POWERUNIT": (None, "WATT"),
        "PRESSUREUNIT": ("KILO", "PASCAL"), "THERMODYNAMICTEMPERATUREUNIT": (None, "DEGREE_CELSIUS"),
        "FORCEUNIT": ("KILO", "NEWTON"),
    }
    for kind, pair in expected.items():
        assert (units[kind].Prefix, units[kind].Name) == pair
    metre = units["MASSDENSITYUNIT"].Elements[1].Unit
    assert (metre.Prefix, metre.Name) == (None, "METRE")
    kelvin = units["THERMALTRANSMITTANCEUNIT"].Elements[2].Unit
    assert (kelvin.Prefix, kelvin.Name) == (None, "KELVIN")
    hour = units["VOLUMETRICFLOWRATEUNIT"].Elements[1].Unit
    assert hour.Name == "hour"
    assert hour.ConversionFactor.UnitComponent.id == units["TIMEUNIT"].id
    assert hour.ConversionFactor.ValueComponent.values == (3600.0,)
    for kind, factors in {
        "MASSDENSITYUNIT": [(units["MASSUNIT"], 1), (metre, -3)],
        "LINEARVELOCITYUNIT": [(metre, 1), (units["TIMEUNIT"], -1)],
        "THERMALTRANSMITTANCEUNIT": [(units["POWERUNIT"], 1), (metre, -2), (kelvin, -1)],
        "VOLUMETRICFLOWRATEUNIT": [(metre, 3), (hour, -1)],
    }.items():
        assert [(e.Unit.id, e.Exponent) for e in units[kind].Elements] == [(u.id, n) for u, n in factors]
    assert model.validate()["counts"]["error_findings"] == 0


@pytest.mark.parametrize("schema", SCHEMAS)
def test_bootstrap_units(schema):
    with slopifc.create(schema) as model:
        ids = model.bootstrap("Plant", owner=OWNER, length_prefix="MILLI", units=UNITS).created_ids.bootstrap
        check_units(model, ids)
        assert model.get_state().undo_count == 1
        assert model.undo().editing.entity_count == 0
        model.redo()
        with slopifc.open_for_edit_bytes(model.save_buffered().bytes) as reopened:
            check_units(reopened, ids)


@pytest.mark.parametrize("schema", SCHEMAS)
def test_bootstrap_units_ifcopenshell(schema, tmp_path):
    pytest.importorskip("ifcopenshell")
    with slopifc.create(schema) as model:
        model.bootstrap("Plant", owner=OWNER, length_prefix="MILLI", units=UNITS)
        model.save(str(tmp_path / "units.ifc"))
    # Isolate IfcOpenShell's absolute import of codegen from this repo's codegen.
    subprocess.run([sys.executable, "-I", "-c", """
import ifcopenshell.validate as validate
logger = validate.json_logger()
validate.validate("units.ifc", logger, express_rules=True)
assert not logger.statements, logger.statements
"""], cwd=tmp_path, check=True)


def test_derived_only_and_default_ids():
    with slopifc.create() as model:
        ids = model.bootstrap("Default", units={}).created_ids.bootstrap
        assert (ids.units, ids.model_context, ids.body_context, ids.axis_context, ids.project) == (5, 8, 9, 10, 11)
        assert len(model.by_id(ids.units).Units) == 4
    with slopifc.create() as model:
        ids = model.bootstrap("Pagoda", units={"mass_density": "kg/m3"}).created_ids.bootstrap
        assigned = model.by_id(ids.units).Units
        assert len(assigned) == 5
        assert assigned[-1].UnitType == "MASSDENSITYUNIT"
        assert assigned[-1].Elements[1].Unit.id == assigned[0].id


@pytest.mark.parametrize("bad", [{"mass": "g"}, {"time": 1}, {"mass": "kg", "length": "m"}, []])
def test_bad_units_leave_empty_model(bad):
    with slopifc.create() as model:
        with pytest.raises((TypeError, ValueError)):
            model.bootstrap("Bad", units=bad)
        state = model.get_state()
        assert state.revision == state.entity_count == state.undo_count == 0
        ids = model.bootstrap("Pagoda", length_prefix="MILLI",
                              units={"mass": "kg", "mass_density": "kg/m3"}).created_ids.bootstrap
        assert len(model.by_id(ids.units).Units) == 6


@pytest.mark.parametrize("key,kind", [
    ("mass", "MASSUNIT"), ("time", "TIMEUNIT"), ("power", "POWERUNIT"),
    ("pressure", "PRESSUREUNIT"), ("temperature", "THERMODYNAMICTEMPERATUREUNIT"),
    ("force", "FORCEUNIT"), ("mass_density", "MASSDENSITYUNIT"), ("speed", "LINEARVELOCITYUNIT"),
    ("thermal_transmittance", "THERMALTRANSMITTANCEUNIT"), ("flow", "VOLUMETRICFLOWRATEUNIT"),
])
def test_unit_flags_are_independent(key, kind):
    with slopifc.create() as model:
        ids = model.bootstrap("P", units={key: UNITS[key]}).created_ids.bootstrap
        assert [u.UnitType for u in model.by_id(ids.units).Units] == [
            "LENGTHUNIT", "AREAUNIT", "VOLUMEUNIT", "PLANEANGLEUNIT", kind,
        ]


def test_invalid_prefix_with_units_rolls_back():
    with slopifc.create() as model:
        with pytest.raises(slopifc.IfcEditError, match="InvalidBootstrap"):
            model.bootstrap("Bad", length_prefix="BAD", units=UNITS)
        state = model.get_state()
        assert state.revision == state.entity_count == state.undo_count == 0
        assert model.bootstrap("Retry", units=UNITS).editing.revision == 1
