#!/usr/bin/env python3
"""Exercise the public Python API from an installed wheel."""

import slopifc


SOURCE = b"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('wheel smoke test'),'2;1');
FILE_NAME('wheel.ifc','2026-01-01',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPERSON($,$,'Wheel',$,$,$,$,$);
ENDSEC;
END-ISO-10303-21;
"""

assert slopifc.version() == f"slopifc {slopifc.__version__}"
with slopifc.open_bytes(SOURCE) as model:
    assert model.schema == "IFC4"
    assert model.by_id(1).is_a("IFCPERSON")
    assert len(model) == 1
print(f"slopifc {slopifc.__version__} wheel smoke test passed")

# The wheel ships the native edit ABI v1 and its header.
edit_source = SOURCE.replace(
    b"#1=IFCPERSON($,$,'Wheel',$,$,$,$,$);",
    b"#9=IFCWALL('0123456789ABCDEFGHIJKL',$,'Old',$,$,$,$,$,.NOTDEFINED.);",
)
with slopifc.open_for_edit_bytes(edit_source) as model:
    result = model.set_attribute(9, "Name", "New", expected_revision=0)
    assert result.revision == 1 and model.by_id(9).Name == "New"
    saved = model.save_buffered()
    model.mark_saved(saved)
    saved.receipt.release()
    assert b"'New'" in saved.bytes and not model.get_state().dirty
print("Python edit wheel smoke test passed")

# Exercise geometry in release environments with the optional NumPy extra.
try:
    import numpy
except ImportError:
    numpy = None
if numpy is not None:
    geometry_source = SOURCE.replace(
        b"#1=IFCPERSON($,$,'Wheel',$,$,$,$,$);",
        b"#1=IFCCARTESIANPOINT((0.,0.,0.));"
        b"#2=IFCDIRECTION((0.,0.,1.));"
        b"#3=IFCAXIS2PLACEMENT3D(#1,$,$);"
        b"#4=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);"
        b"#5=IFCEXTRUDEDAREASOLID(#4,#3,#2,4.);"
        b"#6=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#5));"
        b"#7=IFCPRODUCTDEFINITIONSHAPE($,$,(#6));"
        b"#8=IFCWALL('wall',$,$,$,$,$,#7,$,$);"
    )
    with slopifc.open_bytes(geometry_source) as model:
        geometry = model.prepare_geometry()
    assert len(geometry.instances) == 1
    assert geometry.entities.express_ids.tolist() == [8]
    mesh = geometry.instance_mesh(0)
    assert mesh.triangles.shape[0] > 0
    numpy.testing.assert_allclose(numpy.ptp(mesh.vertices, axis=0), [2, 3, 4])
    print("Python geometry wheel smoke test passed")
