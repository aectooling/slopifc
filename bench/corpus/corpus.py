"""Audit and compare slopifc CLIs on a pinned corpus of real IFC models.

See README.md. Needs Python 3.11+ and numpy.
"""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import ctypes
import functools
import hashlib
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import time

import numpy as np

MANIFEST = Path(__file__).with_name("manifest.json")
TIMEOUT = 600
OPS = ("parse", "glb")
# Columns of the per-product table. Lengths are metres in the exported scene.
COLUMNS = ("triangles", "area", "volume", "open_edges", "crowded_edges", "degenerate",
           "x0", "y0", "z0", "x1", "y1", "z1")
BOUNDS = COLUMNS.index("x0")
LENGTH_TOLERANCE = 1e-3
RATIO_TOLERANCE = 1e-3


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


# ---------------------------------------------------------------- corpus files

def manifest_hash():
    return hashlib.sha256(MANIFEST.read_text("utf-8").encode()).hexdigest()


def load_manifest(only=None):
    models = json.loads(MANIFEST.read_text("utf-8"))["models"]
    if only:
        models = [m for m in models if re.search(only, m["id"])]
    if not models:
        sys.exit("no model matches")
    return models


def locate(model, roots):
    """Return a file with the pinned size. Git LFS pointers resolve to the object."""
    sha = model["sha256"]
    for root in roots[model["source"]]:
        for path in (root / model["path"],
                     root / ".git/lfs/objects" / sha[:2] / sha[2:4] / sha):
            if path.is_file() and path.stat().st_size == model["bytes"]:
                return path
    return None


def resolve(models, args):
    roots = {}
    for source in {m["source"] for m in models}:
        option = "gni" if source == "gni" else "corpora"
        root = getattr(args, option)
        if not root:
            sys.exit(f"the {source} models need --{option} or IFC_{option.upper()}")
        roots[source] = {"gni": [root, root.parent], "web-ifc": [root / "web-ifc-models"],
                         "certification": [root / "buildingsmart-samples"]}[source]
    found = [(m, locate(m, roots)) for m in models]
    missing = [m["id"] for m, path in found if path is None]
    if missing:
        # A smaller corpus would silently weaken every later comparison.
        sys.exit(f"{len(missing)} of {len(found)} models not found: {' '.join(missing[:20])}")
    return found


# ------------------------------------------------------------------- execution

def usage(process):
    """Exact peak memory and CPU time, read from the exited process handle."""
    class Memory(ctypes.Structure):
        _fields_ = [("cb", ctypes.c_uint32), ("faults", ctypes.c_uint32)] + [
            (name, ctypes.c_size_t) for name in
            ("peak_wset", "wset", "a", "b", "c", "d", "pagefile", "peak_pagefile")]
    handle = ctypes.c_void_p(int(process._handle))
    memory = Memory(cb=ctypes.sizeof(Memory))
    times = [ctypes.c_uint64() for _ in range(4)]
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    if not kernel.K32GetProcessMemoryInfo(handle, ctypes.byref(memory), memory.cb) or \
            not kernel.GetProcessTimes(handle, *map(ctypes.byref, times)):
        raise ctypes.WinError(ctypes.get_last_error())
    return {"cpu_ms": (times[2].value + times[3].value) / 1e4,
            "peak_rss": memory.peak_wset, "peak_commit": memory.peak_pagefile}


def launch(command, cwd):
    with open(cwd / "stdout", "wb") as out, open(cwd / "stderr", "wb") as err:
        start = time.perf_counter()
        process = subprocess.Popen(command, cwd=cwd, stdout=out, stderr=err)
        if os.name == "nt":
            try:
                code = process.wait(TIMEOUT)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                code = "timeout"
            ms = (time.perf_counter() - start) * 1e3
            used = usage(process)
        else:
            import threading
            expired = threading.Event()
            timer = threading.Timer(TIMEOUT, lambda: (expired.set(), process.kill()))
            timer.start()
            _, status, r = os.wait4(process.pid, 0)
            ms = (time.perf_counter() - start) * 1e3
            timer.cancel()
            process.returncode = os.waitstatus_to_exitcode(status)
            code = "timeout" if expired.is_set() else process.returncode
            unit = 1 if sys.platform == "darwin" else 1024
            used = {"cpu_ms": (r.ru_utime + r.ru_stime) * 1e3, "peak_rss": r.ru_maxrss * unit,
                    "peak_commit": None}
    return {"exit": code, "ms": round(ms, 2), **used}


