from pathlib import Path
import pytest
import slopifc
from slopifc.ids import compile_ids

DATA = Path(__file__).resolve().parents[3] / "testdata" / "ids"
XML = (DATA / "walls.ids").read_text()
SCHEMAS = ("IFC2X3", "IFC4", "IFC4X3_ADD2")


@pytest.mark.parametrize("schema", SCHEMAS)
def test_ids(schema):
    with slopifc.open_for_edit_bytes(
        (DATA / (schema + ".ifc.txt")).read_bytes()
    ) as model:
        report = model.run_ids(compile_ids(XML))
        assert report["verdict"] == "pass", report
        assert report["specifications"][0]["passedCount"] == 1
        failed = model.run_ids(
            XML.replace("3.2", "3200").replace("Concrete", "Timber"), max_failures=1
        )
        assert failed["totalFailures"] == 2 and failed["truncated"]
        assert failed["failures"][0]["expressId"] == "1"
        for name in ("work_budget", "memory_limit"):
            assert model.run_ids(XML, **{name: 0})["stop"] == name


def test_ids_version_is_metadata():
    xml = XML.replace("IFC2X3 IFC4 IFC4X3_ADD2", "IFC2X3")
    with slopifc.open_for_edit_bytes((DATA / "IFC4.ifc.txt").read_bytes()) as model:
        assert model.run_ids(xml)["specifications"][0]["status"] == "pass"
        assert model.run_ids(xml.replace("Concrete", "Timber"))["verdict"] == "fail"


def test_ids_pattern_alternatives_are_independent_of_other_restrictions():
    def restriction(first, second, length=7, choice="Wall 01"):
        return XML.replace(
            '<xs:pattern value="Wall [0-9]{2}"/>',
            f'<xs:enumeration value="{choice}"/><xs:pattern value="{first}"/>'
            f'<xs:length value="{length}"/><xs:pattern value="{second}"/>',
        )

    with slopifc.open_for_edit_bytes((DATA / "IFC4.ifc.txt").read_bytes()) as model:
        for first, second, verdict in [
            ("Wall.*", "Door [0-9]+", "pass"),
            ("Door.*", "Wall [0-9]+", "pass"),
            ("Door.*", "Panel [0-9]+", "fail"),
        ]:
            assert model.run_ids(restriction(first, second))["verdict"] == verdict
        assert (
            model.run_ids(restriction("Wall.*", ".*01", length=6))["verdict"] == "fail"
        )
        assert (
            model.run_ids(restriction("Wall.*", ".*01", choice="Roof"))["verdict"]
            == "fail"
        )


def test_ids_skips_expensive_patterns_once_their_group_is_decided():
    pattern = '<xs:pattern value="Wall [0-9]{2}"/>'
    with slopifc.open_for_edit_bytes((DATA / "IFC4.ifc.txt").read_bytes()) as model:
        for first, verdict in [
            ('<xs:enumeration value="Roof"/>', "fail"),
            ('<xs:pattern value="Wall.*"/>', "pass"),
            ('<xs:pattern value="Wall.*"/><xs:length value="6"/>', "fail"),
        ]:
            xml = XML.replace(pattern, first + pattern * 100)
            assert model.run_ids(xml, work_budget=5000)["verdict"] == verdict


@pytest.mark.parametrize(
    "actual,expected,verdict",
    [
        ("0.999998", "1.", "pass"),
        ("1.000002", "1.", "pass"),
        ("1.0000021", "1.", "fail"),
        ("-0.0000009000001", "0.0000001", "pass"),
        ("-1000001.000001", "-1000000.", "pass"),
        ("-1000001.0000015", "-1000000.", "fail"),
    ],
)
def test_ids_real_tolerance(actual, expected, verdict):
    source = (
        (DATA / "IFC4.ifc.txt")
        .read_text()
        .replace("IFCLENGTHMEASURE(3200.)", f"IFCREAL({actual})")
    )
    xml = XML.replace("IFCLENGTHMEASURE", "IFCREAL").replace("3.2", expected)
    with slopifc.open_for_edit_bytes(source.encode()) as model:
        assert model.run_ids(xml)["verdict"] == verdict


