"""Public open and delayed value failures (#164)."""

import pytest

import slopifc


HEAD = (
    "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n"
    "FILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n"
)
END = "ENDSEC;\nEND-ISO-10303-21;\n"


def failure(data):
    with pytest.raises(OSError) as caught:
        slopifc.open_bytes(data, "house.ifc")
    assert "house.ifc" in str(caught.value)
    return str(caught.value)


@pytest.mark.parametrize("newline", ["\n", "\r\n", "\r"])
def test_late_record_and_escape(newline):
    # Neither fake records in comments nor references and valid directives in
    # a multiline string can identify the enclosing record or the bad escape.
    prefix = HEAD + "".join(f"#{i}=IFCORGANIZATION($,'Office {i}',$,$,$);\n" for i in range(1, 70000))
    prefix += "#70000=IFCORGANIZATION(/* #1= */ #7,'\\\\ok''#12=\n" + "private" * 20000
    before = b"\xef\xbb\xbf" + prefix.replace("\n", newline).encode()
    data = before + b"\\Office',$,$,$);\n" + END.encode()
    message = failure(data)
    assert f"line 70008, byte offset {len(before)}, #70000" in message
    assert r"\O is not a STEP escape" in message
    assert "private" not in message and len(message) < 512


@pytest.mark.parametrize(("before", "after", "reason"), [
    ("#45 /* #999= */ ", "IFCWALL();", "expected '='"),
    ("#45=IFCWALL('", "\\X2\\00E\\X0\\');", "hexadecimal STEP escape"),
    ("#45=IFCWALL();\n", "#45=IFCWALL();", "duplicate STEP record id"),
    ("#45=IFCWALL('cut", "", "closing apostrophe"),
    ("#45=IFCWALL(", "", "expected ';'"),
])
def test_record_failures(before, after, reason):
    data = (HEAD + before + (after + END if after else "")).encode()
    location = f"line {8 + before.count(chr(10))}, byte offset {len(HEAD + before)}, #45"
    message = failure(data)
    assert location in message and reason in message
    with pytest.raises(slopifc.IfcEditError) as error:
        slopifc.open_for_edit_bytes(data)
    assert error.value.code == "parse_error"
    assert location in str(error.value) and reason in str(error.value)


@pytest.mark.parametrize(("data", "reason"), [
    (b"PK\x03\x04", "not a STEP file"),
    (b"<xml/>", "not a STEP file"),
    (HEAD.encode("utf-16"), "not a STEP file"),
    (b"ISO-10303-21;\nHEADER;\nFILE_NAME('", "unexpected end of file"),
    (b"ISO-10303-21;\nHEADER;\nUNKNOWN;", "expected '(' after header entry"),
    (HEAD.replace("('IFC4')", "IFC4").encode(), "malformed FILE_SCHEMA"),
    (HEAD.replace("('IFC4')", "('IFC4','IFC2X3')").encode(), "found 2"),
    (HEAD.replace("FILE_SCHEMA(('IFC4'));", "").encode(), "missing FILE_SCHEMA"),
    (HEAD.encode(), "expected ENDSEC;"),
])
def test_header_and_section_failures(data, reason):
    message = failure(data)
    assert reason in message and "line " in message and "byte offset " in message
    assert "#" not in message


def test_validation_identifies_the_malformed_value():
    source = b"\xef\xbb\xbf" + (HEAD + "#1=IFCDIRECTION((1.,0.));\n#87=IFCDIRECTION((nan,\n0.));\n" + END).encode()
    with slopifc.open_bytes(source) as model:
        report = model.validate()
    assert report["phase"] == "parse"
    issue, = report["diagnostics"]
    assert issue["instance_id"] == "87"
    assert issue["byte_offset"] == source.index(b"nan")


@pytest.mark.parametrize("version", [1, 2])
def test_unedited_live_validation_locates_the_same_token_as_the_reader(version):
    source = (HEAD + "#73=IFCDIRECTION((nan,0.));\n" + END).encode()
    with slopifc.open_bytes(source) as reader:
        issue, = reader.validate()["diagnostics"]
    assert (issue["instance_id"], issue["byte_offset"]) == ("73", source.index(b"nan"))
    with slopifc.open_for_edit_bytes(source) as owner:
        with pytest.raises(slopifc.IfcEditError) as error:
            owner.validate(budget_version=version)
        stopped = owner.validate(work_budget=0, budget_version=version)
        assert stopped["verdict"] == "indeterminate"
        assert any(d["name"] == "work_budget_exhausted" for d in stopped["diagnostics"])
    assert error.value.code == "invalid_value"
    assert f"MalformedToken at line 8, byte offset {issue['byte_offset']}, #73" in str(error.value)