def invoke(exe, source, op, cwd):
    """Run one operation. Returns its measurements and output signature."""
    for name in ("m.glb", "report.json"):
        (cwd / name).unlink(missing_ok=True)
    command = [exe, "parse", source]
    if op == "glb":
        command = [exe, "convert", source, "-o", "m.glb", "--geometry-report", "report.json",
                   "--diagnostic-capacity", "1000000"]
    result = launch(command, cwd)
    stdout = [line for line in (cwd / "stdout").read_bytes().splitlines()
              if not line.startswith((b"file:", b"convert:"))]  # these contain the path
    result["stdout"] = hashlib.sha256(b"\n".join(stdout)).hexdigest()
    if result["exit"] != 0:
        text = (cwd / "stderr").read_text("utf-8", "replace").replace(str(source), "<input>")
        result["error"] = text.strip()[:300]
    if (cwd / "m.glb").is_file():
        result["output"] = sha256(cwd / "m.glb")
    return result


# ------------------------------------------------------------------ mesh checks

def read_glb(path):
    # Not a memory map: an error would keep the file open and block cleanup.
    data = np.fromfile(path, np.uint8)
    header = data[:20].tobytes()
    size = int.from_bytes(header[12:16], "little")
    if header[:4] != b"glTF" or int.from_bytes(header[8:12], "little") != len(data):
        raise ValueError("bad GLB header")
    return json.loads(data[20:20 + size].tobytes()), data[28 + size:]


def array(doc, binary, index):
    a = doc["accessors"][index]
    view = doc["bufferViews"][a["bufferView"]]
    start = view.get("byteOffset", 0) + a.get("byteOffset", 0)
    dtype = np.dtype({5126: "<f4", 5125: "<u4", 5123: "<u2", 5121: "u1"}[a["componentType"]])
    width = {"VEC3": 3, "SCALAR": 1}[a["type"]]
    stride = view.get("byteStride", dtype.itemsize * width)
    return np.ndarray((a["count"], width), dtype, binary, start, (stride, dtype.itemsize))


def mesh_shape(doc, binary, mesh):
    """Positions, triangles, then open edge, crowded edge and zero-area triangle counts."""
    points, triangles, base = [], [], 0
    for primitive in mesh["primitives"]:
        p = array(doc, binary, primitive["attributes"]["POSITION"])
        t = array(doc, binary, primitive["indices"]).reshape(-1, 3).astype(np.int64)
        if primitive.get("mode", 4) != 4 or not len(t) or t.max() >= len(p):
            raise ValueError("bad primitive")
        points.append(p)
        triangles.append(t + base)
        base += len(p)
    points = np.concatenate(points).astype(np.float32) + np.float32(0)  # -0 equals +0
    if not np.isfinite(points).all():
        raise ValueError("non-finite position")
    # Shading splits vertices, so weld by exact position before counting edges.
    rows = np.ascontiguousarray(points).view("V12").ravel()
    _, first, ids = np.unique(rows, return_index=True, return_inverse=True)
    welded = ids.ravel()[np.concatenate(triangles)]
    points = points[first].astype(np.float64)
    collapsed = (welded == welded[:, [1, 2, 0]]).any(axis=1)
    p = points[welded]
    zero = (np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0]) == 0).all(axis=1)
    u, v = welded.ravel(), welded[:, [1, 2, 0]].ravel()
    keep = u != v
    low, high = np.minimum(u, v)[keep], np.maximum(u, v)[keep]
    _, inverse = np.unique(low * len(points) + high, return_inverse=True)
    # Each closed edge is used as often forwards as backwards.
    balance = np.bincount(inverse.ravel(), np.where(u < v, 1, -1)[keep])
    # More than two users is non-manifold even when the directions balance.
    crowded = np.bincount(inverse.ravel()) > 2
    return points, welded, int(np.abs(balance).sum()), int(crowded.sum()), int((collapsed | zero).sum())


