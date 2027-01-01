"""Check geometry repairs against the same IFC files as geometry.py."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from geometry import check, digest, export, repair, strict_exit


def correct(exe, source, target):
    run = subprocess.run([exe, "repair-geometry", source, "-o", target],
                         capture_output=True, timeout=240, check=True)
    return run.stdout.decode().splitlines()[0]


def audit(before, after, source, root):
    # Separate folders prevent an earlier export or stale sidecar from
    # satisfying a later check. Use the same output basename for materials.
    raw, old, fixed = (root / name / source.name for name in ("original", "prior", "corrected"))
    for path in (raw, old, fixed):
        path.parent.mkdir()
    shutil.copyfile(source, raw)
    identity = digest(raw)
    repair(before, raw, old)
    summary = correct(after, raw, fixed)
    check(digest(raw) == identity, "repair changed the source")
    second = root / "again.ifc"
    correct(after, fixed, second)
    check(digest(fixed) == digest(second), (source.name, "second repair changed the result"))
    result = dict(model=source.name, sha256=identity, repaired_sha256=digest(fixed), changes=summary)
    for fmt in ("obj", "glb"):
        prior, previous = export(before, old, fmt)
        original, regular = export(after, raw, fmt)
        corrected, products = export(after, fixed, fmt)
        check(corrected["default_exit"] == 0, (source.name, fmt, "incomplete after repair"))
        check(previous.keys() == regular.keys() == products.keys(), (source.name, fmt, "product IDs changed"))
        if fmt == "obj":
            check(prior["mtl_sha256"] == corrected["mtl_sha256"], (source.name, "materials changed"))
        check(corrected["items"]["unsupported_items"] <= prior["items"]["unsupported_items"],
              (source.name, fmt, "more unsupported items"))
        for data, path in ((original, raw), (corrected, fixed)):
            data["strict_exit"] = strict_exit(after, path, fmt)
        # A cut which previously covered a void with a separate surface
        # and a repaired outline can yield different numbers of triangles.
        changes = {k: [previous[k], products[k]] for k in sorted(products) if previous[k] != products[k]}
        result[fmt] = dict(prior=prior, original=original, corrected=corrected, triangle_changes=changes)
        if fmt == "obj":
            obj_ids = products.keys()
        else:
            check(products.keys() == obj_ids, (source.name, "OBJ and GLB product IDs differ"))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--web", type=Path, required=True)
    parser.add_argument("--gni", type=Path, required=True)
    parser.add_argument("--models", nargs="+")
    options = parser.parse_args()
    os.environ["SLOPIFC_OBJ_THREADS"] = "8"
    corpus = Path(__file__).with_name("geometry.jsonl")
    rows = list(map(json.loads, corpus.read_bytes().splitlines()))
    check(len(rows) == len({row["model"] for row in rows}) == 23, "expected 23 source files")
    if options.models:
        check(set(options.models) <= {row["model"] for row in rows}, "unknown model")
    for row in rows:
        name = row["model"]
        if options.models and name not in options.models:
            continue
        path = options.web / name
        if not path.is_file():
            path = options.gni / name
        check(digest(path) == row["sha256"], (name, "unexpected input"))
        with tempfile.TemporaryDirectory() as tmp:
            result = audit(options.before.resolve(), options.after.resolve(), path, Path(tmp))
            print(json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