def test_live_validation_omits_stale_locations_after_header_stamp():
    source = (HEAD + "#73=IFCDIRECTION((nan,0.));\n" + END).encode()
    with slopifc.open_for_edit_bytes(source) as owner:
        owner.stamp_header(dict(timestamp="2008-04-10T14:00:00", authors=["Anne"], originating_system="CAD"))
        with pytest.raises(slopifc.IfcEditError) as error:
            owner.validate()
    assert error.value.code == "invalid_value"
    assert "MalformedToken" in str(error.value)
    assert "byte offset" not in str(error.value) and "at line" not in str(error.value)


@pytest.mark.parametrize(("before", "after", "category", "reason"), [
    ("(", "nan /* #99 */\n,0.)", "parse_error", "parameter list"),
    ("(", "1E999,0.)", "invalid_value", "outside the supported range"),
    ("(" * 64, "(1.)" + ")" * 64, "resource_limit", "nesting limit"),
    ("('text\\\\ok", "\\Office\nextra',0.)", "parse_error", r"\O is not"),
    ("(1. ", "'wrong\nextra',0.)", "parse_error", "parameter list"),
])
def test_extension_admission_locates_the_rejected_value(before, after, category, reason):
    prefix = HEAD + "#1=VENDOR('ok');\n#73=IFCDIRECTION(" + before
    start = b"\xef\xbb\xbf" + prefix.replace("\n", "\r\n").encode()
    data = start + (after + ");\n" + END).replace("\n", "\r\n").encode()
    with pytest.raises(slopifc.IfcEditError) as caught:
        slopifc.open_for_edit_bytes(data)
    assert caught.value.code == category
    assert f"line 9, byte offset {len(start)}, #73" in str(caught.value)
    assert reason in str(caught.value)


@pytest.mark.parametrize(("before", "after"), [
    ("(1.,0.)", ";#74=IFCWALL();"),
    ("(1. ", "'wrong\r\nextra',0.));"),
    ("(1.,", "));"),
    ("(", "1E999,0.));"),
    ("(" * 64, "(1.)" + ")" * 65 + ";"),
])
def test_validation_offset_is_the_rejected_token_start(before, after):
    prefix = (HEAD + "#73=IFCDIRECTION(" + before).encode()
    with slopifc.open_bytes(prefix + (after + END).encode()) as model:
        issue, = model.validate()["diagnostics"]
        assert (issue["instance_id"], issue["byte_offset"]) == ("73", len(prefix))


@pytest.mark.parametrize("prior", ["", "#1=VENDOR('ok');\n"])
def test_endsec_consumed_by_record_and_unfinished_data(prior):
    prefix = HEAD + prior + "#73=IFCWALL(('ENDSEC;')) /* ; */\n"
    for open_ifc, error in [(slopifc.open_bytes, OSError), (slopifc.open_for_edit_bytes, slopifc.IfcEditError)]:
        with pytest.raises(error) as caught:
            open_ifc((prefix + "endsec /* ; */ ;\nEND-ISO-10303-21;").encode())
        assert f"byte offset {len(prefix)}, #73: expected ';'" in str(caught.value)
        data = (HEAD + prior + "#73=IFCWALL();\n").encode()
        with pytest.raises(error) as caught:
            open_ifc(data)
        assert f"byte offset {len(data)}:" in str(caught.value)
        assert "unexpected end of file" in str(caught.value) and "ENDSEC" in str(caught.value)


@pytest.mark.parametrize("prefix", [
    "ISO-10303-21;\n", HEAD.split("FILE_SCHEMA")[0] + "FILE_SCHEMA(",
    HEAD, HEAD + "#73=", HEAD + "#73=IFCWALL(", HEAD + "ENDSEC",
    HEAD + "ENDSEC;", HEAD + END, HEAD + "#1=VENDOR(1);\n#73=IFCWALL(",
])
def test_unterminated_comment_has_its_own_reason(prefix):
    data = (prefix + "/* cut").encode()
    for open_ifc, error in [(slopifc.open_bytes, OSError), (slopifc.open_for_edit_bytes, slopifc.IfcEditError)]:
        with pytest.raises(error) as caught:
            open_ifc(data)
        assert f"byte offset {len(data)}" in str(caught.value)
        assert "expected '*/'" in str(caught.value)


def test_closed_comment_does_not_replace_missing_id_diagnostic():
    message = failure((HEAD + "#/* closed */=IFCWALL();" + END).encode())
    assert "expected a decimal STEP id" in message
    assert "end of file" not in message
