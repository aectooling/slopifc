"""Regression tests for mapped CSG primitive instancing (#294),
rebased precision caching (#297), and rotated shared mapped meshes (#309).
"""

from __future__ import annotations

import math

import numpy as np
import pytest

import slopifc
from slopifc.edit_values import Enumeration as E, Ref


_SOLIDS_294 = {
    "sphere": "#11=IFCSPHERE(#4,{r});",
    "cylinder": "#11=IFCRIGHTCIRCULARCYLINDER(#4,0.12,{r});",
    "cone": "#11=IFCRIGHTCIRCULARCONE(#4,0.12,{r});",
    "block": "#11=IFCBLOCK(#4,{r},{r},0.12);",
    "sphere_in_csg_solid": "#10=IFCSPHERE(#4,{r});#11=IFCCSGSOLID(#10);",
}


def _make_mapped_csg_ifc(solid_template: str, r: float, count: int = 200) -> bytes:
    bodies = "".join(
        f"#{100 + 4 * i}=IFCCARTESIANPOINT(({i % 20}.,{i // 20}.,0.));"
        f"#{101 + 4 * i}=IFCAXIS2PLACEMENT3D(#{100 + 4 * i},$,$);"
        f"#{102 + 4 * i}=IFCLOCALPLACEMENT($,#{101 + 4 * i});"
        f"#{103 + 4 * i}=IFCMECHANICALFASTENER('{100 + 4 * i:022}',$,'Part',$,$,#{102 + 4 * i},#17,$,$,$,.BOLT.);\n"
        for i in range(count)
    )
    text = (
        "ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');"
        "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');"
        "FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n"
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);"
        "#3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);"
        "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);"
        f"#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCDIRECTION((0.,0.,1.));{solid_template.format(r=r)}\n"
        "#12=IFCSHAPEREPRESENTATION(#2,'Body','SolidModel',(#11));"
        "#13=IFCREPRESENTATIONMAP(#4,#12);"
        "#14=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#6,$,$);"
        "#15=IFCMAPPEDITEM(#13,#14);"
        "#16=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#15));"
        "#17=IFCPRODUCTDEFINITIONSHAPE($,$,(#16));\n"
        f"{bodies}ENDSEC;END-ISO-10303-21;"
    )
    return text.encode("ascii")


@pytest.mark.parametrize("name,template", list(_SOLIDS_294.items()))
@pytest.mark.parametrize("r,angle", [(0.055, 0.8), (0.055, 0.35), (0.055, 0.1), (0.3, 0.35)])
def test_mapped_csg_primitives_share_single_mesh_294(name: str, template: str, r: float, angle: float) -> None:
    data = _make_mapped_csg_ifc(template, r, count=200)
    with slopifc.open_bytes(data) as model:
        geom = model.prepare_geometry(
            slopifc.GeometryOptions(curve_quality=slopifc.CurveQuality(0.01, angle))
        )
        geom_ids = {int(i) for i in geom.instances.geometry_indices}
        assert len(geom_ids) == 1, f"{name} (r={r}, angle={angle}) emitted {len(geom_ids)} meshes"
        assert len(geom.instances.geometry_indices) == 200
        assert len(geom.mesh(min(geom_ids)).triangles) > 0


