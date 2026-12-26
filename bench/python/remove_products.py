"""Compare one safe-delete batch with single removals on identical IFC4 bytes.

From the repo root, build the Python library with `zig build python -Doptimize=fast`
then run `python bench/python/remove_products.py --boxes 5000 --remove 500`.
"""
import argparse
from pathlib import Path
from statistics import median
import sys
from time import perf_counter

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "packages/python/src"))
import slopifc


def boxes(count):
    # Five rows per occurrence. All boxes use the same profile, direction and placement axis.
    rows = [
        "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;",
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);",
        "#3=IFCCARTESIANPOINT((0.,0.,0.));",
        "#4=IFCAXIS2PLACEMENT3D(#3,$,$);",
        "#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);",
    ]
    products = []
    for i in range(count):
        n = 6 + 5 * i
        rows.extend([
            f"#{n}=IFCEXTRUDEDAREASOLID(#2,$,#1,1.);",
            f"#{n+1}=IFCSHAPEREPRESENTATION(#5,'Body','SweptSolid',(#{n}));",
            f"#{n+2}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{n+1}));",
            f"#{n+3}=IFCLOCALPLACEMENT($,#4);",
            f"#{n+4}=IFCFURNITURE('{n+4:022d}',$,'Box',$,$,#{n+3},#{n+2},$,$);",
        ])
        products.append(n + 4)
    rows.append("ENDSEC;END-ISO-10303-21;")
    return "\n".join(rows).encode("ascii"), products


def measure(data, warmup, ids, batch, expected_removed):
    with slopifc.open_for_edit_bytes(data) as model:
        model.remove_product(warmup)  # Prepare indexes outside the timed region.
        start = perf_counter()
        if batch:
            result = model.remove_products(ids)
        else:
            for product in ids:
                model.remove_product(product)
        elapsed = (perf_counter() - start) * 1000
        if batch:
            assert result.editing.undo_count == 2
            assert result.removed_ids == expected_removed
        return elapsed, model.save_buffered().bytes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--boxes", type=int, default=5000)
    parser.add_argument("--remove", type=int, default=500)
    parser.add_argument("--repeat", type=int, default=3)
    args = parser.parse_args()
    if not 0 < args.remove < args.boxes or args.repeat < 1:
        parser.error("use 0 < remove < boxes (one box for warmup) and repeat >= 1")
    data, products = boxes(args.boxes)
    ids = products[:args.remove]
    # The warmup removes one box. Removing the last user also frees the
    # shared direction and profile. The context still owns the placement axis.
    shared = (1, 2) if args.remove == args.boxes - 1 else ()
    expected_removed = shared + tuple(row for product in ids for row in range(product - 4, product + 1))
    samples = {False: [], True: []}
    for trial in range(args.repeat):
        outputs = []
        for batch in (False, True) if trial % 2 == 0 else (True, False):
            elapsed, output = measure(data, products[-1], ids, batch, expected_removed)
            samples[batch].append(elapsed)
            outputs.append(output)
        assert outputs[0] == outputs[1], "saved IFC differs between batch and sequential removal"
    single, batch = median(samples[False]), median(samples[True])
    print(f"{args.remove} of {args.boxes} shaped boxes, median of {args.repeat} runs")
    print(f"Sequential {single:.2f} ms, batch {batch:.2f} ms ({single / batch:.1f}x), identical output")


if __name__ == "__main__":
    main()
