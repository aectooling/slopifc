"""Regression tests for Wave 6 STEP parser compliance issues (#163, #161, #159)."""

from __future__ import annotations

import pytest

import slopifc

HEAD = (
    "ISO-10303-21;\n"
    "HEADER;\n"
    "FILE_DESCRIPTION((''),'2;1');\n"
    "FILE_NAME('','',(''),(''),'','','');\n"
    "FILE_SCHEMA(('IFC4'));\n"
    "ENDSEC;\n"
    "DATA;\n"
)
END = "ENDSEC;\nEND-ISO-10303-21;\n"
RECORDS = (
    "#1=IFCORGANIZATION($,'Office',$,$,$);\n"
    "#2=IFCORGANIZATION($,'Builder',$,$,$);\n"
)
GOOD = HEAD + RECORDS + END


# ---------------------------------------------------------------------------
# Issue #163: Raw CR/LF line breaks inside STEP strings & escapes, plus \N\ / \F\
# ---------------------------------------------------------------------------

ISSUE_163_CASES = [
    ("no line break", "Bodenplatte", "Bodenplatte"),
    ("LF inside", "Boden\nplatte", "Bodenplatte"),
    ("CR LF inside", "Boden\r\nplatte", "Bodenplatte"),
    ("CR only inside", "Boden\rplatte", "Bodenplatte"),
    ("split doubled apostrophe LF", "O'\n'Brien", "O'Brien"),
    ("split doubled apostrophe CRLF", "O'\r\n'Brien", "O'Brien"),
    ("split doubled apostrophe CR", "O'\r'Brien", "O'Brien"),
    ("LF in an escape", "\\X2\\8E0F\n307F\\X0\\", "踏み"),
    ("CRLF in an escape", "\\X2\\8E0F\r\n307F\\X0\\", "踏み"),
    ("LF after \\X2", "\\X2\n\\8E0F307F\\X0\\", "踏み"),
    ("LF inside \\X2 and \\X0", "\\X\n2\\8E\r\n0F30\r7F\\X\r\n0\n\\", "踏み"),
    ("LF in \\X2 surrogate pair", "\\X2\\D83D\r\nDE00\\X0\\", "😀"),
    ("LF in \\X4 escape", "\\X4\n\\0001\r\nF600\\X\n0\\", "😀"),
    ("LF in \\X\\hh escape", "\\X\n\\4\r\n1", "A"),
    ("explicit hex LF preserved", "a\\X\\0Ab", "a\nb"),
    ("explicit hex CR preserved", "a\\X\\0Db", "a\rb"),
    ("LF in \\\\ escape", "a\\\n\\b", "a\\b"),
    ("LF in \\PB\\ and \\S\\", "\\P\nB\r\n\\\\S\n\\!", "\u0104"),
    ("\\N\\ inside", "Boden\\N\\platte", "Bodenplatte"),
    ("\\F\\ inside", "Boden\\F\\platte", "Bodenplatte"),
    ("wrapped \\N\\ inside", "Boden\\N\n\\platte", "Bodenplatte"),
    ("wrapped \\F\\ inside", "Boden\\\r\nF\\platte", "Bodenplatte"),
]


