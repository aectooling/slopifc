"""IFC4 presentation assignments on a tetrahedron, including face partitions."""
import pytest

import slopifc


def _tetrahedron(style):
    return ("""ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');
FILE_NAME('case.ifc','2026-01-01',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCLOCALPLACEMENT($,#2);
#4=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.),(0.,0.,1.)));
#5=IFCTRIANGULATEDFACESET(#4,$,.T.,((1,3,2),(1,2,4),(2,3,4),(3,1,4)),$);
#6=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#5));
#7=IFCPRODUCTDEFINITIONSHAPE($,$,(#6));
#8=IFCPLATE('0000000000000000000000',$,'Plate',$,$,#3,#7,$,$);
#9=IFCCOLOURRGBLIST(((1.,0.,0.),(0.,0.,1.)));
#10=IFCCOLOURRGB($,0.,1.,0.);
#11=IFCSURFACESTYLESHADING(#10,$);
#12=IFCSURFACESTYLE($,.BOTH.,(#11));
""" + style + "\nENDSEC;END-ISO-10303-21;").encode()


@pytest.mark.parametrize(("style", "expected"), [
    ("#13=IFCINDEXEDCOLOURMAP(#5,$,#9,(2,2,2,2));", {(0, 0, 1, 1): 4}),
    ("#13=IFCINDEXEDCOLOURMAP(#5,0.5,#9,(1,2,1,2));", {(1, 0, 0, 0.5): 2, (0, 0, 1, 0.5): 2}),
    ("#13=IFCPRESENTATIONLAYERWITHSTYLE('A',$,(#5),$,.T.,.F.,.F.,(#12));", {(0, 1, 0, 1): 4}),
    ("#13=IFCINDEXEDCOLOURMAP(#5,$,#9,(1,2,1,2));#14=IFCSTYLEDITEM(#5,(#12),$);", {(0, 1, 0, 1): 4}),
])
def test_face_materials_preserve_topology_and_opacity(style, expected):
    pytest.importorskip("numpy")
    with slopifc.open_bytes(_tetrahedron(style)) as model:
        g = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
    assert g.entities.express_ids.tolist() == [8]
    assert len(g.instances.entity_indices) == len(expected)
    triangles = {}
    for i, material in enumerate(g.instances.material_indices):
        mesh = g.instance_mesh(i)
        rgba = tuple(g.materials.rgba[int(material)])
        triangles[rgba] = len(mesh.triangles)
        if len(expected) > 1:
            # Only the red triangles contain both positive X and Y vertices.
            for triangle in mesh.vertices[mesh.triangles]:
                assert bool((triangle[:, :2].max(axis=0) == 1).all()) == bool(rgba[0])
    assert triangles == expected