def test_ids_integer_values_require_integer_literals():
    source = (
        (DATA / "IFC4.ifc.txt")
        .read_text()
        .replace("IFCLENGTHMEASURE(3200.)", "IFCINTEGER(42)")
    )
    xml = XML.replace("IFCLENGTHMEASURE", "IFCINTEGER")
    with slopifc.open_for_edit_bytes(source.encode()) as model:
        assert model.run_ids(xml.replace("3.2", "42"))["verdict"] == "pass"
    for invalid in ("42.", "42.0", "42e0", "4_2"):
        with pytest.raises(ValueError, match="integer literal"):
            compile_ids(xml.replace("3.2", invalid))
    for variant in (
        xml.replace("<property ", '<property cardinality="prohibited" '),
        xml.replace("IFCWALL", "IFCWINDOW").replace('minOccurs="1"', 'minOccurs="0"'),
        xml.replace(
            "<simpleValue>3.2</simpleValue>",
            '<xs:restriction base="xs:integer"><xs:enumeration value="42"/>'
            '<xs:enumeration value="42.0"/></xs:restriction>',
        ),
    ):
        with pytest.raises(ValueError, match="integer literal"):
            compile_ids(variant)
    malformed = source.replace("IFCINTEGER(42)", "IFCINTEGER(42.0)")
    with slopifc.open_for_edit_bytes(malformed.encode()) as model:
        assert model.run_ids(xml.replace("3.2", "42"))["verdict"] == "fail"


def test_ids_integer_attribute_and_integer_token_in_real_measure():
    source = (
        (DATA / "IFC4.ifc.txt")
        .read_text()
        .replace("IFCLENGTHMEASURE(3200.)", "IFCLENGTHMEASURE(3200)")
    )
    source = source.replace(
        "ENDSEC;\nEND-ISO",
        "#16=IFCSTAIRFLIGHT('000000000000000000000G',$,$,$,$,$,$,$,42,$,$,$,$);\n"
        "ENDSEC;\nEND-ISO",
    )
    xml = XML.split("<requirements>")[0].replace("IFCWALL", "IFCSTAIRFLIGHT") + (
        "<requirements><attribute><name><simpleValue>NumberOfRisers</simpleValue></name>"
        "<value><simpleValue>42</simpleValue></value></attribute></requirements>"
        "</specification></specifications></ids>"
    )
    with slopifc.open_for_edit_bytes(source.encode()) as model:
        assert model.run_ids(XML)["verdict"] == "pass"
        assert model.run_ids(xml)["verdict"] == "pass"
        invalid = xml.replace(">42<", ">42.0<")
        assert model.run_ids(invalid)["verdict"] == "fail"
        prohibited = invalid.replace(
            "<attribute>", '<attribute cardinality="prohibited">'
        )
        assert model.run_ids(prohibited)["verdict"] == "fail"
    with slopifc.open_for_edit_bytes((DATA / "IFC4.ifc.txt").read_bytes()) as empty:
        optional = invalid.replace('minOccurs="1"', 'minOccurs="0"')
        assert empty.run_ids(optional)["verdict"] == "fail"


@pytest.mark.parametrize("schema", SCHEMAS)
def test_classification_failure_reports_the_failed_field_on_shared_types(schema):
    source = (DATA / (schema + ".ifc.txt")).read_text()
    wall = next(line for line in source.splitlines() if line.startswith("#1="))
    second = wall.replace("#1=", "#101=").replace("000001'", "000101'")
    source = source.replace(wall, wall + "\n" + second).replace("(#1),#2);", "(#1,#101),#2);")
    with slopifc.open_for_edit_bytes(source.encode()) as model:
        for actual, expected in (("A12", "B12"), ("Test", "Other")):
            report = model.run_ids(XML.replace(actual, expected))
            failures = [f for f in report["failures"] if f["facetKind"] == "classification"]
            assert {f["expressId"] for f in failures} == {"1", "101"}
            assert all((f["expected"], f["actual"]) == (expected, actual) for f in failures)