@pytest.mark.parametrize("open_model", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
@pytest.mark.parametrize(("label", "encoded", "expected"), ISSUE_163_CASES, ids=[c[0] for c in ISSUE_163_CASES])
def test_issue_163_line_breaks_and_directives_in_strings(open_model, label, encoded, expected):
    source = (
        HEAD
        + f"#1=IFCACTOR('0000000000000000000001',$,'{encoded}',$,$,#2);\n"
        + "#2=IFCORGANIZATION($,'Office',$,$,$);\n"
        + END
    ).encode("utf-8")
    with open_model(source) as model:
        actor = model.by_id(1)
        assert actor.Name == expected
        assert actor[2] == expected
        table = model.table([1], ["Name"])
        assert table["Name"] == [expected]


@pytest.mark.parametrize("open_model", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
@pytest.mark.parametrize(
    "bad_escape",
    [
        "Boden\\Nplatte",
        "Boden\\Fplatte",
        "\\X2\\8E0\n\\X0\\",
        "\\X2\\8E0F\n",
        "\\X\\4\n",
        "\\S\\\n",
    ],
)
def test_issue_163_truncated_escapes_rejected(open_model, bad_escape):
    source = (
        HEAD
        + f"#1=IFCACTOR('0000000000000000000001',$,'{bad_escape}',$,$,#2);\n"
        + "#2=IFCORGANIZATION($,'Office',$,$,$);\n"
        + END
    ).encode("utf-8")
    with pytest.raises((OSError, slopifc.IfcEditError)):
        open_model(source)


def test_issue_163_wrapped_schema_name():
    source = (
        HEAD.replace("FILE_SCHEMA(('IFC4'))", "FILE_SCHEMA(('IF\r\nC4'))")
        + RECORDS
        + END
    ).encode("utf-8")
    with slopifc.open_bytes(source) as reader, slopifc.open_for_edit_bytes(source) as editor:
        assert reader.schema == "IFC4"
        assert editor.schema == "IFC4"
        assert len(reader.by_type("IfcOrganization")) == 2
        assert len(editor.by_type("IfcOrganization")) == 2


# ---------------------------------------------------------------------------
# Issue #161: Parity between open_bytes and open_for_edit_bytes on damaged STEP
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("open_model", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
def test_issue_161_good_and_trailing_zero_bytes_open(open_model):
    for payload in (GOOD.encode("utf-8"), GOOD.encode("utf-8") + b"\x00" * 512):
        with open_model(payload) as model:
            assert len(model.by_type("IfcOrganization")) == 2


@pytest.mark.parametrize("open_model", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
@pytest.mark.parametrize(
    ("label", "source"),
    [
        ("text after the end", GOOD + "ISO-10303-21;\n"),
        ("no ; after #1", GOOD.replace("$);\n#2", "$)\n#2")),
        ("no ; before ENDSEC", GOOD.replace("$);\nENDSEC;", "$)\nENDSEC;")),
        ("no ENDSEC; after header", GOOD.replace("ENDSEC;\nDATA", "DATA")),
    ],
    ids=["text after end", "no ; after #1", "no ; before ENDSEC", "no ENDSEC after header"],
)
def test_issue_161_damaged_files_refused_consistently(open_model, label, source):
    with pytest.raises((OSError, slopifc.IfcEditError)):
        open_model(source.encode("utf-8"))


def test_issue_161_three_walls_missing_semicolon_never_drops_third():
    three = (
        HEAD
        + "#1=IFCORGANIZATION($,'One',$,$,$);\n"
        + "#2=IFCORGANIZATION($,'Two',$,$,$)\n"
        + "#3=IFCORGANIZATION($,'Three',$,$,$);\n"
        + END
    ).encode("utf-8")
    with pytest.raises(OSError):
        slopifc.open_bytes(three)
    with pytest.raises(slopifc.IfcEditError):
        slopifc.open_for_edit_bytes(three)


# ---------------------------------------------------------------------------
# Issue #159: Clear, informative errors when rejecting invalid/unsupported FILE_SCHEMA
# ---------------------------------------------------------------------------

SCHEMA_TEMPLATE = (
    "ISO-10303-21;\n"
    "HEADER;\n"
    "FILE_DESCRIPTION((''),'2;1');\n"
    "FILE_NAME('','',(''),(''),'','','');\n"
    "FILE_SCHEMA(%s);\n"
    "ENDSEC;\n"
    "DATA;\n"
    "#1=IFCSITE('0000000000000000000001',$,'Garden',$,$,$,$,$,$,$,$,$,$,$);\n"
    "ENDSEC;\n"
    "END-ISO-10303-21;\n"
)


@pytest.mark.parametrize(
    ("schema_expr", "expected_count"),
    [
        ("()", 0),
        ("('IFC4','IFC2X3')", 2),
        ("('IFC4','IFC4')", 2),
    ],
)
def test_issue_159_file_schema_wrong_count_reports_count_not_missing_section(schema_expr, expected_count):
    data = (SCHEMA_TEMPLATE % schema_expr).encode("utf-8")
    expected = f"FILE_SCHEMA must name exactly one schema, found {expected_count}"

    with pytest.raises(OSError) as reader_err:
        slopifc.open_bytes(data)
    assert expected in str(reader_err.value)
    assert "required STEP section missing" not in str(reader_err.value)

    with pytest.raises(slopifc.IfcEditError) as edit_err:
        slopifc.open_for_edit_bytes(data)
    assert edit_err.value.code == "parse_error"
    assert expected in str(edit_err.value)


def test_issue_159_unsupported_schema_ifc4x3_messages():
    data = (SCHEMA_TEMPLATE % "('IFC4X3')").encode("utf-8")

    # open_for_edit_bytes rejects with clear message naming schema & known schemas
    with pytest.raises(slopifc.IfcEditError) as edit_err:
        slopifc.open_for_edit_bytes(data)
    assert edit_err.value.code == "parse_error"
    assert "IFC4X3" in str(edit_err.value)
    assert "IFC2X3" in str(edit_err.value)
    assert "IFC4X3_ADD2" in str(edit_err.value)

    # open_bytes succeeds schema-neutrally; schema-dependent operations name 'IFC4X3' & known schemas
    with slopifc.open_bytes(data) as model:
        assert model.schema == "IFC4X3"

        with pytest.raises(ValueError, match="IFC4X3"):
            model.by_type("IfcSite")

        with pytest.raises(ValueError, match="IFC4X3"):
            model.table("IfcSite", ["Name"])

        with pytest.raises(RuntimeError) as table_err:
            model.table([1], ["Name"])
        assert "IFC4X3" in str(table_err.value)
        assert "IFC4X3_ADD2" in str(table_err.value)

        with pytest.raises(RuntimeError) as psets_err:
            model.psets()
        assert "IFC4X3" in str(psets_err.value)
        assert "IFC4X3_ADD2" in str(psets_err.value)

        with pytest.raises(ValueError) as analytic_err:
            model.query_analytic([1])
        assert "IFC4X3" in str(analytic_err.value)
        assert "IFC4X3_ADD2" in str(analytic_err.value)

        with pytest.raises(ValueError) as geom_err:
            model.prepare_geometry()
        assert "UnsupportedSchema" in str(geom_err.value)
        assert "IFC4X3" in str(geom_err.value)
        assert "IFC4X3_ADD2" in str(geom_err.value)

        with pytest.raises(RuntimeError) as sem_err:
            model.query_semantics([1])
        assert "IFC4X3" in str(sem_err.value)
        assert "IFC4X3_ADD2" in str(sem_err.value)

    # create('IFC4X3') names the schema and known schemas
    with pytest.raises(slopifc.IfcEditError) as create_err:
        slopifc.create("IFC4X3")
    assert create_err.value.code == "invalid_value"
    assert "IFC4X3" in str(create_err.value)
    assert "IFC2X3" in str(create_err.value)
    assert "IFC4X3_ADD2" in str(create_err.value)


# ---------------------------------------------------------------------------
# Round-1 review regressions: GlobalId compare, malformed/duplicate FILE_SCHEMA,
# edit open status 44 (parse_error), >64 KiB schema name, and NUL-byte sanitization
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "wrapped_guid",
    [
        "0000000000\n000000000002",
        "0000000000\r\n000000000002",
        "0000000000\\N\\000000000002",
        "0000000000\\F\\000000000002",
    ],
)
def test_compare_decodes_wrapped_global_ids(wrapped_guid):
    base_ifc = (
        HEAD
        + "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);\n"
        + "#2=IFCWALL('0000000000000000000002',$,'Wall',$,$,$,$,$,$);\n"
        + END
    ).encode("utf-8")
    wrapped_ifc = base_ifc.replace(b"0000000000000000000002", wrapped_guid.encode("utf-8"))
    with slopifc.open_for_edit_bytes(base_ifc) as left, slopifc.open_for_edit_bytes(wrapped_ifc) as right:
        assert right.by_guid("0000000000000000000002") is not None
        with left.acquire_view() as lv, right.acquire_view() as rv, slopifc.compare(lv, rv) as report:
            summary = report.summary
            products = summary["counts"]["products"]
            assert products["added"] == 0
            assert products["removed"] == 0
            assert products["changed"] == 0
            assert products["unresolved"] == 0


@pytest.mark.parametrize(
    "bad_header",
    [
        "FILE_SCHEMA(IFC4);",
        "FILE_SCHEMA(123);",
        "FILE_SCHEMA(());FILE_SCHEMA(('IFC4'));",
        "FILE_SCHEMA(('IFC4'));FILE_SCHEMA(('IFC4'));",
    ],
)
def test_malformed_and_duplicate_file_schema_rejected_with_parse_error(bad_header):
    data = (
        "ISO-10303-21;\nHEADER;\n"
        "FILE_DESCRIPTION((''),'2;1');\n"
        "FILE_NAME('','',(''),(''),'','','');\n"
        f"{bad_header}\n"
        "ENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n"
    ).encode("utf-8")
    with pytest.raises(OSError):
        slopifc.open_bytes(data)
    with pytest.raises(slopifc.IfcEditError) as edit_err:
        slopifc.open_for_edit_bytes(data)
    assert edit_err.value.code == "parse_error"
    assert edit_err.value.status == 44


def test_open_for_edit_preserves_parse_error_status_44_on_damaged_headers():
    truncated = b"ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'"
    for payload in (
        truncated,
        GOOD.replace("$);\n#2", "$)\n#2").encode("utf-8"),
        GOOD.replace("ENDSEC;\nDATA", "DATA").encode("utf-8"),
        (GOOD + "ISO-10303-21;\n").encode("utf-8"),
    ):
        with pytest.raises(slopifc.IfcEditError) as err:
            slopifc.open_for_edit_bytes(payload)
        assert err.value.code == "parse_error"
        assert err.value.status == 44


def test_oversized_and_nul_byte_schema_names_format_cleanly():
    # >64 KiB unknown schema name
    long_schema = "X" * 70_000
    long_data = (SCHEMA_TEMPLATE % f"('{long_schema}')").encode("utf-8")
    with slopifc.open_bytes(long_data) as model:
        assert model.schema == long_schema
    with pytest.raises(slopifc.IfcEditError) as long_err:
        slopifc.open_for_edit_bytes(long_data)
    assert long_err.value.code == "parse_error"
    assert "..." in str(long_err.value)
    assert "IFC4X3_ADD2" in str(long_err.value)

    # Embedded NUL byte (\X\00) must not truncate C-string error messages
    nul_data = (SCHEMA_TEMPLATE % "('ABC\\X\\00XYZ')").encode("utf-8")
    with pytest.raises(slopifc.IfcEditError) as edit_err:
        slopifc.open_for_edit_bytes(nul_data)
    assert edit_err.value.code == "parse_error"
    assert "ABC\\x00XYZ" in str(edit_err.value)
    assert "IFC4X3_ADD2" in str(edit_err.value)

    with slopifc.open_bytes(nul_data) as model:
        with pytest.raises(RuntimeError) as table_err:
            model.table([1], ["Name"])
        assert "ABC\\x00XYZ" in str(table_err.value)
        assert "IFC4X3_ADD2" in str(table_err.value)
        with pytest.raises(RuntimeError) as psets_err:
            model.psets()
        assert "ABC\\x00XYZ" in str(psets_err.value)
        assert "IFC4X3_ADD2" in str(psets_err.value)
        with pytest.raises(ValueError) as geom_err:
            model.prepare_geometry()
        assert "ABC\\x00XYZ" in str(geom_err.value)
        assert "IFC4X3_ADD2" in str(geom_err.value)
