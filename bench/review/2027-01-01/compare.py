"""Alternate two slopifc CLIs on identical inputs. Verify every exported byte."""
import argparse
import hashlib
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import tempfile
import time

FIXTURE = Path(__file__).resolve().parents[3] / "src/slopifc/testing/geometry.ifc.txt"


def palette(path, count, collide):
    # The same mapped column, with a distinct surface style per occurrence.
    source = FIXTURE.read_text()
    with path.open("w", encoding="ascii", newline="\n") as f:
        f.write(source.split("#15=")[0])
        for i in range(count):
            n = 100 + i * 8
            label = "paint" if collide else f"paint{i}"
            f.write(
                f"#{n}=IFCMAPPEDITEM(#13,#14);\n"
                f"#{n+1}=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#{n}));\n"
                f"#{n+2}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{n+1}));\n"
                f"#{n+3}=IFCCOLUMN('{i:022d}',$,'Column',$,$,$,#{n+2},$,.COLUMN.);\n"
                f"#{n+4}=IFCCOLOURRGB($,{i/count:.9f},0.5,0.2);\n"
                f"#{n+5}=IFCSURFACESTYLESHADING(#{n+4});\n"
                f"#{n+6}=IFCSURFACESTYLE('{label}',.BOTH.,(#{n+5}));\n"
                f"#{n+7}=IFCSTYLEDITEM(#{n},(#{n+6}),$);\n"
            )
        f.write("ENDSEC;\nEND-ISO-10303-21;\n")


def points(path, rows=200_000):
    """A row-oriented mesh control with typed points."""
    fixture = FIXTURE.read_text()
    with path.open("w", encoding="ascii", newline="\n") as f:
        f.write(fixture.split("ENDSEC;\nEND-ISO")[0])
        for i in range(rows):
            f.write(f"#{i + 101}=IFCCARTESIANPOINT(({i}.5,{i % 127}.,0.));\n")
        f.write("ENDSEC;\nEND-ISO-10303-21;\n")


def facets(path, count=4096):
    """Independent triangles with changing slopes force several cache grows."""
    vertices = ",".join(
        f"({i}.,0.,0.),({i}.5,0.,0.),({i}.,1.,{i/count:.9f})"
        for i in range(count)
    )
    faces = ",".join(f"({k},{k+1},{k+2})" for k in range(1, 3 * count, 3))
    path.write_text(
        FIXTURE.read_text().split("#10=")[0]
        + f"#10=IFCCARTESIANPOINTLIST3D(({vertices}));\n"
        f"#11=IFCTRIANGULATEDFACESET(#10,$,.F.,({faces}),$);\n"
        "#12=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#11));\n"
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));\n"
        "#14=IFCSLAB('slab',$,$,$,$,$,#13,$,.FLOOR.);\n"
        "ENDSEC;\nEND-ISO-10303-21;\n",
        encoding="ascii", newline="\n",
    )


def compare(exes, source, fmt, root, repeat, materials=None):
    output = root / ("model." + fmt)
    files = [output, output.with_suffix(".mtl")] if fmt == "obj" else [output]
    # Generated filenames in OBJ/JSON must be identical across runs.
    src = source.name if source.parent == root else source.resolve()
    args = ["convert", src, "-o", output] if fmt != "parse" else ["parse", src]
    times = [[], []]
    expected = None
    for i in range(repeat + 1):
        for which in ([0, 1] if i % 2 == 0 else [1, 0]):
            for file in files:
                file.unlink(missing_ok=True)
            start = time.perf_counter_ns()
            process = subprocess.run([exes[which], *args], check=True, cwd=root,
                                     stdout=subprocess.PIPE)
            elapsed = (time.perf_counter_ns() - start) / 1e6
            if i:
                times[which].append(round(elapsed, 3))
            digests = [hashlib.sha256(process.stdout).hexdigest()] if fmt == "parse" else []
            for file in ([] if fmt == "parse" else files):
                with file.open("rb") as f:
                    digests.append(hashlib.file_digest(f, "sha256").hexdigest())
            if expected is not None and expected != digests:
                raise ValueError(f"Output mismatch for {source} {fmt} on {exes[which]}")
            expected = digests
            if materials and fmt == "obj" and files[1].read_bytes().count(b"newmtl ") != materials:
                raise ValueError("Fixture did not produce the expected palette")
            if source == root / "facets.ifc" and output.read_bytes().count(b"\nvn ") != 4096:
                raise ValueError("Fixture did not exercise normal table growth")
    print(json.dumps(dict(source=source.name, format=fmt, workers=int(os.environ["SLOPIFC_OBJ_THREADS"]),
                          samples_ms=times,
                          medians_ms=list(map(median, times)), sha256=expected)), flush=True)
    return expected


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("baseline", type=Path)
    p.add_argument("candidate", type=Path)
    p.add_argument("--repeat", type=int, default=9)
    p.add_argument("--count", type=int, default=4000)
    p.add_argument("--extra", type=Path, action="append", default=[])
    p.add_argument("--worker-sweep", action="store_true",
                   help="only measure OBJ with 1, 2, 4, 8, 16 and 32 workers")
    opts = p.parse_args()
    if opts.repeat < 1 or not 1 <= opts.count <= 1_000_000:
        p.error("repeat must be positive and count must be between 1 and 1000000")
    os.environ["SLOPIFC_OBJ_THREADS"] = "4"
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        exes = [opts.baseline.resolve(), opts.candidate.resolve()]
        if opts.worker_sweep:
            for count in (40, opts.count):
                src = root / f"workers-{count}.ifc"
                palette(src, count, False)
                reference = None
                for workers in (1, 2, 4, 8, 16, 32):
                    os.environ["SLOPIFC_OBJ_THREADS"] = str(workers)
                    digest = compare(exes, src, "obj", root, opts.repeat, count)
                    if reference is not None and digest != reference:
                        raise ValueError(f"Output changed with {workers} workers")
                    reference = digest
            return
        for name, collide in [("collisions", True), ("distinct", False)]:
            src = root / f"{name}.ifc"
            palette(src, opts.count, collide)
            compare(exes, src, "obj", root, opts.repeat, opts.count)
            compare(exes, src, "glb", root, opts.repeat)
        compare(exes, FIXTURE, "obj", root, opts.repeat)
        src = root / "facets.ifc"
        facets(src)
        compare(exes, src, "obj", root, opts.repeat)
        src = root / "points.ifc"
        points(src)
        for fmt in ("parse", "json"):
            compare(exes, src, fmt, root, opts.repeat)
        for src in opts.extra:
            for fmt in ("parse", "json", "obj"):
                compare(exes, src, fmt, root, opts.repeat)


if __name__ == "__main__":
    main()