@pytest.mark.parametrize("schema", SCHEMAS)
def test_ifctester_matrix(schema, tmp_path):
    ifcopenshell = pytest.importorskip("ifcopenshell")
    ids = pytest.importorskip("ifctester.ids")
    source = (DATA / (schema + ".ifc.txt")).read_bytes()
    oracle_model = ifcopenshell.file.from_string(source.decode())
    variants = [
        XML,
        XML.replace("Concrete", "Steel"),
        XML.replace("A12", "B12"),
        XML.replace("Wall [0-9]{2}", "Window.*"),
        XML.replace("3.2", "3.21"),
        XML.replace("IFCGROUP", "IFCSYSTEM"),
        XML.replace("<material>", '<material cardinality="prohibited">'),
        XML.replace("<attribute>", '<attribute cardinality="optional">'),
    ]
    with slopifc.open_for_edit_bytes(source) as model:
        for variant in variants:
            path = tmp_path / "wall.ids"
            path.write_text(variant)
            reference = ids.open(str(path))
            reference.validate(oracle_model, should_filter_version=False)
            actual = model.run_ids(variant)
            assert actual["verdict"] == (
                "pass" if reference.specifications[0].status else "fail"
            ), actual


@pytest.mark.parametrize("schema", SCHEMAS)
def test_quantity_units_and_occurrence_override(schema, tmp_path):
    ids = pytest.importorskip("ifctester.ids")
    ifc = pytest.importorskip("ifcopenshell")
    source = (DATA / (schema + ".ifc.txt")).read_text()
    # The project uses millimetres. The overriding occurrence quantity
    # explicitly uses metres, while the inherited property is 3200 mm.
    quantity_tail = "" if schema == "IFC2X3" else ",$"
    additions = (
        "#16=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        f"#17=IFCQUANTITYLENGTH('Height',$,#16,4.{quantity_tail});\n"
        "#18=IFCELEMENTQUANTITY('000000000000000000000I',$,'Common',$,$,(#17));\n"
        "#19=IFCRELDEFINESBYPROPERTIES('000000000000000000000J',$,$,$,(#1),#18);\n"
    )
    source = source.replace("ENDSEC;\nEND-ISO", additions + "ENDSEC;\nEND-ISO")
    reference = ifc.file.from_string(source)
    with slopifc.open_for_edit_bytes(source.encode()) as model:
        for expected, verdict in (("4.0", "pass"), ("3.2", "fail")):
            xml = XML.replace("3.2", expected)
            path = tmp_path / "quantity.ids"
            path.write_text(xml)
            oracle = ids.open(str(path))
            oracle.validate(reference, should_filter_version=False)
            assert ("pass" if oracle.specifications[0].status else "fail") == verdict
            assert model.run_ids(xml)["verdict"] == verdict


def test_ids_xml_and_program_bounds():
    with pytest.raises(ValueError):
        compile_ids("<!DOCTYPE bad>" + XML)
    with pytest.raises(ValueError):
        compile_ids(
            XML.replace(
                'minOccurs="1" maxOccurs="unbounded"', 'minOccurs="5" maxOccurs="2"'
            )
        )
    with slopifc.open_for_edit_bytes((DATA / "IFC4.ifc.txt").read_bytes()) as model:
        with pytest.raises(ValueError):
            model.run_ids(XML, max_failures=True)
        assert model.run_ids(XML.replace("IFCWALL", "IfcWall"))["verdict"] == "fail"
        assert (
            model.run_ids(
                XML.replace(
                    "<name><simpleValue>IFCWALL</simpleValue></name>",
                    "<name><simpleValue>IFCWALL</simpleValue></name><predefinedType><simpleValue>STANDARD</simpleValue></predefinedType>",
                )
            )["verdict"]
            == "pass"
        )
        assert (
            model.run_ids(
                XML.replace(
                    "<name><simpleValue>IFCWALL</simpleValue></name>",
                    "<name><simpleValue>IFCWALL</simpleValue></name><predefinedType><simpleValue>standard</simpleValue></predefinedType>",
                )
            )["verdict"]
            == "fail"
        )
        with pytest.raises(slopifc.IfcEditError):
            model.run_ids(compile_ids(XML)[:-1])
        for pattern in (r"\p{IsBasicLatin}+", r"\S+ \d+"):
            assert (
                model.run_ids(XML.replace("Wall [0-9]{2}", pattern))["verdict"]
                == "pass"
            )
        assert (
            model.run_ids(XML.replace("Wall [0-9]{2}", r"\p{IsGreek}+"))[
                "specifications"
            ][0]["status"]
            == "unsupported_pattern"
        )