def products(path):
    """Measure every exported product in placed, double precision coordinates."""
    doc, binary = read_glb(path)
    shapes = {}
    rows = {}
    parents = {child: i for i, node in enumerate(doc["nodes"]) for child in node.get("children", ())}

    @functools.cache
    def world(i):
        m = np.array(doc["nodes"][i].get("matrix", np.eye(4).ravel()), float).reshape(4, 4).T
        return world(parents[i]) @ m if i in parents else m

    for i, node in enumerate(doc["nodes"]):
        if "mesh" not in node:
            continue
        key = node["mesh"]
        if key not in shapes:
            shapes[key] = mesh_shape(doc, binary, doc["meshes"][key])
        points, t, *defects = shapes[key]
        m = world(i)
        if not np.isfinite(m).all():
            raise ValueError("non-finite placement")
        placed = points @ m[:3, :3].T
        # Volume from a local origin keeps precision far from the world origin.
        p = (placed - placed[0])[t]
        cross = np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0])
        row = [len(t), np.linalg.norm(cross, axis=1).sum() / 2,
               # A mirrored placement reverses the winding.
               np.einsum("ij,ij->", cross, p[:, 0]) / 6 * np.sign(np.linalg.det(m[:3, :3])), *defects]
        low, high = placed.min(axis=0) + m[:3, 3], placed.max(axis=0) + m[:3, 3]
        product = int(node["extras"]["ifcExpressId"])
        if product in rows:
            old = rows[product]
            rows[product] = np.concatenate((old[:BOUNDS] + row, np.minimum(old[BOUNDS:BOUNDS + 3], low),
                                            np.maximum(old[BOUNDS + 3:], high)))
        else:
            rows[product] = np.concatenate((row, low, high))
    ids = sorted(rows)
    return np.array(ids, np.int64), np.array([rows[i] for i in ids]).reshape(-1, len(COLUMNS))


# ----------------------------------------------------------------------- audit

def public(text, *paths):
    """The first line of an error, without local paths."""
    for path in paths:
        text = text.replace(str(path), "<path>")
    text = re.sub(r"""(?:\b[A-Za-z]:[\\/]|(?<![\w<.])/)[^"'\n]*""", "<path>", text.strip())
    return text.partition("\n")[0][:300]


def repair(exe, source, cwd):
    """Repair the source, then its output. Returns the record and any failures."""
    row, failures, given = {}, [], source
    for name in ("first", "second"):
        output = cwd / f"{name}.ifc"
        code = launch([exe, "repair-geometry", given, "-o", output.name], cwd)["exit"]
        row[name] = {"exit": code}
        if code != 0:
            row[name]["error"] = public((cwd / "stderr").read_text("utf-8", "replace"), source, cwd)
            return row, [f"{name} repair failed"]
        if not output.is_file():
            return row, [f"{name} repair wrote no output"]
        row[name]["sha256"] = sha256(output)
        given = output
    if row["first"]["sha256"] != row["second"]["sha256"]:
        failures.append("second repair changed the file")
    (cwd / "second.ifc").unlink()
    return row, failures


def audit_model(job, *, repaired=False, reports=False):
    exe, model, source, out = job
    if sha256(source) != model["sha256"]:
        raise RuntimeError(f"{model['id']}: content does not match the manifest")
    row = {"id": model["id"], "sha256": model["sha256"]}
    with tempfile.TemporaryDirectory(dir=out) as directory:
        cwd = Path(directory)
        if repaired:
            result, failures = repair(exe, source, cwd)
            if sha256(source) != model["sha256"]:
                failures.append("source changed")
            if failures:
                raise RuntimeError(f"{model['id']}: {', '.join(failures)}")
            row["repaired_sha256"] = result["first"]["sha256"]
            source = cwd / "first.ifc"
        row["parse"] = invoke(exe, source, "parse", cwd)
        text = (cwd / "stdout").read_text("utf-8", "replace")
        for key in ("schema", "instances"):
            match = re.search(rf"^{key}: (\S+)", text, re.M)
            row[key] = match and match[1]
        row["glb"] = invoke(exe, source, "glb", cwd)
        report = cwd / "report.json"
        if report.is_file():
            data = json.loads(report.read_bytes())
            counts = data["counts"]
            occurrences = counts["occurrences"]
            row["report"] = {
                "failure": data["failure"], "truncated": data["truncated"],
                "attempted": counts["attempted_products"], "exported": counts["exported_products"],
                "products": counts["products"],
                "items": {k: occurrences[k] for k in ("attempted_items", "emitted_items",
                          "empty_items", "unsupported_items", "failed_items", "partial_items")},
                "reasons": {k: v for k, v in occurrences["reasons"].items() if v},
                "details": Counter(),
            }
            for r in data["records"]:
                row["report"]["details"][f"{r['reason']}/{r['detail']}/{r['origin']}"] += r["occurrences"]
            if reports:
                report.replace(out / "reports" / f"{model['id']}.json")
        if "output" in row["glb"]:
            try:
                ids, table = products(cwd / "m.glb")
                np.savez_compressed(out / "products" / f"{model['id']}.npz", ids=ids, table=table)
                total = table.sum(axis=0)
                row["mesh"] = {"products": len(ids), "triangles": int(total[0]),
                               "area": round(total[1], 4), "open_edges": int(total[3]),
                               "open_products": int((table[:, 3] > 0).sum()),
                               "crowded_edges": int(total[4]), "degenerate": int(total[5])}
            except (ValueError, KeyError, IndexError, TypeError) as error:
                row["mesh_error"] = f"{type(error).__name__}: {error}"
    return row