def test_distant_turned_screws_share_single_mesh_297(tmp_path) -> None:
    path = tmp_path / "screws_297.ifc"
    n = 4000
    apart = 2000.0
    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    tx = model.transaction().begin()
    new = lambda kind, *a: Ref(tx.create_typed(kind, a))
    body = Ref(at.body_context)
    origin = new("IfcCartesianPoint", [0.0, 0.0, 0.0])
    up = new("IfcDirection", [0.0, 0.0, 1.0])
    flat = new("IfcAxis2Placement2D", new("IfcCartesianPoint", [0.0, 0.0]), None)
    solid = new("IfcExtrudedAreaSolid", new("IfcCircleProfileDef", E("AREA"), None, flat, 0.01), None, up, 0.05)
    screw = new(
        "IfcRepresentationMap",
        new("IfcAxis2Placement3D", origin, None, None),
        new("IfcShapeRepresentation", body, "Body", "SweptSolid", [solid]),
    )
    item = new(
        "IfcMappedItem",
        screw,
        new("IfcCartesianTransformationOperator3D", None, None, origin, 1.0, None),
    ).express_id
    i = np.arange(n)
    angle = i % 97 * 0.01 + 0.3
    places = {
        "positions": np.column_stack([i % 100 * 0.1 + (i % 2) * apart, i // 100 * 0.1, 0.0 * i]),
        "axes": np.tile([0.0, 0.0, 1.0], (n, 1)),
        "ref_directions": np.column_stack([np.cos(angle), np.sin(angle), 0.0 * i]),
    }
    tx.add_products(
        {
            "type_names": ["IfcMechanicalFastener"] * n,
            "names": ["Screw"] * n,
            "containers": [at.storey] * n,
            "body_context": at.body_context,
            "placements": places,
            "items": np.full(n, item, np.uint64),
            "item_offsets": np.arange(n + 1, dtype=np.uint64),
        }
    )
    tx.publish()
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as f:
        drawn = f.prepare_geometry()
        geom_ids = {int(g) for g in drawn.instances.geometry_indices}
        assert len(geom_ids) == 1
        assert drawn.products.emitted == n
        assert len(drawn.instances.geometry_indices) == n


def test_rotated_mapped_torus_copies_share_single_mesh_309(tmp_path) -> None:
    side = 32
    positions = np.zeros((48 * side, 3), dtype=np.float64)
    indices = np.zeros((48 * side * 2, 3), dtype=np.uint32)
    for v in range(side):
        for u in range(48):
            idx = v * 48 + u
            a = 2.0 * math.pi * u / 48.0
            b = 2.0 * math.pi * v / side
            r = 1.0 + 0.3 * math.cos(b)
            nxt = v * 48 + (u + 1) % 48
            up = ((v + 1) % side) * 48
            positions[idx] = [r * math.cos(a), r * math.sin(a), 0.3 * math.sin(b)]
            indices[2 * idx] = [idx, nxt, up + (u + 1) % 48]
            indices[2 * idx + 1] = [idx, up + (u + 1) % 48, up + u]

    path = tmp_path / "torus_309.ifc"
    model = slopifc.create("IFC4X3_ADD2", timestamp="2026-01-01T00:00:00Z")
    at = model.bootstrap("case").created_ids.bootstrap
    mesh_id = model.add_triangle_meshes(
        positions,
        indices,
        np.array([0, len(positions)], dtype=np.uint64),
        np.array([0, len(indices)], dtype=np.uint64),
        np.array([1], dtype=np.uint8),
    ).created_ids.row_ids[0]
    tx = model.transaction().begin()
    new = lambda kind, *a: Ref(tx.create_typed(kind, a))
    pt = lambda *p: new("IfcCartesianPoint", list(p))
    dr = lambda *p: new("IfcDirection", list(p))
    body = Ref(at.body_context)
    map_ref = new(
        "IfcRepresentationMap",
        new("IfcAxis2Placement3D", pt(0.0, 0.0, 0.0), None, None),
        new("IfcShapeRepresentation", body, "Body", "Tessellation", [Ref(int(mesh_id))]),
    )
    products = 12
    each = 256
    for p in range(products):
        items = []
        for k in range(each):
            c = math.cos(k / 50.0)
            s = math.sin(k / 50.0)
            op = new(
                "IfcCartesianTransformationOperator3D",
                dr(c, s, 0.0),
                dr(-s, c, 0.0),
                pt(0.0, 0.0, 2.0 * k),
                1.0,
                dr(0.0, 0.0, 1.0),
            )
            items.append(new("IfcMappedItem", map_ref, op))
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "MappedRepresentation", items)],
        )
        lp = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", pt(3.0 * p, 0.0, 0.0), None, None))
        tx.create_typed("IfcMember", [f"{1000 + p:022}", None, f"Row {p}", None, None, lp, shape, None, None])
    tx.publish()
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as f:
        geom = f.prepare_geometry()
        geom_ids = {int(g) for g in geom.instances.geometry_indices}
        assert len(geom_ids) == 1
        assert len(geom.instances.geometry_indices) == products * each
        assert len(geom.mesh(min(geom_ids)).triangles) == 3072
