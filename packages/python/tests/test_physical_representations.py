"""Default physical geometry and coverage for non-body representations (#134)."""

import pytest

import slopifc
from slopifc.edit_values import Ref


def test_axis_and_footprint_only_products(tmp_path):
    model = slopifc.create("IFC4X3_ADD2")
    boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        def new(kind, *args):
            return Ref(tx.create_typed(kind, args))

        line = new("IfcPolyline", [
            new("IfcCartesianPoint", [0.0, 0.0, 0.0]),
            new("IfcCartesianPoint", [0.0, 0.0, -20.0]),
        ])
        for kind, name in (("IfcBorehole", "Axis"), ("IfcWall", "Axis"), ("IfcWall", "FootPrint")):
            rep = new("IfcShapeRepresentation", Ref(boot.body_context), name, "Curve3D", [line])
            shape = new("IfcProductDefinitionShape", None, None, [rep])
            tail = (None,) if kind == "IfcBorehole" else (None, None)
            product = new(kind, slopifc.generate_global_id(), None, name, None, None, None, shape, *tail)
            new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None,
                [product], Ref(boot.storey))
    path = tmp_path / "axis.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        for mode in ("best_effort", "strict"):
            geometry = file.prepare_geometry(slopifc.GeometryOptions(diagnostics=mode, diagnostic_capacity=9))
            assert geometry.report["records"] == []
            assert geometry.products == slopifc.ProductCounts(0, 0, 0)
            assert len(geometry.instances) == 0


def _wall(representations):
    return slopifc.open_bytes(f"""ISO-10303-21;
HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
#4=IFCCARTESIANPOINT((4.,0.,0.));
#5=IFCPOLYLINE((#1,#4));
#6=IFCDIRECTION((0.,0.,1.));
#7=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,0.2);
#8=IFCEXTRUDEDAREASOLID(#7,#2,#6,3.);
#9=IFCEXTRUDEDAREASOLID(#7,#2,#6,5.);
#10=IFCSHAPEREPRESENTATION(#3,'AXis','Curve3D',(#5));
#11=IFCSHAPEREPRESENTATION(#3,'cLeArAnCe','SweptSolid',(#9));
#12=IFCSHAPEREPRESENTATION(#3,'bOdY','SweptSolid',(#8));
#13=IFCSHAPEREPRESENTATION(#3,'Body','Curve3D',(#5));
#14=IFCSHAPEREPRESENTATION(#3,'Bdy','SweptSolid',(#8));
#20=IFCPRODUCTDEFINITIONSHAPE($,$,({representations}));
#21=IFCWALLELEMENTEDCASE('parent',$,$,$,$,$,#20,$,$);
#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#10,#12,#11));
#23=IFCBUILDINGELEMENTPART('part',$,$,$,$,$,#22,$,$);
#24=IFCRELAGGREGATES('rel',$,$,$,#21,(#23));
ENDSEC;END-ISO-10303-21;""".encode())


@pytest.mark.parametrize("roots", ["#10", "#11", "#11,#10", "#10,#11"])
def test_wall_with_bodies_in_its_parts(roots):
    with _wall(roots) as file:
        for mode in ("off", "best_effort", "strict"):
            options = slopifc.GeometryOptions(diagnostics=mode, diagnostic_capacity=0 if mode == "off" else 9)
            geometry = file.prepare_geometry(options)
            assert geometry.entities.express_ids[geometry.instances.entity_indices].tolist() == [23]
            assert geometry.geometries.representation_item_ids[geometry.instances.geometry_indices].tolist() == [8]
            assert geometry.products == slopifc.ProductCounts(1, 1, 0)
            if mode != "off":
                assert geometry.report["records"] == []


def test_unsupported_body_is_reported_once_and_clearance_cannot_replace_it():
    with _wall("#11,#13,#10") as file:
        geometry = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        assert geometry.entities.express_ids[geometry.instances.entity_indices].tolist() == [23]
        assert geometry.products == slopifc.ProductCounts(2, 1, 1)
        record, = geometry.report["records"]
        assert (record["product_id"], record["item_id"], record["occurrences"]) == ("21", "5", 1)
        assert (record["reason"], record["detail"], record["origin"]) == (
            "unsupported_item", "unsupported_type", "engine")
        with pytest.raises(slopifc.GeometryError, match="IncompleteGeometry"):
            file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


def test_misnamed_body_still_draws_without_clearance():
    with _wall("#11,#14,#10") as file:
        geometry = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        assert geometry.geometries.representation_item_ids[geometry.instances.geometry_indices].tolist() == [8, 8]
        record, = geometry.report["records"]
        assert (record["product_id"], record["reason"], record["detail"]) == (
            "21", "representation_fallback", "alternate_representation")


def test_missing_representation_beside_axis_still_fails():
    with _wall("#10,#999") as file:
        geometry = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        record, = geometry.report["records"]
        assert (record["product_id"], record["reason"], record["sub_id"]) == ("21", "missing_reference", "999")
        with pytest.raises(slopifc.GeometryError, match="IncompleteGeometry"):
            file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