def audit(args):
    models = resolve(load_manifest(args.only), args)
    args.out.mkdir(parents=True, exist_ok=True)
    out = args.out.resolve()
    if any(out.iterdir()):
        sys.exit(f"{out} is not empty")
    (out / "products").mkdir()
    if args.reports:
        (out / "reports").mkdir()
    inspect = functools.partial(audit_model, repaired=args.repaired, reports=args.reports)
    exe = args.exe.resolve()
    start = time.time()
    models.sort(key=lambda m: -m[0]["bytes"])
    rows = []
    with ProcessPoolExecutor(args.jobs) as pool:
        for row in pool.map(inspect, [(exe, m, path, out) for m, path in models]):
            rows.append(row)
    rows.sort(key=lambda r: r["id"])
    head = {"exe_sha256": sha256(exe), "models": len(rows), "only": args.only, "jobs": args.jobs,
            "manifest_sha256": manifest_hash(), "repaired": args.repaired,
            "seconds": round(time.time() - start, 1)}
    with open(out / "audit.jsonl", "w", encoding="utf-8", newline="\n") as f:
        for row in [head, *rows]:
            f.write(json.dumps(row) + "\n")
    print(json.dumps({**head, **summary(rows)}, indent=1))


def summary(rows):
    total = Counter()
    for r in rows:
        total[f"parse exit {r['parse']['exit']}"] += 1
        total[f"glb exit {r['glb']['exit']}"] += 1
        total["mesh errors"] += "mesh_error" in r
        for k, v in r.get("mesh", {}).items():
            total[f"mesh {k}"] += v
        report = r.get("report")
        if report:
            total["attempted products"] += report["attempted"]
            total["exported products"] += report["exported"]
            total["fully complete models"] += report["products"]["complete"] == report["attempted"]
            for k, v in report["products"].items():
                total[f"{k} products"] += v
    return {k: round(v, 3) for k, v in total.items()}


# --------------------------------------------------------------------- compare

def read_audit(directory):
    """Load an audit. Refuse one that is stale or incomplete, so that no model drops out unseen."""
    try:
        head, *rows = map(json.loads, (directory / "audit.jsonl").read_text("utf-8").splitlines())
        ids = [r["id"] for r in rows]
        content = {r["id"]: r["sha256"] for r in rows}
        stale = head["manifest_sha256"] != manifest_hash()
        only = head["only"]
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"{directory}: unreadable audit: {error}")
    repeated = [k for k, n in Counter(ids).items() if n > 1]
    if repeated:
        sys.exit(f"{directory}: duplicate rows: {' '.join(repeated[:20])}")
    if stale:
        sys.exit(f"{directory}: made with another manifest, audit again")
    expected = {m["id"]: m["sha256"] for m in load_manifest(only)}
    if wrong := sorted(k for k in content.keys() | expected.keys() if content.get(k) != expected.get(k)):
        sys.exit(f"{directory}: {len(wrong)} models missing, unknown or changed: {' '.join(wrong[:20])}")
    repaired = head.get("repaired", False)
    for row in rows:
        digest = row.get("repaired_sha256")
        if not isinstance(repaired, bool) or repaired != ("repaired_sha256" in row) or (
                repaired and not (isinstance(digest, str) and re.fullmatch("[0-9a-f]{64}", digest))):
            sys.exit(f"{directory}: {row['id']}: missing or inconsistent repair metadata")
        if "mesh" in row:
            try:
                with np.load(directory / "products" / f"{row['id']}.npz") as data:
                    sizes = {len(data["ids"]), len(data["table"])}
            except (OSError, ValueError, KeyError) as error:
                sys.exit(f"{directory}: {row['id']}: unreadable product table: {error}")
            if sizes != {row["mesh"]["products"]}:
                sys.exit(f"{directory}: {row['id']}: product table does not match the audit")
    return head, dict(zip(ids, rows))


