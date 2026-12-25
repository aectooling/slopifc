"""Regression tests for Wave 6 unit resolution (#162) and shapeless openings (#154)."""
import math

import pytest
import slopifc
from slopifc.edit_values import Enumeration as E, Ref


_HEAD_IFC4 = (
    "ISO-10303-21;\n"
    "HEADER;\n"
    "FILE_DESCRIPTION((''),'2;1');\n"
    "FILE_NAME('','',(''),(''),'','','');\n"
    "FILE_SCHEMA(('IFC4'));\n"
    "ENDSEC;\n"
    "DATA;\n"
)
_END = "ENDSEC;\nEND-ISO-10303-21;\n"
_UNITS_MM = (
    "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
    "#2=IFCUNITASSIGNMENT((#1));\n"
)
_SLAB = (
    "#3=IFCPROJECT('0000000000000000000003',$,'House',$,$,$,$,(#4),UNIT);\n"
    "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);\n"
    "#5=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
    "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
    "#7=IFCDIRECTION((0.,0.,1.));\n"
    "#8=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,6000.,4000.);\n"
    "#9=IFCEXTRUDEDAREASOLID(#8,#5,#7,200.);\n"
    "#10=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#9));\n"
    "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));\n"
    "#12=IFCLOCALPLACEMENT($,#5);\n"
    "#13=IFCSLAB('0000000000000000000013',$,'Slab',$,$,#12,#11,$,$);\n"
)
_METRES = (
    "#21=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
    "#22=IFCUNITASSIGNMENT((#21));\n"
)
_LIBRARY_M = (
    _METRES
    + "#23=IFCPROJECTLIBRARY('0000000000000000000023',$,'Library',$,$,$,$,$,#22);\n"
    + "#24=IFCRELDECLARES('0000000000000000000024',$,$,$,#3,(#23));\n"
)
_LIBRARY_MM = (
    "#21=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
    "#22=IFCUNITASSIGNMENT((#21));\n"
    "#23=IFCPROJECTLIBRARY('0000000000000000000023',$,'Library',$,$,$,$,$,#22);\n"
    "#24=IFCRELDECLARES('0000000000000000000024',$,$,$,#3,(#23));\n"
)


@pytest.mark.parametrize(
    ("name", "records", "expected_length_m"),
    [
        ("units of the project", _UNITS_MM + _SLAB.replace("UNIT)", "#2)"), 6.0),
        (
            "a library with metres after them",
            _UNITS_MM + _SLAB.replace("UNIT)", "#2)") + _LIBRARY_M,
            6.0,
        ),
        (
            "a library with metres before them",
            _LIBRARY_M + _UNITS_MM + _SLAB.replace("UNIT)", "#2)"),
            6.0,
        ),
        (
            "UnitsInContext is $, unused units",
            _UNITS_MM + _SLAB.replace("UNIT)", "$)"),
            6000.0,
        ),
        (
            "UnitsInContext is $, no units",
            _SLAB.replace("UNIT)", "$)"),
            6000.0,
        ),
        (
            "UnitsInContext is $, library with mm before",
            _LIBRARY_MM + _SLAB.replace("UNIT)", "$)"),
            6000.0,
        ),
        (
            "UnitsInContext is $, library with mm after",
            _SLAB.replace("UNIT)", "$)") + _LIBRARY_MM,
            6000.0,
        ),
    ],
)
@pytest.mark.parametrize("mode", ["best_effort", "strict"])
def test_issue_162_project_units_consistent(name, records, expected_length_m, mode):
    payload = (_HEAD_IFC4 + records + _END).encode()
    with slopifc.open_bytes(payload) as model:
        geometry = model.prepare_geometry(
            slopifc.GeometryOptions(diagnostics=mode, diagnostic_capacity=16)
        )
        assert geometry.products.emitted == 1, f"{name} ({mode}): expected 1 slab"
        assert geometry.report["records"] == [], f"{name} ({mode}): {geometry.report['records']}"
        low, high = geometry.model_bounds
        assert math.isclose(high[0] - low[0], expected_length_m, rel_tol=1e-4), (
            f"{name} ({mode}): got {high[0] - low[0]} m, expected {expected_length_m} m"
        )


