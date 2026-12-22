#!/usr/bin/env python3
"""Fail when the slopifc bindings disagree about the same IFC file. See README.md."""
import argparse
import json
import math
import shutil
import subprocess
import sys
from collections import defaultdict, namedtuple
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
FIXTURES = sorted(p for p in (ROOT / "testdata").rglob("*") if p.name.endswith((".ifc", ".ifc.txt")))

# Floats agree when |a - b| <= ABSOLUTE + RELATIVE * max(|a|, |b|), in metres or cubic metres.
ABSOLUTE, RELATIVE = 1e-5, 1e-7

# Each section is compared with the first surface in this order that offers it.
SURFACES = {
    "c": [sys.executable, HERE / "dump_c.py"],
    "python": [sys.executable, HERE / "dump_python.py"],
    "dotnet": ["dotnet", "run", "-c", "Release", "--project", HERE / "dotnet", "--"],
    "wasm": ["node", HERE / "dump_wasm.mjs"],
    "cli": [sys.executable, HERE / "dump_cli.py"],
}

# "default" passes no geometry options; the other two set coordinate-to-origin off and on.
MODES = ("default", "as-placed", "to-origin")
SECTIONS = ["file", "types", "products", "properties", "columns", *(f"{kind} {mode}" for mode in MODES for kind in ("geometry", "origin"))]
# What a surface has no way to report. Anything else that is missing from a dump is an error.
NOT_OFFERED = {
    "c": {"geometry default", "origin default"},  # prepare always takes explicit flags
    "wasm": {"properties", "columns"},
    "cli": {"properties", "columns", "geometry default", "geometry to-origin", *(f"origin {mode}" for mode in MODES)},
}

# Which of the other two modes every binding uses when no geometry options are passed.
DEFAULT_MODE = "to-origin"

Difference = namedtuple("Difference", "surface file section entity field value reference expected")


def measure(geometry):
    """Triangle count, world bounding box and signed volume of every exported product."""
    corners = defaultdict(list)
    world = geometry["world_from_model"]
    for instance in geometry["instances"]:
        m = [sum(world[k * 4 + row] * instance["matrix"][col * 4 + k] for k in range(4))
             for col in range(4) for row in range(4)]
        p = instance["positions"]
        points = [[m[row] * p[i] + m[4 + row] * p[i + 1] + m[8 + row] * p[i + 2] + m[12 + row] for row in range(3)]
                  for i in range(0, len(p), 3)]
        t = instance["triangles"]
        for i in range(0, len(t), 3):
            a, b, c = (points[index] for index in t[i:i + 3])
            corners[instance["product"]] += (a, c, b) if instance["reflected"] else (a, b, c)
        corners[instance["product"]]  # an instance without triangles still exports its product
    rows = {}
    for product, points in corners.items():
        volume = 0.0
        for i in range(0, len(points), 3):  # relative to the first point, to keep precision far from the origin
            a, b, c = ([x - o for x, o in zip(point, points[0])] for point in points[i:i + 3])
            volume += (a[0] * (b[1] * c[2] - b[2] * c[1]) + a[1] * (b[2] * c[0] - b[0] * c[2])
                       + a[2] * (b[0] * c[1] - b[1] * c[0])) / 6
        axes = list(zip(*points))
        rows["#" + product] = {"triangles": len(points) // 3, "bbox min": [min(axis) for axis in axes],
                               "bbox max": [max(axis) for axis in axes], "volume": volume}
    return rows


def tabulate(surface, dump):
    """One dump as {section: {entity: {field: value}}}, with exactly the sections the surface offers."""
    table = {"file": {"-": {"schema": dump["schema"], "entity count": dump["count"]}},
             "types": {name: {"count": count} for name, count in dump["types"].items()},
             "products": {"#" + entity: row for entity, row in dump["products"].items()}}
    if "properties" in dump:
        table["properties"] = {"#" + entity: {"digest": value} for entity, value in dump["properties"].items()}
        table["columns"] = {name: {"digest": value} for name, value in dump["columns"].items()}
    for mode, geometry in dump["geometry"].items():
        table[f"geometry {mode}"] = measure(geometry)
        if geometry["model_origin"] is not None:
            table[f"origin {mode}"] = {"-": {"model origin": geometry["model_origin"]}}
    offered = set(SECTIONS) - NOT_OFFERED.get(surface, set())
    if set(table) != offered:
        raise ValueError(f"{surface} dump has sections {sorted(table)}, expected {sorted(offered)}")
    return table