def broken(row):
    """Results that are wrong whatever they are compared with."""
    if "mesh_error" in row:
        yield "invalid mesh"
    if row["glb"]["exit"] == 0:
        if "report" not in row:
            yield "export succeeded without a report"
        elif row["report"]["truncated"]:
            yield "report truncated"
        if "output" not in row["glb"]:
            yield "export succeeded without a mesh"


def compare_products(a, b):
    """Yield (kind, product, before, after) for every product that changed."""
    ids_a, ids_b = a["ids"], b["ids"]
    for i in np.setdiff1d(ids_a, ids_b):
        yield "lost product", i, None, None
    for i in np.setdiff1d(ids_b, ids_a):
        yield "+new product", i, None, None
    _, ia, ib = np.intersect1d(ids_a, ids_b, return_indices=True)
    ids, x, y = ids_a[ia], a["table"][ia], b["table"][ib]
    shift = np.abs(x[:, BOUNDS:] - y[:, BOUNDS:]).max(axis=1, initial=0)
    for i in np.flatnonzero(shift > LENGTH_TOLERANCE):
        yield "bounds moved (m)", ids[i], 0.0, shift[i]

    def differs(c, floor, mask):
        d = np.abs(x[:, c] - y[:, c])
        return np.flatnonzero(mask & (d > floor) & (d > RATIO_TOLERANCE * np.abs(x[:, c])))
    for i in differs(1, 1e-4, True):
        yield "area (m2)", ids[i], x[i, 1], y[i, 1]
    # The signed volume of an open mesh depends on the origin, so skip those.
    for i in differs(2, 1e-6, (x[:, 3] == 0) & (y[:, 3] == 0)):
        yield "volume (m3)", ids[i], x[i, 2], y[i, 2]
    for c, name in ((3, "open edges"), (4, "non-manifold edges"), (5, "degenerate triangles")):
        for i in np.flatnonzero(y[:, c] > x[:, c]):
            yield name, ids[i], x[i, c], y[i, c]
        for i in np.flatnonzero(y[:, c] < x[:, c]):
            yield f"+fewer {name}", ids[i], x[i, c], y[i, c]


def compare_model(a, b, dir_a, dir_b):
    """Yield changes. + marks an improvement and ~ a note. Neither offsets a regression."""
    if a["sha256"] != b["sha256"]:
        yield "input changed", None, a["sha256"], b["sha256"]
        return
    if a.get("repaired_sha256") != b.get("repaired_sha256"):
        yield "~repair output changed", None, a.get("repaired_sha256"), b.get("repaired_sha256")
    for op in OPS:
        x, y = a[op]["exit"], b[op]["exit"]
        if x != y:
            # Two different failures have no order, so that is only a note.
            # A new timeout or crash is always worse than a reported error.
            crashed = not isinstance(y, int) or y < 0 or y > 255
            yield ("+" if y == 0 else "" if x == 0 or crashed else "~") + f"{op} exit", None, x, y
    if a["parse"]["exit"] == b["parse"]["exit"] == 0 and a["parse"]["stdout"] != b["parse"]["stdout"]:
        yield "parse summary changed", None, None, None
    old, new = set(broken(a)), set(broken(b))
    for name in sorted(old | new):
        yield ("~still: " if name in old & new else "+fixed: " if name in old else "") + name, None, None, None
    x, y = a.get("report"), b.get("report")
    if x and not y:
        yield "report missing", None, None, None
    if x and y:
        if x["failure"] != y["failure"]:
            yield ("" if y["failure"] else "+") + "report failure", None, x["failure"], y["failure"]
        for name, p, q in [("attempted products", x["attempted"], y["attempted"]),
                           ("exported products", x["exported"], y["exported"])] + [
                          (k, x["items"][k], y["items"][k]) for k in ("attempted_items", "emitted_items")]:
            if p != q:
                yield ("fewer " if q < p else "+more ") + name, None, p, q

        def levels(report):
            # Going from unsupported to partial is better, so partial only counts
            # together with everything below it.
            bad = ("empty", "unsupported", "failed")
            counts = {f"products {k}": report["products"][k] for k in bad}
            counts["products not complete"] = sum(counts.values()) + report["products"]["partial"]
            items = {f"{k}_items": report["items"][f"{k}_items"] for k in bad}
            items["items not complete"] = sum(items.values()) + report["items"]["partial_items"]
            return Counter(counts | items | {f"reason {k}": v for k, v in report["reasons"].items()} |
                           {f"detail {k}": v for k, v in report["details"].items()})
        p, q = levels(x), levels(y)
        for name in sorted(p | q):
            if p[name] != q[name]:
                yield ("+fewer " if q[name] < p[name] else "more ") + name, None, p[name], q[name]
    if "mesh" in a and "mesh" not in b:
        yield "mesh missing", None, None, None
    if "mesh" in a and "mesh" in b and a["glb"]["output"] != b["glb"]["output"]:
        name = f"products/{a['id']}.npz"
        with np.load(dir_a / name) as p, np.load(dir_b / name) as q:
            yield from compare_products(p, q)


