"""Exercise text export worker stacks with right-nested Boolean operands."""
import argparse
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "2027-01-02-export-throughput"))
from modes import export


def make_model(path, count, depth=200):
    # The same alternating boxes as the geometry suite's nested difference test.
    # Each product has a separate placement and shares the operand tree.
    with path.open("w", encoding="ascii", newline="\n") as f:
        f.write("""ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');
FILE_NAME('nested','2027',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));
ENDSEC;DATA;
#1=IFCPROJECT('0000000000000000000001',$,'Nested',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCDIRECTION((0.,0.,1.));
""")
        for width in range(1, depth + 2):
            i = 10 + width * 5
            f.write(f"""#{i}=IFCCARTESIANPOINT(({width / 2},0.5,0.));
#{i+1}=IFCAXIS2PLACEMENT3D(#{i},$,$);
#{i+2}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{width}.,1.);
#{i+3}=IFCEXTRUDEDAREASOLID(#{i+2},#{i+1},#7,1.);
""")
            if width == 1:
                shape = i + 3
            else:
                f.write(f"#{i+4}=IFCBOOLEANRESULT(.DIFFERENCE.,#{i+3},#{shape});\n")
                shape = i + 4
        for n in range(count):
            i = shape + 1 + n * 6
            f.write(f"""#{i}=IFCCARTESIANPOINT((0.,{2*n}.,0.));
#{i+1}=IFCAXIS2PLACEMENT3D(#{i},$,$);
#{i+2}=IFCLOCALPLACEMENT($,#{i+1});
#{i+3}=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#{shape}));
#{i+4}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{i+3}));
#{i+5}=IFCBUILDINGELEMENTPROXY('{i+5:022d}',$,'Nested',$,$,#{i+2},#{i+4},$,$);
""")
        f.write("ENDSEC;END-ISO-10303-21;\n")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("reference", type=Path)
    p.add_argument("candidate", type=Path)
    args = p.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        model = root / "nested.ifc"
        count = 8
        make_model(model, count)
        for fmt in ("obj", "dxf", "step"):
            for opts in ([], ["--geometry-mode", "strict"]):
                baseline = export(root, args.reference.resolve(), model, fmt, opts, 1)
                candidate = export(root, args.candidate.resolve(), model, fmt, opts, 8)
                if baseline[0] or baseline != candidate:
                    raise ValueError((fmt, opts, baseline, candidate))
                products = json.loads((root / "geometry.json").read_bytes())["counts"]["products"]
                if products["complete"] != count:
                    raise ValueError((fmt, opts, products))
                print(fmt, opts, "matched", count, "complete products")