def agree(a, b):
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(map(agree, a, b))
    if isinstance(a, float) or isinstance(b, float):
        return (isinstance(a, (int, float)) and isinstance(b, (int, float))
                and abs(a - b) <= ABSOLUTE + RELATIVE * max(abs(a), abs(b)))
    return a == b


def compare(file, tables):
    """Compare {surface: table}. Returns (number of fields compared, differences)."""
    compared, differences = 0, []
    for section in SECTIONS:
        offering = [surface for surface in SURFACES if surface in tables and section in tables[surface]]
        if section == "origin default":  # compared with the mode that the binding documents as its default
            pairs = [(surface, surface, f"origin {DEFAULT_MODE}") for surface in offering]
        else:
            pairs = [(surface, offering[0], section) for surface in offering[1:]]
        for surface, reference, base_section in pairs:
            rows, base = tables[surface][section], tables[reference][base_section]
            for entity in sorted(rows.keys() | base.keys()):
                if entity not in rows or entity not in base:
                    cells = [("present", entity in rows, entity in base)]
                else:
                    fields = list(dict.fromkeys([*base[entity], *rows[entity]]))
                    cells = [(f, rows[entity].get(f, "<missing>"), base[entity].get(f, "<missing>")) for f in fields]
                compared += len(cells)
                differences += [Difference(surface, file, section, entity, field, value, reference, expected)
                                for field, value, expected in cells if not agree(value, expected)]
    return compared, differences


def describe(d):
    return (f"{d.file}: {d.section}: {d.entity}: {d.field}: "
            f"{d.surface}={ascii(d.value)}, {d.reference}={ascii(d.expected)}")


def run(surface, files):
    command = SURFACES[surface]
    program = shutil.which(command[0])
    if program is None:
        raise RuntimeError(f"{command[0]} is not on PATH; install it or pass --skip {surface}")
    done = subprocess.run([program, *command[1:], *files], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, encoding="utf-8", errors="replace", cwd=ROOT)
    if done.returncode:
        raise RuntimeError(f"dumper returned {done.returncode}\n{(done.stdout[-2000:] + done.stderr[-4000:]).strip()}")
    dumps = json.loads(done.stdout.rstrip().rpartition("\n")[2])  # the dump is the last line
    if len(dumps) != len(files):
        raise RuntimeError(f"dumper returned {len(dumps)} dumps for {len(files)} files")
    return dumps


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", nargs="*", type=Path, help="IFC files (default: every fixture in testdata/)")
    parser.add_argument("--skip", action="append", default=[], choices=SURFACES, help="leave a surface out; repeatable")
    args = parser.parse_args()
    files = [path.resolve() for path in args.files] or FIXTURES
    names = [p.relative_to(ROOT).as_posix() if p.is_relative_to(ROOT) else p.as_posix() for p in files]
    failures, dumps = 0, {}
    for surface in SURFACES:
        if surface in args.skip:
            print(f"{surface}: SKIPPED (--skip {surface})")
            continue
        try:
            dumps[surface] = run(surface, files)
            missing = [s for s in SECTIONS if s in NOT_OFFERED.get(surface, ())]
            print(f"{surface}: {len(files)} files" + (f"; not offered: {', '.join(missing)}" if missing else ""))
        except (RuntimeError, ValueError, OSError) as error:
            failures += 1
            print(f"{surface}: FAILED: {ascii(str(error)) if not str(error).isascii() else error}")
    if len(dumps) < 2:
        print("FAIL: fewer than two surfaces ran, so nothing was compared")
        return 1

    compared, products = 0, 0
    for index, name in enumerate(names):
        tables = {surface: tabulate(surface, d[index]) for surface, d in dumps.items()}
        count, differences = compare(name, tables)
        compared += count
        products += len(next(iter(tables.values()))["geometry as-placed"])
        failures += len(differences)
        for d in differences:
            print(f"DIFFERENT {describe(d)}")
    if not args.files and not products:
        failures += 1
        print("no fixture has geometry, so no geometry was compared")
    print(f"{'FAIL' if failures else 'OK'}: {compared} values compared across {len(dumps)} surfaces and "
          f"{len(files)} files, {failures} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