def same_glb(a, b):
    """Two failed conversions with no output do not count as an identical file."""
    return a["exit"] == b["exit"] == 0 and a.get("output") is not None and a["output"] == b.get("output")


def cross_parse(args, before, after):
    """Check both parsers on each of two different, reproducible repairs."""
    if (not before.get("repaired_sha256") or not after.get("repaired_sha256")
            or before["repaired_sha256"] == after["repaired_sha256"]
            or not before.get("schema") or before["schema"] != after.get("schema")):
        return False
    [(model, path)] = resolve(load_manifest("^" + re.escape(before["id"]) + "$"), args)
    if sha256(path) != model["sha256"]:
        raise RuntimeError(f"{before['id']}: input changed before parser cross-check")
    for own, peer, row in ((args.before, args.after, before), (args.after, args.before, after)):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp)
            repaired, errors = repair(own.resolve(), path, cwd)
            if errors or repaired["first"]["sha256"] != row["repaired_sha256"] or sha256(path) != model["sha256"]:
                raise RuntimeError(f"{before['id']}: repair changed during parser cross-check")
            result = invoke(peer.resolve(), cwd / "first.ifc", "parse", cwd)
            if result["exit"] != 0 or result["stdout"] != row["parse"]["stdout"]:
                return False
    return True


def compare(args, *, check_args=None):
    (old, a), (new, b) = read_audit(args.before), read_audit(args.after)
    if old.get("repaired", False) != new.get("repaired", False):
        sys.exit("cannot compare a raw audit with a repaired audit")
    if a.keys() != b.keys():
        sys.exit("the audits cover different corpora")
    found = {"": Counter(), "+": Counter(), "~": Counter()}
    models = {}
    records = []
    for key in a:
        for kind, product, x, y in compare_model(a[key], b[key], args.before, args.after):
            if kind == "parse summary changed" and check_args and cross_parse(check_args, a[key], b[key]):
                kind = "~both parsers agree on each distinct repair"
                x, y = a[key].get("instances"), b[key].get("instances")
            sign = kind[0] if kind[0] in "+~" else ""
            kind = kind.removeprefix(sign)
            found[sign][kind] += 1
            if not sign:
                models.setdefault(key, Counter())[kind] += 1
            records.append({"id": key, "change": {"": "regression", "+": "improvement", "~": "note"}[sign],
                            "kind": kind, "product": None if product is None else int(product),
                            "before": x, "after": y})
    regressions = found[""]
    if args.json:
        with open(args.json, "w", encoding="utf-8", newline="\n") as f:
            for record in records:
                f.write(json.dumps(record) + "\n")
    same = sum(same_glb(a[k]["glb"], b[k]["glb"]) for k in a)
    corpus = len(load_manifest())
    print(f"{len(a)} models, {same} with the same GLB output" +
          (f" (SUBSET of {corpus})" if len(a) != corpus else ""))
    before, after = summary(a.values()), summary(b.values())
    for k in before | after:
        if before.get(k, 0) != after.get(k, 0):
            print(f"  {k}: {before.get(k, 0)} -> {after.get(k, 0)}")
    print("improvements:", dict(found["+"]) or "none")
    print("notes:", dict(found["~"]) or "none")
    print("REGRESSIONS:" if regressions else "regressions: none", dict(regressions) or "")
    for key, kinds in sorted(models.items(), key=lambda kv: -sum(kv[1].values())):
        print(f"  {key}: {dict(kinds)}")
    return 1 if regressions else 0


# ---------------------------------------------------------------------- timing

def pick(models, count):
    """Evenly spaced by size, always including the largest."""
    models.sort(key=lambda m: m[0]["bytes"])
    if not count or count >= len(models):
        return models
    step = (len(models) - 1) / max(count - 1, 1)
    return [models[len(models) - 1 - round(i * step)] for i in range(count)][::-1]


