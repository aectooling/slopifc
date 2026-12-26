"""Public comparison of IFC4 temperature units with affine conversions."""

import pytest

import slopifc


def _model(unit: str, *, explicit: bool = False) -> bytes:
    assignment = "#5" if explicit else "#5,#20"
    property_unit = "#20" if explicit else "$"
    return f"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('temperature.ifc','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
#3=IFCUNITASSIGNMENT(({assignment}));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCWALL('0000000000000000000007',$,'Wall',$,$,$,$,$,$);
#8=IFCPROPERTYSINGLEVALUE('Temperature',$,IFCTHERMODYNAMICTEMPERATUREMEASURE(300.),{property_unit});
#9=IFCPROPERTYSET('0000000000000000000009',$,'Conditions',$,(#8));
#10=IFCRELDEFINESBYPROPERTIES('0000000000000000000010',$,$,$,(#7),#9);
{unit}
ENDSEC;
END-ISO-10303-21;
""".encode()


def _si(name: str, number: int = 20, *, prefix: str = "$") -> str:
    return f"#{number}=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,{prefix},.{name}.);"


def _conversion(factor: str, offset: str, base: str, number: int = 20) -> str:
    return f"""{base}
#{number + 1}=IFCDIMENSIONALEXPONENTS(0,0,0,0,1,0,0);
#{number + 2}=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE({factor}),#{number + 3});
#{number}=IFCCONVERSIONBASEDUNITWITHOFFSET(#{number + 1},.THERMODYNAMICTEMPERATUREUNIT.,'Custom',#{number + 2},{offset});"""


def _compare(left: str, right: str, *, explicit: bool = False):
    with (
        slopifc.open_for_edit_bytes(_model(left, explicit=explicit)) as before,
        slopifc.open_for_edit_bytes(_model(right, explicit=explicit)) as after,
        before.acquire_view("current") as lv,
        after.acquire_view("current") as rv,
        slopifc.compare(lv, rv, categories=["properties"]) as report,
    ):
        return report.summary["units"], report.page("entries")["rows"]


