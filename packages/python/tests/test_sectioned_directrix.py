"""Public diagnostics for IfcSectionedSolidHorizontal directrices (#73)."""

import pytest

import slopifc


LINE = "IFCPOLYLINE((#1,#2))"
BOX = "IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.1)"


@pytest.mark.parametrize("curve,profile,along,reason,detail,sub_id", [
    ("IFCCIRCLE(#3,4.)", BOX, "$", "unsupported_item", "unsupported_curve", "5"),
    ("IFCINDEXEDPOLYCURVE(#4,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,4))),.F.)",
     BOX, "$", "unsupported_item", "unsupported_curve", "5"),
    ("IFCINDEXEDPOLYCURVE(#4,(IFCARCINDEX((1,2,99))),.F.)",
     BOX, "$", "invalid_geometry", "invalid_attribute", "11"),
    (LINE, BOX, "1.", "unsupported_item", "unsupported_type", "11"),
    (LINE, "IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#5)", "$", "unsupported_item", "unsupported_profile", "11"),
])
def test_sectioned_solid_diagnostic(tmp_path, curve, profile, along, reason, detail, sub_id):
    path = tmp_path / "section.ifc"
    path.write_text(f"""ISO-10303-21;
HEADER;
FILE_SCHEMA(('IFC4X3_ADD2'));
ENDSEC;
DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCCARTESIANPOINT((4.,0.,0.));
#3=IFCAXIS2PLACEMENT3D(#1,$,$);
#4=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(4.,0.,0.),(5.,1.,0.),(4.,2.,0.)),$);
#5={curve};
#6={profile};
#7=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#5);
#8=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(4.),$,$,{along},#5);
#9=IFCAXIS2PLACEMENTLINEAR(#7,$,$);
#10=IFCAXIS2PLACEMENTLINEAR(#8,$,$);
#11=IFCSECTIONEDSOLIDHORIZONTAL(#5,(#6,#6),(#9,#10));
#12=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#3,$);
#13=IFCSHAPEREPRESENTATION(#12,'Body','AdvancedSweptSolid',(#11));
#14=IFCPRODUCTDEFINITIONSHAPE($,$,(#13));
#15=IFCLOCALPLACEMENT($,#3);
#16=IFCMEMBER('0123456789012345678901',$,$,$,$,#15,#14,$,$);
ENDSEC;
END-ISO-10303-21;
""")
    with slopifc.open(path) as model:
        geometry = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=10))
        assert len(geometry.instances) == 0
        assert [(r["item_id"], r["sub_id"], r["reason"], r["detail"]) for r in geometry.report["records"]] == [
            ("11", sub_id, reason, detail)
        ]