def measure(exes, model, source, op, repeat, cwd, flags, first=0):
    """One untimed pair, then pairs that alternate which executable goes first."""
    runs = ([], [])
    for i in range(repeat + 1):
        for which in ((0, 1) if (i + first) % 2 else (1, 0)):
            result = invoke(exes[which], source, op, cwd)
            runs[which].append(result)
    row = {"id": model["id"], "op": op}
    for name, group in zip(("before", "after"), runs):
        if len({(r["exit"], r["stdout"], r.get("output")) for r in group}) != 1:
            flags.append(f"{model['id']} {op}: {name} output varies between runs")
        row[name] = {"exit": group[0]["exit"], **{k: [r[k] for r in group[1:]] for k in
                     ("ms", "cpu_ms", "peak_rss", "peak_commit")}}
    return row


def timing(args):
    models = pick(resolve(load_manifest(args.only), args), args.sample)
    exes = [args.before.resolve(), args.after.resolve()]
    rows, flags, repeats = [], [], []
    with tempfile.TemporaryDirectory() as directory:
        cwd = Path(directory)
        for n, (model, source) in enumerate(models):
            if sha256(source) != model["sha256"]:  # also warms the file cache
                sys.exit(f"{model['id']}: content does not match the manifest")
            rows += [measure(exes, model, source, op, args.repeat, cwd, flags, n) for op in OPS]
        found = {model["id"]: (model, source) for model, source in models}

        def confirm(row):
            repeats.append(measure(exes, *found[row["id"]], row["op"], max(7, 2 * args.repeat + 1), cwd, flags))
            return repeats[-1]
        code = guard(rows, flags, args, confirm)
    if args.json:
        with open(args.json, "w", encoding="utf-8", newline="\n") as f:
            for row in rows + [{**r, "confirmation": True} for r in repeats]:
                f.write(json.dumps(row) + "\n")
    return code


def slower(row, metric, scale, limit, floor):
    """Medians when a model exceeds both the relative and the absolute limit."""
    p, q = (statistics.median(row[s][metric]) / scale for s in ("before", "after"))
    return (p, q) if q > p * (1 + limit) and q - p > floor else None


def change(p, q):
    return f"{q / p - 1:+.1%}" if p else "from zero"


def guard(rows, flags, args, confirm):
    mib = 1 << 20
    # metric, unit, scale, limit for one model, its absolute floor, limit for the total
    metrics = (("ms", "ms", 1, args.time_each, args.time_floor, args.time_total),
               ("cpu_ms", "ms", 1, None, None, args.cpu_total),
               ("peak_rss", "MiB", mib, args.memory_each, 8, args.memory_total),
               ("peak_commit", "MiB", mib, args.memory_each, 8, args.memory_total))
    for op in OPS:
        # A fast failure is not a speedup. Totals only use pairs that both succeed.
        used = [r for r in rows if r["op"] == op and r["before"]["exit"] == r["after"]["exit"] == 0]
        flags += [f"{r['id']} {op}: exit {r['before']['exit']} -> {r['after']['exit']}"
                  for r in rows if r["op"] == op and r["before"]["exit"] != r["after"]["exit"]]
        if not used:
            flags.append(f"{op}: no model succeeded with both executables, nothing was checked")
            continue
        print(f"{op}: {len(used)} of {sum(r['op'] == op for r in rows)} models timed")
        present = [m for m in metrics if used[0]["before"][m[0]][0] is not None]
        limited = [m for m in present if m[3] is not None]
        # A few samples cannot tell one slow model from machine noise. Replace each
        # suspect with a fresh, longer run, then judge models and totals on that.
        for i, row in enumerate(list(used)):
            suspect = [m[0] for m in limited if slower(row, *m[:1], *m[2:5])]
            if suspect:
                used[i] = confirm(row)
                exits = [used[i][s]["exit"] for s in ("before", "after")]
                if exits != [0, 0]:
                    flags.append(f"{row['id']} {op}: exit {exits[0]} -> {exits[1]} when repeated")
                    used[i] = None
                    continue
                held = [m[0] for m in limited if slower(used[i], *m[:1], *m[2:5])]
                print(f"    {row['id']}: {' '.join(suspect)} above limit, after repeating: {' '.join(held) or 'ok'}")
        used = [r for r in used if r]
        for metric, unit, scale, each, floor, total_limit in present if used else ():
            pairs = [[statistics.median(r[s][metric]) / scale for s in ("before", "after")] for r in used]
            x, y = (sum(p[i] for p in pairs) for i in (0, 1))
            if not x and not y:
                print(f"  {metric}: below timer resolution")
                continue
            middle = statistics.median([q / p for p, q in pairs if p] or [1])
            print(f"  {metric:11} {x:10.1f} -> {y:10.1f} {unit:3}  total {change(x, y)}  median model {middle - 1:+.1%}")
            # Windows counts CPU time in 16 ms ticks, which says nothing about tiny totals.
            if y > x * (1 + total_limit) and y - x > (floor or 0) and (metric != "cpu_ms" or max(x, y) >= 1000):
                flags.append(f"{op} {metric}: total {change(x, y)}")
            for r in used:
                if each is not None and (worse := slower(r, metric, scale, each, floor)):
                    p, q = worse
                    flags.append(f"{r['id']} {op} {metric}: {p:.1f} -> {q:.1f} {unit} ({change(p, q)})")
    print("GUARDRAILS EXCEEDED:" if flags else "guardrails: ok")
    for flag in flags:
        print("  " + flag)
    return 1 if flags else 0


