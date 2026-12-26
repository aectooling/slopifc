"""Public comparison of IFC4 temperature units with affine conversions."""

import re
from decimal import Decimal
from itertools import permutations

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


def _conversion(factor: str, offset: str | None, base: str, number: int = 20) -> str:
    kind = "IFCCONVERSIONBASEDUNIT" if offset is None else "IFCCONVERSIONBASEDUNITWITHOFFSET"
    shift = "" if offset is None else f",{offset}"
    return f"""{base}
#{number + 1}=IFCDIMENSIONALEXPONENTS(0,0,0,0,1,0,0);
#{number + 2}=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE({factor}),#{number + 3});
#{number}={kind}(#{number + 1},.THERMODYNAMICTEMPERATUREUNIT.,'Custom',#{number + 2}{shift});"""


def _compare_models(left: bytes, right: bytes):
    with (
        slopifc.open_for_edit_bytes(left) as before,
        slopifc.open_for_edit_bytes(right) as after,
        before.acquire_view("current") as lv,
        after.acquire_view("current") as rv,
        slopifc.compare(lv, rv, categories=["properties"]) as report,
        slopifc.compare(lv, rv, categories=["properties"], fast_path_off=True) as full,
    ):
        assert report.content_summary_bytes == full.content_summary_bytes
        assert report.page("entries") == full.page("entries")
        return report.summary["units"], report.page("entries")["rows"]


def _compare(left: str, right: str, *, explicit: bool = False):
    return _compare_models(_model(left, explicit=explicit), _model(right, explicit=explicit))


def _assert_unit_edit(before, after, entries, explicit):
    # Put both declarations in one model and change only the unit reference.
    other = re.sub(r"#(\d+)", lambda m: f"#{int(m[1]) + 100}", after)
    with slopifc.open_for_edit_bytes(_model(f"{before}\n{other}", explicit=explicit)) as model:
        unit = slopifc.Ref(120)
        model.commit([(8, 3, unit)] if explicit else [(3, 0, [slopifc.Ref(5), unit])])
        with (
            model.compare(categories=["properties"]) as fast,
            model.compare(categories=["properties"], fast_path_off=True) as full,
        ):
            if explicit:
                assert fast.fast_path
            assert fast.content_summary_bytes == full.content_summary_bytes
            assert fast.page("entries") == full.page("entries")
            assert [e["detail"] for e in fast.page("entries")["rows"]] == [e["detail"] for e in entries]


