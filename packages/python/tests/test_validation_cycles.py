"""Public validate() regressions for #167."""

import pytest

import slopifc


def document(records):
    return f"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
{records}
ENDSEC;
END-ISO-10303-21;
""".encode()


@pytest.mark.parametrize("records, owner, path, rule", [
    ("""#1=IFCBUILDINGSTOREY('0000000000000000000001',$,'Ground floor',$,$,$,$,$,.ELEMENT.,0.);
#2=IFCRELAGGREGATES('0000000000000000000002',$,$,$,#1,(#1));""",
     "2", "RelatedObjects[0]", "IfcRelAggregates.RelatedObjects"),
    ("""#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCLOCALPLACEMENT(#3,#2);
#4=IFCWALL('0000000000000000000004',$,'Wall',$,$,#3,$,$,$);""",
     "3", "PlacementRelTo", "IfcLocalPlacement.PlacementRelTo"),
    ("""#1=IFCCOMPLEXPROPERTY('Lock',$,'Hardware',(#1));
#2=IFCPROPERTYSET('0000000000000000000002',$,'Set',$,(#1));
#3=IFCWALL('0000000000000000000003',$,'Wall',$,$,$,$,$,$);
#4=IFCRELDEFINESBYPROPERTIES('0000000000000000000004',$,$,$,(#3),#2);""",
     "1", "HasProperties[0]", "IfcComplexProperty.HasProperties"),
])
def test_self_reference(records, owner, path, rule):
    with slopifc.open_bytes(document(records)) as model:
        report = model.validate()
        capped = model.validate(max_diagnostics=0)
    assert report["verdict"] == capped["verdict"] == "invalid"
    assert capped["truncated"] and capped["diagnostics"] == []
    assert report["observed_count"] == capped["observed_count"] == 2
    cycle, gap = report["diagnostics"]
    assert gap["name"] == "unsupported_validation_feature"
    assert (cycle["code"], cycle["name"]) == (116, "reference_cycle")
    assert (cycle["instance_id"], cycle["attribute_path"], cycle["rule_id"]) == (owner, path, rule)
    assert f"#{owner}" in cycle["message"] and "cycle" in cycle["message"]


def test_deep_shared_hierarchies():
    # Two paths converge at each level. Enumerating paths would be exponential.
    end = 10_000
    rows = [f"#{i}=IFCCOMPLEXPROPERTY('p{i}',$,'u',(#{i+1},#{i+2}));" for i in range(1, end)]
    rows.extend([
        f"#{end}=IFCPROPERTYSINGLEVALUE('a',$,$,$);",
        f"#{end+1}=IFCPROPERTYSINGLEVALUE('b',$,$,$);",
        "#20000=IFCLOCALPLACEMENT(#20002,#20003);",
        "#20001=IFCLOCALPLACEMENT(#20002,#20003);",
        "#20002=IFCLOCALPLACEMENT($,#20003);",
        "#20003=IFCAXIS2PLACEMENT3D(#20004,$,$);",
        "#20004=IFCCARTESIANPOINT((0.,0.,0.));",
    ])
    with slopifc.open_bytes(document("\n".join(rows))) as model:
        assert model.validate()["verdict"] == "indeterminate"
    rows[end - 1] = f"#{end}=IFCCOMPLEXPROPERTY('a',$,'u',(#1));"
    with slopifc.open_bytes(document("\n".join(rows))) as model:
        report = model.validate()
    assert report["verdict"] == "invalid"
    assert [(d["name"], d["instance_id"]) for d in report["diagnostics"]] == [
        ("reference_cycle", str(end)), ("unsupported_validation_feature", None),
    ]
