"""Check a later repair-geometry build against the 23 results pinned in slivers.jsonl.

Geometry may change and coverage may grow. Products, items, materials and clean
diagnostics may not be lost. Split plate checks need IfcOpenShell and numpy. Each model gives one JSON line, with any "problems".
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from itertools import repeat
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from geometry import check, digest, export, obj, repair, strict_exit
from recovery import correct
from slivers import inspect_glb, read_glb


def glb_contents(path):
    """Return materials by product, and by product and representation item."""
    doc, _ = read_glb(path)
    looks = [json.dumps(m, sort_keys=True) for m in doc.get("materials", [])]
    products, items = defaultdict(set), defaultdict(set)
    for node in doc["nodes"]:
        if "mesh" in node:
            used = {looks[p["material"]] if "material" in p else None
                    for p in doc["meshes"][node["mesh"]]["primitives"]}
            product = int(node["extras"]["ifcExpressId"])
            products[product] |= used
            items[product, int(node["extras"]["ifcRepresentationItemId"])] |= used
    return products, items


def obj_contents(path):
    """Return resolved materials by product, and every material definition."""
    blocks = path.with_suffix(".mtl").read_bytes().split(b"newmtl ")[1:]
    looks = {name.strip(): body.strip() for name, _, body in (b.partition(b"\n") for b in blocks)}
    products = defaultdict(set)
    product = None
    with path.open("rb") as stream:
        for line in stream:
            if line.startswith(b"o "):
                product = int(re.fullmatch(rb"o [^_]+_(\d+)(?:_\d+)*", line.strip())[1])
            elif line.startswith(b"usemtl "):
                name = line[7:].strip()
                products[product].add((name, looks[name]))
    return products, set(looks.items())


def diagnostics(path):
    found = Counter()
    for r in json.loads(path.read_bytes())["records"]:
        if r["reason"] != "absent_representation":
            found[int(r["product_id"]), r["reason"], r["detail"]] += r["occurrences"]
    return found


def breps(path):
    return set(map(int, re.findall(rb"#(\d+)\s*=\s*IFCFACETEDBREP\s*\(", path.read_bytes())))


def snapshot(exe, source, fmt):
    data, triangles = export(exe, source, fmt)
    target = source.parent / ("m." + fmt)
    reported = diagnostics(source.parent / "report.json")
    # export() repeats the conversion without a report, over the same file.
    if fmt == "glb":
        same = digest(target) == data["mesh_sha256"]
        contents = glb_contents(target)
    else:
        same = obj(target.read_bytes())[1] == data["mesh_sha256"]
        contents = obj_contents(target)
    return data, triangles, reported, same, contents


def missing(old, new):
    """Entries of a mapping to sets which the newer mapping does not contain."""
    return sorted(k for k, values in old.items() if not values <= new.get(k, set()))


def verify_shells(path, previous, count):
    """Check the split plate shells independently, using STEP point IDs."""
    import ifcopenshell
    import numpy as np

    model = ifcopenshell.open(str(path))
    shells = {}
    for product, _, detail in previous:
        if detail != "self_intersecting_loop":
            continue
        plate = model.by_id(product)
        if not plate.is_a("IfcPlate"):
            continue
        for rep in plate.Representation.Representations:
            if rep.RepresentationIdentifier == "Body":
                for item in model.traverse(rep):
                    if item.is_a("IfcConnectedFaceSet"):
                        shells[item.id()] = item
    check(len(shells) == 2 * count, "unexpected plate shell count")
    for shell in shells.values():
        edges = Counter()
        volume = 0.0
        origin = None
        for face in shell.CfsFaces:
            for bound in face.Bounds:
                loop = list(bound.Bound.Polygon)
                if not bound.Orientation:
                    loop.reverse()
                points = np.array([p.Coordinates for p in loop], dtype=float)
                if origin is None:
                    origin = points[0].copy()
                points -= origin
                volume += np.cross(points[:-1], points[1:]).sum(axis=0).dot(points[0]) / 6
                edges.update((a.id(), b.id()) for a, b in zip(loop, loop[1:] + loop[:1]))
        check(volume > 0 and np.isfinite(volume), f"invalid volume in shell #{shell.id()}")
        check(all(a != b and n == edges[b, a] == 1 for (a, b), n in edges.items()),
              f"unpaired edge in shell #{shell.id()}")
    return dict(Counter(s.is_a() for s in shells.values()))


def audit(before, after, source, row, root):
    problems = []

    def expect(ok, name, detail=None):
        if not ok:
            problems.append([name] if detail is None else [name, detail])

    raw, old, fixed = (root / name / source.name for name in ("raw", "before", "after"))
    for path in (raw, old, fixed):
        path.parent.mkdir()
    shutil.copyfile(source, raw)
    correct(before, raw, old)
    check(digest(old) == row["repaired_sha256"], "baseline repair differs from slivers.jsonl")
    summary = correct(after, raw, fixed)
    identity = digest(fixed)
    again, faces = root / "again.ifc", root / "faces.ifc"
    correct(after, fixed, again)
    expect(digest(again) == identity, "second pass changed the file")
    repair(after, raw, faces)
    expect(digest(faces) == row["faces_sha256"], "repair-faces output changed")
    expect(digest(raw) == digest(source) == row["sha256"], "source changed")
    expect(digest(fixed) == identity, "second pass changed its input")

    pinched = re.search(r"(\d+) pinched prism", summary)
    # Older summaries do not state this count. The GLB checks below still apply.
    pinched = int(pinched[1]) if pinched else None
    added = breps(fixed) - breps(old)
    expect(pinched is None or len(added) <= pinched, "more new B-reps than split prisms", [len(added), pinched])
    result = dict(model=source.name, sha256=row["sha256"], repaired_sha256=identity,
                  changed=identity != row["repaired_sha256"], pinched=pinched, new_breps=len(added))
    emitted = {}
    for fmt in ("obj", "glb"):
        prior, previous, was, _, held = snapshot(before, old, fmt)
        check(prior["mesh_sha256"] == row[fmt]["mesh_sha256"], "baseline mesh differs from slivers.jsonl")
        data, products, now, same, holds = snapshot(after, fixed, fmt)
        emitted[fmt] = products.keys()
        expect(same, fmt + " default and reported meshes differ")
        expect(data["default_exit"] == 0, fmt + " default export incomplete")
        lost = sorted(previous.keys() - products.keys())
        expect(not lost, fmt + " lost products", lost[:10])
        lost = missing(held[0], holds[0])
        expect(not lost, fmt + " products lost materials", lost[:10])
        # A product absent before may bring its own diagnostics.
        worse = [[*k, n] for k, n in sorted((now - was).items()) if k[0] in previous]
        expect(not worse, fmt + " new product diagnostics", worse[:10])
        expect(data["products"]["complete"] >= prior["products"]["complete"], fmt + " fewer complete products")
        a, b = prior["items"], data["items"]
        growth = b["attempted_items"] - a["attempted_items"]
        gaps = [x["attempted_items"] - x["emitted_items"] for x in (a, b)]
        expect(growth >= 0 and gaps[1] <= gaps[0], fmt + " lost items", [growth, *gaps])
        expect(b["unsupported_items"] <= a["unsupported_items"], fmt + " more unsupported items")
        expect(bool(growth) == bool(added), fmt + " item growth does not match new B-reps", [growth, len(added)])

        # strict_exit() also checks that a refusal keeps the previous files.
        strict = strict_exit(after, fixed, fmt)
        expect(strict <= row[fmt]["strict_exit"], fmt + " strict regression")
        expect(strict or not now, fmt + " strict accepted reported damage")
        result[fmt] = dict(mesh_sha256=data["mesh_sha256"], objects=len(products),
                           triangles=[prior["triangles"], data["triangles"]],
                           partial=[prior["products"]["partial"], data["products"]["partial"]],
                           items=[a["emitted_items"], b["emitted_items"]],
                           strict=[row[fmt]["strict_exit"], strict],
                           details=data["details"])
        if fmt == "obj":
            lost = sorted(name.decode("utf-8", "replace") for name, _ in held[1] - holds[1])
            expect(not lost, "obj lost material definitions", lost[:10])
            continue

        if pinched:
            result["verified_shells"] = verify_shells(fixed, was, pinched)
        lost = missing(held[1], holds[1])
        expect(not lost, "glb lost items or their materials", lost[:10])
        extra = holds[1].keys() - held[1].keys()
        strange = sorted(k for k in extra if k[0] in previous and k[1] not in added)
        expect(not strange, "glb unexpected new items", strange[:10])
        unused = sorted(added - {item for _, item in extra})
        expect(not unused, "glb new B-reps not exported", unused[:10])
        restyled = sorted(k for k in extra if k[1] in added and not holds[1][k] <= held[0].get(k[0], set()))
        expect(not restyled, "glb new B-reps with other materials", restyled[:10])

        (base, losses, _), (stats, current, _) = (inspect_glb(p.parent / "m.glb") for p in (old, fixed))
        expect(not current - losses, "glb new reversals or collapses", (current - losses).most_common(10))
        expect(stats["local_flat"] <= base["local_flat"], "glb more flat local triangles",
               [base["local_flat"], stats["local_flat"]])
        flagged = Counter()
        for (product, _, detail), n in now.items():
            if detail in ("render_sliver", "render_damage"):
                flagged[str(product)] += n
        expect(not current - flagged, "glb unreported reversals or collapses", (current - flagged).most_common(10))
        result["placement"] = {k: [base[k], stats[k]] for k in ("flat", "reversed", "local_flat")}
    expect(emitted["obj"] == emitted["glb"], "OBJ and GLB products differ")
    if problems:
        result["problems"] = problems
    return result


def verify(before, after, source, row):
    try:
        check(source.is_file() and digest(source) == row["sha256"], "missing or unexpected input")
        with tempfile.TemporaryDirectory() as tmp:
            return audit(before, after, source, row, Path(tmp))
    except ValueError as error:
        reason = str(error)
    except subprocess.SubprocessError as error:
        # The full command contains local paths.
        reason = [type(error).__name__, error.cmd[1], getattr(error, "returncode", None)]
    return dict(model=row["model"], problems=[["stopped", reason]])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--web", type=Path, required=True)
    parser.add_argument("--gni", type=Path, required=True)
    parser.add_argument("--models", nargs="+")
    parser.add_argument("--jobs", type=int, default=4, help="models checked at once")
    options = parser.parse_args()
    os.environ["SLOPIFC_OBJ_THREADS"] = "8"
    rows = list(map(json.loads, Path(__file__).with_name("slivers.jsonl").read_bytes().splitlines()))
    check(len(rows) == len({r["model"] for r in rows}) == 23, "expected 23 models")
    if options.models:
        check(set(options.models) <= {r["model"] for r in rows}, "unknown model")
        rows = [r for r in rows if r["model"] in options.models]
    sources = [next((p for p in (options.web / r["model"], options.gni / r["model"]) if p.is_file()),
                    options.web / r["model"]) for r in rows]
    programs = repeat(options.before.resolve(strict=True)), repeat(options.after.resolve(strict=True))
    failed = False
    with ProcessPoolExecutor(options.jobs) as pool:
        for result in pool.map(verify, *programs, sources, rows):
            failed |= "problems" in result
            print(json.dumps(result, separators=(",", ":")), flush=True)
    raise SystemExit(failed)


if __name__ == "__main__":
    main()