def _assert_both_orders(left, right, explicit, reason=None):
    for before, after in [(left, right), (right, left)]:
        units, entries = _compare(before, after, explicit=explicit)
        if reason is None:
            assert (units, entries) == ([], [])
            continue
        assert [unit["reason"] for unit in units] == ([] if explicit else [reason])
        assert [entry["kind"] for entry in entries] == ["unit_mismatch"] * (1 if explicit else 2)
        assert all(entry["detail"].startswith(f"THERMODYNAMICTEMPERATUREUNIT {reason}") for entry in entries)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_partial_offset_cancellation(explicit):
    direct = _conversion("1.", "-0.15", _si("KELVIN", 23))
    celsius = _si("DEGREE_CELSIUS", 23)
    _assert_both_orders(direct, _conversion("1.", "273.", celsius), explicit)
    _assert_both_orders(direct, _conversion("1.", "273.00000000000006", celsius), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_complete_offset_cancellation(explicit):
    milli = _si("KELVIN", prefix=".MILLI.")
    celsius = _si("DEGREE_CELSIUS", 23)
    _assert_both_orders(milli, _conversion("0.001", "273150.", celsius), explicit)
    milli_celsius = _si("DEGREE_CELSIUS", 23, prefix=".MILLI.")
    _assert_both_orders(milli, _conversion("1.", "273150.", milli_celsius), explicit)
    _assert_both_orders(milli, _conversion("0.001", "273150.00000000006", celsius), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_nested_cancellation_preserves_tiny_outer_shift(explicit):
    # 0.1 * 0.01 * 273150 cancels the Celsius base before the final shift.
    base = _conversion("0.1", "0.", _si("DEGREE_CELSIUS", 29), 26)
    inner = _conversion("0.01", "273150.", base, 23)
    nested = _conversion("1.", "1.E-17", inner)
    direct = _conversion("0.001", "1.E-17", _si("KELVIN", 23))
    _assert_both_orders(direct, nested, explicit)
    _assert_both_orders(_si("KELVIN", prefix=".MILLI."), nested, explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_nested_partial_cancellation(explicit):
    inner = _conversion("1.", "273.", _si("DEGREE_CELSIUS", 26), 23)
    _assert_both_orders(_si("KELVIN"), _conversion("1.", "0.15", inner), explicit)
    _assert_both_orders(_si("KELVIN"), _conversion("1.", "0.15000000000000002", inner), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_lost_offset_contribution_is_unresolved(explicit):
    kelvin = _si("KELVIN", 23)
    celsius = _si("DEGREE_CELSIUS", 23)
    huge = _conversion("1.", "1.E20", kelvin)
    _assert_both_orders(huge, _conversion("1.", "1.E20", celsius), explicit, "unresolved")
    _assert_both_orders(_si("DEGREE_CELSIUS"), _conversion("1.", "1.E-20", celsius), explicit, "unresolved")
    tiny = _conversion("1.", "-1.E-20", _si("KELVIN", 26), 23)
    _assert_both_orders(_conversion("1.", "1.", kelvin), _conversion("1.", "1.", tiny), explicit, "unresolved")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_celsius_offset_direction(explicit):
    celsius = _si("DEGREE_CELSIUS")
    kelvin = _si("KELVIN", 23)
    assert _compare(celsius, _conversion("1.", "-273.15", kelvin), explicit=explicit) == ([], [])

    units, entries = _compare(celsius, _conversion("1.", "273.15", kelvin), explicit=explicit)
    assert [unit["reason"] for unit in units] == ([] if explicit else ["different"])
    assert [entry["kind"] for entry in entries] == ["unit_mismatch"] * (1 if explicit else 2)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_fahrenheit_from_kelvin_or_celsius(explicit):
    # IFC's F = 1.8 K - 459.67 and F = 1.8 C + 32 differ by one rounding step in SI.
    factor = "0.5555555555555556"
    direct = _conversion(factor, "-459.67", _si("KELVIN", 23))
    via_celsius = _conversion(factor, "32.", _si("DEGREE_CELSIUS", 23))
    _assert_both_orders(direct, via_celsius, explicit)
    changed = _conversion(factor, "32.0000000001", _si("DEGREE_CELSIUS", 23))
    _assert_both_orders(direct, changed, explicit, "different")


def test_nested_offsets_use_the_composed_scale():
    # Inner maps x to 2x + 12 K, outer maps y to 3(y - 4) in the inner unit.
    inner = _conversion("2.", "-6.", _si("KELVIN", 26), 23)
    nested = _conversion("3.", "4.", inner)
    direct = _conversion("6.", "2.", _si("KELVIN", 23))
    assert _compare(nested, direct) == ([], [])
    # Same SI offset (-12 K), different scale.
    units, _ = _compare(nested, _conversion("3.", "4.", _si("KELVIN", 23)))
    assert units[0]["reason"] == "different"


def test_small_offset_is_distinct_from_zero():
    units, _ = _compare(_si("KELVIN"), _conversion("1.", "1.E-20", _si("KELVIN", 23)))
    assert units[0]["reason"] == "different"


@pytest.mark.parametrize(
    "unit",
    [
        _conversion("1.E308", "2.", _si("KELVIN", 23)),  # offset overflow
        _conversion("1.E-200", "1.E-200", _si("KELVIN", 23)),
        _conversion("1.", "1.E-20", _si("DEGREE_CELSIUS", 23)),
        _conversion("1.E200", "0.", _conversion("1.E200", "0.", _si("KELVIN", 26), 23)),
        _conversion("1.E-200", "0.", _conversion("1.E-200", "0.", _si("KELVIN", 26), 23)),
    ],
    ids=["offset-overflow", "offset-underflow", "lost-shift", "scale-overflow", "scale-underflow"],
)
def test_unrepresentable_conversion_is_unresolved(unit):
    units, _ = _compare(_si("KELVIN"), unit)
    assert units[0]["reason"] == "unresolved"