def _assert_both_orders(left, right, explicit, reason=None):
    for before, after in [(left, right), (right, left)]:
        units, entries = _compare(before, after, explicit=explicit)
        _assert_unit_edit(before, after, entries, explicit)
        if reason is None:
            assert (units, entries) == ([], [])
            continue
        assert [unit["reason"] for unit in units] == ([] if explicit else [reason])
        assert [entry["kind"] for entry in entries] == ["unit_mismatch"] * (1 if explicit else 2)
        assert all(entry["detail"].startswith(f"THERMODYNAMICTEMPERATUREUNIT {reason}") for entry in entries)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_unit_digits_survive_equal_float_evidence(explicit):
    base = _conversion("1.", "-1.E16", _si("KELVIN", 26), 23)
    zero = _conversion("1.", "10000000000000000.", base)
    _assert_both_orders(zero, _conversion("1.", "10000000000000001.", base), explicit, "different")
    _assert_both_orders(zero, _conversion("1.0000000000000001", "1.E16", base), explicit, "different")
    _assert_both_orders(zero, _conversion("10.E-1", "+1.E16", base), explicit)

    # A scale-only component also contributes to an outer shift.
    kelvin = _si("KELVIN", 26)
    plain = _conversion("1.", "1.", _conversion("1.", None, kelvin, 23))
    precise = _conversion("1.", "1.", _conversion("1.0000000000000001", None, kelvin, 23))
    _assert_both_orders(plain, precise, explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_unresolved_unit_evidence_keeps_decimal_digits(explicit):
    celsius = _si("DEGREE_CELSIUS", 23)
    lost = _conversion("1.", "1.E20", celsius)
    _assert_both_orders(lost, _conversion("1.", "100000000000000000001.", celsius), explicit, "unresolved")
    _assert_both_orders(lost, _conversion("1.0000000000000001", "1.E20", celsius), explicit, "unresolved")
    _assert_both_orders(lost, _conversion("+10.00E-1", "100.E18", celsius), explicit)
    wide = "1." + "9" * 50
    _assert_both_orders(_conversion("1.", wide, celsius), _conversion("1.", wide + "1", celsius), explicit, "unresolved")
    _assert_both_orders(_conversion("1.", wide, celsius), _conversion("1.", wide + "00E0", celsius), explicit)


def test_explicit_unit_mismatch_is_independent_of_neighboring_property():
    def model(offset, note):
        unit = _conversion("1.", offset, _si("DEGREE_CELSIUS", 23))
        extra = f"#11=IFCPROPERTYSINGLEVALUE('Note',$,IFCLABEL('{note}'),$);"
        return _model(f"{unit}\n{extra}", explicit=True).replace(b"(#8));", b"(#8,#11));")

    original = model("273.15", "x")
    # Ordinary property values retain their usual binary64 comparison.
    assert _compare_models(original, original.replace(b"(300.)", b"(300.00000000000001)")) == ([], [])
    for note in ("x", "y"):
        changed = model("273.14999999999998", note)
        for left, right in [(original, changed), (changed, original)]:
            _, entries = _compare_models(left, right)
            kinds = ["unit_mismatch"] if note == "x" else ["property_changed", "unit_mismatch"]
            assert [e["kind"] for e in entries] == kinds
            assert entries[-1]["detail"] == "THERMODYNAMICTEMPERATUREUNIT different"


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_partial_offset_cancellation(explicit):
    direct = _conversion("1.", "-0.15", _si("KELVIN", 23))
    celsius = _si("DEGREE_CELSIUS", 23)
    _assert_both_orders(direct, _conversion("1.", "273.", celsius), explicit)
    _assert_both_orders(direct, _conversion("1.", "273.00000000000006", celsius), explicit, "different")
    # The implied ratio rounds to one, but the decimal offsets differ.
    hundred = _conversion("1.", "-100.", _si("KELVIN", 23))
    _assert_both_orders(hundred, _conversion("1.", "173.15000000000001", celsius), explicit, "different")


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
def test_large_offset_preserves_representable_difference(explicit):
    kelvin = _si("KELVIN", 23)
    large = _conversion("1.", "2.E18", kelvin)
    # The Celsius contribution still changes the reported offset by one f64 step.
    _assert_both_orders(large, _conversion("1.", "2.E18", _si("DEGREE_CELSIUS", 23)), explicit, "different")
    _assert_both_orders(large, _conversion("1.", "2000000000000000256.", kelvin), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_exact_product_remainder(explicit):
    # 1 - (1 + x)(1 - x) = x², even after cancelling much larger shifts.
    factor = "1.0000000001"
    one = _conversion("1.", "-1.", _si("KELVIN", 26), 23)
    tiny = _conversion("1.", "-1.E-20", _si("KELVIN", 26), 23)
    direct = _conversion(factor, "0.", tiny)
    _assert_both_orders(_conversion(factor, "0.9999999999", one), direct, explicit)

    large = _conversion("1.", "-1.E13", _si("KELVIN", 29), 26)
    residual = _conversion("1.", "9999999999999.", large, 23)
    nested = _conversion(factor, "0.9999999999", residual)
    _assert_both_orders(nested, direct, explicit)
    _assert_both_orders(nested, _conversion(factor, "0.", _si("KELVIN", 23)), explicit, "different")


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
    for offset in ("32.0000000001", "32.00000000000001"):
        _assert_both_orders(direct, _conversion(factor, offset, _si("DEGREE_CELSIUS", 23)), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_reciprocal_uses_the_composed_scale(explicit):
    factor = "0.5555555555555556"
    direct = _conversion(factor, "-459.67", _si("KELVIN", 23))
    for prefix, multiplier in [
        (".MILLI.", "555.5555555555556"),
        (".CENTI.", "55.55555555555556"),
        (".KILO.", "0.0005555555555555556"),
    ]:
        kelvin = _si("KELVIN", 23, prefix=prefix)
        _assert_both_orders(direct, _conversion(multiplier, "-459.67", kelvin), explicit)
        _assert_both_orders(direct, _conversion(multiplier + "1", "-459.67", kelvin), explicit, "different")

    # Neither the order of factors nor a zero shift changes their product.
    for inner, outer in [("0.5", "1.1111111111111112"), ("1.1111111111111112", "0.5")]:
        for shift in (None, "-0."):
            half = _conversion(inner, shift, _si("KELVIN", 26), 23)
            _assert_both_orders(direct, _conversion(outer, "-459.67", half), explicit)
    half_c = _conversion("0.5", "0.", _si("DEGREE_CELSIUS", 26), 23)
    _assert_both_orders(direct, _conversion("1.1111111111111112", "32.", half_c), explicit)
    _assert_both_orders(direct, _conversion("1.1111111111111112", "32.000000000000001", half_c), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_reciprocal_spans_offset_conversions(explicit):
    factor = "0.5555555555555556"
    direct = _conversion(factor, "-459.67", _si("KELVIN", 23))

    # Both chains have a scale of 0.5 K per degree. Restore absolute zero
    # or the Celsius origin before completing the same Fahrenheit scale.
    for first, second, final in [("-546.3", "546.3", "-459.67"), ("-600.", "53.7", "32.")]:
        half = _conversion("0.5", first, _si("KELVIN", 29), 26)
        restored = _conversion("1.", second, half, 23)
        split = _conversion("1.1111111111111112", final, restored)
        _assert_both_orders(direct, split, explicit)
        near = _conversion("1.11111111111111121", final, restored)
        _assert_both_orders(direct, near, explicit, "different")

    # The first two shifts leave 4/3 K at the origin and a scale of
    # (1.5 / 3) K. The last shift accounts for those 4/3 K as 2.4 F.
    third = _conversion("0.3333333333333333", "-1.", _si("KELVIN", 29), 26)
    half = _conversion("1.5", "-2.", third, 23)
    _assert_both_orders(direct, _conversion("1.1111111111111112", "-457.27", half), explicit)
    _assert_both_orders(direct, _conversion("1.1111111111111112", "-457.27000000000001", half), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_split_reciprocal_carries_local_translations(explicit):
    # 1.111... * (x + 1) composed with 0.5 * (y - 2) has zero net
    # translation. Recognizing the scale must affect both terms equally.
    for name in ("KELVIN", "DEGREE_CELSIUS"):
        first = _conversion("1.1111111111111112", "-1.", _si(name, 26), 23)
        direct = _conversion("0.5555555555555556", None, _si(name, 23))
        _assert_both_orders(direct, _conversion("0.5", "2.", first), explicit)
        _assert_both_orders(direct, _conversion("0.5", "2.00000000000000001", first), explicit, "different")

    first = _conversion("1.1111111111111112", "-1.", _si("KELVIN", 26), 23)
    tiny = _conversion("0.5555555555555556", "1.E-17", _si("KELVIN", 23))
    _assert_both_orders(tiny, _conversion("0.5", "2.00000000000000001", first), explicit)

    # Completing the scale without a shift still carries the same origin
    # into the next conversion.
    first = _conversion("1.1111111111111112", "-1.", _si("KELVIN", 29), 26)
    split = _conversion("0.5", None, first, 23)
    direct = _conversion("0.5555555555555556", "-2.", _si("KELVIN", 26), 23)
    _assert_both_orders(_conversion("7.", "3.", split), _conversion("7.", "3.", direct), explicit)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_reciprocal_after_rescaling_and_cancellation(explicit):
    # Restore half-kelvin from 0.9/1.8 or 2.25/4.5, cancelling a shift
    # of 1 K. Split the next scale across two factors and shift again.
    factor = "0.5555555555555556"
    direct = _conversion(factor, "-1.8", _si("KELVIN", 26), 23)
    zero = _conversion("2.", "0.9", direct)
    tiny = _conversion("2.", "0.90000000000000001", direct)
    for multiplier, offset, restore in [(factor, "-1.8", "0.9"), ("0.2222222222222222", "-4.5", "2.25")]:
        first = _conversion(multiplier, offset, _si("KELVIN", 35), 32)
        half = _conversion(restore, "2.", first, 29)
        quarter = _conversion("0.5", None, half, 26)
        shifted = _conversion("2.2222222222222224", "-1.8", quarter, 23)
        residual = _conversion("2.", "0.90000000000000001", shifted)
        _assert_both_orders(zero, _conversion("2.", "0.9", shifted), explicit)
        _assert_both_orders(tiny, residual, explicit)
        _assert_both_orders(zero, residual, explicit, "different")

    # Two successive reciprocal factors give 1/3.24. The second shift
    # must cancel 1 K exactly, even though its digits share factors with 1.8.
    twice = _conversion(factor, "3.24", direct)
    scale_only = _conversion(factor, None, _conversion(factor, None, _si("KELVIN", 26), 23))
    _assert_both_orders(scale_only, twice, explicit)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_reciprocal_after_an_earlier_shift(explicit):
    factor = "0.5555555555555556"
    first = _conversion(factor, "16.", _si("DEGREE_CELSIUS", 26), 23)
    direct = _conversion(factor, "9.", first)
    base = _conversion(factor, "16.", _si("DEGREE_CELSIUS", 29), 26)
    split = _conversion("1.1111111111111112", "0.", base, 23)
    _assert_both_orders(direct, _conversion("0.5", "9.", split), explicit)
    _assert_both_orders(direct, _conversion("0.5", "9.000000000000001", split), explicit, "different")

    # Shift in a unit 1000 times as large and restore the scale afterwards.
    large = _conversion("555.5555555555556", "0.009", base, 23)
    _assert_both_orders(direct, _conversion("0.001", None, large), explicit)

    # Two earlier shifts restore kelvin with a scale of 3/3. Its numerator
    # must not change whether the next factor is a rounded reciprocal.
    third = _conversion("0.3333333333333333", "3.", _si("KELVIN", 29), 26)
    restored = _conversion("3.", "-1.", third, 23)
    fahrenheit = _conversion(factor, "-459.67", _si("KELVIN", 23))
    _assert_both_orders(fahrenheit, _conversion(factor, "-459.67", restored), explicit)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_reciprocal_composes_through_splits_and_rescaling(explicit):
    factor = "0.5555555555555556"
    direct = _conversion(factor, "-459.67", _si("KELVIN", 23))
    celsius = _si("DEGREE_CELSIUS", 26)
    first = _conversion(factor, "16.", celsius, 23)
    split = _conversion("1.", "16.", first)
    _assert_both_orders(direct, split, explicit)
    half = _conversion("0.2777777777777778", None, celsius, 23)
    _assert_both_orders(direct, _conversion("2.", "32.", half), explicit)
    _assert_both_orders(split, _conversion(factor, "32.", _si("DEGREE_CELSIUS", 23)), explicit)
    _assert_both_orders(direct, _conversion("1.", "16.000000000000001", first), explicit, "different")

    kelvin_f = _conversion(factor, "-459.67", _si("KELVIN", 26), 23)
    celsius_f = _conversion(factor, "32.", celsius, 23)
    _assert_both_orders(_conversion("7.", "-3.", kelvin_f), _conversion("7.", "-3.", celsius_f), explicit)
    _assert_both_orders(_conversion("2.", None, kelvin_f), _conversion("2.", "8.", first), explicit)

    rankine = _conversion(factor, None, _si("KELVIN", 23))
    from_c = _conversion("1.", "459.67", celsius_f)
    from_k = _conversion("1.", "459.67", kelvin_f)
    _assert_both_orders(from_k, from_c, explicit)
    _assert_both_orders(rankine, from_c, explicit)
    _assert_both_orders(rankine, _conversion("1.", "459.67000000000001", celsius_f), explicit, "different")

    # A real shift after cancellation must survive, even far below one ulp of the original base.
    inner = _conversion(factor, "32.", _si("DEGREE_CELSIUS", 29), 26)
    zero = _conversion("1.", "459.67", inner, 23)
    for offset in ("1.E-25", "1.E-100"):
        tiny = _conversion("1.", offset, zero)
        _assert_both_orders(_conversion(factor, offset, _si("KELVIN", 23)), tiny, explicit)
        _assert_both_orders(rankine, tiny, explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_rankine_composes_identically_after_offset_cancellation(explicit):
    factor = "0.5555555555555556"
    rankine = _conversion(factor, None, _si("KELVIN", 26), 23)
    fahrenheit = _conversion(factor, "-459.67", _si("KELVIN", 29), 26)
    restored = _conversion("1.", "459.67", fahrenheit, 23)
    from_celsius = _conversion(factor, "32.", _si("DEGREE_CELSIUS", 29), 26)
    via_celsius = _conversion("1.", "459.67", from_celsius, 23)
    for multiplier, offset in [("7.", "3."), ("1.8", "-273.15"), (factor, "3.24")]:
        direct = _conversion(multiplier, offset, rankine)
        _assert_both_orders(direct, _conversion(multiplier, offset, restored), explicit)
        _assert_both_orders(direct, _conversion(multiplier, offset, via_celsius), explicit)

    celsius = _si("DEGREE_CELSIUS")
    _assert_both_orders(celsius, _conversion("1.8", "-273.15", rankine), explicit)
    _assert_both_orders(celsius, _conversion("1.8", "-273.15000000000001", rankine), explicit, "different")

    # Both paths now span two Rankine degrees. The intermediate product
    # has a short spelling of its own, but the next shift uses both factors.
    first = _conversion(factor, None, _si("KELVIN", 29), 26)
    double = _conversion("2.", None, first, 23)
    shifted = _conversion(factor, "-2.", _si("KELVIN", 29), 26)
    cancelled = _conversion("2.", "1.", shifted, 23)
    _assert_both_orders(_conversion("7.", "3.", double), _conversion("7.", "3.", cancelled), explicit)
    _assert_both_orders(celsius, _conversion("0.9", "-273.15", double), explicit)


def _kelvin_chain(*steps):
    number = 20 + 3 * len(steps)
    base = _si("KELVIN", number)
    for factor, offset in steps:
        number -= 3
        base = _conversion(factor, offset, base, number)
    return base


def _scaled_shift(factors, offset, origin=None):
    steps = [("1.", origin)] if origin is not None else []
    steps.extend((factor, None) for factor in factors[:-1])
    return _kelvin_chain(*steps, (factors[-1], offset))


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_factor_order_before_common_shift(explicit):
    rankine = "0.5555555555555556"
    celsius = _si("DEGREE_CELSIUS")
    for factors in permutations((rankine, "1.8")):
        for chain in (factors, (*factors, "1.")):
            unit = _scaled_shift(chain, "-273.15")
            _assert_both_orders(celsius, unit, explicit)
            _assert_both_orders(unit, _scaled_shift(chain, "-273.15000000000001"), explicit, "different")
        _assert_both_orders(_scaled_shift(factors, "1.E-100"), _scaled_shift(("1.",), "1.E-100"), explicit)

    # The reciprocal itself can be split, even with another factor
    # between its two parts. The same origin must be restored in all orders.
    for factors in permutations(("0.5", "1.1111111111111112", "1.8")):
        _assert_both_orders(_si("KELVIN"), _scaled_shift(factors, "273.15", "-273.15"), explicit)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_exact_identity_factors_do_not_change_a_shift(explicit):
    # Half of this scale looks like a rounded reciprocal. The half and
    # double together must leave the declared scale and all its digits alone.
    scale = "1.1111111111111112"
    direct = _scaled_shift((scale,), "125.")
    for factors in permutations(("0.5", "2.", scale)):
        _assert_both_orders(direct, _scaled_shift(factors, "125."), explicit)
        _assert_both_orders(direct, _scaled_shift(factors, "125.00000000000001"), explicit, "different")

    # A unit product need not be a pair, or adjacent in the declaration.
    origin = "-273.15"
    direct = _scaled_shift((scale,), "125.", origin)
    grouped = ("0.5", scale, "0.25", "8.")
    _assert_both_orders(direct, _scaled_shift(grouped, "125.", origin), explicit)
    _assert_both_orders(direct, _scaled_shift(grouped, "125.00000000000001", origin), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_opposite_translations_use_one_effective_scale(explicit):
    factor, third = "0.5555555555555556", "0.3333333333333333"

    def unit(origin, *shifts):
        return _kelvin_chain((factor, origin), (third, None), *shifts)

    # The declared product of a rounded third and three is just below
    # one. Switching to the recovered ratio mid-pair can erase a whole degree.
    for origin, changed in [("-450.", "-451."), ("-459.67", "-460.67")]:
        plain = unit(origin, ("3.", None))
        different = unit(changed, ("3.", None))
        for tail in [(("1.", "-1.E16"),), (("2.", None), ("0.5", "-1.E16"))]:
            cancelled = unit(origin, ("3.", "1.E16"), *tail)
            _assert_both_orders(cancelled, plain, explicit)
            _assert_both_orders(cancelled, different, explicit, "different")

    direct = unit("-459.67", ("3.", "3."))
    split = unit("-459.67", ("3.", "1."), ("1.", "2."))
    _assert_both_orders(split, direct, explicit)
    _assert_both_orders(split, unit("-459.67", ("3.", "3.0000000000000001")), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_cancelled_translations_leave_factors_for_later_shifts(explicit):
    # The third and the final multiplier still form a single product
    # after the intervening translations cancel at a nonzero origin.
    first = _conversion("0.5555555555555556", "-459.67", _si("KELVIN", 32), 29)
    third = "0.3333333333333333"
    plain = _conversion(third, None, first, 26)
    shifted = _conversion(third, "-6.", first, 26)
    for multiplier, opposite in [("1.", "6."), ("2.", "3.")]:
        direct = _conversion("3.", "3.", _conversion(multiplier, None, plain, 23))
        cancelled = _conversion(multiplier, opposite, shifted, 23)
        _assert_both_orders(direct, _conversion("3.", "3.", cancelled), explicit)
        _assert_both_orders(direct, _conversion("3.", "3.000000000000001", cancelled), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_split_shifts_leave_the_same_scale_for_later_conversions(explicit):
    factor, third = "0.5555555555555556", "0.3333333333333333"
    for origin, changed in [("-450.", "-451."), ("-459.67", "-460.67")]:
        for outer in [("3.", "1."), ("3.", "1.E16")]:
            direct = _kelvin_chain((factor, origin), (third, None), outer)
            for shifts in permutations(("-3.", "1.", "2.")):
                split = [(third, shifts[0]), ("1.", shifts[1]), ("1.", shifts[2])]
                _assert_both_orders(direct, _kelvin_chain((factor, origin), *split, outer), explicit)
                _assert_both_orders(direct, _kelvin_chain((factor, changed), *split, outer), explicit, "different")

    # Splitting 6 into 5 + 1 still cancels -3 across a change of scale.
    start = ("1.1111111111111112", "-3.")
    direct = _kelvin_chain(start, ("0.5", "6."), ("2.", "1.25E16"))
    split = [start, ("0.5", "5."), ("1.", "1.")]
    _assert_both_orders(direct, _kelvin_chain(*split, ("2.", "1.25E16")), explicit)
    _assert_both_orders(direct, _kelvin_chain(*split, ("2.", "12500000000000001.")), explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
@pytest.mark.parametrize("shift", [None, "1.", "4.05E16"])
def test_redistributed_half_shift_preserves_the_next_reciprocal(explicit, shift):
    factor, double = "0.5555555555555556", "1.1111111111111112"
    tail = [] if shift is None else [(double, shift)]
    # 448.2 + 0.5 * 3.6 = 450. Dropping the 3.6 changes the origin by
    # one kelvin, even when the common final shift subtracts 1.25E16 K.
    split = _kelvin_chain((factor, "-448.2"), ("0.5", "-3.6"), *tail)
    folded = _kelvin_chain((factor, "-450."), ("0.5", "0."), *tail)
    changed = _kelvin_chain((factor, "-448.2"), ("0.5", "0."), *tail)
    _assert_both_orders(split, folded, explicit)
    _assert_both_orders(split, changed, explicit, "different")
    _assert_both_orders(folded, changed, explicit, "different")
    if shift is not None:
        # The second reciprocal is itself split across the half and double.
        direct = _kelvin_chain((factor, "-450."), (factor, shift))
        _assert_both_orders(split, direct, explicit)
    if shift == "1.":
        # The last two shifts cancel only with the rounded spelling of
        # double. Discarding that pair before normalization loses a residual.
        near = _kelvin_chain((factor, "-449.4444444444444444"), ("0.5", "-" + double), *tail)
        _assert_both_orders(near, folded, explicit)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_weighted_shift_splits_with_a_common_suffix(explicit):
    factor, double, third = "0.5555555555555556", "1.1111111111111112", "0.3333333333333333"
    for first, middle, last in [
        (factor, "0.5", double),
        (double, "0.5", "7."),
        (third, "2.", third),
        (double, "0.9", factor),
        ("0.5", "7.", double),
    ]:
        for sign in (-1, 1):
            # Move all or part of six degrees through the middle factor.
            # Include an overshoot and a split across inverse scale changes.
            tail = (last, f"{sign}.")
            direct = _kelvin_chain((first, None), (middle, f"{6 * sign}."), tail)
            for moved in (2, 6, 8):
                earlier = format(Decimal(middle) * moved * sign, ".1f")
                later = (6 - moved) * sign
                split = [(first, earlier), (middle, f"{later}.")]
                _assert_both_orders(direct, _kelvin_chain(*split, tail), explicit)
                repeated = [(first, earlier), (middle, f"{later - 1}."), ("2.", "1."), ("0.5", "-1.")]
                _assert_both_orders(direct, _kelvin_chain(*repeated, tail), explicit)
                changed = _kelvin_chain(*split, ("1.", "0.01"), tail)
                _assert_both_orders(direct, changed, explicit, "different")

    # A trailing scale-only step can complete a reciprocal too.
    _assert_both_orders(
        _kelvin_chain((double, "-1."), ("0.5", None)),
        _kelvin_chain((factor, "-2.")),
        explicit,
    )


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_cancellation_across_nonterminating_inverses(explicit):
    third = ("0.3333333333333333", None)
    for origin in [[], [("0.5555555555555556", "-459.67")]]:
        for factor, first, last in [("3.", "-6.", "2."), ("3.", "-3.E16", "1.E16"), ("7.", "-7.E16", "1.E16")]:
            # Both terms share the same scale s. Their sum is zero for
            # any interpretation of s, even when 1 / factor repeats.
            plain = [*origin, third, ("3.", None), (factor, None)]
            cancelled = _kelvin_chain(*origin, third, ("3.", first), (factor, last))
            _assert_both_orders(cancelled, _kelvin_chain(*plain), explicit)
            _assert_both_orders(cancelled, _kelvin_chain(*plain, ("1.", "1.")), explicit, "different")
            if last == "1.E16":
                # The nearest integer on either side must survive even
                # though all three offsets round to the same binary64.
                for near, residual in [("9999999999999999.", "-1."), ("10000000000000001.", "1.")]:
                    shifted = _kelvin_chain(*origin, third, ("3.", first), (factor, near))
                    _assert_both_orders(shifted, _kelvin_chain(*plain, ("1.", residual)), explicit)
                    _assert_both_orders(shifted, cancelled, explicit, "different")

        # Here the residual is exact only in the earlier unit. In
        # particular, 10^16 - 3 * 3333333333333333 is one, not zero.
        for factor, outer, residual in [("3.", "3333333333333333.", "-1."), ("7.", "1428571428571428.", "-4.")]:
            shifted = _kelvin_chain(*origin, third, ("3.", "-1.E16"), (factor, outer))
            folded = _kelvin_chain(*origin, third, ("3.", residual), (factor, None))
            zero = _kelvin_chain(*origin, third, ("3.", None), (factor, None))
            _assert_both_orders(shifted, folded, explicit)
            _assert_both_orders(shifted, zero, explicit, "different")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_nested_weighted_cancellation_at_depth_limit(explicit):
    origin = ("0.5555555555555556", "-450.")
    third = "0.3333333333333333"
    # -21 + 3 * (-14 + 7 * (1 + 1) + 7 * 1) = 0. The inner
    # cancellation and the inserted identity must leave all factors intact.
    direct = _kelvin_chain(origin, (third, None), ("3.", None), ("7.", None), ("3.", "1."))
    steps = [origin, (third, "-21."), ("3.", "-14."), ("7.", "1."), ("0.5", None), ("2.", "1.")]
    _assert_both_orders(direct, _kelvin_chain(*steps, ("1.", "1."), ("3.", "1.")), explicit)
    residual = _kelvin_chain(*steps, ("1.", "1.0000000000000001"), ("3.", "1."))
    _assert_both_orders(direct, residual, explicit, "different")

    # No pair cancels on its own in -3 + 3 * (-6 + 7 * 1).
    start = [origin, (third, None)]
    plain = _kelvin_chain(*start, ("3.", None), ("3.", None), ("7.", None))
    combined = _kelvin_chain(*start, ("3.", "-3."), ("3.", "-6."), ("7.", "1."))
    _assert_both_orders(plain, combined, explicit)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_cancellation_preserves_intermediate_scale_and_validation(explicit):
    # The shifted third still restores 3/3 before the Fahrenheit conversion
    # if both offsets are split into several declarations.
    fahrenheit = ("0.5555555555555556", "-459.67")
    split = [("0.3333333333333333", "-2."), ("1.", "-1."), ("3.", "0.75"), ("1.", "0.25")]
    _assert_both_orders(_kelvin_chain(fahrenheit), _kelvin_chain(*split, fahrenheit), explicit)
    delayed = [("0.3333333333333333", None), ("1.", "-3."), ("3.", "1.")]
    _assert_both_orders(_kelvin_chain(fahrenheit), _kelvin_chain(*delayed, fahrenheit), explicit)

    # Two separate pairs close at their own scales. Neither restores a
    # shifted third across the multiplication by three.
    plain = _kelvin_chain(("0.3333333333333333", None), ("3.", None), fahrenheit)
    pairs = [("0.3333333333333333", "-3."), ("1.", "3."), ("3.", "1."), ("1.", "-1.")]
    _assert_both_orders(plain, _kelvin_chain(*pairs, fahrenheit), explicit)

    # Neither a lost shift nor a lost origin is repaired by its opposite.
    origin = ("1.", "-273.15")
    for shift in ("1.E-20", "1.E20"):
        invalid = _kelvin_chain(origin, ("1.", shift), ("1.", "-" + shift))
        _assert_both_orders(_kelvin_chain(origin), invalid, explicit, "unresolved")


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_declared_product_at_nonzero_origin(explicit):
    third = "0.3333333333333333"
    for factor, literal, shift, prefix, one_kelvin in [
        ("3.", "0.9999999999999999", "1.E16", "$", "-1."),
        ("0.003", "0.0009999999999999999", "1.E19", ".MILLI.", "-1000."),
    ]:
        # 10^16 - 0.9999999999999999 * 10^16 = 1 K.
        zero = _si("KELVIN", prefix=prefix)
        one = _conversion("1.", one_kelvin, _si("KELVIN", 23, prefix=prefix))
        direct = _scaled_shift((literal,), shift, "-1.E16")
        _assert_both_orders(one, direct, explicit)
        for factors in permutations((third, factor)):
            split = _scaled_shift(factors, shift, "-1.E16")
            _assert_both_orders(split, direct, explicit)
            _assert_both_orders(split, zero, explicit, "different")
            _assert_both_orders(_scaled_shift(factors, shift), _scaled_shift((literal,), shift), explicit)

    # The complete decimal product also applies over a previously
    # recovered divisor. It is still distinct from an exact unit factor.
    base = _conversion("0.5555555555555556", "-459.67", _si("KELVIN", 26), 23)
    direct = _conversion("0.9999999999999999", "3.", base)
    _assert_both_orders(direct, _conversion("1.", "3.", base), explicit, "different")
    start = _conversion("0.5555555555555556", "-459.67", _si("KELVIN", 29), 26)
    for inner, outer in permutations((third, "3.")):
        split = _conversion(outer, "3.", _conversion(inner, None, start, 23))
        _assert_both_orders(split, direct, explicit)

    # Retain the decimal divisor of the first conversion. Expanding it
    # to an integer denominator can overflow the final shifted numerator.
    for inner, outer in permutations((third, "0.003")):
        steps = [("0.5555555555555556", "-459.67"), (inner, "-3.")]
        exact = _kelvin_chain(*steps, (outer, "3."))
        changed = _kelvin_chain(*steps, (outer, "3.0000000000000001"))
        _assert_both_orders(exact, changed, explicit, "different")

    # Recovering Rankine before or after the other factors must leave
    # the same decimal numerator over its divisor.
    rankine = "0.5555555555555556"
    literal = _scaled_shift((rankine, "0.9999999999999999"), "3.")
    for factors in permutations((rankine, third, "3.")):
        _assert_both_orders(literal, _scaled_shift(factors, "3."), explicit)
    for first, shift, remaining in [(rankine, "459.67", third), (third, "3.", rankine)]:
        shifted = _conversion(first, "-" + shift, _si("KELVIN", 32), 29)
        restored = _conversion("1.", shift, shifted, 26)
        split = _conversion("3.", "3.", _conversion(remaining, None, restored, 23))
        _assert_both_orders(literal, split, explicit)


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_rounded_reciprocal_requires_the_declared_digits(explicit):
    kelvin = _si("KELVIN", 23)
    one = _conversion("1.", "-1.", _si("KELVIN", 26), 23)
    direct = _conversion("0.3333333333333333", "-6.", kelvin)
    _assert_both_orders(direct, _conversion("0.3333333333333333", "-3.", one), explicit)
    _assert_both_orders(direct, _conversion("0.33333333333333331", "-3.", one), explicit, "different")

    # A zero offset must not turn an intermediate rounded third into 1/3.
    third = _conversion("0.3333333333333333", "0.", _si("KELVIN", 26), 23)
    product = _conversion("3.", "1.", third)
    _assert_both_orders(product, _conversion("0.9999999999999999", "1.", kelvin), explicit)
    _assert_both_orders(product, _conversion("1.", "1.", kelvin), explicit, "different")
    shifted_third = _conversion("0.3333333333333333", "-1.", _si("KELVIN", 29), 26)
    restored = _conversion("1.", "1.", shifted_third, 23)
    _assert_both_orders(product, _conversion("3.", "1.", restored), explicit)
    # Cancelling while rescaling also leaves the same declared product.
    shifted_third = _conversion("0.3333333333333333", "-3.", _si("KELVIN", 29), 26)
    restored = _conversion("3.", "1.", shifted_third, 23)
    _assert_both_orders(product, _conversion("1.", "1.", restored), explicit)

    # 3 * 1/9 is the same declared scale as 1/3.
    large = "30000000000000000000000000000000000001."
    ninth = _conversion("0.1111111111111111", None, _si("KELVIN", 26), 23)
    _assert_both_orders(_conversion("0.3333333333333333", large, kelvin), _conversion("3.", large, ninth), explicit)
    # Shift before rescaling so the denominators differ. Both numerators fit
    # in i128, but their cross products do not.
    shifted = _conversion("0.1111111111111111", "90000000000000000000000000000000000003.", _si("KELVIN", 26), 23)
    _assert_both_orders(_conversion("0.3333333333333333", large, kelvin), _conversion("3.", None, shifted), explicit)


def test_nested_offsets_use_the_composed_scale():
    # Inner maps x to 2x + 12 K, outer maps y to 3(y - 4) in the inner unit.
    inner = _conversion("2.", "-6.", _si("KELVIN", 26), 23)
    nested = _conversion("3.", "4.", inner)
    direct = _conversion("6.", "2.", _si("KELVIN", 23))
    assert _compare(nested, direct) == ([], [])
    # Same SI offset (-12 K), different scale.
    units, _ = _compare(nested, _conversion("3.", "4.", _si("KELVIN", 23)))
    assert units[0]["reason"] == "different"


@pytest.mark.parametrize("explicit", [False, True], ids=["project", "property"])
def test_scale_only_chain_keeps_subnormal_factor(explicit):
    # Rounding the first factor to f64 before multiplying would give 4.94...E-16.
    inner = _conversion("5.E-324", None, _si("KELVIN", 26), 23)
    direct = _conversion("5.E-16", None, _si("KELVIN", 23))
    _assert_both_orders(_conversion("1.E308", None, inner), direct, explicit)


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
        _conversion("1.", "1." + "9" * 60, _si("KELVIN", 23)),
        _conversion("1.00000000000000000001", "1.00000000000000000001", _si("KELVIN", 23)),
    ],
    ids=[
        "offset-overflow", "offset-underflow", "lost-shift", "scale-overflow", "scale-underflow",
        "coefficient-overflow", "product-overflow",
    ],
)
def test_unrepresentable_conversion_is_unresolved(unit):
    units, _ = _compare(_si("KELVIN"), unit)
    assert units[0]["reason"] == "unresolved"