def test_issue_162_conflicting_project_units_still_fail():
    records = (
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
        "#21=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#2=IFCUNITASSIGNMENT((#1,#21));\n"
        + _SLAB.replace("UNIT)", "#2)")
    )
    with slopifc.open_bytes((_HEAD_IFC4 + records + _END).encode()) as model:
        with pytest.raises(Exception):
            model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


@pytest.mark.parametrize(
    ("with_shape", "without", "expected_tris"),
    [
        (1, 0, 32),
        (0, 1, 12),
        (1, 1, 32),
    ],
)
@pytest.mark.parametrize("mode", ["best_effort", "strict"])
def test_issue_154_earthworks_cut_without_representation(tmp_path, with_shape, without, expected_tris, mode):
    model = slopifc.create("IFC4X3_ADD2")
    boot = model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    guid = slopifc.generate_global_id
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        place = new(
            "IfcLocalPlacement",
            None,
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None),
        )

        def box(side):
            solid = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, side, side),
                None,
                new("IfcDirection", [0.0, 0.0, 1.0]),
                1.0,
            )
            return new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new(
                        "IfcShapeRepresentation",
                        Ref(boot.body_context),
                        "Body",
                        "SweptSolid",
                        [solid],
                    )
                ],
            )

        ground = new(
            "IfcGeotechnicalStratum",
            guid(),
            None,
            "Ground",
            None,
            None,
            place,
            box(10.0),
            None,
            E("SOLID"),
        )
        new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [ground], Ref(boot.site))
        for shape in [box(2.0)] * with_shape + [None] * without:
            cut = new(
                "IfcEarthworksCut",
                guid(),
                None,
                "Cut",
                None,
                None,
                place,
                shape,
                None,
                E("EXCAVATION"),
            )
            new("IfcRelVoidsElement", guid(), None, None, None, ground, cut)
    path = tmp_path / f"cut_{with_shape}_{without}_{mode}.ifc"
    model.save(path)
    model.close()

    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics=mode, diagnostic_capacity=16))
        assert len(g.instance_mesh(0).triangles) == expected_tris
        assert g.report["records"] == []
        assert g.products.opening_fallbacks == 0


