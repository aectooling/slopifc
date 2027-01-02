"""Independently decode the 54 DXF modes on two translated columns (ezdxf 1.4.5)."""
import argparse
from itertools import product
from pathlib import Path
import subprocess
import tempfile

import ezdxf
import numpy as np


def decode(path, geometry, layers, colors, units):
    doc = ezdxf.readfile(path)
    audit = doc.audit()
    if audit.errors or audit.fixes:
        raise ValueError((audit.errors, audit.fixes))
    expected = {"class": {"IFCCOLUMN"}, "product": {"P100", "P4294967396"}, "single": {"0"}}
    entities = list(doc.modelspace())
    assert {e.dxf.layer for e in entities} == expected[layers]
    triangles = []
    for e in entities:
        assert e.dxf.color == (112 if colors == "item" else 256)
        if colors == "none":
            assert doc.layers.get(e.dxf.layer).dxf.color == 7
        if geometry == "faces":
            assert e.dxftype() == "3DFACE" and e.dxf.vtx2 == e.dxf.vtx3
            triangles.append(e.wcs_vertices())
        else:
            assert e.is_poly_face_mesh
            for face in e.faces():
                triangles.append([v.dxf.location for v in face[:-1]])
    data = np.array(triangles) * (1000 if units == "m" else 1)
    assert data.shape == (24, 3, 3)
    np.testing.assert_allclose(data.min(axis=(0, 1)), [999800, 1999700, 0], rtol=0, atol=1e-8)
    np.testing.assert_allclose(data.max(axis=(0, 1)), [1002200, 2000300, 3000], rtol=0, atol=1e-8)
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    args = parser.parse_args()
    reference = None
    source = Path(__file__).resolve().parents[3] / "src/slopifc/testing/geometry.ifc.txt"
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "columns.dxf"
        modes = product(("polyface", "faces"), ("class", "single", "product"),
                        ("item", "layer", "none"), ("model", "m", "mm"))
        for geometry, layers, colors, units in modes:
            subprocess.run([args.exe.resolve(), "convert", source, "-o", path,
                            "--dxf-geometry", geometry, "--dxf-layers", layers,
                            "--dxf-colors", colors, "--dxf-units", units],
                           check=True, stdout=subprocess.DEVNULL)
            data = decode(path, geometry, layers, colors, units)
            if reference is None:
                reference = data
            np.testing.assert_allclose(data, reference, rtol=0, atol=1e-8)
    print("All 54 combinations passed with ezdxf", ezdxf.__version__)