def check(args):
    """Audit both paths before measuring, and keep evidence even if comparison fails."""
    args.out.mkdir(parents=True, exist_ok=True)
    if any(args.out.iterdir()):
        sys.exit(f"{args.out} is not empty")
    failed = 0
    for mode in ("raw", "repaired"):
        pair = {}
        for side in ("before", "after"):
            pair[side] = args.out / f"{mode}-{side}"
            audit(argparse.Namespace(exe=getattr(args, side), out=pair[side], repaired=mode == "repaired",
                                     reports=args.reports, jobs=args.jobs, only=args.only,
                                     corpora=args.corpora, gni=args.gni))
        failed |= compare(argparse.Namespace(**pair, json=args.out / f"{mode}.jsonl"),
                          check_args=args if mode == "repaired" else None)
    args.json = args.out / "time.jsonl"
    return failed | timing(args)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)

    def command(name, text, corpus=True):
        p = commands.add_parser(name, help=text)
        if corpus:
            p.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA") or None,
                           help="ifc-bench corpus cache ($IFC_CORPORA)")
            p.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI") or None,
                           help="GNI BIM dataset directory ($IFC_GNI)")
            p.add_argument("--only", help="regular expression on model ids")
        return p
    p = command("audit", "record statuses and per-product geometry for one CLI")
    p.add_argument("exe", type=Path)
    p.add_argument("out", type=Path, help="new or empty directory")
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--repaired", action="store_true",
                   help="require a byte-stable second repair and audit every repaired model")
    p.add_argument("--reports", action="store_true", help="retain full diagnostic reports in the audit directory")
    p = command("compare", "fail on any regression between two audits", corpus=False)
    p.add_argument("before", type=Path)
    p.add_argument("after", type=Path)
    p.add_argument("--json", type=Path, help="write every change as JSON lines")
    for name, description in (("time", "paired serial timing and peak memory guardrails"),
                              ("check", "compare raw and repaired geometry, then time both CLIs")):
        p = command(name, description)
        if name == "check":
            p.add_argument("--candidate", dest="after", type=Path, required=True)
            p.add_argument("before", type=Path)
            p.add_argument("out", type=Path, help="new or empty directory")
            p.add_argument("--jobs", type=int, default=4)
            p.add_argument("--reports", action="store_true")
        else:
            p.add_argument("before", type=Path)
            p.add_argument("after", type=Path)
            p.add_argument("--json", type=Path)
        p.add_argument("--repeat", type=int, default=3)
        p.add_argument("--sample", type=int, help="only this many models, evenly spaced by size")
        p.add_argument("--time-each", type=float, default=0.10)
        p.add_argument("--time-total", type=float, default=0.03)
        p.add_argument("--cpu-total", type=float, default=0.05)
        p.add_argument("--time-floor", type=float, default=5, help="ignore smaller changes, in ms")
        p.add_argument("--memory-each", type=float, default=0.05)
        p.add_argument("--memory-total", type=float, default=0.02)
    args = parser.parse_args()
    for name in ("jobs", "repeat", "sample"):
        if getattr(args, name, None) is not None and getattr(args, name) < 1:
            parser.error(f"--{name} must be at least 1")
    sys.exit({"audit": audit, "compare": compare, "time": timing, "check": check}[args.command](args))


if __name__ == "__main__":
    main()