def test_issue_154_opening_empty_pds_inherited_and_broken_refs():
    base = (
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#2=IFCUNITASSIGNMENT((#1));\n"
        "#3=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#4=IFCAXIS2PLACEMENT3D(#3,$,$);\n"
        "#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#6=IFCPROJECT('0000000000000000000006',$,'P',$,$,$,$,(#5),#2);\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#8=IFCDIRECTION((0.,0.,1.));\n"
        "#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,10.,10.);\n"
        "#11=IFCEXTRUDEDAREASOLID(#10,#4,#8,1.);\n"
        "#12=IFCSHAPEREPRESENTATION(#5,'Body','SweptSolid',(#11));\n"
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));\n"
        "#14=IFCWALL('0000000000000000000014',$,'Wall',$,$,#7,#13,$,$);\n"
        "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);\n"
        "#21=IFCEXTRUDEDAREASOLID(#20,#4,#8,1.);\n"
        "#22=IFCSHAPEREPRESENTATION(#5,'Body','SweptSolid',(#21));\n"
        "#23=IFCPRODUCTDEFINITIONSHAPE($,$,(#22));\n"
        "#24=IFCPRODUCTDEFINITIONSHAPE($,$,());\n"
    )

    # Empty IfcProductDefinitionShape($,$,()) and inherited shapeless opening pass cleanly.
    for extra, expected_tris in [
        (
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#24,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            12,
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,$,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n"
            "#32=IFCOPENINGELEMENT('0000000000000000000032',$,'Op2',$,$,#7,#23,$,.OPENING.);\n"
            "#33=IFCRELVOIDSELEMENT('0000000000000000000033',$,$,$,#14,#32);\n",
            32,
        ),
    ]:
        for mode in ("best_effort", "strict"):
            with slopifc.open_bytes((_HEAD_IFC4 + base + extra + _END).encode()) as model:
                g = model.prepare_geometry(
                    slopifc.GeometryOptions(diagnostics=mode, diagnostic_capacity=16)
                )
                assert len(g.instance_mesh(0).triangles) == expected_tris
                non_absent = [
                    r for r in g.report["records"] if r["reason"] != "absent_representation"
                ]
                assert non_absent == [], g.report["records"]
                assert [r for r in g.report["records"] if r["product_id"] == "14"] == []
                assert g.products.opening_fallbacks == 0

    # Dangling #ref, wrong-type Representation, non-subtraction targets,
    # malformed Reference siblings, and malformed inherited openings MUST still
    # report opening_fallback and fail strict mode.
    for extra, expected_detail in [
        (
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#99999,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "missing_reference",
        ),
        (
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#3,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#6);\n",
            "invalid_attribute",
        ),
        (
            "#30=IFCPROJECTLIBRARY('0000000000000000000030',$,'Lib',$,$,$,$,$,#2);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#30=IFCWALL('0000000000000000000030',$,'EmptyWall',$,$,#7,$,$,$);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));\n"
            "#30=IFCWALL('0000000000000000000030',$,'RefWall',$,$,#7,#26,$,$);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n"
            "#30=IFCWALL('0000000000000000000030',$,'RefWall',$,$,#7,#26,$,$);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#999999));\n"
            "#30=IFCWALL('0000000000000000000030',$,'RefWall',$,$,#7,#26,$,$);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n"
            "#30=IFCWALL('0000000000000000000030',$,'RefWall',$,$,#7,#26,$,$);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n",
            "invalid_attribute",
        ),
        (
            "#28=IFCPRESENTATIONLAYERASSIGNMENT('L',$,(#22),$);\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#28,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#999999));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "missing_reference",
        ),
        (
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n",
            "invalid_attribute",
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#42=IFCCARTESIANPOINT((100.,0.,0.));\n"
            "#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n"
            "#44=IFCLOCALPLACEMENT($,#43);\n"
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#999999));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#44,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n",
            "missing_reference",
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#42=IFCCARTESIANPOINT((100.,0.,0.));\n"
            "#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n"
            "#44=IFCLOCALPLACEMENT($,#43);\n"
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#44,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n",
            "invalid_attribute",
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#42=IFCCARTESIANPOINT((100.,0.,0.));\n"
            "#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n"
            "#44=IFCLOCALPLACEMENT($,#43);\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#3));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#44,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n",
            "invalid_attribute",
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#42=IFCCARTESIANPOINT((100.,0.,0.));\n"
            "#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n"
            "#44=IFCLOCALPLACEMENT($,#43);\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#3,#22));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#44,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n",
            "invalid_attribute",
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#999999,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n",
            "missing_reference",
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#3,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n",
            "invalid_attribute",
        ),
    ]:
        with slopifc.open_bytes((_HEAD_IFC4 + base + extra + _END).encode()) as model:
            g = model.prepare_geometry(
                slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=16)
            )
            # Best-effort host must remain completely uncut (12 triangles, never subtracting Reference or PresentationLayerAssignment).
            assert len(g.instance_mesh(0).triangles) == 12
            details = [(r["reason"], r["detail"]) for r in g.report["records"]]
            assert ("opening_fallback", expected_detail) in details, details
            assert g.products.opening_fallbacks >= 1
            with pytest.raises(Exception):
                model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))

    # Intersecting direct & inherited openings with Body + wrong-type sibling (#22,#3) / (#3,#22):
    # best_effort retains the valid Body cut (32 triangles) while reporting opening_fallback,
    # and strict mode fails.
    for extra in [
        (
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#3));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n"
        ),
        (
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#3,#22));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#14,#30);\n"
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#3));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n"
        ),
        (
            "#40=IFCELEMENTASSEMBLY('0000000000000000000040',$,'Asm',$,$,#7,$,$,$,$);\n"
            "#41=IFCRELAGGREGATES('0000000000000000000041',$,$,$,#40,(#14));\n"
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#3,#22));\n"
            "#30=IFCOPENINGELEMENT('0000000000000000000030',$,'Op',$,$,#7,#26,$,.OPENING.);\n"
            "#31=IFCRELVOIDSELEMENT('0000000000000000000031',$,$,$,#40,#30);\n"
        ),
    ]:
        with slopifc.open_bytes((_HEAD_IFC4 + base + extra + _END).encode()) as model:
            g = model.prepare_geometry(
                slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=16)
            )
            assert len(g.instance_mesh(0).triangles) == 32
            details = [(r["reason"], r["detail"]) for r in g.report["records"]]
            assert ("opening_fallback", "invalid_attribute") in details, details
            assert g.products.opening_fallbacks >= 1
            with pytest.raises(Exception):
                model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
